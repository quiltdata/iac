terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

locals {
  match     = regex("^([^.]+)(\\..*)$", var.quilt_web_host)
  subdomain = local.match[0]
  remainder = local.match[1]
}

resource "aws_route53_record" "cnames" {
  for_each = toset(concat(["", "-registry", "-s3-proxy"], var.data_products ? ["-dpp"] : []))
  zone_id  = var.zone_id
  name     = format("%s%s%s", local.subdomain, each.key, local.remainder)
  type     = "CNAME"
  ttl      = var.ttl
  records  = [var.lb_dns_name]
}
