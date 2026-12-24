# Stops a plan or apply when age-keygen isn't on the PATH of the machine running Terraform. Every TeamMind root
# calls this module. The script always exits 0 and the postcondition gives the error, so `terraform destroy`, which
# skips conditions, never needs age-keygen.

terraform {
  required_version = ">= 1.9"
  required_providers {
    external = {
      source  = "hashicorp/external"
      version = "~> 2.3"
    }
  }
}

data "external" "age_keygen" {
  program = ["sh", "-c", "if command -v age-keygen >/dev/null 2>&1; then echo '{\"found\":\"true\"}'; else echo '{\"found\":\"false\"}'; fi"]

  lifecycle {
    postcondition {
      condition     = self.result.found == "true"
      error_message = "age-keygen is not on your PATH. Install age, then run terraform apply again. Installation instructions: https://age-encryption.org/"
    }
  }
}
