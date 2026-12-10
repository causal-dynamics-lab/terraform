<#
.SYNOPSIS
  Sets up TeamMind on an existing Ubuntu 24.04 server (CLOUD=host) from Windows, with no WSL, Git Bash or Docker.

.DESCRIPTION
  The Windows twin of operator/teammind-host.sh, from the same settings file (operator/teammind.conf.host.example).
  It uses only what Windows 10 and 11 ship (ssh.exe, scp.exe, tar.exe, curl.exe), plus age-keygen.exe the first time,
  to make your backup keys. The setup itself runs on the server: this script copies the scripts, the settings and the
  files they name there, runs operator/teammind-host.sh on the server with HOST=local, and brings back the reader token
  and the backup signing key.

    1. checks the server's ssh host key against host\.known-hosts\<name> (written from its console) and sudo;
    2. runs bootstrap/teammind-preflight.sh on the server, before anything else of ours is there;
    3. makes your age keys here if missing: only their public halves go to the server;
    4. installs jq, curl and dig on the server if missing (the setup scripts need them);
    5. copies the scripts, the settings, the memory archive and the secret files to ~/.teammind/<name>/ on the server
       (mode 700), and runs teammind-host.sh there: stage, copy, secrets, DNS, bootstrap, finish;
    6. copies the reader token and the signing key back here, and deletes the secret files and the archive there.

  The memory engine comes from MEMORY_ARCHIVE, the file Cielara sent (no GitHub on Windows). Safe to rerun: change the
  settings file and run it again.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File operator\teammind-host.ps1 host\teammind.conf
#>
param([Parameter(Mandatory = $true, Position = 0)][string]$Conf)

# Continue, not Stop: Windows PowerShell 5.1 turns a native command's stderr into errors, and Stop would end the script
# on ssh's first warning. Every native call's exit code is checked instead.
$ErrorActionPreference = 'Continue'
Set-StrictMode -Version 2

function Die([string]$Message) { Write-Host "error: $Message" -ForegroundColor Red; exit 1 }
function Say([string]$Message) { Write-Host ""; Write-Host "==> $Message" -ForegroundColor Cyan }
function Expand-Home([string]$Path) {
  if ($Path -match '^~[\\/]') { return (Join-Path $HOME $Path.Substring(2)) }
  return $Path
}
# A value for bash, single-quoted. The settings checks on the server refuse what doesn't belong; a quote can't be in it.
function Bash-Quote([string]$Value) {
  if ($Value.Contains("'")) { Die "a setting holds a single quote, which isn't allowed: $Value" }
  return "'" + $Value + "'"
}

# ---------- tools ----------
foreach ($t in 'ssh', 'scp', 'tar', 'curl') {
  if (-not (Get-Command "$t.exe" -ErrorAction SilentlyContinue)) {
    Die "$t.exe isn't on this machine: Settings > System > Optional features > OpenSSH Client (Windows 10 1809 or newer has it)"
  }
}

# ---------- the settings ----------
if (-not (Test-Path -LiteralPath $Conf -PathType Leaf)) { Die "no settings file at $Conf (copy operator\teammind.conf.host.example)" }
$ConfPath = (Resolve-Path -LiteralPath $Conf).Path
$Here = Split-Path -Parent $PSScriptRoot   # olyvr-teammind\

# The settings file is bash: KEY=value lines, values quoted or not, comments after #. This reads what Windows needs;
# the server reads the whole file again.
$Settings = @{}
foreach ($line in Get-Content -LiteralPath $ConfPath) {
  if ($line -match '^\s*([A-Z_][A-Z0-9_]*)=(.*)$') {
    $k = $Matches[1]; $v = $Matches[2].Trim()
    if ($v.StartsWith('"') -and $v.IndexOf('"', 1) -gt 0) { $v = $v.Substring(1, $v.IndexOf('"', 1) - 1) }
    elseif ($v.StartsWith("'") -and $v.IndexOf("'", 1) -gt 0) { $v = $v.Substring(1, $v.IndexOf("'", 1) - 1) }
    else { $v = ($v -replace '(^|\s+)#.*$', '').Trim() }
    $Settings[$k] = $v
  }
}
function Get-Setting([string]$Key, [string]$Default = '') {
  if ($Settings.ContainsKey($Key)) { return [string]$Settings[$Key] }
  return $Default
}

