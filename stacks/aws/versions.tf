terraform {
  required_version = ">= 1.10"
  required_providers {
    aws        = { source = "hashicorp/aws", version = "~> 6.0" }
    cloudflare = { source = "cloudflare/cloudflare", version = "~> 5.0" }
    random     = { source = "hashicorp/random", version = "~> 3.6" }
    tls        = { source = "hashicorp/tls", version = "~> 4.0" }
    http       = { source = "hashicorp/http", version = "~> 3.4" }
    archive    = { source = "hashicorp/archive", version = "~> 2.4" }
  }
  backend "s3" {} # bucket and region are passed by the pipeline
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = "p5-citizen-portal-iac", Owner = var.owner, Environment = "lab", ManagedBy = "terraform" }
  }
}

provider "cloudflare" {} # reads CLOUDFLARE_API_TOKEN
