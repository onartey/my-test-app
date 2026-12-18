# OLD (commented out): public IP lookup that was used only for the bastion's SSH rule.
# Why removed: the SSH ingress rule no longer exists (SSM Session Manager replaces it).
# data "http" "my_ip" {
#   url = "https://checkip.amazonaws.com"
# }

# UNCHANGED: Ubuntu AMI lookup, still used by module "bastion_host"
data "aws_ami" "ubuntu" {
  most_recent = true

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  owners = ["099720109477"] # Canonical
}