if ((Get-Setting 'CLOUD') -ne 'host') { Die "$Conf is not CLOUD=host: this script sets up an existing server" }
$Name = Get-Setting 'NAME'
if ($Name -notmatch '^[a-z][a-z0-9-]{0,40}$') { Die "NAME: lowercase letters, digits and -, starting with a letter" }
$HostName = Get-Setting 'HOST'
if (-not $HostName -or $HostName -eq 'local') { Die "HOST is required: the server's address, or its alias in your ssh config" }
if ($HostName -notmatch '^[A-Za-z0-9._-]+$') { Die "HOST: an address or ssh alias (letters, digits, . _ -)" }
if (Get-Setting 'MEMORY_RUN') { Die "MEMORY_RUN needs GitHub, which this script doesn't use: set MEMORY_ARCHIVE to the file Cielara sent" }
if ((Get-Setting 'OLYVR_TRACK' 'beta') -eq '') { Die "OLYVR_TRACK=`"`" needs GitHub (OLYVR_RUN): keep OLYVR_TRACK at beta or stable" }
$MemoryArchive = Expand-Home (Get-Setting 'MEMORY_ARCHIVE')
$Artifacts = Get-Setting 'ARTIFACTS'
if (-not $MemoryArchive -and -not $Artifacts) { Die "set MEMORY_ARCHIVE to the memory archive Cielara sent (reasonara-memory-<tag>-linux-x86_64.tar.gz)" }
$TlsMode = Get-Setting 'TLS_MODE' 'letsencrypt'
$GatePort = Get-Setting 'GATE_PORT' '8013'
$HostForce = Get-Setting 'HOST_FORCE' '0'
$Domain = Get-Setting 'DOMAIN'
$Trust = Get-Setting 'TRUST_FIRST_CONTACT' '0'
foreach ($p in @(@('GATE_PORT', $GatePort, '^[0-9]{1,5}$'), @('HOST_FORCE', $HostForce, '^[01]$'),
                 @('TRUST_FIRST_CONTACT', $Trust, '^[01]$'), @('TLS_MODE', $TlsMode, '^(letsencrypt|self_signed|provided)$'))) {
  if ($p[1] -notmatch $p[2]) { Die "$($p[0]) $($p[1]) isn't valid" }
}

# Files the settings name on this machine: copied to the server for the run, deleted there after.
$FileSettings = @{}
foreach ($k in 'LLM_KEY_FILE', 'TLS_PEM_FILE', 'BACKUP_REMOTES_FILE', 'GRAFANA_ENV_FILE') {
  $f = Expand-Home (Get-Setting $k)
  if ($f) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Die "$k`: no file at $f" }
    $FileSettings[$k] = (Resolve-Path -LiteralPath $f).Path
  }
}
if ($MemoryArchive) {
  if (-not (Test-Path -LiteralPath $MemoryArchive -PathType Leaf)) { Die "MEMORY_ARCHIVE: no file at $MemoryArchive" }
  $MemoryArchive = (Resolve-Path -LiteralPath $MemoryArchive).Path
  if ((Split-Path -Leaf $MemoryArchive) -notmatch '^reasonara-memory-(v[0-9]+\.[0-9]+\.[0-9]+(-[a-z]+\.[0-9]+)?)-linux-x86_64\.tar\.gz$') {
    Die "MEMORY_ARCHIVE is reasonara-memory-<tag>-linux-x86_64.tar.gz, named as it was sent"
  }
  $MemoryTag = $Matches[1]
}

