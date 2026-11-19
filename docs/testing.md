# Testing

```bash
make test         # everything below. free, offline, ~25s
make lint         # shell syntax, shellcheck, yaml, terraform fmt/validate, tflint
make docs-check   # markdown: code fences balanced, relative links resolve
make tf-test      # terraform test, the cost guardrails
make alert-test   # promtool over the GPU alert rules, 19 cases
make alert-mutate # break each rule on purpose, confirm the cases above go red
make tflint-init  # once after installing tflint, to fetch the aws ruleset
make tf-upgrade   # after bumping a module version in main.tf, rewrites the lock file
```

There are no git hooks. Checks run in `make test` and CI runs `make test`, so there is one place to look when something is red and one place to change when a rule moves.

Everything here runs without AWS credentials, without a cluster, and without creating a resource. That is deliberate: a test suite you hesitate to run because it might cost something is a test suite you don't run.

## What `terraform test` asserts

The risk in this repo isn't that Terraform is syntactically wrong; `validate` catches that. It's that a plausible-looking change quietly costs money. So the assertions are cost guardrails, not correctness checks.

| Run block | Catches | Why it matters |
|---|---|---|
| `control_plane_is_on_standard_support` | a `k8s_version` past its standard-support date | extended support bills **$0.60/hr against $0.10/hr** for an identical cluster |
| `one_nat_gateway_not_one_per_az` | `single_nat_gateway = false` | $0.045/hr each, billed whether or not a pod exists |
| `karpenter_can_discover_the_network` | a missing `karpenter.sh/discovery` subnet tag | Week 2's NodePool silently finds no subnets; the symptom is a Pending pod |
| `karpenter_matches_the_manifests_and_the_helm_install` | the Pod Identity namespace drifting from where helm installs the controller, or a chart pin below 1.x | the controller runs with no permissions and every NodeClaim fails on IAM, an hour into a paid session; or every manifest in `lab/eks/` stops applying |

The first two are money. The third and fourth are Week 2 dependencies whose failure modes look like scheduling or IAM bugs, on the meter, which is worse.

## Why it costs nothing

Two settings do the work:

- `command = plan` on every run block. Terraform's default is `apply`, which builds real infrastructure. Plan never does.
- `mock_provider "aws"`. No credentials are read and no API call is made.

Mocking a module tree this large needs help. Left to the generator, `aws_iam_policy_document.json` comes back as a random string and the provider rejects it as non-JSON before any assertion runs; `aws_availability_zones.names` comes back empty and `slice(names, 0, 2)` fails. The `mock_data` blocks at the top of the file supply realistic defaults for exactly those, and they apply inside the VPC and EKS modules too, which `override_data` in a single run block would not.

`data.aws_availability_zones` is mocked with four AZs, so the test also exercises the `slice(..., 0, 2)` selection rather than working around it.

## Proof the tests can fail

A test that cannot fail is decoration. Each guardrail was mutation-tested: break the thing it guards, confirm it goes red, and confirm nothing else does:

| Mutation | Result |
|---|---|
| `k8s_version` → `1.33` | `control_plane_is_on_standard_support` fails, the others pass |
| `single_nat_gateway` → `false` | `one_nat_gateway_not_one_per_az` fails, the others pass |
| delete the `karpenter.sh/discovery` tag | `karpenter_can_discover_the_network` fails, the others pass |
| `karpenter_version` → `0.37.0` | `karpenter_matches_the_manifests_and_the_helm_install` fails, the others pass |
| `namespace` → `karpenter` in `karpenter.tf` | same block fails, the others pass |

One failure per mutation, every time. No cross-talk, so a red test names its own cause.

Re-run that exercise after adding a guardrail. It takes two minutes and is the only way to know the assertion is wired to the thing you think it is.

### The guardrail that was guarding its own fixture

That table was wrong for three months, and the first row is why the exercise has to be re-run rather than remembered.

The test file carried `k8s_version = "1.34"` in its own `variables` block, next to the test cluster's name and region. A value set there overrides the default in `variables.tf`. So `control_plane_is_on_standard_support` was asserting that the test file's `1.34` was in the allowed list, which it always is. Changing the real default to `1.33`, the exact mistake the block exists for, **passed all four run blocks**.

The original mutation had been made by editing the value in the test file, which proves the assertion can fail and nothing about what deploys. The line is gone, the block now reads the default that `make plan` reads, and the mutation is made in `variables.tf`.

