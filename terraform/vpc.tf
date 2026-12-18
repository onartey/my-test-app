###############################################################################
# FILE: vpc.tf  (keep your existing module "vpc" block as-is, then ADD the
#                new section at the bottom of this file)
###############################################################################

# -----------------------------------------------------------------------------
# UNCHANGED: your existing VPC module. Do not edit anything in this block.
# (The module already enables DNS support and DNS hostnames by default.)
# -----------------------------------------------------------------------------
module "vpc" {
  source = "terraform-aws-modules/vpc/aws"

  #output "vpc_id" {
  # value = module.vpc.vpc_id

  name = "test-vpc-01"
  cidr = "10.0.0.0/16"

  azs             = ["us-east-1a", "us-east-1b", "us-east-1c"]
  private_subnets = ["10.0.1.0/24", "10.0.2.0/24", "10.0.3.0/24"]
  public_subnets  = ["10.0.101.0/24", "10.0.102.0/24", "10.0.103.0/24"]

  #
  enable_nat_gateway      = true
  enable_vpn_gateway      = false
  single_nat_gateway      = true
  map_public_ip_on_launch = true

  tags = {
    Terraform   = "true"
    Environment = "dev"
  }
  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
}


# =============================================================================
# EVERYTHING BELOW IS NEW (add it to the bottom of vpc.tf)
# Purpose: lets the private bastion talk to Systems Manager without going
#          through the internet. Optional, since you have a NAT gateway, but
#          cleaner and more secure. Cost is roughly $7-8/month per endpoint
#          per AZ.
# =============================================================================

# NEW: used to build the endpoint service names for whatever region you deploy in
data "aws_region" "current" {}

# NEW: security group for the endpoints. Allows HTTPS (443) from inside the VPC only.
resource "aws_security_group" "ssm_endpoints" {
  name        = "ssm-endpoints-sg"
  description = "HTTPS from within the VPC to SSM endpoints"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "HTTPS from VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [module.vpc.vpc_cidr_block]
  }

  tags = { Name = "ssm-endpoints-sg" }
}

# NEW: three interface endpoints that Session Manager needs:
#   ssm         -> Systems Manager API
#   ssmmessages -> the session's data channel
#   ec2messages -> agent-to-service messaging
# They go in the private subnets, where the bastion now lives.
resource "aws_vpc_endpoint" "ssm" {
  for_each = toset(["ssm", "ssmmessages", "ec2messages"])

  vpc_id = module.vpc.vpc_id
  # Note: on AWS provider v6, `.region` is the current attribute.
  # On provider v5, change `.region` to `.name`.
  service_name        = "com.amazonaws.${data.aws_region.current.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = module.vpc.private_subnets
  security_group_ids  = [aws_security_group.ssm_endpoints.id]
  private_dns_enabled = true

  tags = { Name = "${each.key}-endpoint" }
}
