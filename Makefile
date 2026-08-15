.PHONY: lab-up lab-test lab-down plan up down destroy-check set-budget set-quota test lint tf-init tf-test tflint-init tf-upgrade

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

destroy-check:
	@bash scripts/destroy-check.sh

set-budget:
	@bash scripts/set-budget.sh

set-quota:
	@bash scripts/set-quota.sh

# everything below is free and offline: no AWS credentials, no cluster, nothing created
test: lint tf-test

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
	@python3 -c "import pathlib, sys; \
	  hits = [f'  {p}:{n}: {l.strip()}' for p in pathlib.Path('.').rglob('*') \
	          if p.is_file() and not {'.git', '.terraform'} & set(p.parts) \
	          for n, l in enumerate(p.read_text(errors='ignore').splitlines(), 1) \
	          if chr(0x2014) in l]; \
	  hits and sys.stderr.write('em dash, see CLAUDE.md:\n' + '\n'.join(hits) + '\n'); \
	  sys.exit(1 if hits else 0)" \
	  && echo "no em dash    ok"

# downloads the aws ruleset; needed once after install and after a version bump
tflint-init:
	@tflint --init --config=$(CURDIR)/.tflint.hcl

# mock_provider + command=plan: asserts the cost guardrails without an AWS account
tf-test: tf-init
	@$(TF) test