A second, smaller one in the same pass: deleting the discovery tag produced `Error: Invalid index` rather than a failed assertion, because the condition indexed a map key that was no longer there. The run block went red, but with Terraform's message instead of the one written for it, and every block after it was **skipped**. It uses `lookup()` now, so the failure is the assertion's own and the rest still run.

Both are the same lesson as the alert suite below: mutate the thing that ships, not the test's copy of it, and read *how* it failed.

## Alert rules, tested without a Prometheus

```bash
make alert-test        # part of `make test`
make alert-mutate      # also part of `make test`
```

`lab/monitoring/gpu-alerts.yaml` is a `PrometheusRule` CRD, which promtool cannot
read. Rather than keep a second copy that drifts, the harness extracts
`.spec.groups` from the CRD at test time, so **the rules tested are the rules
deployed**.

Eight rules, nineteen test cases, no cluster and no GPU involved. Each rule has a
positive case and a negative one, because the negative half is what catches a rule
that fires on everything. Week 3 shipped six rules and nine cases. The Xid
rewrite, the two `gpu.meta` rules from the Week 4 chaos drill, and the mutation
runs below account for the rest.

**This is the only way to prove `GPUXidError` at all.** The kind lab's fake
exporter emits no Xid metric, so no free environment can make that rule fire
against live data. Here it costs nothing.

### The mutation that escaped, and what it taught

The rules were mutation-tested the same way the Terraform guardrails are. The
first mutation, making `GPUXidError` impossible to trigger, was caught at once.

The second was not. Swapping the throttle counter for `DCGM_FI_DEV_SM_CLOCK < 1500`,
which is exactly the mistake Week 1 exists to warn against, **passed the whole
suite**. Both existing throttling tests happened to give the right answer for the
wrong reason: on the flat-clock P100 case the bad rule fired and the card really
was throttling, and on the swinging-clock MX450 case `for: 5m` never held long
enough because the clock kept touching its maximum and resetting the timer.

The case that kills it is an **idle** GPU. A measured idle MX450 sits at 300 MHz
against a 1515 MHz maximum, so any `SM_CLOCK < threshold` rule fires continuously
on every idle GPU in the fleet while the violation counter stays flat. That test
now exists, and the mutation fails against it.

The lesson is about tests rather than alerts: **a mutation surviving means the test
suite is weak, not that the mutation is harmless.** Two passing tests that agree
with a broken rule are worth less than one that disagrees.

### Mutation testing as a target, and the nine it found

That exercise was done by hand, twice, and then trusted. `make alert-mutate` does
it every time: 28 mutations, each applied to the extracted rules and run through
the same promtool suite, about 15 seconds in total. It runs inside `make test`, so
CI refuses a change that weakens the tests as well as one that breaks a rule.

The first run, against the suite as it stood, let **9 of 28** through:

| Mutation that survived | Why the suite could not see it |
|---|---|
| delete `GPUPowerThrottling` outright | the rule had no test case at all |
| power rule on `SM_CLOCK < 1500`, on the thermal metric, on the counter's level, `for: 0m` | same: four more ways to break a rule nothing exercised |
| ECC rule pointed at the single-bit counter | the one ECC case moved both counters, so either rule fired |
| `GPUHot` with `for: 0m` | the spike case asserted only after the card had cooled |
| `GPUThermalThrottling` with `for: 0m` | nothing asserted during the pending window |
| `GPUMonitoringBlind` with `for: 0m` | no case had a scrape gap shorter than the window |

The power rule is the one that stings. It was the rule that went `pending` the
moment a real T4 exported its metric, and it was the only rule in the file with
zero test cases. Deleting it would have passed CI.

Four new cases and two extra assertions later the count is 27 killed, 1 accepted, 0 escaped. The accepted one is
`DCGMExporterDown` at `for: 5m` instead of `15m`: the suite pins "must outlast a 3
minute rollout", and the distance from there to 15m is margin, which is a
judgement call rather than a behaviour. It is listed in the script as accepted so
that it is a decision somebody made and not a gap nobody noticed.

`TEST_FILE` points the target at another suite, which is how the 9 was measured:

```bash
git show <older-commit>:lab/monitoring/gpu-alerts.test.yaml > /tmp/old.yaml
TEST_FILE=/tmp/old.yaml make alert-mutate
```

Adding a rule means adding its mutations to `scripts/alert-mutate.sh` in the same
commit. A rule with no mutations listed is back to being trusted on sight.

## The docs get one check too

```bash
make docs-check        # part of `make test`
```

Stdlib Python, no renderer. It asserts two things about every Markdown file: no
heading sits inside a fenced code block and no block is left open, and every relative
link points at a file that exists.

