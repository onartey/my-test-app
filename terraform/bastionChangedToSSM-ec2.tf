###############################################################################
# FILE: bastion-ec2.tf  (replace the ENTIRE contents of this file with this)
#
# GOAL: Replace the SSH bastion with an SSM Session Manager bastion.
#   - Old code is kept but commented out with "#" and marked "OLD".
#   - New code is marked "NEW" and says what it replaces.
###############################################################################


# -----------------------------------------------------------------------------
# OLD (commented out): SSH key generation
# Why removed: Session Manager uses IAM for access, so no SSH keys are needed.
# Side effect: Terraform will delete bastion-key.pem and stop storing the
#              private key in terraform.tfstate.
# -----------------------------------------------------------------------------
# # Generate a key and registers it in AWS.
#
# resource "tls_private_key" "bastion_key" {
#   algorithm = "RSA"
#   rsa_bits  = 4096
# }
#
# resource "aws_key_pair" "bastion_keypair" {
#   key_name   = "bastion-key"
#   public_key = tls_private_key.bastion_key.public_key_openssh
# }
#
#
#
# # Save the private key locally
#
# resource "local_file" "bastion_private_key" {
#   content         = tls_private_key.bastion_key.private_key_pem
#   filename        = "bastion-key.pem"
#   file_permission = "0400"
# }


# -----------------------------------------------------------------------------
# NEW: IAM role for the bastion
# Replaces: the SSH key pair above. This is how the instance gets permission to
#           register with Systems Manager. Without it, Session Manager
#           cannot connect.
# -----------------------------------------------------------------------------
resource "aws_iam_role" "bastion_ssm" {
  name = "bastion-ssm-role"

  # Lets EC2 instances assume this role
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

# NEW: AWS-managed policy that the SSM agent needs to register with Systems Manager
resource "aws_iam_role_policy_attachment" "bastion_ssm_core" {
  role       = aws_iam_role.bastion_ssm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# NEW: lets `aws eks update-kubeconfig` work when run on the bastion
resource "aws_iam_role_policy" "bastion_eks_describe" {
  name = "eks-describe-cluster"
  role = aws_iam_role.bastion_ssm.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["eks:DescribeCluster"]
      Resource = "*"
    }]
  })
}

# NEW: instance profile = the wrapper that attaches the IAM role to an EC2 instance
resource "aws_iam_instance_profile" "bastion_ssm" {
  name = "bastion-ssm-profile"
  role = aws_iam_role.bastion_ssm.name
}


# -----------------------------------------------------------------------------
# Security Group for Bastion
# CHANGED: the SSH ingress rule is commented out (OLD). Nothing connects IN to
# the bastion now, since Session Manager connects OUT over HTTPS.
# The resource name "bastion_sg" is unchanged, so eks.tf still references it.
# -----------------------------------------------------------------------------
resource "aws_security_group" "bastion_sg" {
  name   = "bastion-sg"
  vpc_id = module.vpc.vpc_id

  # OLD (commented out): SSH open to your public IP
  # ingress {
  #   description = "SSH from my IP"
  #   from_port   = 22
  #   to_port     = 22
  #   protocol    = "tcp"
  #   cidr_blocks = ["${chomp(data.http.my_ip.response_body)}/32"]
  # }

  # UNCHANGED: outbound allowed (SSM agent needs outbound HTTPS)
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "bastion-sg"
  }
}


# -----------------------------------------------------------------------------
# Bastion Host
# CHANGED: moved to a private subnet, no public IP, no key, SSM role attached.
# -----------------------------------------------------------------------------
module "bastion_host" {
  source = "terraform-aws-modules/ec2-instance/aws"

  name          = "bastion-host"
  ami           = data.aws_ami.ubuntu.id
  instance_type = "t3.micro"

  # OLD (commented out): SSH key
  # key_name      = aws_key_pair.bastion_keypair.key_name

  monitoring = true

  # OLD (commented out): public subnet
  # subnet_id              = element(module.vpc.public_subnets, 0)
  # NEW: private subnet, so the bastion is not exposed to the internet
  subnet_id              = element(module.vpc.private_subnets, 0)
  vpc_security_group_ids = [aws_security_group.bastion_sg.id]

  # OLD (commented out): public IP
  # associate_public_ip_address = true
  # NEW: no public IP
  associate_public_ip_address = false

  # NEW: attaches the SSM role created above
  iam_instance_profile = aws_iam_instance_profile.bastion_ssm.name

  # NEW: require IMDSv2 (security hardening)
  metadata_options = {
    http_tokens = "required"
  }

  tags = {
    Terraform   = "true"
    Environment = "dev"
    Role        = "bastion"
  }

  # NEW: wait for the SSM endpoints (defined in vpc.tf) before launching
  depends_on = [aws_vpc_endpoint.ssm]
}


# -----------------------------------------------------------------------------
# OLD (commented out): public IP lookup used only for the SSH rule
# Why removed: no SSH rule exists anymore, so nothing needs your IP.
# -----------------------------------------------------------------------------
# data "http" "my_ip" {
#   url = "https://checkip.amazonaws.com"
# }


# # UNCHANGED: Ubuntu AMI lookup
# data "aws_ami" "ubuntu" {
#   most_recent = true

#   filter {
#     name   = "name"
#     values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
#   }

#   filter {
#     name   = "virtualization-type"
#     values = ["hvm"]
#   }

#   owners = ["099720109477"] # Canonical
# }
