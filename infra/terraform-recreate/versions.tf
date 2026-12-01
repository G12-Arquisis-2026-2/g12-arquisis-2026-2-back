# Recreación de la infraestructura que existía antes de la E3 (EC2, ECR, API Gateway,
# S3 + CloudFront, CloudTrail) para levantarla en una cuenta AWS limpia.
# NO se aplica sobre la cuenta actual: ahí estos recursos ya existen y fueron creados a mano.
# Lo nuevo de la E3 (sagas, Lambdas, tabla de tokens, secretos, New Relic, budget) está en ../terraform.

terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "energyshark"
      ManagedBy = "terraform"
    }
  }
}

# CloudFront solo acepta certificados ACM emitidos en us-east-1.
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  default_tags {
    tags = {
      Project   = "energyshark"
      ManagedBy = "terraform"
    }
  }
}

data "aws_caller_identity" "current" {}

locals {
  prefix     = "energyshark"
  account_id = data.aws_caller_identity.current.account_id
}