It exists because of one bug. Three sections of [cloud.md](cloud.md) were pasted into
the middle of the GPU Day code block, and a fence carrying an info string cannot close
a block, so the next ` ```bash ` was swallowed as content. In an editor the file read
perfectly. On GitHub four headings rendered as code, the teardown comment rendered as
a page title, and the whole "throwaway GPU box" section vanished into a second block.
It shipped that way from 2026-08-22 to 2026-11-15. The docs are most of what this repo
is, and nothing was looking at them the way a reader does.

Mutation-tested like everything else: restoring that commit's `cloud.md` gives four
failures, a link to a renamed file gives one, an unclosed block gives one.

It does not check prose, spelling, or whether a claim is still true. Those stay a
reading job.

## What is not covered

Worth being explicit, because a green suite invites the assumption that everything is checked.

- **Nothing is ever applied.** `plan` proves the config is coherent and cheap. It does not prove AWS will accept it. The end-to-end proof is still `make up` → `make down` → `make destroy-check`, once, for about $0.53.
- **The kind lab has no unit tests.** Its test is `make lab-test`, which needs a running cluster and is therefore not part of `make test`. It asserts the thing that matters: a pod requesting `nvidia.com/gpu` actually schedules.
- **`shellcheck` and `tflint` are optional locally.** `make lint` skips either one if it is not on PATH and says so rather than passing silently, because a check that quietly disappears is worse than one that is absent. CI installs both, so they always run there. Locally: `apt install shellcheck`, and for tflint the install script from the project README followed by `make tflint-init`.
- **`gpu-burn`, `cuda-probe` and `kaggle-probe` are not in `make test`.** All three are $0, but they need something CI does not have: a real NVIDIA GPU on the host for the first two, and a Kaggle API token for the third. `make test` has to stay runnable on a laptop with no GPU and in CI with no credentials, so these stay manual. Their correctness is checked by the reproductions in [driver-stack.md](driver-stack.md), which state the expected result for each.
- **Alert rules are unit-tested, not integration-tested.** `promtool` proves a rule
  fires on a series shaped like reality. It cannot prove the exporter emits that
  series, that the label names match, or that Alertmanager routes it anywhere. Only
  a live cluster shows those, which is why Week 3 still fires one real alert, and
  why `make dashboard-check` exists. It is not hypothetical: on a real T4 with a
  stock GPU Operator, 4 of the 6 hardware rules had no data while this suite was
  green. And a test can only be as right as the series you invent for it. The
  original Xid cases passed for weeks against an input shape no card produces.
- **`GPUXidError` has never fired against live data.** No free environment emits
  an Xid and a healthy T4 exports no Xid series at all. The rule is correct by
  construction and by test. That is a weaker claim than "verified".
- **Nothing runs at commit time.** There are no git hooks, so a bad commit is caught by CI rather than refused locally. That is the deliberate trade: one definition of "clean" that cannot be bypassed with `--no-verify`, at the cost of finding out a minute later.

## tflint

`validate` checks that the configuration is internally coherent. It does not know that `t3.lrage` is not a real instance type, or that an AMI id is malformed. Those plan fine and fail at apply, which on a GPU Day means failing with the meter running.

`.tflint.hcl` enables the terraform ruleset at its `recommended` preset plus the AWS ruleset, which is where the instance-type and IAM checks live. `terraform_module_pinned_source` is switched off deliberately: it fires on the upstream VPC and EKS modules, which are pinned by version in `main.tf` and are not ours to restructure.

## CI

`.github/workflows/ci.yml` runs `make test` on push to `main`, on every pull request, and on manual dispatch. It installs Terraform, tflint and shellcheck first, so the run is stricter than a default local one.

`make test` is the whole job: lint, the docs check, the Terraform guardrails, the alert rules, and the mutation run over them. Nothing runs in CI that you cannot run locally with the same command, which is why a red build is reproducible in one step rather than a guess about what the runner did differently.

**No AWS credentials are configured for that job, and none are needed.** Every check is `command = plan` against mocks. That is the useful invariant: if a change ever makes CI ask for credentials, that change creates real resources, and the missing secret is the alarm.

## Adding a guardrail

Assertions can reference `var.*` and any module output. Check the output exists first. `private_subnet_tags_all` seemed obvious and does not exist, while `private_subnet_objects` does:

```bash
grep -E '^output' terraform/.terraform/modules/vpc/outputs.tf
```

Then write the assertion, mutate the thing it guards, and confirm it fails.
