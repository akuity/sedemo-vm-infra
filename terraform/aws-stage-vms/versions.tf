terraform {
  # use_lockfile (native S3 locking) needs 1.10.
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # One state per stage. Supply the key at init time:
  #   -backend-config=key=deploy-anywhere-vm/<stage>/terraform.tfstate
  backend "s3" {
    bucket       = "arad-tf-state-files"
    region       = "us-west-2"
    use_lockfile = true
  }
}
