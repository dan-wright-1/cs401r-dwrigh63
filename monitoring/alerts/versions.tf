# NorthStar Lab 6 Task 3: alert architecture.
#
# A separate root module from infrastructure/environments/dev on purpose: these
# alarms point at the endpoint, which only exists during a live session, so they
# are applied and destroyed with it rather than with the Lab 2 platform.
#
# State lives in the same remote bucket under its own key, so no terraform.tfstate
# is ever written into this directory (and so can never be committed from it).
#
#   terraform init
#   terraform plan -out=tfplan
#   terraform apply tfplan
#   ...
#   terraform destroy        # BEFORE scripts/teardown-lab6.sh (see README.md)

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  backend "s3" {
    bucket         = "northstar-tfstate-767397742230"
    key            = "lab6/alerts.tfstate"
    region         = "us-east-1"
    encrypt        = true
    dynamodb_table = "northstar-tfstate-lock"
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "northstar"
      Environment = "dev"
      ManagedBy   = "terraform"
      Component   = "lab6-alerts"
    }
  }
}
