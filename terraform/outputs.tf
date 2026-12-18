###############################################################################
# FILE: outputs.tf  (replace the ENTIRE contents of this file with this)
#
# NOTE: If these outputs were pasted at the bottom of eks.tf in your project,
# delete them from there. Output names must exist in only one file, or
# Terraform will fail with a "duplicate output" error.
###############################################################################

# UNCHANGED
output "cluster_name" {
  value = module.eks.cluster_name
}

# OLD (commented out): the bastion no longer has a public IP, so this would be empty
# output "bastion_public_ip" {
#   value = module.bastion_host.public_ip
# }

# NEW: replaces bastion_public_ip. This is the ID you pass to
# `aws ssm start-session --target <this value>`
output "bastion_instance_id" {
  value = module.bastion_host.id
}

# UNCHANGED
output "vpc_id" {
  value = module.vpc.vpc_id
}
