terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    bucket       = "dash-terraform-state-854439639386"
    key          = "dash-infra/mainnet-seeds.tfstate"
    region       = "us-east-1"
    use_lockfile = true
  }
}

# The seeds are in three regions: each regional resource names its own.
provider "aws" {
  region = "us-west-2"

  default_tags {
    tags = {
      ManagedBy = "terraform"
      Source    = "dashpay/infra"
      Stack     = "mainnet-seeds"
    }
  }
}