# ---------- ssh ----------
$SshG = & ssh.exe -G $HostName 2>$null
if ($LASTEXITCODE -ne 0) { Die "ssh -G $HostName failed" }
function From-SshG([string]$Key) {
  foreach ($l in $SshG) { if ($l -match "^$Key (.+)$") { return $Matches[1].Trim() } }
  return ''
}
$SshUser = Get-Setting 'SSH_USER'
if (-not $SshUser) { $SshUser = From-SshG 'user' }
if ($SshUser -notmatch '^[a-z_][a-z0-9_-]*$') { Die "SSH_USER $SshUser isn't a user name" }
$PublicIp = Get-Setting 'PUBLIC_IP'
if (-not $PublicIp) {
  $hn = From-SshG 'hostname'
  if ($hn -match '^[0-9]+(\.[0-9]+){3}$') { $PublicIp = $hn }
  else {
    $a = Resolve-DnsName -Name $hn -Type A -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'A' } | Select-Object -First 1
    if ($a) { $PublicIp = $a.IPAddress }
  }
  if (-not $PublicIp) { Die "can't find an IPv4 address for $HostName ($hn): set PUBLIC_IP" }
}
if ($PublicIp -notmatch '^[0-9]+(\.[0-9]+){3}$') { Die "PUBLIC_IP $PublicIp isn't an IPv4 address" }

$KnownDir = Join-Path $Here 'host\.known-hosts'
$Known = Join-Path $KnownDir $Name
$KnownName = From-SshG 'hostkeyalias'
if (-not $KnownName) {
  $KnownName = From-SshG 'hostname'
  $port = From-SshG 'port'
  if ($port -and $port -ne '22') { $KnownName = "[$KnownName]:$port" }
}
# ssh reads -o values its own way: Windows 10's OpenSSH 8.1 splits a path at a space whatever the quoting or escaping
# (and Windows PowerShell 5.1 mangles double quotes inside an argument). So the path ssh gets has no space: the file's
# 8.3 short name when its path has one. The file is made empty first, so it has a short name.
function Get-SshPath([string]$Path) {
  $p = $Path
  if ($p.Contains(' ')) {
    try { $p = (New-Object -ComObject Scripting.FileSystemObject).GetFile($Path).ShortPath } catch { $p = $Path }
    if ($p.Contains(' ')) {
      Die "$Path has a space in its path and Windows has no short name for it, which Windows 10's ssh can't read: clone the repository into a folder without spaces, such as C:\teammind"
    }
  }
  return ($p -replace '\\', '/')
}
New-Item -ItemType Directory -Force -Path $KnownDir | Out-Null
if (-not (Test-Path -LiteralPath $Known)) { [IO.File]::WriteAllText($Known, '') }
$KnownForSsh = Get-SshPath $Known
$SshOpts = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', '-o', 'LogLevel=ERROR',
             '-o', "UserKnownHostsFile=$KnownForSsh", '-o', 'StrictHostKeyChecking=yes')
$KeyFile = Expand-Home (Get-Setting 'SSH_PUBLIC_KEY_FILE')
if ($KeyFile) {
  $priv = $KeyFile -replace '\.pub$', ''
  if (-not (Test-Path -LiteralPath $priv -PathType Leaf)) { Die "SSH_PUBLIC_KEY_FILE: no private key at $priv" }
  $SshOpts += @('-i', $priv)
}
$Target = "$SshUser@$HostName"
# Runs a command on the server. The command is one string, in single quotes where it needs them (never double).
# Its output goes to the console, so the function returns only the exit code.
function On-Server([string]$Command) { & ssh.exe @SshOpts $Target $Command | Out-Host; return $LASTEXITCODE }
function Copy-To([string]$Local, [string]$Remote) {
  & scp.exe -q @SshOpts $Local "${Target}:$Remote"
  if ($LASTEXITCODE -ne 0) { Die "couldn't copy $Local to the server" }
}
function Copy-From([string]$Remote, [string]$Local) {
  & scp.exe -q @SshOpts "${Target}:$Remote" $Local 2>$null
  return ($LASTEXITCODE -eq 0)
}

