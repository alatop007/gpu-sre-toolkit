.PHONY: dashboard-check alert-test alert-mutate docs-check gpu-mps gpu-kind gpu-kind-test gpu-kind-timeslice gpu-kind-down karpenter-kwok karpenter-kwok-test karpenter-kwok-down lab-up lab-test lab-down plan up down gpu-burn cuda-probe kaggle-probe gpu-box gpu-box-down destroy-check set-budget set-quota test lint tf-init tf-test tflint-init tf-upgrade

# read by `make gpu-box` and nothing else. The EKS path does not see it: the
# Karpenter NodePool picks by instance family in lab/eks/nodepool-gpu-spot.yaml,
# so GPU Day #2's A10G is an edit to that list, not `make up GPU_INSTANCE_TYPE=`.
GPU_INSTANCE_TYPE ?= g4dn.xlarge
KIND_CLUSTER      ?= aiops-lab
BURN_SECONDS      ?= 60
CUDA_IMAGE        ?= nvidia/cuda:13.0.3-base-ubuntu24.04
TF                ?= terraform -chdir=terraform

# pinned: docs/lab.md asserts exact behaviour (port name gpu-metrics, the
# release: kps selector, three DCGM metrics) that a silent chart bump can break
FGO_VERSION       ?= 0.0.59
KPS_VERSION       ?= 88.2.0

lab-up:
	@for b in docker kind kubectl helm; do command -v $$b >/dev/null || { echo "missing dependency: $$b" >&2; exit 1; }; done
	kind get clusters | grep -qx $(KIND_CLUSTER) || kind create cluster --name $(KIND_CLUSTER) --config lab/kind.yaml --wait 120s
	helm repo add --force-update fake-gpu-operator https://fake-gpu-operator.storage.googleapis.com
	helm repo add --force-update prometheus-community https://prometheus-community.github.io/helm-charts
	helm repo update
	helm upgrade -i gpu-operator fake-gpu-operator/fake-gpu-operator \
	  --version $(FGO_VERSION) -f lab/fgo-values.yaml \
	  -n gpu-operator --create-namespace --wait --timeout 10m
	helm upgrade -i kps prometheus-community/kube-prometheus-stack \
	  --version $(KPS_VERSION) \
	  -n monitoring --create-namespace --wait --timeout 10m \
	  --set grafana.service.type=NodePort --set grafana.service.nodePort=30300 \
	  --set prometheus.service.type=NodePort --set prometheus.service.nodePort=30090
	kubectl apply -f lab/manifests/dcgm-servicemonitor.yaml
	kubectl get nodes -o custom-columns=NAME:.metadata.name,GPU:.status.capacity.'nvidia\.com/gpu'

# $0 layer 4 FOR REAL: the actual nvidia-device-plugin against the host GPU, so
# nvidia.com/gpu is allocatable and a pod requesting one runs real CUDA. separate
# cluster from lab-up, because the fake operator claims the same resource name.
# needs docker's default runtime to be nvidia; the script prints the sudo commands.
gpu-kind:
	@bash scripts/gpu-kind.sh

gpu-kind-test:
	@bash scripts/gpu-kind-test.sh

# $0. time-slicing is a device-plugin setting, not a hardware feature, so a 2 GB
# laptop card teaches it as well as a T4 and hits the memory wall sooner. Proves
# the useful half: one GPU advertised as four, then four pods failing to share
# memory nobody partitioned. Needs `make gpu-kind` first.
gpu-kind-timeslice:
	@bash scripts/gpu-kind-timeslice.sh

gpu-kind-down:
	@bash scripts/gpu-kind-down.sh

# $0 Karpenter: real controller, real CRDs, simulated nodes. rehearses NodePool
# shape, scheduling, limits and consolidation before any of it bills on EKS.
# see docs/karpenter-kwok.md
karpenter-kwok:
	@bash scripts/karpenter-kwok.sh

karpenter-kwok-test:
	@bash scripts/karpenter-kwok-test.sh

karpenter-kwok-down:
	@bash scripts/karpenter-kwok-down.sh

# the exit criterion is not "it installed", it's "a GPU pod schedules"
lab-test:
	kubectl delete -f lab/manifests/gpu-smoke.yaml --ignore-not-found
	kubectl apply -f lab/manifests/gpu-smoke.yaml
	kubectl wait --for=condition=Ready pod/gpu-smoke --timeout=90s
	kubectl logs gpu-smoke
	kubectl delete -f lab/manifests/gpu-smoke.yaml

lab-down:
	kind delete cluster --name $(KIND_CLUSTER)

plan:
	$(TF) init -input=false
	$(TF) plan -out=tf.plan

# applies only a plan you already generated and read; the saved plan is the
# approval, and it is deleted afterwards so a stale one can never be re-applied
up:
	@test -f terraform/tf.plan || { echo "no terraform/tf.plan: run make plan and read it first" >&2; exit 1; }
	$(TF) apply tf.plan
	@rm -f terraform/tf.plan

down:
	$(TF) destroy -auto-approve

