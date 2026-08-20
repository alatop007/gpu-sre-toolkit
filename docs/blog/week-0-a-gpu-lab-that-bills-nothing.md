# Week 0: a GPU-on-Kubernetes lab that bills $0

I'm an SRE moving into AI infrastructure. The plan is 24 weeks, and the constraint I set myself up front was that compute shouldn't be the expensive part. Certifications can have my money, EC2 can't. Total cloud target for the whole thing: under $20.

Week 0 was setup. No GPUs, no models, no inference. Just the boring foundation: a local lab, spend guardrails, and enough Terraform to prove I can build and destroy a cluster on demand. It took longer than I expected and taught me more than I expected, mostly because several things I "knew" were wrong.

## The aim

Three things had to be true before Week 1:

1. A daily driver I can break for free. Kubernetes scheduling, tolerations, probes, dashboards, chaos drills: none of that needs a real GPU, and paying hourly to rehearse it is how a learning budget evaporates.
2. Guardrails that fail loudly. A budget with alerts, and a teardown check I actually trust.
3. A paid path that is rehearsed, not improvised. When I do spend, it should be a batched session where every command is muscle memory.

## What I built

```
kind (3 containers)
├── control-plane        no GPU, publishes 3000 + 9090 to localhost
├── worker  ──┐
└── worker2 ──┴─ labeled run.ai/simulated-gpu-node-pool=default
                 └── fake-gpu-operator → 2x "Tesla-T4" each
                     └── fake dcgm-exporter :9400
                         └── ServiceMonitor → Prometheus → Grafana
```

`run-ai/fake-gpu-operator` advertises `nvidia.com/gpu` as a real extended resource and writes the same `nvidia.com/gpu.*` node labels the real GPU Operator would. The scheduler cannot tell the difference. Neither can a dashboard query.

Alongside it: Terraform for a VPC plus EKS with one CPU node group, two idempotent scripts for the AWS budget and the GPU quota, and a `destroy-check` that asserts nothing is still billing.

The repo is laid out by what each directory costs to run, so the tree answers "what's free?" before you open anything:

```
lab/              $0.  kind.yaml, fgo-values.yaml, manifests/
terraform/        💰   VPC + EKS. the only thing here that bills
scripts/               destroy-check.sh, set-budget.sh, set-quota.sh
aws/                   budget.json, budget-notifications.json
docs/                  guides, runbooks/, blog/
```

That layout came late. It started as `hack/`, `aws-budget-notification/` and `aws-service-quotas/`, which is what you get when directories are named after whatever was just built rather than after the question a reader turns up with. Each script is now named for the `make` target that calls it, so `make set-budget` runs `scripts/set-budget.sh` and there is nothing to look up.

## How to use it

```bash
make test          # lint + cost guardrails. free, offline, no AWS account needed

make lab-up        # kind + fake-gpu-operator + kube-prometheus-stack. free.
make lab-test      # a pod requesting nvidia.com/gpu actually schedules
make lab-down

make set-quota     # request G-family vCPUs. do this first, it takes days
make set-budget    # $20/mo cap, email alerts at 25/50/100% + forecast

make plan          # terraform plan. free, run it as often as you like
make up            # 💰 the only target that spends money
make down
make destroy-check # exit 0 clean, exit 1 dirty
```

`lab-up` takes 3–5 minutes cold and is re-runnable. Cluster creation is skipped if the cluster exists, and both Helm releases are `upgrade -i`.

The exit criterion I hold it to isn't "Helm reported success", it's `make lab-test` going green:

```
pod/gpu-smoke condition met
scheduled on aiops-lab-worker2
```

and four DCGM series in Prometheus, which is two simulated GPUs on each of two workers:

```
DCGM series: 4 | model: Tesla-T4
```

`make up` refuses to run without a saved plan. `terraform apply tf.plan` doesn't prompt, so the saved plan *is* the approval, and it gets deleted after a successful apply so a stale one can't be replayed against changed state.

## Testing something whose failure mode is a bill

`terraform validate` tells me the configuration is internally coherent. It does not tell me I just doubled the standing cost. Every mistake that actually hurts here passes validation cleanly: a NAT gateway per AZ instead of one for the VPC, a Kubernetes version that quietly crossed into extended support, a missing subnet tag that will make Week 2's autoscaler find nothing.

So the assertions are cost guardrails, not correctness checks:

| Run block | Catches | Cost of missing it |
|---|---|---|
| `control_plane_is_on_standard_support` | `k8s_version` past its standard-support date | $0.60/hr against $0.10/hr |
| `one_nat_gateway_not_one_per_az` | `single_nat_gateway = false` | $0.045/hr each, billed idle |
| `karpenter_can_discover_the_network` | missing `karpenter.sh/discovery` tag | not money. Week 2's NodePool finds no subnets, and the symptom is a Pending pod |

Two settings keep this free, and both are easy to get wrong. Every run block is `command = plan`, because `terraform test` defaults to `apply` and builds real infrastructure. And `mock_provider "aws"` means no credentials are read and no API call is made.

Mocking a module tree this size needs help. Left to the generator, `aws_iam_policy_document.json` comes back as a random string and the AWS provider rejects it as non-JSON before a single assertion runs. `aws_availability_zones.names` comes back empty, and `slice(names, 0, 2)` blows up. Provider-level `mock_data` blocks supply realistic defaults for exactly those, and unlike `override_data` inside one run block they reach into the VPC and EKS modules.

`tflint` covers the half that plan cannot. `validate` has no idea that `t3.lrage` is not a real instance type. That plans fine and fails at apply, which on a GPU Day means failing with the meter running.

All of it runs in GitHub Actions on push, with **no AWS credentials configured for the job**. That is the invariant worth keeping: if a change ever makes CI ask for a secret, that change creates real resources.

I did briefly wire the same checks into pre-commit hooks, then took them back out. Two systems that can disagree about what "clean" means is one more than I want, and the hook version is bypassable with `--no-verify` anyway, so it was never the real gate. Now CI runs `make test` and that's the whole job, which means a red build is reproducible locally with one command instead of a guess about what the runner did differently.

## What it costs

The lab is $0. It's three Docker containers.

The cloud side, priced for a 3-hour session in us-east-1:

| Resource | Rate | 3 hrs |
|---|---|---|
| EKS control plane | $0.10/hr | $0.30 |
| 1× t3.large spot | ~$0.025/hr | $0.08 |
| NAT gateway | $0.045/hr | $0.14 |
| Elastic IP | $0.005/hr | $0.02 |
| | | **~$0.53** |

Left running, that's $0.175/hr, or $126/month, which burns a $20 cap in under five days.

Then I ran it, which is the only way to find out whether a rate table is a plan or a guess. One full cycle: `make plan`, `make up`, confirm the control plane ACTIVE on 1.34 and the node `Ready`, `make down`, `make destroy-check`. 58 resources up, 58 down, six checks green, nothing left in state.

**Cost Explorer charged $0.11.** The cluster existed for about 40 minutes, which at $0.175/hr is exactly what the table says it should be. That's the useful outcome: not that it was cheap, but that the estimate and the bill agree, so from here I can price a session before running it instead of after.

The number I hadn't estimated was time. `make up` is roughly 14 minutes and about 9 of those are the EKS control plane on its own, doing nothing I can watch or hurry. `make down` is another 10. So of a 40-minute session, over half was spent staring at Terraform. A "3-hour GPU Day" is really about 2.5 hours of cluster, and the rehearse-on-kind rule exists precisely because that 25 minutes is a fixed toll you pay every time you spend money. Rehearsing a command you could have practised for free costs the same as running it.

Whole-roadmap projection: **$7–9**, against a $20 hard cap. One paid box in Week 1, three batched GPU Days, and pennies of fault-injection. Everything else runs on kind, Kaggle's free 30 GPU-hrs/week, and Modal credits.

## Cautions

**The NAT gateway is the quiet one.** $0.045/hr whether or not a single pod exists. That's about $1/day, forever, and it's the resource most likely to survive a sloppy teardown. `destroy-check` counts NAT gateways, Elastic IPs and EBS volumes for exactly that reason. You can take it to zero by putting nodes in public subnets and setting `enable_nat_gateway = false`. Less production-shaped, structurally unable to leak.

**Delete Kubernetes-created resources before Terraform runs.** A Service of type LoadBalancer creates a real ELB. A PVC creates a real EBS volume. Terraform doesn't know about either, so `destroy` leaves them behind and then can't delete the VPC they're attached to. That's the teardown deadlock, and it presents as `terraform destroy` hanging for twenty minutes on a subnet.

**The budget is a backstop, not a control.** At $20/mo the first alert fires at $5, roughly 4.5 days of a forgotten NAT gateway. It will catch a leak. It will not catch it quickly.