# ---------- 1. the host key and sudo ----------
Say "The server: $Target ($PublicIp)"
if ((Get-Item -LiteralPath $Known).Length -eq 0) {
  if ($Trust -ne '1') {
    Write-Host @"
No host key for $HostName in $Known. Write it there from the server's console (the provider's web console, not ssh):

  on the server:  cat /etc/ssh/ssh_host_ed25519_key.pub
  here:           Set-Content -Encoding ascii -LiteralPath '$Known' -Value '$KnownName <the line it printed, without the comment>'

then rerun. For a server you just made yourself, on a network you trust, TRUST_FIRST_CONTACT=1 in $(Split-Path -Leaf $ConfPath)
pins the key that answers first instead.
"@ -ForegroundColor Yellow
    exit 1
  }
  $first = $SshOpts -replace '^StrictHostKeyChecking=yes$', 'StrictHostKeyChecking=accept-new'
  & ssh.exe @first $Target true | Out-Host
  if ($LASTEXITCODE -ne 0) { Die "can't ssh to $Target" }
  Write-Host "TRUST_FIRST_CONTACT=1: pinned the key that answered in ${Known}:"
  & ssh-keygen.exe -lf $Known
  Write-Host "  compare with the server's own (its console: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub); stop here if they differ"
}
# A file written with Set-Content has Windows line endings; ssh wants one key per Unix line.
$knownText = [IO.File]::ReadAllText($Known) -replace "`r", ''
[IO.File]::WriteAllText($Known, $knownText, (New-Object Text.UTF8Encoding($false)))
if ((On-Server 'true') -ne 0) {
  Die "ssh to $Target failed, or refused the host key in ${Known}: if the server was rebuilt, put its new key there from its console and rerun"
}
if ((On-Server 'sudo -n true 2>/dev/null') -ne 0) { Die "$SshUser can't sudo without a password on $HostName (give it NOPASSWD, or use a user that has it)" }

# The scripts must reach the server with Unix line endings: a checkout with core.autocrlf=true turns them into CRLF.
$crlf = Get-ChildItem -LiteralPath (Join-Path $Here 'bootstrap'), (Join-Path $Here 'operator') -File |
  Where-Object { $_.Extension -ne '.ps1' -and [IO.File]::ReadAllText($_.FullName).Contains("`r") } | Select-Object -First 1
if ($crlf) {
  Die "$($crlf.FullName) has Windows line endings (CRLF), which bash can't run. Clone again with: git clone -c core.autocrlf=false https://github.com/causal-dynamics-lab/terraform.git"
}

$Remote = ".teammind/$Name"   # under the ssh user's home on the server
$RemoteHome = (& ssh.exe @SshOpts $Target 'printf %s $HOME')
if ($LASTEXITCODE -ne 0 -or $RemoteHome -notmatch '^/') { Die "couldn't read the ssh user's home on the server" }
$RemoteAbs = "$RemoteHome/$Remote"
if ((On-Server "umask 077; mkdir -p $Remote/secrets $Remote/in $Remote/out $Remote/olyvr-teammind/host && chmod 700 .teammind $Remote") -ne 0) {
  Die "couldn't make ~/$Remote on the server"
}

# A run still going (a dropped connection, or another operator): teammind-host.sh follows it, so skip what could
# disturb it here. The preflight could refuse while it restarts PostgreSQL, and apt-get would meet its dpkg lock.
$Running = ((On-Server 'systemctl is-active --quiet teammind-bootstrap') -eq 0)

