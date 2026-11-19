# Spot interruption on a GPU workload

Spot is how a $20 budget buys a T4 comfortably: measured $0.31 to $0.33/hr against
$0.526/hr on demand, roughly 40% off, when there is any. Of three paid GPU sessions
here, spot had capacity for one. The price is that AWS can take the instance
back with **two minutes of warning**, and a GPU workload is unusually bad at
surviving that. A web pod restarts in seconds somewhere else. A training job loses
everything since the last checkpoint, and the replacement node measured **91s** to
arrive before it even starts pulling the image.

This runbook covers both halves: the interruption itself, and the more common Week 1
failure of spot capacity simply not existing.

Capacity behaviour and Karpenter timings here are measured (Weeks 1 to 3). The
two-minute interruption flow is documented, not measured: no node has been
reclaimed mid-session yet, and it is worth forcing one with FIS during a GPU Day.

## Symptoms

**Interruption in progress:**

- Node goes `NotReady` then disappears, ~2 minutes after an EventBridge event
- Pods on it go `Terminating` then `Pending`
- Karpenter logs a `SpotInterrupted` disruption, or `Terminating node` with a taint
- Training job restarts from its last checkpoint, or from step 0 if there was none

**Capacity that never arrives:**

- `make gpu-box` fails `InsufficientInstanceCapacity`
- Karpenter logs `no instance type satisfied resources` or launch failures in a loop
- GPU pods sit `Pending` with no node ever appearing
- The NodePool shows no nodes and no errors, which is the confusing case

## Probable causes

1. **AWS reclaimed the capacity.** The normal case, and not a fault. Nothing to fix,
   only to absorb.
2. **No spot capacity in the region for that type.** Measured 2026-08-20: **every AZ
   in us-east-1 returned `InsufficientInstanceCapacity` for `g4dn.xlarge` while still
   quoting a price.** A quoted spot price is not an offer of capacity.
3. **NodePool too narrow.** One instance type in one AZ gives AWS one pool to satisfy.
   GPU types are scarcer than CPU types, so this bites harder here.
4. **The interruption queue is not wired up**, so Karpenter finds out when the node
   dies rather than two minutes earlier.
5. **NodePool `limits` reached.** Fails closed and looks like missing capacity. In
   this repo `limits: nvidia.com/gpu: 4` is a deliberate spend guardrail, and the
   symptom is a `Pending` pod whose scheduler event blames capacity **and** an
   untolerated taint, both wrong. Only the Karpenter event says `exceed limits for nodepool`.
6. **The workload cannot survive restart.** Not an infrastructure failure, but it is
   what turns a routine interruption into lost work.

## Diagnostics

```bash
# 1. was this an interruption, or did the node never exist?
kubectl get events -A --sort-by=.lastTimestamp | grep -iE 'spot|interrupt|disrupt|Terminating node'
kubectl logs -n kube-system -l app.kubernetes.io/name=karpenter --tail=200 | grep -iE 'interrupt|spot|launch|exceed'

# 2. is the interruption queue actually receiving anything?
aws sqs get-queue-attributes --queue-url "$(aws sqs get-queue-url \
  --queue-name "$CLUSTER_NAME" --query QueueUrl --output text)" \
  --attribute-names ApproximateNumberOfMessages

# 3. THE CAPACITY QUESTION, before blaming config.
#    A price with no capacity is the trap: this returns a price either way.
aws ec2 describe-spot-price-history --instance-types g4dn.xlarge \
  --product-descriptions "Linux/UNIX" --max-items 8 \
  --query 'SpotPriceHistory[].[AvailabilityZone,SpotPrice]' --output table

#    which AZs even offer the type
aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --filters Name=instance-type,Values=g4dn.xlarge \
  --query 'InstanceTypeOfferings[].Location' --output text

# 4. did Karpenter try and get refused? the reason is in the NodeClaim, not the pod
kubectl get nodeclaims -o wide
kubectl describe nodeclaim <name> | sed -n '/Events/,$p'

# 5. is it the limit rather than the capacity?
kubectl describe nodepool gpu-spot | grep -A6 -iE 'limits|resources'

# 6. from inside a node, is a reclaim already scheduled? (IMDSv2)
TOKEN=$(curl -sX PUT http://169.254.169.254/latest/api/token \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 60")
curl -s -H "X-aws-ec2-metadata-token: $TOKEN" \
  http://169.254.169.254/latest/meta-data/spot/instance-action
#    404 = no interruption pending. A JSON body with `action` and `time` = ~2 minutes left.
```

Step 3 is the one to run first when nothing is launching. It separates "my config is
wrong" from "AWS has none", and those waste time in completely different directions.

## Fix

**During an interruption, there is no fix.** Two minutes is not enough to migrate GPU
state. The only useful action is making sure the next one is cheaper, which is
prevention, below.

**No spot capacity.** Widen the pool before falling back to on-demand:

```yaml
# lab/eks/nodepool-gpu-spot.yaml already does this
- key: karpenter.sh/capacity-type
  operator: In
  values: ["spot", "on-demand"]    # spot first, on-demand fallback
```

Karpenter tries spot and falls back on its own. For the standalone box,
`scripts/gpu-box.sh` walks live spot prices cheapest first, intersected with the AZs
that actually offer the type, and falls back to on-demand. Force it with:

```bash
make gpu-box GPU_BOX_MARKET=on-demand
```

Widening the instance list also helps more than widening AZs: `g4dn.xlarge`,
`g4dn.2xlarge` and `g5.xlarge` are separate capacity pools, and any of them runs the
workload.

**Limit reached.** Raise `limits` deliberately, or accept the guardrail. It is doing
its job. Do not remove it to unblock a session.

**Interruption queue missing.** It comes from `terraform/karpenter.tf`, which
provisions the SQS queue and EventBridge rules via the EKS module's karpenter
submodule. Without it Karpenter learns about the reclaim when the node vanishes, so
pods are killed rather than drained.

## Prevention

The point is not to avoid interruptions. It is to make one boring.

- **Checkpoint on a wall clock, not on epochs.** An epoch can be longer than the mean
  time between interruptions, and then no checkpoint is ever written. Every N minutes,
  to durable storage off the node.
- **Checkpoint to S3, not to the node.** The disk goes with the instance. Week 7's
  S3 model puller is the same pattern in reverse.
- **Set `terminationGracePeriodSeconds` under 120.** The window is two minutes total.
  A grace period longer than the warning means SIGKILL instead of a clean save.
- **Handle SIGTERM in the training loop.** Save, flush, exit. A job that ignores
  SIGTERM converts a graceful drain into lost work.
- **Widen the NodePool to several GPU instance types.** More pools, fewer total
  interruptions, and a fallback when one type is exhausted region-wide.
- **Keep `expireAfter` short.** This repo uses `4h`, so nothing outlives a session. It
  also means nodes recycle regularly, which surfaces restart bugs while you are watching
  rather than during an interruption at 3am.
- **Budget the replacement time.** Measured scale-from-zero on EKS was **91s** on
  spot and **125s** on the on-demand fallback, of which ~85s is EC2 launch, AMI boot,
  kubelet and device plugin, against 2 to 7s on simulated nodes. Any recovery
  estimate built from a kwok rehearsal is off by more than 10x.
- **Never run a single-replica inference service on spot** without on-demand
  fallback. For training, spot plus checkpointing is the right trade. For serving,
  a two-minute gap is an outage.