# $0, and needs a real NVIDIA GPU on this host, not kind. the kind lab fakes the
# device plugin and nothing below it, so neither of these works there.
gpu-burn:
	@python3 scripts/gpu-burn.py $(BURN_SECONDS)

# $0, needs a real local GPU. MPS against plain time-slicing on the same kernel.
# MPS_BLOCKS controls whether one process can fill the SMs, which is the whole
# variable: small kernel and MPS scales, saturating kernel and it does nothing.
gpu-mps:
	@bash scripts/gpu-mps.sh

# $0 on Kaggle's free tier (30 GPU-hrs/week). pushes a PRIVATE kernel to your
# account, runs it on a real datacenter card, and prints the diff block. no Docker
# there, so it cannot cover the CDI timings. see kaggle/README.md
kaggle-probe:
	@bash scripts/kaggle-probe.sh

cuda-probe:
	@docker build -q -t cuda-probe:local --build-arg BASE=$(CUDA_IMAGE) \
	  -f scripts/Dockerfile.cuda-probe scripts/ >/dev/null
	@docker run --rm --gpus all -v $(CURDIR)/scripts/cuda-probe.py:/p.py:ro cuda-probe:local python3 /p.py

# 💰 one throwaway spot GPU box, no cluster, no Terraform. rehearse the install on
# the laptop's own Turing card first, then do it here: same procedure, but the
# paid hours buy 16 GB VRAM and a full DCGM field set. it carries its own
# dead-man switch (GPU_BOX_HOURS), which is why it is safe to leave and why it is
# not Terraform. see docs/adr/001-gpu-box-is-a-script.md
gpu-box:
	@GPU_INSTANCE_TYPE=$(GPU_INSTANCE_TYPE) bash scripts/gpu-box.sh

gpu-box-down:
	@bash scripts/gpu-box-down.sh

destroy-check:
	@bash scripts/destroy-check.sh

set-budget:
	@bash scripts/set-budget.sh

set-quota:
	@bash scripts/set-quota.sh

# $0 and fully offline: no cluster, no Prometheus, no exporter, no GPU. Extracts
# .spec.groups from the PrometheusRule CRD so the rules tested are the rules
# deployed, then runs promtool against them. The only way to prove GPUXidError at
# all, since no free environment emits that metric.
alert-test:
	@bash scripts/alert-test.sh

# $0, offline, ~15s. Breaks each rule on purpose and confirms the suite above
# goes red. A green alert-test says the rules agree with the tests; this says the
# tests would notice if the rules were wrong.
alert-mutate:
	@bash scripts/alert-mutate.sh

# $0, needs `make lab-up`. Cross-checks every DCGM metric the dashboard and the
# alert rules reference against what Prometheus is actually scraping. A panel on a
# missing metric draws empty axes; an ALERT on one never fires and looks healthy.
# Neither surfaces as an error anywhere.
dashboard-check:
	@bash scripts/dashboard-check.sh

# $0, offline, stdlib python. Two things nothing else here would catch: a code
# fence left open, which reads fine in an editor and swallows the rest of the page
# on GitHub, and a relative link to a file that moved.
docs-check:
	@python3 scripts/docs-check.py

# everything below is free and offline: no AWS credentials, no cluster, nothing created
test: lint docs-check tf-test alert-test alert-mutate

# validate and test both need the modules on disk, and .terraform/ is gitignored,
# so a fresh clone (CI, every time) has nothing until this runs
tf-init:
	@$(TF) init -input=false -backend=false >/dev/null

# run after changing a module version in main.tf, then commit the lock file in
# the same commit. Modules are not locked by .terraform.lock.hcl, so a module
# bump can move the provider floor past what the lock pins and CI fails on a
# clean checkout while a warm .terraform/ locally still passes.
tf-upgrade:
	@$(TF) init -input=false -backend=false -upgrade
	@git -C . diff --stat -- terraform/.terraform.lock.hcl

# each optional tool is an if/else, never `cmd && ok || skipped`: that form
# prints "not installed" when the tool ran and *failed*, turning a real lint
# error into a passing build
lint: tf-init
	@for f in scripts/*.sh; do bash -n "$$f" || exit 1; done; echo "shell syntax  ok"
	@if command -v shellcheck >/dev/null; then \
	  shellcheck -S warning scripts/*.sh && echo "shellcheck    ok"; \
	else echo "shellcheck    not installed, skipped"; fi
	@python3 -c "import yaml,glob; [list(yaml.safe_load_all(open(f))) for f in glob.glob('lab/**/*.yaml',recursive=True)]" \
	  && echo "yaml          ok"
	@terraform fmt -check -recursive >/dev/null && echo "terraform fmt ok"
	@$(TF) validate -no-color >/dev/null && echo "terraform     valid"
	@if command -v tflint >/dev/null; then \
	  tflint --chdir=terraform --config=$(CURDIR)/.tflint.hcl && echo "tflint        ok"; \
	else echo "tflint        not installed, skipped"; fi

# downloads the aws ruleset; needed once after install and after a version bump
tflint-init:
	@tflint --init --config=$(CURDIR)/.tflint.hcl

# mock_provider + command=plan: asserts the cost guardrails without an AWS account
tf-test: tf-init
	@$(TF) test
