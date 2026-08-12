# The paid path

Everything here bills. `make lab-up` is the daily driver ([lab.md](lab.md)); this is the batched 2 to 4 hour GPU Day, rehearsed on kind first and destroyed the same day.

## Targets

| Target | Cost | Does |
|---|---|---|
| `make plan` | $0 | `init` + `plan -out=tf.plan`. Repeat as often as you like |
| `make up` | 💰 | applies `tf.plan`, then deletes it |
| `make down` | $0 | `destroy -auto-approve` |
| `make destroy-check` | $0 | asserts nothing billable survived |

`up` refuses to run without a saved plan:

```
no terraform/tf.plan — run make plan and read it first
```

The saved plan is the approval. `terraform apply tf.plan` does not prompt, so applying a plan you never read is the failure mode being designed out. It is deleted after a successful apply so a stale plan can never be replayed against changed state.

## What terraform builds

Four files in `terraform/`: `versions.tf` (provider pins), `variables.tf`, `main.tf` (VPC + EKS), `outputs.tf`.

58 resources. Exactly four of them bill:

| Resource | Rate | 3-hr session |
|---|---|---|
| `aws_eks_cluster` | $0.10/hr | $0.30 |
| `aws_eks_node_group`, 1× t3.large spot | ~$0.025/hr | $0.08 |
| `aws_nat_gateway` | $0.045/hr | $0.14 |
| `aws_eip` | $0.005/hr | $0.02 |

**~$0.53 for the proving apply.** Left running it is $0.175/hr, or $126/month, which burns the $20 cap in under 5 days. The 25% budget alert lands after roughly 28 hours.

Two AZs, one NAT gateway for the whole VPC rather than one per AZ. Node group is `min 1 / max 2 / desired 1` on spot, CPU only. Karpenter's controller must not run on nodes Karpenter manages, so this group stays the fixed floor and GPU capacity arrives via Karpenter in Week 2.

The private subnets and the node security group are already tagged `karpenter.sh/discovery = var.name`, so Week 2 installs Karpenter without editing this config.

## Pin the Kubernetes version deliberately

`k8s_version` defaults to **1.34**. Check before changing it:

```bash
aws eks describe-cluster-versions --region us-east-1 \
  --query 'clusterVersions[].[clusterVersion,versionStatus,endOfStandardSupportDate]' --output table
```

Any version past its `endOfStandardSupportDate` bills **extended support at $0.60/hr instead of $0.10/hr**, six times the control plane for an identical cluster. 1.33 crossed that line on 2026-07-29 and 1.31 back in 2025-11-26. At extended-support rates a 3-hour session costs $1.80 in control plane alone, more than the rest of the stack combined.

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

**The sweep is account-wide on purpose**, not filtered to `Project = gpu-sre-toolkit`. The resources most worth catching are the ones born without this repo's tags: nodes Karpenter launched, ELBs a Service created, EBS volumes a PVC left behind. Tag-scoping the check would skip exactly those. The cost is noise if the account holds unrelated resources, so a failed check prints the IDs:

```
✗ EC2 instances    2 remaining
    i-0abc123
    i-0def456
```

One glance says whether a survivor is yours. When it isn't obvious:

```bash
aws ec2 describe-tags --region us-east-1 --filters Name=resource-id,Values=<id>
```

Region comes from `LAB_REGION`, then `AWS_REGION`, then us-east-1. It reads the same `.env` as the other scripts.

## The GPU Day sequence

```bash
make plan                                   # free, read it
time make up                                # 💰 start a timer
aws eks update-kubeconfig --region us-east-1 --name aiops-lab
kubectl get nodes
# ... the rehearsed work, nothing improvised ...
make down                                   # ✂️
make destroy-check                          # the falsifiable part
```

`terraform output kubeconfig_command` prints the update-kubeconfig line with the right name and region already filled in.

## Version pinning

VPC is on `~> 6.0`, EKS on `~> 21.0`, AWS provider on `~> 6.52`. VPC `~> 5.0` validated fine but emitted a deprecation warning from inside the module (`data.aws_region.current.name`) under provider 6.x, unfixable from this config; v6 is the pairing the EKS v21 examples use and `terraform validate` comes back clean.

The provider constraint is `~>` rather than `>=` deliberately. `>= 6.52` permits 7.x, and a major provider bump is exactly the kind of thing that turns a rehearsed GPU Day into a debugging session with the meter running.

`.terraform.lock.hcl` is committed. It records the provider versions and their hashes, so `terraform init` resolves identically on another machine instead of quietly picking up whatever is newest that morning. Ignoring it is a common reflex and the wrong one — it is a lock file, not a cache.
