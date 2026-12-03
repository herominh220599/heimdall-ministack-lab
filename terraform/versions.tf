terraform {
  required_version = ">= 1.6"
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
