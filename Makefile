.PHONY: lab-up lab-test lab-down plan up down destroy-check set-budget set-quota

# GPU Day #2 needs A10G/bf16: consumed by the Karpenter NodePool in Week 2, not by the node group here
GPU_INSTANCE_TYPE ?= g4dn.xlarge
KIND_CLUSTER      ?= aiops-lab
TF                ?= terraform -chdir=terraform

# pinned: docs/lab.md asserts exact behaviour (port name gpu-metrics, the
# release: kps selector, three DCGM metrics) that a silent chart bump can break
FGO_VERSION       ?= 0.0.59
KPS_VERSION       ?= 88.2.0

lab-up:
	@for b in docker kind kubectl helm; do command -v $$b >/dev/null || { echo "missing dependency: $$b" >&2; exit 1; }; done
	kind get clusters | grep -qx $(KIND_CLUSTER) || kind create cluster --name $(KIND_CLUSTER) --config kind.yaml --wait 120s
	helm repo add --force-update fake-gpu-operator https://fake-gpu-operator.storage.googleapis.com
	helm repo add --force-update prometheus-community https://prometheus-community.github.io/helm-charts
	helm repo update
	helm upgrade -i gpu-operator fake-gpu-operator/fake-gpu-operator \
	  --version $(FGO_VERSION) -f hack/fgo-values.yaml \
	  -n gpu-operator --create-namespace --wait --timeout 10m
	helm upgrade -i kps prometheus-community/kube-prometheus-stack \
	  --version $(KPS_VERSION) \
	  -n monitoring --create-namespace --wait --timeout 10m \
	  --set grafana.service.type=NodePort --set grafana.service.nodePort=30300 \
	  --set prometheus.service.type=NodePort --set prometheus.service.nodePort=30090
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

plan:
	$(TF) init -input=false
	$(TF) plan -out=tf.plan

# applies only a plan you already generated and read; the saved plan is the
# approval, and it is deleted afterwards so a stale one can never be re-applied
up:
	@test -f terraform/tf.plan || { echo "no terraform/tf.plan — run make plan and read it first" >&2; exit 1; }
	$(TF) apply tf.plan
	@rm -f terraform/tf.plan

down:
	$(TF) destroy -auto-approve

destroy-check:
	@bash scripts/destroy-check.sh

set-budget:
	@bash aws-budget-notification/budgets.sh

set-quota:
	@bash aws-service-quotas/quotas.sh
