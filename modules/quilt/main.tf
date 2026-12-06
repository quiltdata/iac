terraform {
  required_version = ">= 1.5.0"
}

locals {
  template_key = "quilt.yaml"
  template_url = "https://${aws_s3_bucket.cft_bucket.bucket_regional_domain_name}/${local.template_key}"

  # ConnectPublic is an application parameter, not a second Terraform knob.
  # Only internal stacks need additional public subnet wiring when it is Enabled.
  connect_public             = var.internal && try(var.parameters["ConnectPublic"] == "Enabled", false)
  connect_enabled            = try(var.parameters["ConnectAllowedHosts"] != null && var.parameters["ConnectAllowedHosts"] != "", false)
  connect_has_security_group = try(var.parameters["ConnectSecurityGroup"] != null && var.parameters["ConnectSecurityGroup"] != "", false)

  # AWS Partner Revenue Measurement attribution; 730278974607 is Quilt's Partner Central account.
  tags = var.marketplace_product_code == "" ? {} : {
    "aws-apn-id-730278974607" = "pc:${var.marketplace_product_code}"
  }
}

module "vpc" {
  source = "../vpc"

  name           = var.name
  cidr           = var.cidr
  internal       = var.internal
  connect_public = local.connect_public

  enable_transit_gateway      = var.enable_transit_gateway
  transit_gateway_id          = var.transit_gateway_id
  transit_gateway_ipv6_egress = var.transit_gateway_ipv6_egress

  create_new_vpc               = var.create_new_vpc
  existing_api_endpoint        = var.api_endpoint
  existing_vpc_id              = var.vpc_id
  existing_intra_subnets       = var.intra_subnets
  existing_private_subnets     = var.private_subnets
  existing_public_subnets      = var.public_subnets
  existing_user_security_group = var.user_security_group
  existing_user_subnets        = var.user_subnets

  tags = local.tags
}

module "db" {
  source = "../db"

  identifier = var.name

  snapshot_identifier = var.db_snapshot_identifier

  network_type = var.db_network_type
  vpc_id       = module.vpc.vpc_id
  subnet_ids   = module.vpc.intra_subnets

  instance_class      = var.db_instance_class
  multi_az            = var.db_multi_az
  deletion_protection = var.db_deletion_protection

  tags = local.tags
}

module "search" {
  source = "../search"

  domain_name = var.name

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.intra_subnets

  auto_tune_desired_state  = var.search_auto_tune_desired_state
  instance_count           = var.search_instance_count
  instance_type            = var.search_instance_type
  dedicated_master_enabled = var.search_dedicated_master_enabled
  dedicated_master_count   = var.search_dedicated_master_count
  dedicated_master_type    = var.search_dedicated_master_type
  zone_awareness_enabled   = var.search_zone_awareness_enabled
  volume_size              = var.search_volume_size
  volume_type              = var.search_volume_type
  volume_iops              = var.search_volume_iops
  volume_throughput        = var.search_volume_throughput

  tags = local.tags
}

resource "random_password" "admin_password" {
  length = 16
}

resource "aws_s3_bucket" "cft_bucket" {
  bucket_prefix = "quilt-templates-${var.name}-"

  # Nothing valuable in this bucket, so make the cleanup easier.
  force_destroy = true

  tags = local.tags
}

resource "aws_s3_bucket_versioning" "cft_bucket_versioning" {
  bucket = aws_s3_bucket.cft_bucket.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_object" "cft" {
  count  = var.template_file != null ? 1 : 0
  bucket = aws_s3_bucket.cft_bucket.id
  key    = local.template_key
  source = var.template_file
  etag   = filemd5(var.template_file)
  tags   = local.tags
}

resource "aws_cloudformation_stack" "stack" {
  name         = var.name
  template_url = local.template_url
  depends_on = [
    aws_s3_object.cft,
    /* Prevent races between module.vpc and module.quilt resources. For example:
     * If ECS tries to reach ECR before private subnet NAT is available then ECS fails. */
    module.vpc,
  ]
  capabilities      = ["CAPABILITY_NAMED_IAM"]
  notification_arns = var.stack_notification_arns

  parameters = merge(
    var.parameters,
    {
      VPC               = module.vpc.vpc_id
      Subnets           = join(",", module.vpc.private_subnets)
      PublicSubnets     = (var.internal && !local.connect_public) || module.vpc.public_subnets == null ? null : join(",", module.vpc.public_subnets)
      UserSubnets       = module.vpc.user_subnets == null ? null : join(",", module.vpc.user_subnets)
      UserSecurityGroup = module.vpc.ingress_security_group

      ApiGatewayVPCEndpoint = module.vpc.api_endpoint

      DBUrl = format("postgresql://%s:%s@%s/%s",
        module.db.db.db_instance_username,
        module.db.db.db_instance_password,
        module.db.db.db_instance_endpoint,
        module.db.db.db_instance_name,
      )

      DBAccessorSecurityGroup = module.db.db_accessor_security_group.security_group_id

      SearchDomainEndpoint = module.search.search.endpoint
      SearchDomainArn      = module.search.search.arn

      SearchClusterAccessorSecurityGroup = module.search.search_accessor_security_group.security_group_id

      AdminPassword = random_password.admin_password.result
    }
  )

  timeouts {
    delete = var.delete_timeout
    update = var.update_timeout
    create = var.create_timeout
  }

  on_failure = var.on_failure

  lifecycle {
    ignore_changes = [
      on_failure,
    ]
    precondition {
      condition     = var.template_file != null
      error_message = "template_file is required for plan/apply. Pass null only with terraform destroy."
    }
    # Unknown values (e.g. an SG created in this configuration) defer this
    # check to apply. CloudFormation remains the authoritative template check.
    precondition {
      condition     = !local.connect_public || !local.connect_enabled || local.connect_has_security_group
      error_message = "ConnectPublic Enabled with non-empty ConnectAllowedHosts requires ConnectSecurityGroup."
    }
  }
}
