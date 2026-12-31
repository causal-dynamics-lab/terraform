#!/usr/bin/env bash
# Stages a TeamMind bundle: the folder the `artifacts` variable names, the only way a server gets Olyvr and the memory
# API (bootstrap.sh, step 3); servers never fetch source. BUNDLE's tools_commit is this repo's commit (the backup
# tools come from here), not Olyvr's.
#
#   teammind-stage.sh --installer <file> [--with-olyvr] s3://bucket/teammind
#   teammind-stage.sh --appimage <file> --memory <file> [--track dev|beta|stable] s3://bucket/teammind
#   teammind-stage.sh --appimage <file> --memory <file> gs://bucket/teammind
#   teammind-stage.sh --appimage <file> --memory <file> https://<account>.blob.core.windows.net/<container>/teammind
#   teammind-stage.sh --memory <file> gs://bucket/teammind      # no Olyvr: for a server with olyvr_track set
#
# --installer is the TeamMind download from your Olyvr account, olyvr-teammind-<version>-linux-x86_64.tar.gz: the memory
# API comes out of it, and with --with-olyvr its Olyvr AppImage too. The other forms take the files one by one:
# --appimage is Olyvr's Linux AppImage (--track says which services it uses), --memory the linux-x86_64 archive of
# the memory API, reasonara-memory-<tag>-linux-x86_64.tar.gz, for the tag memory_release names. The backup tools
# come from this checkout.
#
# Without --appimage or --with-olyvr the bundle holds no Olyvr, for a server that installs the public AppImage of its
# olyvr_track; it goes to <dest>/memory-<tag>/.
# Writes <dest>/<track>-<version>/ (olyvr.AppImage, reasonara-memory.tar.gz, teammind-tools.tar.gz, BUNDLE with what
# went in, SHA256SUMS), so bundles of different tracks sit side by side; uploads it with your AWS credentials when DEST is
# s3://, your gcloud login when it is gs://, or your az login when it is an Azure Blob container (you need Storage Blob
# Data Contributor on it), and prints the two variables to set. Switching a server between bundles is those two values
# (README.md).
# A DEST without a scheme is a local folder, for serving over https:// some other way.
set -euo pipefail

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
appimage=""; memory=""; track=""; installer=""; with_olyvr=0
while [ $# -gt 1 ]; do
  case $1 in
    --with-olyvr) with_olyvr=1; shift; continue ;;
    --installer) installer=$2 ;;
    --appimage) appimage=$2 ;;
    --memory) memory=$2 ;;
    --track) track=$2 ;;
    *) usage ;;
  esac
  shift 2
done
[ $# -eq 1 ] || usage
dest=${1%/}
if [ -n "$installer" ]; then
  [ -z "$appimage$memory$track" ] || usage
else
  if [ -z "$memory" ] || [ "$with_olyvr" = 1 ]; then usage; fi
fi
here=$(cd "$(dirname "$0")" && pwd)
bootstrap=$here/../bootstrap

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
out=$work/bundle; mkdir -p "$out"

version=""; memory_tag=""
if [ -n "$installer" ]; then
  [ -f "$installer" ] || { echo "no installer at $installer" >&2; exit 1; }
  root=$(tar -tzf "$installer" | sed -n 's|^\(olyvr-teammind-[A-Za-z0-9._-]*\)/bundle/BUNDLE$|\1|p')
  [ -n "$root" ] || { echo "$installer isn't a TeamMind installer download" >&2; exit 1; }
  members="BUNDLE reasonara-memory.tar.gz"
  [ "$with_olyvr" = 0 ] || members="$members olyvr.AppImage"
  in=$work/installer/$root/bundle
  mkdir -p "$work/installer"
  # Only what is used is unpacked, and each file is checked against the installer's own SHA256SUMS.
  # shellcheck disable=SC2086,SC2046  # plain file names
  tar -xzf "$installer" -C "$work/installer" $(printf "$root/bundle/%s " SHA256SUMS $members)
  for m in $members; do
    (cd "$in" && grep -E "^[0-9a-f]{64}  ${m//./\\.}\$" SHA256SUMS | sha256sum -c - >/dev/null) \
      || { echo "the installer is damaged: $m doesn't match its SHA256SUMS" >&2; exit 1; }
  done
  val() { sed -n "s/^$1=//p" "$in/BUNDLE"; }
  memory=$in/reasonara-memory.tar.gz
  memory_tag=$(val memory_release)
  [[ $memory_tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[a-z]+\.[0-9]+)?$ ]] || { echo "the installer names no memory release" >&2; exit 1; }
  if [ "$with_olyvr" = 1 ]; then
    appimage=$in/olyvr.AppImage
    version=$(val olyvr_version); track=$(val olyvr_track)
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-z]+\.[0-9]+)?$ ]] || { echo "the installer names no Olyvr version" >&2; exit 1; }
  fi
