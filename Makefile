.PHONY: lab-up up down destroy-check

lab-up:
	@echo "TODO: kind cluster + fake-gpu-operator + kube-prometheus-stack (free daily driver)"

up:
	@echo "TODO: terraform apply — VPC + EKS + Karpenter + GPU Operator (GPU Day only)"

down:
	@echo "TODO: terraform destroy / helm uninstall workloads"

destroy-check:
	@echo "TODO: assert no EC2/EKS-billable resources remain"
