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
