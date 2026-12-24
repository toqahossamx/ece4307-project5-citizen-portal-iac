variable "region" {
  type    = string
  default = "eu-west-1"
}
variable "name" {
  description = "Prefix of every resource. Differs from the first build (p5-) so the two never clash."
  type        = string
  default     = "p5iac"
}
variable "owner" {
  type    = string
  default = "p5-team"
}
variable "image_tag" {
  type = string
}
variable "alert_email" {
  type = string
}
variable "domain" {
  type    = string
  default = "cloudcourseaast221004061.dpdns.org"
}
variable "subdomain" {
  type    = string
  default = "iac"
}
variable "cloudflare_zone_id" {
  type = string
}
variable "desired_count" {
  type    = number
  default = 2
}

data "aws_caller_identity" "me" {}
data "aws_availability_zones" "az" {
  state = "available"
}
locals {
  account = data.aws_caller_identity.me.account_id
  host    = "${var.subdomain}.${var.domain}"
  azs     = slice(data.aws_availability_zones.az.names, 0, 2)
}
