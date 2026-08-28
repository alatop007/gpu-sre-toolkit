# The paid path

Everything in this document bills. `make lab-up` is the daily driver and is documented in [lab.md](lab.md); this is the batched 2 to 4 hour GPU Day, rehearsed on kind first and destroyed the same day.

- [Account setup, once](#account-setup-once): budget and GPU quota
- [Targets](#targets)
- [The GPU Day sequence](#the-gpu-day-sequence)
- [What Terraform builds](#what-terraform-builds): component by component
- [What actually bills](#what-actually-bills)
- [destroy-check](#destroy-check)
- [Version pinning](#version-pinning)

---

## Account setup, once

Two scripts, both idempotent, both reading `.env`. Run them in Week 0 and never think about them again. Neither costs anything.

```bash
cp .env.sample .env    # EMAIL, AWS_PROFILE, AWS_REGION, LAB_REGION
make set-quota         # do this first, approval takes days
make set-budget
```

`.env` carries two regions on purpose. `LAB_REGION` is where nodes launch and what quotas apply to. Budgets is a global service that only answers on us-east-1, so `set-budget` pins itself there whatever `.env` says. Move the lab and you must re-file the quota; requests do not follow you.

### The budget

`make set-budget` applies an AWS Budget so a node that survives `make down` arrives as an email instead of an invoice.

| Key | Default | Notes |
|---|---|---|
| `BUDGET_NAME` | `aiops-monthly` | MONTHLY / COST budget |
| `BUDGET_AMOUNT` | `20` | USD cap for the month |
| `EMAIL` | | subscribed directly, no SNS topic to confirm |
| `ACCT` | | blank resolves via `sts get-caller-identity` |

Four alerts, all email:

| Type | Threshold | At the $20 cap |
|---|---|---|
| ACTUAL | 25% | $5 |
| ACTUAL | 50% | $10 |
| ACTUAL | 100% | $20 |
| FORECASTED | 50% | $10 projected |

$20 sits well above expected spend: a busy month is one paid session plus pennies of fault injection. The 25% alert is the one that matters, because $5 of actual spend means something is still running.

The script is idempotent. On an existing budget it calls `update-budget` for the limit, then adds notifications one at a time and swallows `DuplicateRecordException`, because `update-budget` ignores notifications entirely.

Adding is only half of it. `create-notification` never removes anything, so a threshold edited in `aws/budget-notifications.json` would leave the old alert live and firing on a rule no longer in the repo. The script closes that by diffing what AWS holds against the file and deleting the difference:

```
removed stale notification: {"NotificationType":"ACTUAL",...,"Threshold":80.0,...}
```

Comparison is on the four fields that identify a notification (type, operator, threshold, threshold type) with `NotificationState` stripped, since AWS returns it and the file does not. Re-run whenever the cap, the thresholds or the email change. Requires `aws`, `jq`, `envsubst`.

### The GPU quota

`make set-quota` requests 8 vCPUs on both G-family quotas in `LAB_REGION`. Raising a quota bills nothing, but a new account usually sits at **0 vCPUs** for the G family, and `make up` cannot launch a GPU node until that changes.

| Quota code | Name | Why |
|---|---|---|
| `L-DB2E81BA` | Running On-Demand G and VT instances | the NodePool's on-demand fallback path |
| `L-3819A6DF` | All G and VT Spot Instance Requests | every GPU Day node |

Both are family-wide (g4dn, g5, g6 and VT1 draw from one bucket) and counted in vCPUs, not instances. Spot and on-demand are separate buckets: raise only spot, and when spot capacity dries up in your AZ the fallback path is fiction.

**Why 8.** g4dn.xlarge and g5.xlarge are 4 vCPU each, so 8 buys two concurrent nodes. Two is the floor for scale-from-zero to 2 replicas and for the FIS interruption drill, where one node dies and requests reroute to a survivor. Asking for 8 rather than 4 costs nothing and saves a second multi-day round trip. Do not ask for 64: large asks on GPU families get routed to a human and can be denied.

**Why it blocks Week 1.** At 0 spot quota `RunInstances` fails outright with `MaxSpotInstanceCountExceeded`. Karpenter's version is worse, because there is no CLI error at all: the pod sits `Pending` and the limit surfaces only in the NodeClaim, which reads exactly like a taint or toleration bug. Same symptom, different fix, discovered mid-session with the meter running.

Re-run the script as the status check:

| Line | Meaning |
|---|---|
| `requested ... 0.0 → 8` | just filed |
| `pending ... already requested` | waiting. the left number is the applied quota, still 0.0 |
| `ok ... = 8.0 vCPU` | approved and live, `make up` can launch |

The left number is the applied value and the only one that decides whether EC2 hands over a node. The history table underneath shows what was asked for, not what is in force. `CASE_CLOSED` there means resolved, not necessarily granted.

It finishes by listing which AZs actually offer each instance type, because an approved quota still will not launch in an AZ that does not carry the card, and Karpenter reports that as a Pending pod rather than an error.

A `DENIED` request is deliberately not in the skip filter, so the next run files a fresh one. Denials usually need justification added to the case, so check Support Center before re-running into a second denial.

---

## Targets

| Target | Cost | Does |
|---|---|---|
| `make plan` | $0 | `init` + `plan -out=tf.plan`. Repeat as often as you like |
| `make up` | 💰 | applies `tf.plan`, then deletes it |
| `make down` | $0 | `destroy -auto-approve` |
| `make gpu-box` | 💰 | one throwaway GPU instance, no cluster. Spot first, on-demand fallback. Rehearse locally first |
| `make gpu-box-down` | $0 | terminates it, deletes the SG and key, runs `destroy-check` |
| `make destroy-check` | $0 | asserts nothing billable survived |

`up` refuses to run without a saved plan:

```
no terraform/tf.plan: run make plan and read it first
```

The saved plan is the approval. `terraform apply tf.plan` does not prompt, so applying a plan you never read is the failure mode being designed out. It is deleted after a successful apply so a stale plan can never be replayed against changed state.

## The GPU Day sequence

Everything before the meter is free and none of it is optional. Week 1 measured what improvising costs: 31 of 75 paid minutes went to a driver install that should never have been on the clock.

```bash
# ---------- PRE-FLIGHT, free ----------
aws login                      # expired twice on us mid-session
make test                      # lint + 4 cost guardrails
make destroy-check             # $0 baseline, expect 6/6
make set-quota                 # G-family 8 vCPU still CASE_CLOSED?
make plan                      # READ IT. ~88 resources, exactly one NAT gateway.
```

A saved plan is the approval, and it goes stale. If more than a day passes, re-run `make plan` rather than applying an old one against changed state.

```bash
# ---------- 💰 METER STARTS ----------
time make up                                  # ~14 min, ~9 of it the control plane
aws eks update-kubeconfig --region us-east-1 --name aiops-lab
kubectl config current-context                # confirm it switched
kubectl get nodes

# Karpenter. The version is literal on purpose: it is a repo decision, and an
# earlier version of this doc read it from a terraform output, which reads STATE.
# After pinning the version down, the output kept emitting the old one and
# reinstalled a broken chart twice. Keep this in step with variables.tf.
#
# replicas=1 and 200m: the chart defaults to 2 replicas, and a t3.large has 2 vCPU
# with CoreDNS already on it. At the chart's production-sized requests the second
# replica cannot fit, and Karpenter will not rescue itself because the only
# NodePool here offers GPU instances tainted nvidia.com/gpu. One replica is a
# working controller; two is an HA posture this cluster has no room for.
helm upgrade -i karpenter oci://public.ecr.aws/karpenter/karpenter \
  --version 1.7.1 -n kube-system \
  --set settings.clusterName=aiops-lab \
  --set "settings.interruptionQueue=$(terraform -chdir=terraform output -raw karpenter_queue_name)" \
  --set replicas=1 \
  --set controller.resources.requests.cpu=200m \
  --set controller.resources.requests.memory=512Mi \
  --wait

# --wait is NOT proof. It waits for the Deployment to report ready, and chart
# 1.8.0 created a pod that then panicked on its own startup, which helm read as a
# rollout in progress rather than a failure. Check restarts, not just Running.
kubectl -n kube-system get pods -l app.kubernetes.io/name=karpenter
kubectl -n kube-system get deploy karpenter \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'   # confirm the tag
kubectl -n kube-system logs deploy/karpenter -f &     # leave running all session

# the node role is generated, so substitute it rather than hardcoding
sed -i "s/__NODE_ROLE__/$(terraform -chdir=terraform output -raw karpenter_node_iam_role_name)/" \
  lab/eks/ec2nodeclass.yaml
kubectl apply -f lab/eks/ec2nodeclass.yaml
kubectl apply -f lab/eks/nodepool-gpu-spot.yaml
kubectl get nodepool gpu-spot -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'

# VERIFY THE AMI BEFORE LAUNCHING ANYTHING. `driver.enabled=false` below is only
# correct if this resolves to an NVIDIA variant.
kubectl get ec2nodeclass gpu -o jsonpath='{.status.amis[*].name}{"\n"}'   # expect "nvidia" in it

# GPU Operator. driver.enabled=false because the AMI already ships layers 1 to 3.
helm repo add nvidia https://nvidia.github.io/gpu-operator && helm repo update
helm upgrade -i gpu-operator nvidia/gpu-operator -n gpu-operator --create-namespace \
  --set driver.enabled=false --wait

# ---------- THE EXIT CRITERION ----------
t0=$(date +%s)
kubectl apply -f lab/eks/gpu-smoke.yaml
kubectl wait --for=condition=Ready pod/gpu-smoke --timeout=15m || kubectl describe pod gpu-smoke
echo "scale-from-zero: $(( $(date +%s) - t0 ))s"
kubectl logs gpu-smoke          # must print a real GPU. allocatable is NOT proof.
```

**Compare that number to kwok's 2 to 7s** from [karpenter-kwok.md](karpenter-kwok.md). The difference is EC2 provisioning plus AMI boot plus kubelet registration, isolated, and it is the number worth quoting.

```bash
# ---------- OPTIONAL: time-slicing on the real T4 (Week 3's paid task) ----------
# Rehearsed in full on the laptop first: see docs/gpu-kind.md. Only run this to
# diff the numbers, and only if the free rung is already boring.
#
# The GPU Operator owns the device plugin here, so the ConfigMap is not picked up
# by merely existing. Two things wire it: the helm values below, and (for
# per-node control) a nvidia.com/device-plugin.config label.
kubectl apply -f lab/eks/time-slicing-config.yaml
helm upgrade -i gpu-operator nvidia/gpu-operator -n gpu-operator \
  --set driver.enabled=false \
  --set devicePlugin.config.name=time-slicing-config \
  --set devicePlugin.config.default=any --wait

# allocatable should go 1 -> 4 on the GPU node. If it stays 1 the ConfigMap is
# present, valid and ignored, which is the same trap as CONFIG_FILE on kind and
# the release: kps label on PrometheusRules.
kubectl get nodes -l nvidia.com/gpu.present=true \
  -o custom-columns=NODE:.metadata.name,GPU:.status.allocatable.'nvidia\.com/gpu'

kubectl apply -f lab/eks/timeslice-share.yaml
kubectl wait --for=condition=complete job/timeslice-share --timeout=5m
kubectl logs -l job-name=timeslice-share --tail=1        # expect 4 lines, ONE uuid
kubectl logs -l job-name=timeslice-share --tail=1 | cut -d, -f1 | sort -u | wc -l

kubectl apply -f lab/eks/timeslice-oom.yaml              # 4 x 5300 MiB on 15360
sleep 90 && kubectl logs -l job-name=timeslice-oom --tail=3 --prefix
kubectl delete job timeslice-share timeslice-oom --ignore-not-found

# ---------- DRILLS, the same four rehearsed free ----------
# limits exhausted / missing toleration / over-request / 2 GPUs on a 1-GPU node.
# compare every event string against the table in karpenter-kwok.md. if they
# match, the free rung is validated as a rehearsal tool permanently.

# ---------- CONSOLIDATION ----------
kubectl delete -f lab/eks/gpu-smoke.yaml
time kubectl wait --for=delete nodeclaim --all --timeout=10m

### What the T4 time-slicing run is for, and what it is not

**It is a diff, not a discovery.** The whole lesson was measured free on a 2 GB
MX450 (see [gpu-kind.md](gpu-kind.md)): one card advertised as four, four pods
reporting the same UUID and the full VRAM, then 4 of 4 dying at 137%
oversubscription. Time-slicing behaves identically on a T4. Only the wall moves.

`lab/eks/timeslice-oom.yaml` asks for **5300 MiB x 4 on 15360 MiB = 138%**, chosen
to match the laptop's 137% rather than to be a round number, so the two runs are
comparable rather than merely similar.

Three things only the T4 run can actually add:

1. whether the **GPU Operator's** wiring behaves like the hand-patched plugin
2. real DCGM metrics under contention, which the fake exporter cannot produce
3. `make dashboard-check` against a cluster with a full metric set, which is the
   only way to find out which alert rules are genuinely covered

That third one is the real reason to bother. On kind, 3 of 8 metrics have data and
5 of 6 rules are inert. Nobody knows the real number until this runs.

### Measured 2026-08-26, and the answer was not 8 of 8

**A stock GPU Operator install gives 4 of 8, so 4 of 6 alert rules were inert on real
hardware.** The exporter was healthy and emitting 20 DCGM metrics; its default field
list simply omits `XID_ERRORS`, `ECC_DBE_VOL_TOTAL`, `POWER_VIOLATION` and
`THERMAL_VIOLATION`. Week 1 read every one of those off a T4 with `dcgmi`, so the
fields exist on the card. They were missing from the exporter, which is a different
problem with the same symptom: a rule that looks healthy forever.

That includes both rules Week 1's "alert on the throttle counters, never on sampled
clocks" produced. `SM_CLOCK` ships by default. `THERMAL_VIOLATION` does not.

The fix is `lab/eks/dcgm-metrics.yaml`, which takes it to **7 of 8**:

```bash
kubectl apply -f lab/eks/dcgm-metrics.yaml
helm upgrade -i gpu-operator nvidia/gpu-operator --version v26.7.0 \
  -n gpu-operator --create-namespace \
  --set driver.enabled=false \
  --set dcgmExporter.config.name=dcgm-metrics \
  --set dcgmExporter.serviceMonitor.additionalLabels.release=kps --wait
```

Both `--set` lines are load-bearing and neither is obvious:

- **`serviceMonitor.additionalLabels.release=kps`**: the operator creates its own
  ServiceMonitor with `additionalLabels: {}`, and kube-prometheus-stack only selects
  ServiceMonitors carrying its release label. Without this the exporter is up, the
  Service is correct, and Prometheus never scrapes it. Same trap as the port name on
  kind, from a different direction.
- **`config.name=dcgm-metrics`**: without it you get the default field list and the
  four inert rules above.

The eighth metric stays empty. `DCGM_FI_DEV_XID_ERRORS` exports **nothing at all** on
a healthy card even when explicitly enabled: the series appears at the moment of the
fault. That is what broke the alert rule, and the fix is in
`lab/monitoring/gpu-alerts.yaml`. Do not claim Xid coverage on the strength of the
field being enabled; it has never been observed firing against live data.

Prometheus is not part of the sequence above by default. Install it lean, since
Grafana and Alertmanager do not fit usefully on one `t3.large` and neither is needed
to answer the coverage question:

```bash
helm upgrade -i kps prometheus-community/kube-prometheus-stack --version 88.2.0 \
  -n monitoring --create-namespace \
  --set grafana.enabled=false --set alertmanager.enabled=false --wait
kubectl apply -f lab/monitoring/gpu-alerts.yaml
kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-prometheus 9090:9090 &
make dashboard-check
```

### Three things that cost minutes, so they are written down

1. **Cap the NodePool at 1 GPU before running the time-slicing jobs.** Karpenter
   sizes from the instance type, not from time-slicing replicas, so four pods each
   requesting one GPU provision **four** `g4dn.xlarge`. With
   `limits: { nvidia.com/gpu: 1 }` the single node advertises 4 and all four pods
   land on it, which is the experiment you meant to run.
2. **Raise `consolidateAfter` to 10m for the session.** At 60s Karpenter reclaimed
   the node holding a finished job's logs, and `kubectl logs` then returns a kubelet
   i/o timeout rather than anything explanatory. Correct behaviour, wrong setting for
   a lab where the logs are the deliverable.
3. **`kubectl delete job` does not stop pods that are still sleeping.** The previous
   run's allocator pods held all four GPU slots while the new job sat Pending behind
   them. Force-delete the pods, not just the job.

**Cost:** roughly $0.175/hr for the cluster plus $0.526/hr for the g4dn once it
launches. A focused 40 minute session is about **$0.25**. Do it as part of
GPU Day #2 rather than alone if you can.

### Measured on GPU Day #1, 2026-08-22

| | |
|---|---|
| scale-from-zero, pod created to Ready | **91s** (kwok: 2 to 7s) |
| instance provisioned | `g4dn.xlarge` **spot**, us-east-1b |
| card | Tesla T4, cc 7.5, **15360 MiB**, driver 580.178.04 |
| session cost | ~$0.37 |

15360 MiB matches `lab/fgo-values.yaml` exactly, so the kind lab has been
simulating the right card since Week 0. Spot had capacity this time; five days
earlier every AZ in the region refused g4dn at any price.

**Four things went wrong, none of them the infrastructure.** All four were the
install layer, and all four are now fixed in this doc:

1. **Chart 1.8.0 does not start.** It renders an empty feature gate and the
   controller panics: `invalid value of StaticCapacity: , strconv.ParseBool`. The
   chart exposes no `featureGates` key, so no `--set` fixes it. Pinned to 1.7.1.
2. **`--wait` did not catch it.** The pod was created and then panicked on its own
   startup, which helm read as a rollout in progress. Check the image tag and the
   restart count, never just `Running`.
3. **A terraform output went stale.** `karpenter_helm_command` baked the chart
   version into state, and `terraform output` reads state, not your files. After
   pinning the version down it kept emitting the broken one and reinstalled it
   twice. The output is gone; see the comment in `outputs.tf`.
4. **The chart wants 2 replicas at production-sized requests.** A `t3.large` has
   2 vCPU with CoreDNS already on it, so the second never schedules, and Karpenter
   cannot rescue itself because the only NodePool offers GPU instances tainted
   `nvidia.com/gpu`. Now `replicas=1` and `200m`.

**And the teardown gap.** "Teardown done" turned out to mean the NodePool was
deleted but `make down` had not completed: the EKS cluster, a `t3.large`, the NAT
gateway, 2 volumes and an EIP were all still billing. `make destroy-check` caught
it in one command. **Never take teardown on trust, including your own.**

# ---------- ✂️ TEARDOWN, in this order ----------
helm uninstall gpu-operator -n gpu-operator
kubectl delete -f lab/eks/nodepool-gpu-spot.yaml
kubectl wait --for=delete nodeclaim --all --timeout=10m    # WAIT for the nodes to go
make down
make destroy-check                                         # must be 6/6
```

**Delete the NodePool and wait for the NodeClaims before `make down`.** Terraform does not know about Karpenter-created instances, so `destroy` can hang on a VPC that still has nodes in it, or leave them running. That is the single most likely way this session bills overnight.

`terraform -chdir=terraform output -raw kubeconfig_command` prints the update-kubeconfig line with the name and region filled in, so nobody has to remember flag order on a paid clock.

---

---

## The throwaway GPU box

A separate paid path that has nothing to do with the cluster. One `g4dn.xlarge`, Ubuntu 22.04, root, a real Tesla T4, and no Kubernetes anywhere near it. Spot by default, on-demand when spot has no capacity.

### Rehearse it locally, then run it here

**Do the whole install on the laptop first, then do it again on this box.** The development laptop has a GeForce MX450: Turing, compute capability 7.5, the same as the T4. The kernel driver, the CUDA libraries, the container toolkit, the legacy hook, CDI, stale specs and version mismatches all behave the same way there, for free and with as many attempts as you want.

The rehearsal is not a substitute for this run, it is what makes it worth its rate. Arrive having already met the errors and the paid hours go to measuring what only a datacenter card has: **16 GB of VRAM** against the laptop's 2, tensor cores, a DCGM that supports its full field set rather than returning N/A for half of it, the datacenter `nvidia-smi` fields, and `cuda-compat` forward compatibility, which does not work on GeForce at all. Kaggle's free 2×T4 is a closer rehearsal still for several of those.

Then diff the two runs. Every timing that moved, every field that appeared, every command that behaved differently. That comparison is usually the most useful thing to come out of the session.

```bash
make gpu-box                                # 💰 launches and prints the ssh line
ssh -i gpu-box.pem ubuntu@<ip>
cat /run/systemd/shutdown/scheduled         # confirm the dead-man switch armed, first thing
# ... the same install as the rehearsal, from your own notes ...
make gpu-box-down                           # ✂️ terminate + clean up + destroy-check
```

It is a shell script rather than Terraform, and the reasoning is in [adr/001-gpu-box-is-a-script.md](adr/001-gpu-box-is-a-script.md). Short version: the box terminates itself by design, which is precisely the thing Terraform cannot model without permanent drift.

### The dead-man switch, and why it re-arms itself

`make gpu-box` writes an epoch deadline into `/etc/gpu-box-deadline`, installs
`gpu-box-deadline.service` enabled at boot, and sets the instance's shutdown behaviour to
**terminate**. At the deadline the box powers off, and powering off terminates it.

**It re-arms on every boot, and that is not decoration.** The first version wrote a plain
`shutdown -P +240` into user-data. Measured 2026-08-20: **a reboot silently cancels a
scheduled shutdown**, and user-data only executes on first boot, so from the first reboot the
box was unprotected. Installing an NVIDIA driver *requires* a reboot, which makes that the
normal path rather than an edge case. The deadline file survives; the schedule is rebuilt from
it at every boot.

That matters more than it sounds. Every other paid thing in this repo is behind `make down`,
which needs you awake and at the keyboard. A bare EC2 instance is the one that gets left
running: laptop sleeps, SSH drops, you go to bed, and a $0.66 session is $22 by Wednesday. The
switch runs **inside the guest**, so it survives your laptop dying, your network dropping and
you forgetting.

Terminate rather than stop is deliberate. A stopped instance stops charging for compute and
keeps charging for its root volume, which is the leak nobody notices.

Your $20 budget alarm does not cover this. Budgets evaluate a few times a day against delayed
billing data, so that email arrives hours after the money is gone. The alarm reports. The
switch prevents.

```bash
cat /run/systemd/shutdown/scheduled   # confirm it is armed. do this first, every session
sudo rm /etc/gpu-box-deadline         # disarm permanently, and then the bill is yours
```

`GPU_BOX_HOURS=2 make gpu-box` shortens it.

### What it costs, and what actually happened

Spot price for `g4dn.xlarge` is per-AZ and the spread is real: on 2026-08-17 it ran $0.3051 in
us-east-1c against $0.3431 in us-east-1d, 12% on an identical card. The script reads live
prices at launch and walks them **cheapest first**, because a price is not an offer.

**On 2026-08-20 every AZ in us-east-1 returned `InsufficientInstanceCapacity`**, for
`g4dn.xlarge` and `g4dn.2xlarge` alike, while `describe-spot-price-history` happily quoted
prices for all five. Region-shopping is not available either: the G-family quota is per-region
and only us-east-1 has one. So the script falls back through the whole list and then tells you
to use on-demand.

Two things worth knowing from that day:

- **Spot pricing inverts.** `g4dn.2xlarge` at $0.3250 was *cheaper* than `g4dn.xlarge` at
  $0.3268: same T4, twice the CPU, because demand concentrates on the smaller size.
- **On-demand is a separate capacity pool** and worked first try, at $0.526/hr, within 4% of
  what spot had been quoting anyway. `GPU_BOX_MARKET=on-demand make gpu-box`.

| Component | Rate |
|---|---|
| `g4dn.xlarge` spot | ~$0.31 to $0.33/hr, when capacity exists |
| `g4dn.xlarge` on-demand | $0.526/hr |
| 80 GB gp3 root | $0.0088/hr |
| **measured session, 75 min on-demand** | **$0.66** |

**Budget for the driver install, not the work.** That session spent **1862 seconds, 31
minutes**, installing the NVIDIA driver, plus a reboot cycle. On a 3 hr GPU Day that is 17% of
the meter gone before anything interesting happens. Name the driver packages explicitly rather
than letting `ubuntu-drivers install --gpgpu` choose: it picked the 595 branch, pulled a whole
new kernel, installed modules for *that* kernel rather than the running one, and landed
`nvidia-headless-no-dkms`, which ships no `nvidia-smi`.

80 GB is not generosity. The Ubuntu AMI ships an 8 GB root, and a driver install plus two CUDA
images plus a load test will fill that and fail somewhere unhelpful with the meter running.

No MaxPrice is set, so the spot ceiling is the on-demand rate. Capping tighter invites an
interruption mid-session, and losing a half-finished measurement costs more in time than the
few cents it saves.

### SSH is opened to your address only

The script reads your public IP from `checkip.amazonaws.com` and authorises `<your-ip>/32` on port 22. If that lookup fails it refuses to launch rather than falling back to `0.0.0.0/0`. A GPU box with open SSH is found by scanners in minutes and is running someone else's miner by morning, on your bill, inside your quota.

The rule set is rebuilt on every launch, because your IP changes between sessions and stale `/32` entries from a cafe three weeks ago are exactly what nobody ever prunes.

### Nothing on it persists

It is a throwaway. Notes go to `lab-notes`, anything reusable becomes a doc or a script in this repo, and the box dies. `make gpu-box` run twice will not start a second meter; it prints the running box's ssh line instead.

---

## What Terraform builds

Four files build one EKS cluster on a VPC of its own. That is 58 AWS resources, of which exactly four bill by the hour.

```
terraform/
├── versions.tf     provider and version pins
├── variables.tf    region, cluster name, kubernetes version
├── main.tf         the VPC and EKS modules
├── outputs.tf      cluster name, endpoint, kubeconfig command
├── tests/          cost guardrails, see testing.md
└── .terraform.lock.hcl   committed on purpose
```

### What it looks like once it is running

```mermaid
flowchart LR
    laptop["your laptop<br>kubectl"]
    internet(("internet"))
    cp["EKS control plane<br>API server + etcd<br>AWS-managed, 3 AZs<br><b>$0.10/hr</b>"]

    subgraph vpc["VPC 10.0.0.0/16"]
        subgraph public["public subnets 10.0.101.0/24 + 10.0.102.0/24"]
            igw["Internet Gateway<br>$0"]
            nat["NAT Gateway + EIP<br><b>$0.050/hr</b>"]
        end
        subgraph private["private subnets 10.0.1.0/24 + 10.0.2.0/24<br>tagged karpenter.sh/discovery"]
            eni["control plane ENIs"]
            node["managed node group<br>1x t3.large SPOT<br>no public IP<br><b>$0.025/hr</b>"]
        end
    end

    laptop -->|"HTTPS 443, public endpoint"| cp
    cp --- eni
    eni -->|"kubelet 10250"| node
    node -->|"register, watch, 443"| eni
    node -->|"outbound only"| nat
    nat --> igw
    igw --> internet
```

The node has no public IP and nothing can reach it from the internet. It reaches out through the NAT gateway to pull images and talk to anything outside the VPC. The control plane reaches *in* through ENIs that EKS places in the same private subnets, which is why `subnet_ids` matters and why the cluster and the nodes have to share a network.

### The order it gets built in

Dependencies, not preference. This is also why an apply takes 12 to 16 minutes and where it spends them.

```mermaid
flowchart TB
    az["data: availability_zones<br>slice(names, 0, 2)"] --> vpc["VPC + Internet Gateway"]
    vpc --> subnets["4 subnets<br>2 private, 2 public"]
    subnets --> nat["NAT Gateway + EIP"]
    nat --> rt["2 route tables<br>4 associations"]
    subnets --> iam["IAM roles<br>cluster + node"]
    iam --> kms["KMS key + alias<br>CloudWatch log group"]
    kms --> cluster["<b>aws_eks_cluster</b><br>~9 min of the apply"]
    rt --> cluster
    cluster --> wait["time_sleep<br>let the API settle"]
    wait --> oidc["OIDC provider<br>access entry + policy"]
    wait --> pre["addons marked before_compute<br>vpc-cni, pod-identity-agent"]
    pre --> ng["launch template<br><b>node group</b>, ~3 min"]
    ng --> post["addons: coredns, kube-proxy"]
```

`vpc-cni` carries `before_compute = true` because it is what assigns pods their IP addresses. A node that joins before the CNI exists gets pods that schedule and then sit without networking. `coredns` is a Deployment and needs a node to land on, so it can only come after.

### variables.tf: three inputs, one of which is a cost decision

| Variable | Default | Notes |
|---|---|---|
| `region` | `us-east-1` | must agree with `LAB_REGION` in `.env`, since that is what the quota was filed against |
| `name` | `aiops-lab` | cluster name, and the value of the `karpenter.sh/discovery` tag |
| `k8s_version` | `1.34` | see below |

`k8s_version` is not a taste question. EKS charges **$0.10/cluster/hr on standard support and $0.60 on extended support** for an identical control plane. Versions cross that line on a published date: 1.33 crossed on 2026-07-29, 1.31 back on 2025-11-26. At extended-support rates a 3-hour session costs $1.80 in control plane alone, more than the rest of the stack combined. Check before changing it:

```bash
aws eks describe-cluster-versions --region us-east-1 \
  --query 'clusterVersions[].[clusterVersion,versionStatus,endOfStandardSupportDate]' --output table
```

A `terraform test` run block asserts this, so the mistake cannot land silently.

### The availability-zone lookup

```hcl
data "aws_availability_zones" "available" {
  filter { name = "opt-in-status", values = ["opt-in-not-required"] }
}
```

The filter excludes opt-in regions like Local Zones, which would otherwise appear and fail. `slice(..., 0, 2)` then takes the first two, giving `us-east-1a` and `us-east-1b`.

Two AZs, not three: EKS requires at least two, and each extra would add a subnet. Note the selection is positional rather than capability-aware. It is correct today, since both chosen AZs offer `g4dn.xlarge` and `g5.xlarge` while GPU-free `us-east-1e` sits at position five, but if that ever shifts a GPU node would fail to launch and Karpenter would report it as a Pending pod rather than an error.

### The VPC module

19 of the 58 resources.

**Private subnets hold the nodes.** Worker nodes and control-plane ENIs live there with no public IP. They reach the internet outbound through the NAT gateway for image pulls, the EKS API and object storage, and nothing reaches them inbound. This is the production shape, and it is why the cluster needs a NAT gateway at all.

**Public subnets hold the NAT gateway and, later, load balancers.** Nearly empty today. They exist because the NAT gateway must sit in one, and because a `Service` of type LoadBalancer in Week 7 will want them.

**`single_nat_gateway = true` is the single most important cost line in the file.** A NAT gateway is $0.045/hr billed whether or not a pod exists, plus data processing. One per AZ is the resilient choice and doubles the standing cost of a lab that never needs the availability. `terraform test` asserts there is exactly one.

The subnet tags are load-bearing:

```hcl
public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
private_subnet_tags = {
  "kubernetes.io/role/internal-elb" = 1
  "karpenter.sh/discovery"          = var.name
}
```

- `kubernetes.io/role/elb` and `internal-elb` tell the AWS load balancer controller where to place an ELB. Without them a `Service` of type LoadBalancer stays `Pending` with an unhelpful event.
- `karpenter.sh/discovery` is how Karpenter finds subnets to launch nodes into. Week 2 installs Karpenter without editing this file, which only works because the tag is already here. A `terraform test` run block asserts it.

### The EKS module

39 of the 58 resources. "One EKS cluster" hides a lot:

| What | Count | Purpose |
|---|---|---|
| `aws_eks_cluster` | 1 | the control plane. **$0.10/hr** |
| `aws_eks_node_group` + `aws_launch_template` | 2 | the managed CPU node group |
| `aws_eks_addon` | 4 | coredns, kube-proxy, vpc-cni, pod-identity-agent |
| `aws_iam_role` + `_policy` + `_policy_attachment` | 8 | cluster role, node role, and their AWS-managed policies |
| `aws_iam_openid_connect_provider` | 1 | IRSA: lets a pod assume an IAM role via its service account |
| `aws_eks_access_entry` + `_access_policy_association` | 2 | your identity as cluster admin |
| `aws_security_group` + `aws_security_group_rule` | 14 | cluster and node security groups, and the traffic between them |
| `aws_kms_key` + `aws_kms_alias` | 2 | envelope encryption for Kubernetes secrets at rest |
| `aws_cloudwatch_log_group` | 1 | control-plane logs |
| `aws_ec2_tag` | 2 | applies the discovery tag to resources the module did not create |
| `null_resource`, `time_sleep` | 2 | ordering: wait for the cluster before addons and nodes |

**Access: no more aws-auth.** EKS access used to be an `aws-auth` ConfigMap you could lock yourself out of by editing badly. Module v20 moved to access entries, which are real AWS API objects. `enable_cluster_creator_admin_permissions = true` creates the entry and policy association that make the identity running `terraform apply` a cluster admin. Turn it off and you get a cluster you cannot `kubectl` into. It also means `make up` should be run as the identity you intend to use: the caller at apply time is the one that gets access.

**Addons and `before_compute`.** `vpc-cni` and `eks-pod-identity-agent` carry `before_compute = true`, which installs them before the node group exists. The VPC CNI is what hands pods their IP addresses; if nodes join before it exists, pods land on them and get stuck without networking. coredns and kube-proxy have no such ordering requirement.

**The node group.**

- **AL2023** is the default EKS AMI family from 1.30 onward. Amazon Linux 2 is on the way out.
- **`t3.large` on SPOT** is roughly $0.025/hr against $0.0832 on-demand. This node runs system pods, not workloads.
- **`desired_size = 1`, `max_size = 2`** is a fixed floor, not an autoscaling target. From Week 2 Karpenter provisions everything else, and Karpenter's own controller must not run on nodes Karpenter manages or it can evict itself. That is what this group is for.
- **No GPU here.** This cluster is CPU only. GPU capacity arrives through Karpenter's NodePool in Week 2, which is when `GPU_INSTANCE_TYPE` (default `g4dn.xlarge`) starts being read.

`node_security_group_tags` applies `karpenter.sh/discovery` to the node security group, exactly as the subnets are tagged. Both halves have to carry it or Week 2 stalls.

### What is deliberately absent

- **Karpenter**, the **GPU Operator**, and any **GPU node**. All Week 2, using the tags this file already sets.
- **A remote state backend.** State is local. For one operator on a cluster that lives three hours, S3 plus DynamoDB is more moving parts than it is worth. Revisit if this ever becomes shared.
- **Any `Service` of type LoadBalancer.** Nothing here creates one, and nothing should until you are ready to delete it before `make down`. See [runbooks/destroy-check-fails.md](runbooks/destroy-check-fails.md).

---

## What actually bills

Of 58 resources, four:

| Resource | Rate | 3-hr session |
|---|---|---|
| `aws_eks_cluster` | $0.10/hr | $0.30 |
| `aws_eks_node_group`, 1× t3.large spot | ~$0.025/hr | $0.08 |
| `aws_nat_gateway` | $0.045/hr | $0.14 |
| `aws_eip` | $0.005/hr | $0.02 |
| | | **~$0.53** |

Everything else (subnets, route tables, IAM roles, security groups, the OIDC provider, KMS key, log group) is free to exist.

Left running, those four come to $0.175/hr, or $126/month, which burns the $20 cap in under 5 days. The 25% budget alert lands after roughly 28 hours.

### Measured, not projected

The Week 0 proving run applied all 58 resources, confirmed the control plane ACTIVE on 1.34 and the node `Ready`, then destroyed. The cluster existed for roughly 40 minutes and Cost Explorer charged **$0.11**, which is $0.175/hr held for about two thirds of an hour. The rate table above is correct.

Budget the wall clock as carefully as the dollars, because most of that 40 minutes was spent watching Terraform rather than using the cluster:

| Step | Roughly |
|---|---|
| `make up` | ~14 min, of which ~9 is `aws_eks_cluster` alone |
| usable time on the cluster | whatever you planned for |
| `make down` | ~10 min |

A "3-hour session" is therefore about 2.5 hours of cluster. Timings vary with region and AWS's mood on the day; the control plane is the long pole every time.

## destroy-check

```bash
make destroy-check
```

```
region us-east-1
✓ EKS clusters     clean      ✓ Load balancers   clean
✓ EC2 instances    clean      ✓ EBS volumes      clean
✓ NAT gateways     clean      ✓ Elastic IPs      clean
```

Exit 0 clean, exit 1 dirty. Six checks, because `terraform destroy` is not the same thing as nothing running: PVCs leave EBS volumes behind, Services of type LoadBalancer leave ELBs behind, and the NAT gateway is the quiet one at $0.045/hr whether or not a single pod exists.

A failed AWS call and a clean region both return nothing, and treating the two alike would report a credential failure as `clean`. Every query is wrapped so a non-zero exit becomes `__ERR__`, printed as `? lookup failed` and counted as a failure. A guard that fails open is worse than no guard.

**The sweep is account-wide on purpose**, not filtered to `Project = gpu-sre-toolkit`. The resources most worth catching are the ones born without this repo's tags: nodes Karpenter launched, ELBs a Service created, EBS volumes a PVC left behind. Tag-scoping would skip exactly those. The cost is noise if the account holds unrelated resources, so a failed check prints the IDs:

```
✗ EC2 instances    2 remaining
    i-0abc123
    i-0def456
```

One glance says whether a survivor is yours. When it is not obvious:

```bash
aws ec2 describe-tags --region us-east-1 --filters Name=resource-id,Values=<id>
```

Region comes from `LAB_REGION`, then `AWS_REGION`, then us-east-1, reading the same `.env` as the other scripts.

## Version pinning

VPC on `~> 6.6.0`, EKS on `~> 21.25.0`, AWS provider on `~> 6.52`, Terraform `>= 1.5.7` (the floor the EKS module declares).

VPC `~> 5.0` validated fine but emitted a deprecation warning from inside the module (`data.aws_region.current.name`) under provider 6.x, unfixable from this config. v6 is also the pairing the EKS v21 examples use, and `terraform validate` comes back clean on it.

The provider constraint is `~>` rather than `>=` deliberately. `>= 6.52` permits 7.x, and a major provider bump is exactly the kind of thing that turns a rehearsed GPU Day into a debugging session with the meter running.

`.terraform.lock.hcl` is committed. It records the provider version *and its hashes*, so `terraform init` resolves identically on another machine instead of quietly picking up whatever is newest that morning. Ignoring it is a common reflex and the wrong one: it is a lock file, not a cache.

### Modules are pinned to the patch, and here is what taught us that

The lock file locks **providers only**. Module versions are resolved fresh on every `init`, so `~> 21.0` means any 21.x can arrive without a commit.

That is not theoretical. EKS module 21.25.0 raised its own requirement to `aws >= 6.59` while the committed lock pinned 6.58.0. CI broke on a clean checkout with `locked provider ... does not match configured version constraint`, and it kept passing locally, because a warm `.terraform/modules/` still held 21.24.2. A green local run and a red CI run, from an identical tree, with nobody having changed anything.

Hence `~> 21.25.0` and `~> 6.6.0`: patch releases only, minor bumps by hand. To bump one:

```bash
# edit the version in terraform/main.tf, then
make tf-upgrade     # re-resolves modules and providers, rewrites the lock file
make test
```

Commit `main.tf` and `.terraform.lock.hcl` **together**. Splitting them across commits reintroduces exactly the mismatch above.

The general rule: if a version can change without a commit, it will, and it will do so on the day you are trying to demonstrate something.

Verify any change for free before spending, with `make test` and `make plan`. See [testing.md](testing.md).