# ---------- 2. preflight ----------
if ($Running) {
  Say "A bootstrap run is in progress on ${HostName}: following it (rerun when it ends to apply changed settings)"
} else {
  Say "Can this server take TeamMind? (only this check is copied before it passes)"
  Copy-To (Join-Path $Here 'bootstrap\teammind-preflight.sh') "$Remote/teammind-preflight.sh"
  if ((On-Server "sudo env TLS_MODE=$TlsMode GATE_PORT=$GatePort HOST_FORCE=$HostForce bash $Remote/teammind-preflight.sh") -ne 0) {
    Die "the server can't take TeamMind as it is (above); nothing else was changed on it"
  }
}

# ---------- 3. your age keys, here ----------
Say "Backup encryption keys (private halves stay on this machine)"
function Get-AgeRecipient([string]$KeyPath) {
  foreach ($l in Get-Content -LiteralPath $KeyPath) {
    if ($l -match '^# public key: age1pq1') { Die "$KeyPath is a post-quantum age key, which the server's age 1.1 can't encrypt to: delete it and rerun (or make one with age-keygen -pq=false)" }
    if ($l -match '^# public key: (age1[0-9a-z]+)$') { return $Matches[1] }
  }
  Die "$KeyPath has no '# public key:' line: is it an age key made by age-keygen?"
}
function New-AgeKey([string]$KeyPath) {
  if (-not (Get-Command 'age-keygen.exe' -ErrorAction SilentlyContinue)) {
    Die "age-keygen.exe is needed once, to make ${KeyPath}: winget install FiloSottile.age (or https://github.com/FiloSottile/age/releases), then rerun"
  }
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $KeyPath) | Out-Null
  # age 1.3+ makes post-quantum keys by default, which the server's age (Ubuntu 24.04: 1.1.1) can't encrypt to.
  $pq = @(); if ((& age-keygen.exe --help 2>&1 | Out-String) -match '-pq') { $pq = @('-pq=false') }
  & age-keygen.exe @pq -o $KeyPath 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { Die "age-keygen couldn't write $KeyPath" }
  & icacls.exe $KeyPath /inheritance:r /grant:r "${env:USERNAME}:F" | Out-Null
}
$AgeKey = Expand-Home (Get-Setting 'AGE_KEY' '~/.config/teammind/age.key')
if (-not (Test-Path -LiteralPath $AgeKey)) { New-AgeKey $AgeKey; Write-Host "made your age key: $AgeKey" }
$AgeRecipient = Get-AgeRecipient $AgeKey
$Breakglass = Get-Setting 'BREAKGLASS_RECIPIENT'
if (-not $Breakglass) {
  $bg = Join-Path $HOME 'teammind-backup-breakglass.key'
  if (-not (Test-Path -LiteralPath $bg)) {
    New-AgeKey $bg
    Write-Host "made the break-glass key: $bg" -ForegroundColor Yellow
    Write-Host "  MOVE IT OFFLINE (a 1Password item), then delete it here and set BREAKGLASS_RECIPIENT in $ConfPath" -ForegroundColor Yellow
  }
  $Breakglass = Get-AgeRecipient $bg
}
if ($Breakglass -notmatch '^age1[0-9a-z]+$') { Die "BREAKGLASS_RECIPIENT isn't an age public key" }
if ($Breakglass -eq $AgeRecipient) { Die "the break-glass key must differ from yours" }

# ---------- 4. what the setup scripts need on the server ----------
if (-not $Running -and (On-Server 'command -v jq >/dev/null && command -v dig >/dev/null && command -v curl >/dev/null') -ne 0) {
  Say "Installing jq, curl and dig on the server (the setup scripts use them)"
  if ((On-Server 'sudo apt-get update -q && sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q jq curl bind9-dnsutils') -ne 0) {
    Die "couldn't install jq, curl and dig on the server"
  }
}

