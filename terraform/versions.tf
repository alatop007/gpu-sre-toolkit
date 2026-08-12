terraform {
  required_version = ">= 1.5.7"

  required_providers {
    # ~> not >=: the lock file is committed, and an unbounded constraint would
    # still let a fresh `init -upgrade` cross into 7.x on someone else's machine
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.52"
    }
  }
}

provider "aws" {
  region = var.region
}
