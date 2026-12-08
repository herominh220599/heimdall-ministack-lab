terraform {
  required_version = ">= 1.6"

  # State lives OUTSIDE the git checkout so the CI runner (which uses a fresh checkout for every
  # run) and manual runs on the server share one state file. The location comes from
  # lab.backend.hcl:  terraform init -backend-config=lab.backend.hcl
  backend "local" {}

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.70, < 7.0"
    }
  }
}

locals {
  ministack = var.ministack_endpoint != ""
}

# Same code targets MiniStack (ministack_endpoint set) or real AWS (left empty).
provider "aws" {
  region = var.region

  access_key                  = local.ministack ? "test" : null
  secret_key                  = local.ministack ? "test" : null
  skip_credentials_validation = local.ministack
  skip_metadata_api_check     = local.ministack
  skip_requesting_account_id  = local.ministack

  dynamic "endpoints" {
    for_each = local.ministack ? [var.ministack_endpoint] : []
    content {
      autoscaling = endpoints.value
      cloudwatch  = endpoints.value
      ec2         = endpoints.value
      elbv2       = endpoints.value
      iam         = endpoints.value
      rds         = endpoints.value
      ssm         = endpoints.value
      sts         = endpoints.value
    }
  }

  default_tags {
    tags = {
      Project   = var.name
      ManagedBy = "terraform"
    }
  }
}
