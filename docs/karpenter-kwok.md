# Karpenter for $0, with kwok

The real Karpenter controller, the real `karpenter.sh/v1` CRDs, real scheduling and real disruption logic. Only the EC2 launch is simulated.

`kubernetes-sigs/karpenter` ships a **kwok cloud provider** built so contributors need no cloud account. That makes NodePool shape, scheduling, limits and consolidation rehearsable at your desk, which matters because those are exactly the things you get wrong in YAML and exactly the mistakes you do not want to debug on a paid cluster.

```bash
make karpenter-kwok        # cluster + kwok + karpenter + a NodePool, ~3 min first run
make karpenter-kwok-test   # scale-from-zero and consolidation, timed
make karpenter-kwok-down   # delete it all
```

## What it can and cannot tell you

**Can:** NodePool and NodeClass shape, requirements and their operators, taints and tolerations, `limits` as a spend guardrail, disruption budgets, `consolidationPolicy`, scheduling decisions, the full NodeClaim lifecycle, and every controller log line you will read on EKS.

**Cannot:** real instance types, real AMIs, real IAM or IRSA, real spot interruption, and real instance boot time. Those are the only reasons to pay, and knowing that is the point.

## Measured

Two runs on the same laptop, minutes apart:

| | run 1 | run 2 |
|---|---|---|
| scale-from-zero, 0 to 5 pods at 1 cpu each | 7s | **2s** |
| consolidation, back to 0 | 39s | **45s** |

Quote the range, not the number. What is stable is the ordering and the shape; the exact seconds move with scheduler timing and whether anything is warm.

The disruption lifecycle is identical every time, and it is the sequence worth being able to narrate:

```
registered nodeclaim -> marking consolidatable -> disrupting node(s)
  -> tainted node -> deleted node -> deleted nodeclaim
```

**Run the same drill on EKS afterwards.** kwok removes the instance launch, so `EKS total - kwok total` is the EC2 provisioning time isolated. That is the number you cannot optimise away, and separating it from the scheduling latency is worth more than either figure alone.

## Four things that are wrong if you follow the README

Every one of these cost a debugging cycle, and one fails silently.

**`ko` is required and undocumented.** `make build` captures ko's output through `$(shell ...)`. With ko absent the command fails, the variable is empty, and helm cheerfully installs a Deployment with a malformed image. You get a pod stuck `InvalidImageName` and a zero exit code. The script installs ko rather than trusting it is there.

**`yq` is required** by the `verify` prerequisite, which fails with a wall of `yq: not found`.

**`make apply` is the wrong target on kind.** Use `make apply-with-kind`, which has ko publish straight into the kind node instead of assuming a real registry.

**The chart enables a ServiceMonitor**, so `monitoring.coreos.com/v1` must exist or helm fails on an unknown kind. One CRD file is enough; kube-prometheus-stack also supplies it.

## The guard worth keeping

`make apply` installs into **whatever kubectl currently points at**. When this was first run the context was a stale `arn:aws:eks:...` from a cluster deleted weeks earlier. That is how a controller ends up in the wrong cluster, so the script refuses to run unless the context matches its own kind cluster:

```
context is 'arn:aws:eks:us-east-1:...:cluster/aiops-lab', expected 'kind-karpenter-kwok'. refusing to install.
```

Nothing about that check is clever. It is just the difference between a script you can run while tired and one you cannot.

## Drills worth doing here rather than on EKS

All four were run on 2026-08-21. Every one produces a Pending pod, and **the default scheduler describes all four almost identically**. Karpenter is the one that names the cause:

| Drill | What `default-scheduler` says | What `karpenter` says |
|---|---|---|
| NodePool `limits.cpu` exhausted | `Insufficient cpu` **and** `node(s) had untolerated taint(s)` | `all available instance types exceed limits for nodepool (NodePool=default)` |
| Pod missing a toleration | `node(s) had untolerated taint(s)` | `did not tolerate taint (taint=nvidia.com/gpu:NoSchedule)` |
| Request bigger than any instance | `Insufficient cpu` | `no instance type has enough resources` plus the full requirement set and the exact resources requested |
| Request 2 GPUs on a 1-GPU node | `Insufficient nvidia.com/gpu` | nothing, there is no Karpenter on that cluster |