# ---------- 5. copy and run ----------
Say "Copying the scripts and the settings to ~/$Remote on the server"
$Work = Join-Path ([IO.Path]::GetTempPath()) ("teammind-" + $Name + "-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Work | Out-Null
$status = 1
try {
  $tarFile = Join-Path $Work 'scripts.tar'
  & tar.exe -cf $tarFile -C $Here bootstrap operator | Out-Host
  if ($LASTEXITCODE -ne 0) { Die "tar couldn't pack the scripts" }
  Copy-To $tarFile "$Remote/scripts.tar"
  if ((On-Server "cd $Remote/olyvr-teammind && rm -rf bootstrap operator && tar -xf ../scripts.tar && rm ../scripts.tar && chmod +x bootstrap/*.sh operator/*.sh") -ne 0) {
    Die "couldn't unpack the scripts on the server"
  }

  # The secret files, into a folder only the ssh user can read; deleted after the run.
  $overrides = [ordered]@{
    HOST = 'local'; PUBLIC_IP = $PublicIp; SSH_USER = ''; SSH_PUBLIC_KEY_FILE = ''; TRUST_FIRST_CONTACT = '0'
    AGE_KEY = ''; AGE_RECIPIENT = $AgeRecipient; BREAKGLASS_RECIPIENT = $Breakglass
    LLM_KEY_FILE = ''; TLS_PEM_FILE = ''; BACKUP_REMOTES_FILE = ''; GRAFANA_ENV_FILE = ''; MEMORY_ARCHIVE = ''
  }
  # Files written on Windows have CRLF endings (Notepad) or are UTF-16 (echo > in Windows PowerShell 5.1): a \r would end
  # up in the model key, and rclone's [remote] lines wouldn't match. ReadAllText reads any BOM; each file goes as UTF-8
  # without one, with Unix line endings, the model key without a trailing newline.
  foreach ($k in $FileSettings.Keys) {
    $text = [IO.File]::ReadAllText($FileSettings[$k]) -replace "`r", ''
    if ($k -eq 'LLM_KEY_FILE') { $text = $text.Trim() } elseif (-not $text.EndsWith("`n")) { $text += "`n" }
    $clean = Join-Path $Work $k.ToLower()
    [IO.File]::WriteAllText($clean, $text, (New-Object Text.UTF8Encoding($false)))
    $dest = "$Remote/secrets/" + $k.ToLower()
    Copy-To $clean $dest
    Remove-Item -Force -LiteralPath $clean
    $overrides[$k] = "$RemoteHome/$dest"
  }

  # The memory archive, unless the server already staged this very file (same tag and SHA-256). teammind-host.sh stages
  # it straight into /opt/olyvr/staged there and deletes it from in/ once staged.
  if ($MemoryArchive) {
    $leaf = Split-Path -Leaf $MemoryArchive
    $overrides['MEMORY_ARCHIVE'] = "$RemoteAbs/in/$leaf"
    $sha16 = (Get-FileHash -Algorithm SHA256 -LiteralPath $MemoryArchive).Hash.ToLower().Substring(0, 16)
    # As teammind-host.sh decides: the record names this file, and the bundle it records is still there.
    $rec = "$Remote/olyvr-teammind/host/$Name.bundle"
    $have = On-Server "grep -qxF '# memory_archive=$MemoryTag sha256=$sha16 olyvr_run=' $rec 2>/dev/null && a=`$(sed -n 's/^artifacts *= *.\(.*\).$/\1/p' $rec) && sudo -n test -f `${a:-/nonexistent}/SHA256SUMS"
    if ($have -eq 0) { Write-Host "the server already staged $leaf" }
    else {
      Write-Host ("copying {0} ({1:N0} MB)" -f $leaf, ((Get-Item -LiteralPath $MemoryArchive).Length / 1MB))
      Copy-To $MemoryArchive "$Remote/in/$leaf"
    }
  }

  # The settings file as bash reads it on the server: Unix line endings, and the lines above replaced.
  $lines = @(Get-Content -LiteralPath $ConfPath | Where-Object {
    -not ($_ -match '^\s*([A-Z_][A-Z0-9_]*)=' -and $overrides.Contains($Matches[1]))
  })
  $lines += '# Written by operator/teammind-host.ps1 for a run on the server itself: edit the file on Windows and rerun it.'
  foreach ($k in $overrides.Keys) { $lines += "$k=$(Bash-Quote $overrides[$k])" }
  $confOut = Join-Path $Work "$Name.conf"
  [IO.File]::WriteAllText($confOut, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
  Copy-To $confOut "$Remote/olyvr-teammind/host/$Name.conf"

  Say "Running the setup on the server (the first run takes a while: the memory API's install)"
  # -t: the setup may ask for the model key without echoing it. A dropped connection doesn't stop the bootstrap, which
  # runs in its own unit; rerun this script to follow it.
  & ssh.exe -t @SshOpts $Target "TEAMMIND_CONFIG_DIR=$RemoteAbs/out bash $RemoteAbs/olyvr-teammind/operator/teammind-host.sh $RemoteAbs/olyvr-teammind/host/$Name.conf"
  $status = $LASTEXITCODE

  # ---------- 6. bring back the token and the signing key ----------
  $configDir = Join-Path $HOME '.config\teammind'
  New-Item -ItemType Directory -Force -Path $configDir | Out-Null
  $tokenLocal = Join-Path $configDir "$Name.token"
  if (Copy-From "$Remote/out/$Name.token" $tokenLocal) {
    & icacls.exe $tokenLocal /inheritance:r /grant:r "${env:USERNAME}:F" | Out-Null
    Write-Host "reader token saved to $tokenLocal"
  }
  $signersRemote = Join-Path $Work 'allowed_signers'
  if (Copy-From "$Remote/out/allowed_signers" $signersRemote) {
    $signersLocal = Join-Path $configDir 'allowed_signers'
    $have = @(); if (Test-Path -LiteralPath $signersLocal) { $have = @(Get-Content -LiteralPath $signersLocal) }
    $new = @(Get-Content -LiteralPath $signersRemote | Where-Object { $_ -and ($have -notcontains $_) })
    if ($new.Count -gt 0) { Add-Content -LiteralPath $signersLocal -Value $new; Write-Host "added the server's signing key to $signersLocal" }
  }

  # The gate from this machine, as colleagues will reach it, whatever the run's exit: the server checked its gate
  # through 127.0.0.1, so this is the one check of the public address and the provider's firewall. A self-signed gate
  # was already checked on the server against the certificate it holds; Windows has no way to pin it here.
  if ($TlsMode -ne 'self_signed' -and (Test-Path -LiteralPath $tokenLocal)) {
    $url = "https://$(if ($Domain) { $Domain } else { $PublicIp }):$GatePort"
    $token = (Get-Content -LiteralPath $tokenLocal -Raw).Trim()
    $code = & curl.exe -sS -o NUL -w '%{http_code}' -H "Authorization: Bearer $token" "$url/health"
    if ($code -eq '200') { Write-Host "the gate answers from this machine: $url" }
    else { Write-Host "the gate didn't answer from this machine ($url/health: $code): check the provider's firewall for port $GatePort" -ForegroundColor Yellow }
  }
} finally {
  # The secret files and the archive leave the server whatever happened; the staged bundle and its record stay, so a
  # rerun with nothing changed stages nothing.
  $cleanup = "rm -rf $Remote/secrets $Remote/in $Remote/out $Remote/teammind-preflight.sh $Remote/scripts.tar"
  if ((On-Server $cleanup) -ne 0) {
    Write-Host "couldn't delete the secret files from the server (the model key and the backup remotes' credentials may be there): run" -ForegroundColor Red
    Write-Host "  ssh $Target '$cleanup'" -ForegroundColor Red
  }
  Remove-Item -Recurse -Force -LiteralPath $Work -ErrorAction SilentlyContinue
}
if ($status -ne 0) { Write-Host "the setup on the server ended with exit $status (above)" -ForegroundColor Red }
exit $status
