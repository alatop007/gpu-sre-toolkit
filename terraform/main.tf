data "aws_availability_zones" "available" {
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  tags = {
    Project   = "gpu-sre-toolkit"
    ManagedBy = "terraform"
  }
}

# patch-level pin, not `~> 6.0`. .terraform.lock.hcl locks providers only, so a
# minor module release lands unannounced on a fresh init and can raise the
# provider floor above the locked version. That is a CI break nobody committed.
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.6.0"

  name = var.name
  cidr = "10.0.0.0/16"
  azs  = slice(data.aws_availability_zones.available.names, 0, 2)

  private_subnets = ["10.0.1.0/24", "10.0.2.0/24"]
  public_subnets  = ["10.0.101.0/24", "10.0.102.0/24"]

  # one NAT for the VPC, not one per AZ. $0.045/hr each, billed whether or not
  # a pod exists, and the resource most likely to outlive a sloppy teardown.
  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
    "karpenter.sh/discovery"          = var.name # Week 2 needs this tag
  }

  tags = local.tags
}

# 21.25.0 is what raised the aws floor to >= 6.59 and broke CI on a clean
# checkout while a cached 21.24.2 kept passing locally. Bump deliberately:
# change this, run `make tf-upgrade`, commit the lock file with it.
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.25.0"

  name               = var.name
  kubernetes_version = var.k8s_version

  endpoint_public_access                   = true
  enable_cluster_creator_admin_permissions = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  addons = {
    coredns                = {}
    kube-proxy             = {}
    vpc-cni                = { before_compute = true }
    eks-pod-identity-agent = { before_compute = true }
  }

  eks_managed_node_groups = {
    cpu = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["t3.large"]
      capacity_type  = "SPOT"

      min_size     = 1
      max_size     = 2
      desired_size = 1
    }
  }

  # Karpenter discovers the node security group by tag, same as the subnets
  node_security_group_tags = {
    "karpenter.sh/discovery" = var.name
  }

  tags = local.tags
}