**The takeaway is the first row.** A NodePool limit is reported by the scheduler as *insufficient capacity and an untolerated taint*, which is two wrong answers in one line. Chase either and you will edit tolerations that were already correct. Only the Karpenter event mentions limits at all.

So the triage habit is: on a Pending pod, filter events by source before reading them.

```bash
kubectl describe pod <pod> | sed -n '/Events:/,$p'          # read ALL of it, not the first line
kubectl get events --field-selector reason=FailedScheduling --sort-by=.lastTimestamp
kubectl get nodepool default -o jsonpath='{.spec.limits} {.status.resources}{"\n"}'   # limits vs used
```

Two behaviours worth knowing, both observed:

- **Karpenter will not provision a node it knows the pod cannot use.** The missing-toleration drill produced **0 NodeClaims**. It is not stuck; it has correctly decided a node would not help.
- **`limits` is a spend guardrail that fails closed.** With `limits.cpu: 2` it provisioned one node, used 1100m, and refused to launch a second. On EKS that is the difference between a runaway Deployment costing you a node and costing you twenty.

### Validated against real EKS, and one place it lies

Run on a live EKS cluster 2026-08-22 and compared drill for drill.

**Two of three matched word for word.** The NodePool-limit drill produced the
identical pair of events, scheduler blaming capacity *and* an untolerated taint,
Karpenter naming the limit. The over-request drill produced the identical
`no instance type has enough resources` plus the requirements dump. For those,
this rung is a faithful rehearsal and you can trust what you learn here.

**The toleration drill diverges, and it diverges in the expensive direction.**

| | kwok | real EKS |
|---|---|---|
| Karpenter event | `did not tolerate taint (taint=nvidia.com/gpu:NoSchedule)` | `Nominated: Pod should schedule on nodeclaim/gpu-spot-r4w8t` |
| NodeClaims created | **0** | **1, a real g4dn.xlarge** |
| Cost of the mistake | nothing | a GPU node that launches, cannot be used, and does not clean up promptly |

On kwok, Karpenter declines to provision a node the pod could not use, and the
lesson reads as "it is smart enough not to waste a node." On EKS it launched one
anyway, which then sat idle because the pod could not tolerate its taint.

**So the rehearsal understates the consequence of a toleration bug.** Practise the
diagnosis here, but do not conclude the mistake is free. On a real cluster it is a
GPU instance on the bill, and during teardown that node kept being replaced until
the NodePool itself was deleted. Delete the NodePool first, then wait for the
NodeClaims, then destroy.

### Scale-from-zero, both rungs

| | kwok | real EKS |
|---|---|---|
| 0 to Ready | **2 to 7s** | **91s** |
| what is included | scheduling and NodeClaim lifecycle | the same, plus EC2 launch, AMI boot, kubelet registration, device plugin |

Roughly **85 seconds** of the 91 is the part kwok removes. That is the honest
answer to "how fast does scale-from-zero take", and separating the two is worth
more than either figure: the 6s is yours to optimise, the 85s is not.

Measure it from the API, not a shell variable. A `t0=$(date +%s)` set earlier in
the session reported 1054s, seventeen minutes of it unrelated setup:

```bash
kubectl get pod gpu-smoke -o jsonpath='{.metadata.creationTimestamp}{"\n"}'
kubectl get pod gpu-smoke -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.lastTransitionTime}{"\n"}{end}'
```

### Taint the control-plane or your drills lie

kind's control-plane is schedulable. The first attempt at the toleration drill "passed" with both pods **Running and 0 NodeClaims**, because they quietly landed on the control-plane and Karpenter was never involved. The drill tested nothing and looked fine.

```bash
kubectl taint node karpenter-kwok-control-plane sim-only=true:NoSchedule --overwrite
```

Then give test pods a matching toleration when you *want* them on the control-plane. Without this, every scheduling drill on kind is suspect.

`lab/karpenter/nodepool.yaml` is deliberately shaped like the `gpu-spot` NodePool used on EKS, minus the cloud-specific fields, so the diff between them is small and readable.

## Notes

`.karpenter-src/` is a shallow clone used as a build cache and `.localbin/` holds ko and yq. Both are gitignored; neither is source. `KARPENTER_KEEP_SRC=1 make karpenter-kwok-down` keeps the clone so the next run skips a fetch and a Go build.
