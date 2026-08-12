# `make destroy-check` fails

The only runbook here that is about money. Everything still listed is still billing, and unlike the rest of the lab it bills while you sleep.

## Symptoms

```
region us-east-1
✓ EKS clusters     clean
✗ NAT gateways     1 remaining
    nat-0a1b2c3d4e5f
✗ Elastic IPs      1 remaining
    eipalloc-0a1b2c3d
```

Variants:

- `? EKS clusters     lookup failed`, meaning the check could not answer, which is counted as a failure on purpose
- `terraform destroy` reported success and `destroy-check` still fails
- `terraform destroy` itself hangs for 20+ minutes on the VPC
- Everything reads clean and the bill still moves

## Probable causes

1. **Resources Kubernetes created, Terraform never knew about.** A Service of type LoadBalancer provisions a real ELB. A PVC provisions a real EBS volume. Neither is in Terraform state, so `destroy` leaves both behind and then cannot delete the VPC they are attached to. This is the classic EKS teardown deadlock and the reason `destroy` sometimes hangs rather than fails.
2. **Partial destroy.** A dependency error left NAT gateway, EIP or ENIs behind. NAT is the expensive survivor at $0.045/hr, about $1/day, forever.
3. **Not your resources.** The sweep is account-wide by design, not filtered to `Project = gpu-sre-toolkit`. Anything unrelated in the region reports here too.
4. **Credential or region failure.** A failed AWS call returns nothing, and nothing looks exactly like clean. The script rejects that ambiguity: `__ERR__` becomes `? lookup failed` and exits non-zero. A guard that fails open is worse than no guard.
5. **Clean output, moving bill.** Wrong region. `destroy-check` only ever looks at one.

## Diagnostics

```bash
make destroy-check                       # prints IDs, not just counts

# whose is it?
aws ec2 describe-tags --region us-east-1 --filters Name=resource-id,Values=<id>

# is terraform even aware of it?
terraform -chdir=terraform state list

# the deadlock: ENIs held by something outside terraform
aws ec2 describe-network-interfaces --region us-east-1 \
  --filters Name=vpc-id,Values=<vpc-id> \
  --query 'NetworkInterfaces[].[NetworkInterfaceId,Description,Status]' --output table

# load balancers kubernetes made
aws elbv2 describe-load-balancers --region us-east-1 \
  --query 'LoadBalancers[].[LoadBalancerName,VpcId,CreatedTime]' --output table

# check other regions if the bill disagrees with a clean run
for r in us-east-1 us-west-2 eu-west-1; do
  printf '%-12s %s\n' "$r" "$(aws ec2 describe-instances --region $r \
    --filters Name=instance-state-name,Values=running \
    --query 'length(Reservations[].Instances[])' --output text)"
done
```

## Fix

**Order matters.** Delete what Kubernetes made before asking Terraform to remove the network underneath it:

```bash
kubectl delete svc --all-namespaces --field-selector spec.type=LoadBalancer
kubectl delete pvc --all --all-namespaces
# wait for the ELBs to actually disappear, then:
make down
make destroy-check
```

Do this and `terraform destroy` stops hanging on the VPC, because nothing outside its state is holding an ENI any more.

**Orphans after a partial destroy.** Re-run `make down` first. It is idempotent and usually finishes what it started. If a resource is genuinely stranded outside state, delete it directly, in dependency order:

```bash
aws ec2 delete-nat-gateway --region us-east-1 --nat-gateway-id <nat-id>
# NAT deletion takes a few minutes; the EIP cannot be released until it completes
aws ec2 release-address --region us-east-1 --allocation-id <eipalloc-id>
aws ec2 delete-volume --region us-east-1 --volume-id <vol-id>
```

Check the tags before deleting anything you did not recognise. The sweep is account-wide, and this is the one runbook where a wrong command destroys something real.

**Lookup failed.** Not a teardown problem. See [aws-preflight.md](aws-preflight.md); it is almost always an expired session. Re-authenticate and run it again; until it answers, you do not know whether you are clean.

**Clean but still billing.** Check the other regions, then Cost Explorer grouped by service. The usual answer is a NAT gateway or an EIP in a region you forgot you used.

## Prevention

- `make destroy-check` before closing the laptop, every session. It is in the Weekly Habits list for the whole 24 weeks, not just GPU Days.
- Exit code, not eyeballs. It exits 0 clean and 1 dirty, so it can gate a script or a pre-commit hook. Reading six lines of output at 1am is how a NAT gateway survives a month.
- Never `kubectl apply` a Service of type LoadBalancer in a cluster you plan to destroy the same day without deleting it first. That single habit prevents most of this page.
- The budget is the backstop, not the control. At $20/mo the 25% alert fires at $5, roughly 4.5 days of a forgotten NAT gateway. It will catch the leak; it will not catch it quickly.
- To remove the NAT risk entirely, put the node group in public subnets and set `enable_nat_gateway = false`. Less production-shaped, $0.045/hr cheaper, and structurally unable to leak.
