###############################################################################
# FILE: eks.tf  (replace the ENTIRE contents of this file with this)
#
# Two small changes only:
#   1. Security group: description text updated (rule logic is the same)
#   2. module "eks": new `access_entries` block so the bastion's IAM role is
#      allowed to run kubectl against the cluster
###############################################################################

resource "aws_security_group" "add_sg_eks" {
  name   = "additional-eks-sg"
  vpc_id = module.vpc.vpc_id

  ingress {
    # OLD (commented out): description = "HTTPS from bastion host"
    # NEW: text only, so the description reflects the SSM-managed bastion
    description = "HTTPS from SSM-managed bastion host"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    # UNCHANGED: still points at bastion_sg, which now lives in bastion-ec2.tf
    # without SSH. The bastion still reaches the EKS API on 443 through this rule.
    security_groups = [aws_security_group.bastion_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "additional-eks-sg"
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = "terraform-cluster"
  kubernetes_version = "1.34"

  addons = {
    coredns = {}
    eks-pod-identity-agent = {
      before_compute = true
    }
    kube-proxy = {}
    vpc-cni = {
      before_compute = true
    }
  }

  # Optional
  endpoint_public_access = false

  # Optional: Adds the current caller identity as an administrator via cluster access entry
  enable_cluster_creator_admin_permissions = true

  # ---------------------------------------------------------------------------
  # NEW: gives the bastion's IAM role (created in bastion-ec2.tf) permission
  # inside the cluster.
  # Why: the security group only opens the NETWORK path (port 443). Running
  #      kubectl also needs EKS-level authorization, which is what this adds.
  # The old SSH bastion had no IAM identity, so this is new with SSM.
  # For read-only access, change AmazonEKSClusterAdminPolicy to
  # AmazonEKSViewPolicy.
  # ---------------------------------------------------------------------------
  access_entries = {
    bastion = {
      principal_arn = aws_iam_role.bastion_ssm.arn

      policy_associations = {
        admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }

  vpc_id                        = module.vpc.vpc_id
  subnet_ids                    = module.vpc.private_subnets
  additional_security_group_ids = [aws_security_group.add_sg_eks.id]

  eks_managed_node_groups = {
    example = {
      # Starting on 1.30, AL2023 is the default AMI type for EKS managed node groups
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["c7i-flex.large"]

      min_size     = 2
      max_size     = 10
      desired_size = 2
    }
  }

  tags = {
    Environment = "dev"
    Terraform   = "true"
  }
}
