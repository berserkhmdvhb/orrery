terraform {
  required_version = "1.13.10"

  required_providers {
    openstack = {
      source  = "terraform-provider-openstack/openstack"
      version = "3.5.1"
    }
  }

  # The path is set at init by scripts/tofu.sh (-backend-config=path=...), outside the repository.
  backend "local" {}

  encryption {
    key_provider "pbkdf2" "main" {
      passphrase = var.state_passphrase
    }
    method "aes_gcm" "main" {
      keys = key_provider.pbkdf2.main
    }
    state {
      method   = method.aes_gcm.main
      enforced = true
    }
    plan {
      method   = method.aes_gcm.main
      enforced = true
    }
  }
}

# Credentials come from the OS_* environment (scripts/lib/ovh-env.sh); only the region is a variable, so a test can set it.
provider "openstack" {
  region = var.region
}