fi
[ -z "$appimage" ] || [ -f "$appimage" ] || { echo "no AppImage at $appimage" >&2; exit 1; }
[ -f "$memory" ] || { echo "no memory archive at $memory" >&2; exit 1; }
if [ -n "$appimage" ]; then
  case $track in dev|beta|stable) ;; *) echo "the build's track is '$track': give --track dev, beta or stable" >&2; exit 1 ;; esac
fi
tar -tzf "$memory" reasonara-memory/pyproject.toml >/dev/null 2>&1 \
  || { echo "$memory isn't a memory API archive (no reasonara-memory/pyproject.toml)" >&2; exit 1; }
# Only a compiled release goes to a server: a source archive has no COMPILED.
tar -tzf "$memory" reasonara-memory/COMPILED >/dev/null 2>&1 \
  || { echo "$memory isn't a compiled memory API release (no reasonara-memory/COMPILED)" >&2; exit 1; }

# Files given one by one are named as they are published, Olyvr-<version>-x86_64.AppImage and
# reasonara-memory-<tag>[-<platform>].tar.gz: a name that doesn't match is refused, not guessed at.
if [ -z "$installer" ]; then
  memory_tag=$(basename "$memory" | sed -nE 's/^reasonara-memory-(v[0-9]+\.[0-9]+\.[0-9]+(-[a-z]+\.[0-9]+)?)(-(linux|windows|macos)-[a-z0-9_]+)?\.tar\.gz$/\1/p')
  [ -n "$memory_tag" ] || { echo "can't read the release tag from $(basename "$memory") (reasonara-memory-<tag>-<platform>.tar.gz)" >&2; exit 1; }
  if [ -n "$appimage" ]; then
    version=$(basename "$appimage" | sed -n 's/^Olyvr-\(.*\)-x86_64\.AppImage$/\1/p')
    [ -n "$version" ] || { echo "can't read the version from $(basename "$appimage")" >&2; exit 1; }
  fi
fi
files="reasonara-memory.tar.gz teammind-tools.tar.gz BUNDLE"
if [ -n "$appimage" ]; then
  cp "$appimage" "$out/olyvr.AppImage"
  files="olyvr.AppImage $files"
fi
cp "$memory" "$out/reasonara-memory.tar.gz"
tar -czf "$out/teammind-tools.tar.gz" -C "$bootstrap" teammind-backup.sh teammind-restore.sh teammind-check-sftp.sh teammind-check.sh \
  teammind-monitoring.sh teammind-sandbox.sh
cat > "$out/BUNDLE" <<EOF
olyvr_version=$version
olyvr_track=$track
memory_release=$memory_tag
tools_commit=$(git -C "$here" rev-parse HEAD 2>/dev/null || echo unknown)
staged=$(date -u +%FT%TZ)
EOF
# shellcheck disable=SC2086  # a list of plain file names
(cd "$out" && sha256sum $files > SHA256SUMS)
sums=$(sha256sum "$out/SHA256SUMS" | cut -d' ' -f1)

if [ -n "$version" ]; then folder=$dest/$track-$version; else folder=$dest/memory-$memory_tag; fi
case $dest in
  s3://*) aws s3 cp --only-show-errors --recursive "$out" "$folder" ;;
  gs://*) gcloud storage cp --quiet "$out"/* "$folder/" ;;
  https://*.blob.core.windows.net/*)
    rest=${folder#https://}; account=${rest%%.*}; rest=${rest#*/}; container=${rest%%/*}
    az storage blob upload-batch --only-show-errors --auth-mode login --overwrite --account-name "$account" \
      -d "$container" --destination-path "${rest#*/}" -s "$out" >/dev/null ;;
  *://*) echo "DEST is an s3:// or gs:// folder, an Azure Blob container URL, or a local folder" >&2; exit 1 ;;
  *) mkdir -p "$folder" && cp "$out"/* "$folder/" ;;
esac

cat "$out/BUNDLE"
echo
echo "artifacts        = \"$folder\""
echo "artifacts_sha256 = \"$sums\""
echo "memory_release   = \"$memory_tag\""
