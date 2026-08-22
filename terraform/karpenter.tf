# Karpenter's IAM, SQS interruption queue and EventBridge rules. Hand-rolling
# these is where paid sessions die, so use the module's own submodule and pin it
# to the same patch as the eks module: they share a provider floor, and a version
# skew between them is the CI break documented in docs/cloud.md.
#
# The controller itself is NOT installed here. It goes in via the helm CLI during
# the session, for two reasons: the chart version should be swappable without a
# terraform apply, and adding the helm provider would drag cluster auth into
# `terraform test`, which is credential-free by design and must stay that way.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "~> 21.25.0"

  cluster_name = module.eks.cluster_name

  # v21 defaults to EKS Pod Identity rather than IRSA, which is why main.tf keeps
  # the eks-pod-identity-agent addon at before_compute. Namespace defaults to
  # kube-system, so the helm install must target the same namespace or the
  # association points at a service account that does not exist.
  namespace = "kube-system"

  # nodes join via SSM rather than a bastion, and it costs nothing
  node_iam_role_additional_policies = {
    AmazonSSMManagedInstanceCore = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  # records which chart version this IAM and queue were provisioned for. Karpenter
  # controller permissions change between majors, so an operator looking at the
  # queue can see what it was built against. Also keeps the pin referenced, so
  # tflint's unused-declaration rule stays useful rather than being suppressed.
  tags = merge(local.tags, {
    KarpenterChartVersion = var.karpenter_version
  })
}
