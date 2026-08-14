# Testing

```bash
make test        # lint + tf-test. free, offline, ~20s
make lint        # shell syntax, shellcheck, yaml, terraform fmt/validate, tflint
make tf-test     # terraform test, the cost guardrails
make tflint-init # once after installing tflint, to fetch the aws ruleset
make hooks       # once per clone, installs the pre-commit and pre-push hooks
```

Everything here runs without AWS credentials, without a cluster, and without creating a resource. That is deliberate: a test suite you hesitate to run because it might cost something is a test suite you don't run.

## What `terraform test` asserts

The risk in this repo isn't that Terraform is syntactically wrong; `validate` catches that. It's that a plausible-looking change quietly costs money. So the assertions are cost guardrails, not correctness checks.

| Run block | Catches | Why it matters |
|---|---|---|
| `control_plane_is_on_standard_support` | a `k8s_version` past its standard-support date | extended support bills **$0.60/hr against $0.10/hr** for an identical cluster |
| `one_nat_gateway_not_one_per_az` | `single_nat_gateway = false` | $0.045/hr each, billed whether or not a pod exists |
| `karpenter_can_discover_the_network` | a missing `karpenter.sh/discovery` subnet tag | Week 2's NodePool silently finds no subnets; the symptom is a Pending pod |

The first two are money. The third is a Week 2 dependency whose failure mode looks like a scheduling bug, which is worse.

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
| `k8s_version` → `1.33` | `control_plane_is_on_standard_support` fails, other 2 pass |
| `single_nat_gateway` → `false` | `one_nat_gateway_not_one_per_az` fails, other 2 pass |
| delete the `karpenter.sh/discovery` tag | `karpenter_can_discover_the_network` fails, other 2 pass |

One failure per mutation, every time. No cross-talk, so a red test names its own cause.

Re-run that exercise after adding a guardrail. It takes two minutes and is the only way to know the assertion is wired to the thing you think it is.

## What is not covered

Worth being explicit, because a green suite invites the assumption that everything is checked.

- **Nothing is ever applied.** `plan` proves the config is coherent and cheap. It does not prove AWS will accept it. The end-to-end proof is still `make up` → `make down` → `make destroy-check`, once, for about $0.53.
- **The kind lab has no unit tests.** Its test is `make lab-test`, which needs a running cluster and is therefore not part of `make test`. It asserts the thing that matters: a pod requesting `nvidia.com/gpu` actually schedules.
- **Alert rules aren't tested yet.** The fake exporter emits no `DCGM_FI_DEV_XID_ERRORS`, so an Xid rule can't be exercised against live data. `promtool test rules` needs no exporter and is the right tool when those rules exist, around Week 3.
- **`shellcheck` and `tflint` are optional locally.** `make lint` skips either one if it is not on PATH and says so rather than passing silently, because a check that quietly disappears is worse than one that is absent. CI installs both, so they always run there. Locally: `apt install shellcheck`, and for tflint the install script from the project README followed by `make tflint-init`.
- **Hooks are advisory locally.** `git commit --no-verify` skips them entirely, which is why CI runs them too.

## tflint

`validate` checks that the configuration is internally coherent. It does not know that `t3.lrage` is not a real instance type, or that an AMI id is malformed. Those plan fine and fail at apply, which on a GPU Day means failing with the meter running.

`.tflint.hcl` enables the terraform ruleset at its `recommended` preset plus the AWS ruleset, which is where the instance-type and IAM checks live. `terraform_module_pinned_source` is switched off deliberately: it fires on the upstream VPC and EKS modules, which are pinned by version in `main.tf` and are not ours to restructure.

## pre-commit

```bash
uv tool install pre-commit   # or pipx install pre-commit
make hooks                   # installs both hook types, once per clone
```

`.git/hooks/` is not tracked, so a fresh clone has no hooks until `make hooks` runs. It fails loudly if `pre-commit` is missing rather than skipping, because silently not installing a guard is how you find out at review time.

The config is deliberately thin. `make lint` stays the single definition of "clean" and the hook just calls it, so there is no second copy of the terraform fmt / validate / tflint rules free to drift. The rest of the hooks check things `make lint` cannot see.

| Hook | Stage | Catches |
|---|---|---|
| `make-lint` | commit | the same thing CI runs, on the files that would change it |
| `make-tf-test` | push | the cost guardrails. ~10s, too slow per commit, too important to leave to CI alone |
| `no-env-file` | commit | `.env` reaching the index, which only happens via `git add -f` |
| `no-em-dash` | commit | the character CLAUDE.md bans outright |
| `detect-aws-credentials`, `detect-private-key` | commit | an access key id or key material in staged content |
| `trailing-whitespace`, `end-of-file-fixer`, `check-yaml`, `check-merge-conflict`, `check-added-large-files` | commit | ordinary hygiene |

`make-lint` carries a `files:` filter, so a docs-only commit does not pay for a `terraform init`. `make-tf-test` is `always_run` on push instead, because a diff touching no `.tf` file can still change what the config costs.

Two details that are not obvious and cost time to rediscover:

- **pygrep compiles its pattern as bytes.** A `\u2014` pattern raises `bad escape \u` and the hook crashes rather than failing cleanly. The em dash is written as its UTF-8 bytes, `\xe2\x80\x94`, in single quotes so YAML passes them through unexpanded. Writing the character literally would make the config file the first thing the hook rejects.
- **The en dash is left alone on purpose.** `2–4 hr` and `3–5 minutes` are legitimate numeric ranges, so a blanket ban would be false positives.

Same mutation-testing rule as the terraform tests: each guard was broken on purpose and confirmed to fail.

| Mutation | Result |
|---|---|
| a file containing an em dash | `no-em-dash` fails and prints file, line and content |
| `pre-commit run no-env-file --files .env` | `no-env-file` fails with the .env.sample message |
| misaligned `variable` block in `variables.tf` | `make-lint` fails on `terraform fmt` |

## CI

`.github/workflows/ci.yml` runs `make test` on push to `main`, on every pull request, and on manual dispatch. It installs Terraform, tflint and shellcheck first, so the run is stricter than a default local one.

It also runs `pre-commit run --all-files`, because hooks live in `.git/hooks/` and `--no-verify` bypasses them. `SKIP=make-lint,make-tf-test` keeps that step from re-running the two hooks that are just `make test` under another name.

**No AWS credentials are configured for that job, and none are needed.** Every check is `command = plan` against mocks. That is the useful invariant: if a change ever makes CI ask for credentials, that change creates real resources, and the missing secret is the alarm.

## Adding a guardrail

Assertions can reference `var.*` and any module output. Check the output exists first. `private_subnet_tags_all` seemed obvious and does not exist, while `private_subnet_objects` does:

```bash
grep -E '^output' terraform/.terraform/modules/vpc/outputs.tf
```

Then write the assertion, mutate the thing it guards, and confirm it fails.
