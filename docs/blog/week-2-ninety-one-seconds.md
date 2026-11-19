# Week 2: ninety-one seconds, and the four things that broke first

The goal for Week 2 was one number: how long does a GPU node take to appear when a pod asks for one.

The answer is **91 seconds**. Getting there took four failures, none of which were the infrastructure, and produced one finding that says something uncomfortable about rehearsing on simulators.

## Rehearsing Karpenter without a cloud account

Week 1 taught that the expensive part of a paid session is not the work, it is discovering a typo with the meter running. So Week 2 started by finding out how much of it could be done for free.

More than expected. `kubernetes-sigs/karpenter` ships a **kwok provider**, built so contributors can develop without a cloud bill. You get the real controller, the real `karpenter.sh/v1` CRDs, real scheduling, real consolidation, against simulated nodes.

On a laptop, scale-from-zero took **2 to 7 seconds** and consolidation 39 to 45, through the genuine lifecycle:

```
registered nodeclaim -> marking consolidatable -> disrupting node(s)
  -> tainted node -> deleted node -> deleted nodeclaim
```

The upstream README is thin, and four things are wrong if you follow it. One fails silently and is worth naming: **without `ko` installed, `make build` captures an empty image reference** through `$(shell ...)`, helm installs a Deployment with a malformed image, and you get a pod stuck `InvalidImageName` with a zero exit code. Nothing errors. It just does not work.

The other three: `yq` is an undocumented prerequisite, `apply-with-kind` is the correct target rather than `apply`, and the chart enables a ServiceMonitor whose CRD must exist first.

## The drill that teaches the most

Four ways to make a pod Pending, run on kwok. The point is not the failures, it is that **the default scheduler describes all of them almost identically**.

| Actual cause | `default-scheduler` says | `karpenter` says |
|---|---|---|
| NodePool `limits` exhausted | `Insufficient cpu` **and** `untolerated taint(s)` | `all available instance types exceed limits for nodepool` |
| Missing toleration | `untolerated taint(s)` | `did not tolerate taint (taint=...)` |
| Request exceeds every instance type | `Insufficient cpu` | `no instance type has enough resources` + full requirements |

Look at the first row. A NodePool limit is reported by the scheduler as insufficient capacity **and** an untolerated taint. Two wrong answers in one line. Chase either and you will spend twenty minutes editing tolerations that were already correct.

Only the Karpenter event mentions limits at all. So the habit is: on a Pending pod, read every event and filter by source, because the loudest one is the least informative.

## A drill that quietly tested nothing

The toleration drill passed first time. Both pods **Running**, zero NodeClaims. Encouraging, and completely wrong.

kind's control-plane is schedulable by default, so the pods had quietly landed there and Karpenter was never involved. The drill exercised nothing and reported success.

```bash
kubectl taint node <cluster>-control-plane sim-only=true:NoSchedule --overwrite
```

Without that, every scheduling drill on kind is suspect. It is the same shape as the benchmark from Week 1 that measured how fast Docker rejects a malformed flag: **a test that cannot fail is not a passing test.**

## A real GPU in kind, and the trap underneath it

The second free rung: the actual `nvidia-device-plugin` against the laptop's own GPU, rather than `fake-gpu-operator`.

Partway through, the cluster reached this state:

```
allocatable nvidia.com/gpu = 1     <- Kubernetes is happy
pod gpu-smoke-real  Running        <- the scheduler is happy
$ kubectl logs gpu-smoke-real
sh: 1: nvidia-smi: not found       <- nothing was ever injected
```

Every signal a dashboard can see said healthy. The GPU was not in the container.

The device plugin publishes **a number** and hands kubelet a set of device IDs. The **container runtime** does the injection. Inside kind, the node itself could see the GPU because the outer Docker nvidia runtime injected it, but the *inner* containerd that actually starts pods knew nothing about NVIDIA. Layer 4 worked perfectly and layer 3 did not exist.

`fake-gpu-operator` produces this exact state permanently and on purpose. That is why the smoke test greps the pod's logs for a real GPU UUID rather than asserting the pod scheduled. A test asserting `Ready` would have passed against a GPU that was not there.

## Then the paid hour

EKS up, and then four failures in a row, none of them AWS.

**Chart 1.8.0 does not start.** It renders a feature gate with an empty value and the controller panics before serving:

```
panic: parsing feature gates, invalid value of StaticCapacity: ,
err: strconv.ParseBool: parsing "": invalid syntax
```

The chart exposes no `featureGates` key, so there is no `--set` that fixes it. Pinned back to 1.7.1, still the v1 API, so every manifest stayed valid.

