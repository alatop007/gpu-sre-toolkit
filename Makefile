.PHONY: lab-up up down destroy-check set-budget set-quota

# GPU Day #2 needs A10G/bf16: make up GPU_INSTANCE_TYPE=g5.xlarge
GPU_INSTANCE_TYPE ?= g4dn.xlarge #default GPU instance type for lab-up

lab-up:
	@echo "TODO: kind cluster + fake-gpu-operator + kube-prometheus-stack (free daily driver)"

up:
	@echo "TODO: terraform apply — VPC + EKS + Karpenter + GPU Operator on $(GPU_INSTANCE_TYPE) spot (GPU Day only)"

down:
	@echo "TODO: terraform destroy / helm uninstall workloads"

destroy-check:
	@echo "TODO: assert no EC2/EKS-billable resources remain"

set-budget:
	@bash aws-budget-notification/budgets.sh

set-quota:
	@bash aws-service-quotas/quotas.sh
