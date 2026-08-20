# 001: the throwaway GPU box is a shell script, not Terraform

**Status:** accepted 2026-08-17, context amended the same day

## Context

One `g4dn.xlarge`, Ubuntu 22.04, root, a real Tesla T4, about three hours, then gone. Spot by default, on-demand when spot has no capacity, which on 2026-08-20 was every AZ in us-east-1.

It exists for what only a T4 shows: 16 GB of VRAM, a DCGM that reports its full field set rather than half of it, the datacenter `nvidia-smi` output, and the exact card Kaggle hands out free, so a number measured here transfers to the free tier unchanged.

**Amended.** This ADR first justified the box as the only place to learn the driver stack, reasoning that kind fakes the device plugin and Kaggle pre-installs everything inside a container where you cannot load a kernel module. Both of those are true, and the conclusion was still wrong: nobody checked the development laptop, which has a GeForce MX450. Turing, compute capability 7.5, the same as the T4. The kernel driver, the CUDA libraries and the container toolkit behave the same way there.

That does not remove this box, it reorders it. **The stack gets rehearsed on the laptop for free, then installed again here.** The rehearsal is what makes the paid hours worth their rate: you arrive knowing the commands and having already met the errors, so the meter runs while you measure the things only a datacenter card has (16 GB of VRAM, tensor cores, DCGM's full field set, working `cuda-compat`) rather than while you read documentation. The diff between the two runs is the artifact.

The decision below is unaffected either way. It was never about which GPU.

Everything else that touches AWS in this repo is Terraform. `terraform/` builds a 58-resource VPC + EKS stack behind a saved-plan approval workflow, `make lint` runs `fmt`, `validate` and tflint over it, and `make tf-test` asserts cost guardrails against mocks. A shell script that calls `aws ec2 run-instances` is an exception to all of that and has to earn it.

## Decision

`scripts/gpu-box.sh` and `scripts/gpu-box-down.sh`, driven by `make gpu-box` and `make gpu-box-down`. No Terraform, no state, no root module.

### The resource is built to delete itself

Terraform's contract is that it owns a resource from create to destroy. This box's safety design is a self-terminate deadline in the guest, which means **the instance terminates itself out from under Terraform on purpose**. Spot adds a second source of the same problem: AWS can reclaim the instance at any moment for capacity.

Terraform manages things whose desired state is *exists*. This box's desired state is *gone in four hours*. Every plan after the box dies reports drift and offers to rebuild something that was killed deliberately, and the cleanup is `terraform destroy` against an already-dead instance or `rm` on the state file. Both are admissions the tool does not fit the job.

### It cannot share the existing root module

`make plan` and `make up` apply all of `terraform/`. Putting the box there means standing up the VPC, NAT gateway and EKS control plane, $0.145/hr, every time you want a bare EC2 instance that needs none of them. It uses the **default VPC**, which the stack does not touch.

So it would need its own root module, `terraform/gpu-box/`: a second `init`, a second `.terraform.lock.hcl` to keep pinned to the patch, a second tflint pass, a second test file. That is real recurring maintenance for one `aws_instance` and one `aws_security_group` used during a single week.

### There is no graph to manage

Terraform earns its keep on dependency ordering across coupled resources. Week 0's stack is exactly that. This is one instance in a default subnet with nothing depending on it and nothing it depends on. `run-instances` returns in about two seconds against minutes for init, plan and apply, and those minutes bill at $0.31/hr.

## Consequences

**Lost:** `terraform destroy` would guarantee the security group and key pair die with the instance. They are free, so `destroy-check` will never flag them, which makes them exactly the kind of debris that accumulates unnoticed. `gpu-box-down.sh` deletes both explicitly and retries the security group for 30s, because the ENI can outlive the instance by a few seconds. That is a deliberate reimplementation of something Terraform gives away, and it is the main cost of this decision.

**Lost:** the `make plan` → read it → `make up` ritual. Acceptable here. That ritual exists because a 58-resource plan can hide a NAT gateway. One known instance type at a known hourly rate has nowhere to hide.

**Kept:** `destroy-check` is account-wide and unfiltered for EC2, so it catches this box with no tagging required, and `gpu-box-down` ends by running it.

**Gained:** the script walks live spot prices cheapest first, intersected with the AZs that actually offer the type, and falls back to on-demand. Measured spread on 2026-08-17 was $0.3051 in us-east-1c against $0.3431 in us-east-1d, 12% on the same card, and us-east-1e offers no g4dn at all. On 2026-08-20 **every** AZ returned `InsufficientInstanceCapacity` while still quoting a price, so the fallback is not hypothetical. A Terraform variable would have pinned one AZ and been wrong on price, or wrong on capacity, or both, and would have needed a human to notice and edit it mid-session.

**Gained, and the reason this decision keeps paying:** the self-terminate had a bug. A reboot cancels a scheduled shutdown, and user-data runs only on first boot, so the box was unprotected from the first reboot onward, which a driver install forces. Fixing it meant changing what user-data writes: a deadline file plus a boot-time unit that re-arms from it. That is a script edit. In Terraform it would have been a `user_data` change, which **replaces the instance**, so the fix would have been indistinguishable from a destroy-and-recreate on a resource whose whole purpose is to not persist.

## Revisit when

The box stops being disposable. If it needs the EKS VPC, or an IAM role something else also uses, or you need several of them reproducibly, the graph is back and so is the argument for Terraform.

None of that is coming. From Week 2 on, GPU capacity arrives through Karpenter, which is declarative and lives in the cluster. This box is the plan's only pet, and it is one on purpose: a machine you hold root on for an afternoon and then throw away.