**`--wait` did not catch it.** Helm waits for the Deployment to report ready. The pod was *created* successfully and then panicked in its own startup, which helm read as a rollout in progress rather than a failure. Same lesson as the container with no GPU inside it: **created is not working.**

**A Terraform output went stale, and cost the most time.** I had generated the helm command as an output so nobody would mistype the SQS queue name. It baked the chart version in. `terraform output` reads **state**, not your files, so after pinning the version down it kept emitting the broken one and reinstalled 1.8.0 twice before I worked out why.

The rule that came out of it: **never put a value in Terraform state that you need to change faster than you can apply.** The queue name is real state. The chart version is a repo decision. They do not belong in the same place.

**The chart wants two replicas at production-sized requests.** A `t3.large` has 2 vCPU with CoreDNS already on it, so the second never scheduled. Karpenter could not rescue itself either, because the only NodePool defined offers GPU instances tainted `nvidia.com/gpu`. Its only route to hosting its own second replica was launching a GPU node to run a controller on. It correctly declined.

## Ninety-one seconds

```
pod created  2026-08-22T02:26:35Z
pod ready    2026-08-22T02:28:06Z
```

`g4dn.xlarge`, **spot**, us-east-1b. Tesla T4, compute capability 7.5, **15360 MiB**, driver 580.178.04.

Two things worth pulling out. That VRAM figure matches `lab/fgo-values.yaml` exactly, so the kind lab has been simulating the correct card since Week 0, which had been an assumption until now. And spot had capacity, two days after every availability zone in the region refused g4dn at any price.

The first number I got was **1054 seconds**, because `t0` had been set in the shell before the GPU Operator install. Measure from the API, not from a shell variable you set seventeen minutes ago:

```bash
kubectl get pod gpu-smoke -o jsonpath='{.metadata.creationTimestamp}'
kubectl get pod gpu-smoke -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.lastTransitionTime}{end}'
```

**91 seconds against kwok's 2 to 7.** So roughly 85 seconds is EC2 launch, AMI boot, kubelet registration and the device plugin coming up. That split is worth more than either number on its own: the 6 seconds is scheduling latency you can influence, the 85 is physics you cannot.

## The finding that matters most

The same four drills, now on real EKS. **Two matched kwok word for word**, including the NodePool limit with its pair of misleading scheduler messages.

The toleration drill did not.

| | kwok | real EKS |
|---|---|---|
| Karpenter event | `did not tolerate taint` | `Nominated: Pod should schedule on nodeclaim/gpu-spot-r4w8t` |
| NodeClaims created | **0** | **1, a real g4dn.xlarge** |
| Cost of the mistake | nothing | a GPU node that launches, cannot be used, and lingers |

On kwok, Karpenter declines to provision a node the pod could not use, and the lesson reads as "it is smart enough not to waste a node." On EKS it launched one anyway, which then sat idle because the pod could not tolerate its own NodePool's taint.

**The simulator understates the consequence.** Not the diagnosis, which was identical, but the cost. Practise there, and do not conclude the mistake is free.

That is the honest limit of rehearsing on a simulator, and it is only findable by paying for the real thing once. Which is the argument for doing both rather than choosing.

## Teardown, and taking my own word for it

I said teardown was done. It was not. The NodePool had been deleted, but `terraform destroy` had not completed: the EKS control plane, a `t3.large`, the NAT gateway, two volumes and an Elastic IP were all still billing.

One command caught it:

```
✗ EKS clusters     1 remaining
✗ EC2 instances    1 remaining
✗ NAT gateways     1 remaining
```

That script has existed since Week 0 and this is the first time it caught a real leak rather than a mutation test. **Never take teardown on trust, including your own.**

Order matters too. While the NodePool exists, Karpenter replaces nodes it disrupts, so the sequence is: delete the NodePool, *wait for the NodeClaims to go*, then destroy. Terraform has no knowledge of Karpenter-created instances.

## What it cost

**About $0.37** for the session, roughly $1.14 across two GPU Days.

> **Update, 2026-11-19.** Cost Explorer billed this session at **$0.52** before tax, 40% over the estimate. The estimate priced hours. $0.16 of the session was bytes: 3.0 GB of image pulls through the NAT gateway at $0.045/GB, and 3.1 GB across availability zones, because the GPU node landed in us-east-1b and the only NAT gateway is in us-east-1a. Running total through this week, billed, before tax: $1.28. Full reconciliation in [docs/cloud.md](../cloud.md#measured-not-projected).

Almost all of the learning was free. The paid hour bought exactly two things: the 91 seconds, and the knowledge that one of my four rehearsal drills lies about what a mistake costs.
