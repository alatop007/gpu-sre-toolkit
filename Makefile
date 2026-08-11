.PHONY: lab-up lab-test lab-down up down destroy-check set-budget set-quota

# GPU Day #2 needs A10G/bf16: make up GPU_INSTANCE_TYPE=g5.xlarge
GPU_INSTANCE_TYPE ?= g4dn.xlarge #default GPU instance type for lab-up
KIND_CLUSTER      ?= aiops-lab

lab-up:
	@for b in docker kind kubectl helm; do command -v $$b >/dev/null || { echo "missing dependency: $$b" >&2; exit 1; }; done
	kind get clusters | grep -qx $(KIND_CLUSTER) || kind create cluster --config kind.yaml --wait 120s
	helm repo add --force-update fake-gpu-operator https://fake-gpu-operator.storage.googleapis.com
	helm repo add --force-update prometheus-community https://prometheus-community.github.io/helm-charts
	helm repo update
	helm upgrade -i gpu-operator fake-gpu-operator/fake-gpu-operator \
	  -n gpu-operator --create-namespace --wait --timeout 10m
	helm upgrade -i kps prometheus-community/kube-prometheus-stack \
	  -n monitoring --create-namespace --wait --timeout 10m \
	  --set grafana.service.type=NodePort
	kubectl apply -f hack/dcgm-servicemonitor.yaml
	kubectl get nodes -o custom-columns=NAME:.metadata.name,GPU:.status.capacity.'nvidia\.com/gpu'

# the exit criterion is not "it installed", it's "a GPU pod schedules"
lab-test:
	kubectl delete -f hack/gpu-smoke.yaml --ignore-not-found
	kubectl apply -f hack/gpu-smoke.yaml
	kubectl wait --for=condition=Ready pod/gpu-smoke --timeout=90s
	kubectl logs gpu-smoke
	kubectl delete -f hack/gpu-smoke.yaml

lab-down:
	kind delete cluster --name $(KIND_CLUSTER)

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
