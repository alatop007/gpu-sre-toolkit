output "cluster_name" {
  value = module.eks.cluster_name
}

output "cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

# everything the session needs to hand to helm and to the EC2NodeClass, so nobody
# is copying ARNs out of the console on a meter
output "karpenter_queue_name" {
  description = "SQS queue Karpenter watches for spot interruption notices"
  value       = module.karpenter.queue_name
}

output "karpenter_node_iam_role_name" {
  description = "goes in the EC2NodeClass role field"
  value       = module.karpenter.node_iam_role_name
}

output "karpenter_service_account" {
  value = module.karpenter.service_account
}

# There is deliberately no karpenter_helm_command output.
#
# It existed and was removed 2026-08-22. It baked the chart version into an
# output, and `terraform output` reads STATE, not your files. After pinning the
# version down in variables.tf the output kept emitting the old one, so the eval
# reinstalled the broken chart twice before anyone noticed.
#
# Rule it taught: never put a value in Terraform state that you need to change
# faster than you can apply. The chart version is a repo decision, not
# infrastructure state, so it lives in variables.tf as the pin and in
# docs/cloud.md as the command. The queue and role names below ARE real state,
# and the runbook substitutes them inline.
