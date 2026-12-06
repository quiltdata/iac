data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_vpc" "existing_vpc" {
  count = var.existing_vpc_id != null ? 1 : 0
  id    = var.existing_vpc_id
}

locals {
  public_subnets_required = !var.internal || var.connect_public

  existing_network_requires = {
    "create_new_vpc == false" : var.create_new_vpc == false,
    "vpc_id (required)" : var.existing_vpc_id != null,
    "intra_subnets (required)" : var.existing_intra_subnets != null,
    "private_subnets (required)" : var.existing_private_subnets != null,
    "public_subnets (required for public ALB or public Connect, else must be null)" : local.public_subnets_required == (var.existing_public_subnets != null),
    "public Connect requires two distinct non-empty public subnet IDs" : !var.connect_public || try(length(distinct(var.existing_public_subnets)) == 2 && alltrue([for id in var.existing_public_subnets : trimspace(id) != ""]), false),
    "user_security_group (required)" : var.existing_user_security_group != null,
    "user_subnets (required if var.internal == true and var.create_new_vpc == false, else must be null)" : (var.internal && !var.create_new_vpc) == (var.existing_user_subnets != null)
    "api_endpoint (required if var.internal == true, else must be null)" : var.internal == (var.existing_api_endpoint != null),
    "enable_transit_gateway == false (TGW egress requires create_new_vpc == true)" : var.enable_transit_gateway == false,
  }
  new_network_requires = {
    "create_new_vpc == true" : var.create_new_vpc == true,
    "vpc_id == null" : var.existing_vpc_id == null,
    "intra_subnets == null" : var.existing_intra_subnets == null,
    "private_subnets == null" : var.existing_private_subnets == null,
    "public_subnets == null" : var.existing_public_subnets == null,
    "user_security_group == null" : var.existing_user_security_group == null,
    "user_subnets == null" : var.existing_user_subnets == null,
    "api_endpoint == null" : var.existing_api_endpoint == null,
  }
  existing_network_valid = alltrue(values(local.existing_network_requires))
  new_network_valid      = alltrue(values(local.new_network_requires))
  configuration_error    = !local.existing_network_valid && !local.new_network_valid

  # TGW egress is gated on the bool (not transit_gateway_id != null) so the
  # resource counts stay known at plan time even when transit_gateway_id is a
  # computed value (e.g. a TGW created in the same configuration).
  transit_gateway_enabled = local.new_network_valid && var.enable_transit_gateway

  azs          = slice(data.aws_availability_zones.available.names, 0, 2)
  subnet_cidrs = [for k, v in local.azs : cidrsubnet(var.cidr, 1, k)]
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  create_vpc = local.new_network_valid

  name = var.name
  cidr = var.cidr

  azs = local.azs
  # 1/2 of address space for each AZ
  # within AZ:
  # 1/2 for private
  # 1/4 for public
  # 1/8 for intra
  # 1/8 spare
  public_subnets               = [for cidr in local.subnet_cidrs : cidrsubnet(cidr, 2, 2)]
  private_subnets              = [for cidr in local.subnet_cidrs : cidrsubnet(cidr, 1, 0)]
  intra_subnets                = [for cidr in local.subnet_cidrs : cidrsubnet(cidr, 3, 6)]
  public_subnet_ipv6_prefixes  = [for k, v in local.azs : k]
  private_subnet_ipv6_prefixes = [for k, v in local.azs : k + 2]
  intra_subnet_ipv6_prefixes   = [for k, v in local.azs : k + 4]

  enable_ipv6                                    = true
  public_subnet_assign_ipv6_address_on_creation  = true
  private_subnet_assign_ipv6_address_on_creation = true
  intra_subnet_assign_ipv6_address_on_creation   = true

  # Disable DNS64. We don't need it, and it breaks IPv4-only services like VPC endpoints.
  public_subnet_enable_dns64  = false
  private_subnet_enable_dns64 = false
  intra_subnet_enable_dns64   = false

  enable_dns_hostnames   = true
  enable_dns_support     = true
  enable_nat_gateway     = !var.enable_transit_gateway
  one_nat_gateway_per_az = !var.enable_transit_gateway
  create_egress_only_igw = !var.enable_transit_gateway

  tags = var.tags
}

resource "aws_ec2_transit_gateway_vpc_attachment" "egress" {
  count = local.transit_gateway_enabled ? 1 : 0

  # Intra subnets only host the attachment ENIs (they have no internet route).
  # The egress default routes go in the private route tables below — don't move
  # this to private_subnets.
  subnet_ids         = module.vpc.intra_subnets
  transit_gateway_id = var.transit_gateway_id
  vpc_id             = module.vpc.vpc_id
  ipv6_support       = var.transit_gateway_ipv6_egress ? "enable" : "disable"

  tags = merge(var.tags, {
    Name = "${var.name}-egress"
  })

  lifecycle {
    precondition {
      condition     = var.transit_gateway_id != null
      error_message = "transit_gateway_id is required when enable_transit_gateway is true."
    }
  }
}

resource "aws_route" "private_tgw_ipv4_egress" {
  count = local.transit_gateway_enabled ? length(module.vpc.private_route_table_ids) : 0

  route_table_id         = module.vpc.private_route_table_ids[count.index]
  destination_cidr_block = "0.0.0.0/0"
  transit_gateway_id     = var.transit_gateway_id

  depends_on = [aws_ec2_transit_gateway_vpc_attachment.egress]
}

resource "aws_route" "private_tgw_ipv6_egress" {
  count = local.transit_gateway_enabled && var.transit_gateway_ipv6_egress ? length(module.vpc.private_route_table_ids) : 0

  route_table_id              = module.vpc.private_route_table_ids[count.index]
  destination_ipv6_cidr_block = "::/0"
  transit_gateway_id          = var.transit_gateway_id

  depends_on = [aws_ec2_transit_gateway_vpc_attachment.egress]
}

// Module name no longer accurate (see description); changing name causes tf apply to fail
module "api_gateway_security_group" {
  source  = "terraform-aws-modules/security-group/aws"
  version = "~> 5.0"

  create = local.new_network_valid

  name        = "${var.name}-user-ingress"
  description = "User ingress security group for API Gateway Endpoint, Quilt load balancer"
  vpc_id      = module.vpc.vpc_id

  ingress_cidr_blocks = ["0.0.0.0/0"]
  ingress_rules       = ["https-443-tcp", "http-80-tcp"]

  tags = var.tags
}

module "vpc_endpoints" {
  source  = "terraform-aws-modules/vpc/aws//modules/vpc-endpoints"
  version = "~> 6.0"

  create = local.new_network_valid

  vpc_id             = module.vpc.vpc_id
  security_group_ids = [module.api_gateway_security_group.security_group_id]

  endpoints = {
    s3 = {
      service         = "s3"
      service_type    = "Gateway"
      route_table_ids = concat(module.vpc.public_route_table_ids, module.vpc.private_route_table_ids)
    },
    api = {
      service             = "execute-api"
      private_dns_enabled = true
      subnet_ids          = module.vpc.private_subnets
      create              = var.internal
    },
  }

  tags = var.tags
}