**The lab can't teach you everything.** The fake exporter emits three metrics: `DCGM_FI_DEV_FB_FREE`, `DCGM_FI_DEV_FB_USED`, `DCGM_FI_DEV_GPU_UTIL`. No Xid errors, no temperature, no power draw. Utilization and framebuffer dashboards build here in full; Xid alerting can't be exercised against live data. I unit-test those rules with `promtool test rules`, which needs no exporter, and confirm against real DCGM on a GPU Day.

## Lessons learnt

**The cheapest GPU wasn't in the family I was searching.** I filtered the EC2 console on `g5` and concluded `g5.xlarge` at $1.006/hr was the floor. Two things were wrong with that. The price column was on-demand, and I'd be buying spot. And the cheapest x86 NVIDIA instance AWS rents isn't in the g5 family at all. `g4dn.xlarge` is $0.526/hr on-demand, ~$0.16–0.25 spot (measured $0.31–0.33 three days later, and unavailable at any price on 2026-08-20; see the update below). Half the price for work where the GPU model is irrelevant: installing drivers, reading `nvidia-smi`, watching `dcgmi dmon` under load. I was paying for root on a VM, not for FLOPs.

The better reason to switch had nothing to do with price. A g4dn carries a T4, the same card Kaggle hands out free. My paid box and my free tier now have identical constraints: fp16 yes, bf16 no, AWQ yes, FP8 no. One cheat-sheet covers both.

**The Kubernetes version is a 6× cost decision.** EKS bills $0.10/cluster/hr on standard support and **$0.60 on extended support**. Same cluster, same everything. Versions cross that line on a published date: 1.33 did on 2026-07-29. Copying a version number out of a tutorial can sextuple your control plane cost with no visible difference. `aws eks describe-cluster-versions` tells you where the line is.

**Simulate the card you'll actually rent.** fake-gpu-operator defaults to a Tesla-K80 with 11441 MiB. I nearly spent the next several weeks tuning node selectors and dashboard queries against a card I will never touch. Overriding the topology to a T4 at 15360 MiB means `nvidia.com/gpu.product` selectors survive the move to real hardware unchanged. The metric itself now reports `modelName="Tesla-T4"`, matching what a g4dn will actually give me.

**A guard that fails open is worse than no guard.** My first `destroy-check` counted resources and compared with `[ "$count" -gt 0 ]`. A failed AWS call returns an empty string, and `[ "" -gt 0 ]` is false, so an expired session reported **clean**. The one script whose entire job was telling me I'd stopped spending money would have said exactly that while knowing nothing. It now treats an unanswerable check as a failure.

**A test that can't fail is decoration.** Three green run blocks told me nothing at all until I broke each thing they guard: set `k8s_version` to 1.33, flip `single_nat_gateway` to false, delete the discovery tag. One failure per mutation, every time, and never the wrong one. That took two minutes and is the entire reason I trust the suite. Without it I'd have three assertions that look right and no evidence any of them is wired to anything. I'll do the same for every guardrail I add.

**Config that can't take effect is worse than none.** I set `grafana.service.type=NodePort` and moved on. kind publishes no NodePort to the host, so it did nothing at all, but the setting was there, so it looked handled. Fixing it with `extraPortMappings` surfaced a second problem: kind binds published ports to `0.0.0.0` by default, which had just put Grafana's default `admin` login on every interface my laptop attaches to. Both are now pinned: fixed node ports in the chart, `listenAddress: 127.0.0.1` in the kind config.

**Quota is a dependency with a multi-day lead time.** New accounts sit at **0 vCPUs** for the G family. Not low, zero. Spot and on-demand are separate buckets, so a spot-first node pool with on-demand fallback needs both raised or the fallback is fiction. And the Kubernetes failure mode is nasty: no error at the CLI, just a pod stuck `Pending`, which reads exactly like a taint or toleration bug. Same symptom, completely different fix, discovered mid-session with the meter running. File it on day one.

**The lock file is not a cache.** I'd gitignored `.terraform.lock.hcl` out of habit, the way you ignore `.terraform/`. It's a lock file: it pins provider versions *and their hashes*, so `terraform init` resolves identically on another machine instead of quietly picking up whatever shipped that morning. It belongs in git. Pairing it with `~>` instead of `>=` on the provider constraint closes the other half: `>= 6.52` cheerfully permits 7.x.

**The lock file also doesn't lock what you think it does.** A week after committing it, CI went red on a commit that touched only markdown:

```
locked provider hashicorp/aws 6.58.0 does not match configured
version constraint >= 6.0.0, >= 6.28.0, ~> 6.52, >= 6.59.0
```

