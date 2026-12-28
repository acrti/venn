terraform {
  required_version = ">= 1.11" # write-only arguments keep passwords out of the state

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.70"
    }
    # The Ops Agent account association only exists in the Cloud Control provider.
    awscc = {
      source  = "hashicorp/awscc"
      version = "~> 1.98"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.13"
    }
  }
}

provider "aws" {
  region = var.region
  # Refuse to run against any account other than the one the lab was built in.
  allowed_account_ids = [var.account_id]

  default_tags {
    tags = {
      Project   = var.name
      ManagedBy = "ops-agent-lab"
    }
  }
}

provider "awscc" {
  region = var.region
}
