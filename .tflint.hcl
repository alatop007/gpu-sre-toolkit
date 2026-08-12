plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

# catches instance types, AMI ids and IAM shapes that plan cannot: a t3.lrage
# typo plans fine and fails at apply, with the meter already running
plugin "aws" {
  enabled = true
  version = "0.48.0"
  source  = "github.com/terraform-linters/tflint-ruleset-aws"
}

config {
  call_module_type = "local"
}

# the VPC and EKS modules are upstream code and not ours to fix
rule "terraform_module_pinned_source" {
  enabled = false
}
