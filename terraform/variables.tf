variable "region" {
  type    = string
  default = "us-east-1"
}

variable "name" {
  type    = string
  default = "aiops-lab"
}

#1.34 is the lowest version still on standard.
# Check before changing: aws eks describe-cluster-versions --region us-east-1
variable "k8s_version" {
  type    = string
  default = "1.34"
}

variable "karpenter_version" {
  description = "Karpenter chart version. Pinned: the NodePool/EC2NodeClass API moved at v1 and the manifests in lab/eks/ assume it."
  type        = string

  # 1.8.0 does not start. Measured 2026-08-22 on a live cluster: the chart renders
  # an empty feature-gate value and the controller panics before serving:
  #   panic: parsing feature gates, invalid value of StaticCapacity: ,
  #   err: strconv.ParseBool: parsing "": invalid syntax
  # The chart exposes no featureGates key, so there is no --set that fixes it.
  # 1.7.1 is still the v1 API, so everything in lab/eks/ is unchanged.
  # Verify a bump boots before trusting it; `helm --wait` will not save you here
  # because the pod is created and then crashloops.
  #
  # This variable is the PIN and what guardrail 4 asserts on. The actual helm
  # command lives in docs/cloud.md with the version written literally, because an
  # output would read state and go stale. Move both together.
  default = "1.7.1"
}
