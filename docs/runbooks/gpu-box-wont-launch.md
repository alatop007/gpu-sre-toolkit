# `make gpu-box` will not launch

Nothing bills while this is failing, which is the one comfortable thing about it. `RunInstances` either returns an instance id or it does not; a refusal costs nothing.

Written after 2026-08-20, when every AZ in us-east-1 refused a `g4dn.xlarge` for twenty minutes while cheerfully quoting a spot price for all five.

## Symptoms

- `InsufficientInstanceCapacity: We currently do not have sufficient g4dn.xlarge capacity in the Availability Zone you requested`
- `MaxSpotInstanceCountExceeded`
- `no AZ in us-east-1 had g4dn.xlarge spot capacity`
- the script lists candidate AZs with prices, then fails against every one of them

## Probable causes

1. **Spot capacity is genuinely gone in that AZ.** The common case, and it is transient. `describe-spot-price-history` will still quote a price for an AZ that cannot sell you an instance, so a price is not an offer.
2. **Spot capacity is gone region-wide for that instance type.** Rarer, and it is what happened on 2026-08-20 for both `g4dn.xlarge` and `g4dn.2xlarge`.
3. **The G-family quota is 0, or spot and on-demand were not both raised.** They are separate buckets. `MaxSpotInstanceCountExceeded` rather than a capacity error points here.
4. **Wrong region.** The quota is per-region. There is no point retrying elsewhere unless you filed there too, and approval takes days.
5. **The instance type is not offered in that AZ at all.** `us-east-1e` carries no g4dn. The script already intersects against this, so it should not reach you.

## Diagnostics

```bash
# what does AWS think it can sell, right now
aws ec2 describe-spot-price-history --instance-types g4dn.xlarge \
  --product-descriptions "Linux/UNIX" --region us-east-1 \
  --start-time "$(date -u +%Y-%m-%dT%H:%M:%S)" \
  --query 'SpotPriceHistory[].[AvailabilityZone,SpotPrice]' --output text | sort -k2 -n

# which AZs even offer the type
aws ec2 describe-instance-type-offerings --location-type availability-zone \
  --region us-east-1 --filters Name=instance-type,Values=g4dn.xlarge \
  --query 'InstanceTypeOfferings[].Location' --output text

# quota: the applied value is the left one, and spot is a separate bucket
make set-quota
```

A price with no capacity looks identical to a price with capacity. There is no API that tells you in advance; `RunInstances` is the only test.

## Fix

In order of preference.

**Wait and retry.** Capacity comes back, often within the hour. The script walks all AZs already, so a retry is one command.

**Try a different size of the same card.** The GPU is what you came for, and the CPU count rarely matters:

```bash
make gpu-box GPU_INSTANCE_TYPE=g4dn.2xlarge
```

Check the price first: **spot pricing inverts**. On 2026-08-20 the 2xlarge was $0.3250 against the xlarge at $0.3268, same T4, twice the CPU, because demand concentrates on the smaller size. Watch the quota, though: 8 vCPU is the ceiling and the 2xlarge is exactly 8.

**Fall back to on-demand.** A separate capacity pool, so it frequently works when spot does not:

```bash
GPU_BOX_MARKET=on-demand make gpu-box
```

For g4dn that is $0.526/hr against roughly $0.33 spot, so about 60% more for a session that is usually under two hours. The dead-man switch is what caps the bill here, not the spot discount, so this is a safe trade rather than a reckless one.

**Change card only as a last resort.** `GPU_INSTANCE_TYPE=g5.xlarge` gets you an A10G, which is a different compute capability (8.6 against the T4's 7.5) and a different price. Fine if you need any datacenter GPU, wrong if you are diffing against a T4 baseline.

## Prevention

**Do not pin an AZ.** The script picks from live prices, cheapest first, and walks the whole list. A hardcoded AZ is wrong on price or wrong on capacity eventually, and it fails at the worst moment.

**Do not treat a quoted price as availability.** This is the load-bearing lesson. Anything that reads `describe-spot-price-history` and then commits to a single AZ has a bug that only appears under capacity pressure, which is exactly when you least want to debug it.

**Raise both quota buckets in Week 0.** `make set-quota` does both, and the on-demand fallback above is fiction without the on-demand quota.

**Budget for it.** If a session must happen on a schedule, start with on-demand rather than discovering a shortage after twenty minutes of retries. The discount is not worth a missed session.
