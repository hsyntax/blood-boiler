terraform {
  required_version = ">= 1.10"

  # Supply the dedicated state bucket and region at init. The worker's
  # cache bucket belongs to this stack and is removed on destroy.
  backend "s3" {
    key          = "blood-boiler/terraform.tfstate"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    tailscale = {
      source  = "tailscale/tailscale"
      version = "~> 0.30.0"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = var.name }
  }
}

provider "tailscale" {
  # The provider requires a nonempty key even for zero resources. Hosted
  # stacks have no Tailscale API resources and never use operator credentials.
  api_key = var.hosted ? "disabled" : null
}