Nobody asked for `>= 6.59.0`. The lock file locks **providers**; module versions re-resolve on every `init`. My `~> 21.0` on the EKS module let 21.25.0 land on its own schedule, and 21.25.0 raised its own AWS requirement past the 6.58.0 my lock pinned.

The part that took longest was that it passed locally. My `.terraform/modules/` still held 21.24.2 from an earlier init, so my machine was testing a version the repo no longer resolved to. Identical tree, green here, red there, and no commit anywhere that caused it. I only got a clean read by cloning into a temp directory and running it cold, which is now the first thing I do when CI and local disagree.

Fix was `init -upgrade` plus pinning both modules to the patch: `~> 21.25.0`, `~> 6.6.0`. The general rule I took from it is broader than Terraform. **If a version can change without a commit, it will, and it will pick the day you're trying to demonstrate something.**

**A guard is worth nothing until you've watched it fail.** I added a check that scanned the repo for a character I'd banned from my own writing, and it reported clean. It also reported clean with a file full of that character sitting in the tree. Two reasons, both invisible: `make` runs recipes under `/bin/sh`, where `printf '\xe2\x80\x94'` emits the twelve literal characters instead of the three bytes, and my `grep` turned out to be `ugrep`, which handles `-P` differently from the GNU grep on the CI runner. That second one is the same bug as the module pinning: local and CI quietly disagreeing. I'd already mutation-tested the Terraform assertions and trusted them. I hadn't bothered for a one-line grep, which is exactly the size of thing you skip and exactly the size of thing that's silently wrong.

## Week 0 is closed

The exit criteria were falsifiable on purpose, so closing it is a checklist rather than a feeling:

- `make lab-up` is the daily driver, `make lab-test` schedules a GPU pod, four DCGM series in Prometheus
- `make up` applied once, verified, and destroyed. `make destroy-check` exits 0 with nothing in state
- budget live at $20/mo, alerts confirmed by test email
- G-family quota approved at 8 vCPUs, on-demand and spot both
- `make test` green in CI with no AWS credentials configured

Total spend for the week: **$0.11**.

## What's next

Week 1 is the driver stack, on the one paid box the plan allows: a `g4dn.xlarge` spot instance for about three hours, roughly $0.75. Install the kernel driver, the container toolkit and CUDA by hand, break the version compatibility on purpose to see what the error actually looks like, then terminate it.

> **Update, 2026-08-20.** Two things in that paragraph turned out to be wrong, and both are worth more than the original claim.
>
> The box was not needed for the driver stack at all. Nobody had checked the laptop, which has a GeForce MX450: Turing, compute capability **7.5, the same as the T4**. Layers 1 to 3 behave identically on it, so the whole of Week 1's driver work happened for **$0**. The paid box got reordered rather than removed: it is where you go for what only a datacenter card has, and it earned that when DCGM reported **9 of 9 fields** there against 0 on a free tier that could not start its host engine.
>
> And $0.75 was optimistic. Spot was unavailable in **every AZ** on the day, so it ran on-demand, and `ubuntu-drivers install --gpgpu` spent **31 minutes** installing a driver. The session cost **$0.66** for 75 minutes, most of it `apt`. The full account is in [docs/cloud.md](../cloud.md) and the layer-by-layer reference is in [docs/driver-stack.md](../driver-stack.md).

There's a second thread in that week I only added after digging into the toolkit docs. The `--gpus all` flag everyone reaches for is the legacy path: a hook that runs `nvidia-container-cli` on every container start. The modern path is CDI, where `nvidia-ctk cdi generate` writes a declarative spec to `/etc/cdi/nvidia.yaml` and the runtime just consumes it, which is why `--device nvidia.com/gpu=all` works and `--gpus` doesn't once you're in that mode. Same GPU, different contract. I'll set up both, time the cold starts, then upgrade the driver on purpose to watch the CDI spec go stale, because a snapshot of device paths is exactly the kind of thing that rots silently. That's not trivia. Week 2's GPU Operator uses CDI, containerd 2.0 turns it on by default, and Kubernetes DRA is built on it, so the choice is whether it's something I understand or a black box that happens to work.

Everything after that runs on kind until there's a number worth paying for.

---

*Repo: [gpu-sre-toolkit](https://github.com/alatop007/gpu-sre-toolkit). Three guides in `docs/`: `lab.md` for the kind lab, `cloud.md` for the AWS side (account setup, the Terraform resource by resource, what bills, teardown), and `testing.md` for the guardrails. A runbook per failure mode above lives in `docs/runbooks/`.*
