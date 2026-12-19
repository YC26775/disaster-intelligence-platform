# Operations Runbook

What runs unattended, what it does when it breaks, and what to do about it. This document
assumes the system described in [architecture.md](architecture.md) is already deployed; it
is about the *running* system, not how it was built.

Every figure here is measured against the deployed stack, with the date it was measured.
Where a number is a threshold, the value it was calibrated against is given next to it —
a threshold without an observation behind it is a guess.

---

## 1. What runs on its own

| thing | when | what happens if it does not run |
| :-- | :-- | :-- |
| **`dip-pipeline`** state machine | `cron(0 7 3 * ? *)` — 07:00 UTC on the 3rd, which is 01:00 US Central | the data gets a month stale; the site keeps serving |
| **CI** (`ci.yml`) | every push, every pull request | nothing is blocked; a bad commit can reach `main` |
| **Deploy** (`deploy.yml`) | pushes to `main` that touch `backend/`, `frontend/`, `pipeline/` or `db/` | the change is in git and in ECR but not serving |
| **9 CloudWatch alarms** | continuously | you find out from a user instead |

Nothing else is scheduled. There is no nightly job, no cache warmer, and no cleanup cron —
the pipeline cleans up after itself as part of its own run (§4).

## 2. The monthly run, stage by stage

Four stages, one Step Functions execution, measured at **1h20m end to end** on
2026-12-18 (`fullchain-20261218-225433`).

| stage | measured | what it does | what it touches |
| :-- | --: | :-- | :-- |
| Ingest | 5 min | pulls NOAA, FEMA and Census into the S3 raw zone | S3 only |
| Provision | 13 min | snapshots the serving instance, restores the snapshot as a **new** build instance | creates one instance, one snapshot |
| Rebuild | 60 min | runs `db/rebuild.sh` against the build instance — the same script and the same SQL a laptop runs | the build instance only |
| Promote | 1.5 min | repoints the SSM pointer and the Lambda env, repoints the two DB alarms, deletes the outgoing instance, sweeps old snapshots | SSM, Lambda, CloudWatch, RDS |

**The site stays up throughout.** That is the whole point of the build-instance design, and
it is measured rather than assumed: during the 2026-12-18 run, 80 probes against the live
site returned **0 non-200s, 0.27s median, 1.33s worst**. The previous design rebuilt in
place and produced **100% edge errors for three separate hours** — see §6.

Verify runs inside the Rebuild stage. **A single `FAIL` row aborts the run**
(`db/rebuild.sh` exits 1) and the promotion never happens. `DRIFT` rows do not abort — they
are pinned vintage counts that are expected to move. The 2026-12-18 run reported
**140 PASS / 0 FAIL / 0 ERROR / 7 DRIFT**.

Those are *rows*, not assertions, and the difference matters when reading the log: the six
`db/verify/*.sql` files hold 84 result-emitting expressions, several of which are
`UNION ALL` blocks that emit one row per branch. `rebuild.sh` counts rows, because a row is
what fails.

## 3. When an alarm fires

All nine publish to `dip-pipeline-alerts`, which is one confirmed email address. The topic
name is narrower than its job — it predates the API alarms, and renaming it would force the
subscription to be confirmed again.

Thresholds come from the 2026-12-18 incident, so each one has a real observation behind it.

| alarm | fires at | healthy | first thing to check |
| :-- | :-- | :-- | :-- |
| `dip-edge-5xx` | 5xx rate > 5% for 10 min | 0% | is the origin up? `curl .../api/health` |
| `dip-api-5xx` | > 5 in 5 min | 0 | Lambda logs — `/aws/lambda/dip-api` |
| `dip-api-slow` | p99 > 5s for 10 min | ~270 ms median | the database panel on the dashboard |
| `dip-api-lambda-errors` | > 3 in 5 min | 0 | the exception in the Lambda log |
| `dip-api-lambda-throttled` | any | 0 always | account concurrency quota is **10**; this means you hit it |
| `dip-db-storage-low` | < 3 GB free | ~13.7 GB free | did a run leave an extra instance behind? |
| `dip-db-saturated` | disk queue > 8 for 15 min | 0.66 | is something rebuilding against the *serving* instance? |
| `dip-pipeline-failed` | any | 0 | §4 |
| `dip-pipeline-timed-out` | any | 0 | §4 |

### `dip-db-saturated` deserves a note

This is the metric that described the outage while CPU looked unremarkable at 61%. If it
fires, the question to ask is **which instance is busy** — the dashboard's RDS panels use
`SEARCH()` and show every instance at once, so during a run you see two lines. A busy
*build* instance is the system working correctly. A busy *serving* instance is not.

### The alarms that follow the instance

`dip-db-storage-low` and `dip-db-saturated` are pinned to a `DBInstanceIdentifier`, and that
identifier changes every month. Terraform creates them and owns their thresholds; the
Promote stage moves them onto the new instance by reading the live alarm back and re-putting
it with one field replaced (`repoint_alarms` in `pipeline/promote-instance.sh`).

**This is worth checking after a run**, because the failure is silent: an alarm on a deleted
instance does not error, it sits in `INSUFFICIENT_DATA` looking calm.

```
aws cloudwatch describe-alarms --alarm-names dip-db-saturated \
  --query "MetricAlarms[0].Dimensions[?Name=='DBInstanceIdentifier'].Value | [0]" --output text
aws ssm get-parameter --name /dip/db/serving-host --query Parameter.Value --output text
```

The first should be the hostname's leading label in the second.

## 4. When the monthly run fails

A failed run **does not promote**, by construction — Promote is the last stage and only
runs after Verify passes. The serving database is untouched, and the site is still serving
last month's data.

1. **Find the execution.** `aws stepfunctions list-executions --state-machine-arn ... --status-filter FAILED`
2. **Read the stage that failed.** Container logs are in `/aws/ecs/dip-pipeline`; the state
   machine's own history is in `/aws/states/dip-pipeline`.
3. **Check what it left behind.** A failed run should clean up after itself —
   `cleanup-build-instance.sh` deletes the build instance *and* its rollback snapshot on the
   failure path. Confirm:

```
aws rds describe-db-instances --query "DBInstances[].DBInstanceIdentifier" --output text
```

One instance is correct. Two means cleanup did not run, and the second one is **billing at
about $14/month** until it is removed (§cost).

4. **Re-run when fixed.** There is no partial resume — start a fresh execution. The run is
   idempotent: it builds into a new instance from a fresh snapshot every time.

## 5. Rolling back a promotion

The Provision stage snapshots the serving database *before* anything changes, and that
snapshot is kept as the rollback point (`dip-rollback-<stamp>`, retention 1). Restoring it
takes **about 15 minutes**, and — this is the part that matters — **the site keeps serving
the whole time**. The restore happens alongside the live instance; nothing is down until
the pointer moves.

```
aws rds restore-db-instance-from-db-snapshot \
  --db-instance-identifier dip-pg-rollback \
  --db-snapshot-identifier <the newest dip-rollback-* snapshot> \
  --db-instance-class db.t4g.micro --publicly-accessible --no-multi-az
pipeline/promote-instance.sh <its endpoint> --yes
```

So the 15 minutes is **time to remedy, not downtime** — the distinction that makes one
instance plus a snapshot an adequate substitute for keeping two instances running.

## 6. The incident this system is shaped by

On 2026-12-18 the rebuild ran **in place** on the serving instance. Recorded:

| metric | during | healthy |
| :-- | --: | --: |
| CloudFront 5xx rate | **100%**, three separate hours | 0 |
| API Gateway 5xx | 64 / hour | 0 |
| API Gateway latency, max | 30,002 ms — the integration timeout | ~270 ms median |
| Lambda errors | 13 / hour | 0 |
| Lambda duration, average | 11,277 ms | sub-second |
| RDS disk queue | 23.47 | 0.66 |
| RDS write latency | 1.63 s | 0.03 s |

Three things came out of it: the build-instance design (§2), the alarm thresholds (§3), and
a 15s `statement_timeout`, because a request that hangs for 30s also holds one of **79**
connections for 30s.

## 7. Deploying a change

Pushing to `main` is the deploy. `deploy.yml` decides what to ship by diffing the push
against `github.event.before` and echoing the file list into the log.

| you changed | what ships automatically | what does not |
| :-- | :-- | :-- |
| `backend/` | new image → `lambda:UpdateFunctionCode` → smoke test → **all 40 tests against the deployed API** | — |
| `frontend/` | `aws s3 sync` → CloudFront invalidation of `/index.html` | — |
| `pipeline/`, `db/` | image pushed to ECR | **it is not deployed** |
| `infrastructure/` | nothing | `terraform apply` is manual, always |

The pipeline image is deliberately a two-step deploy: bump `pipeline_image_tag` in
`infrastructure/deployed.auto.tfvars` and apply. **Pushing the image only puts it in ECR.**
The pipeline is the only component that can destroy data and it runs unattended, so it does
not get to change itself.

### Ordering, when a change spans both

If a Terraform change depends on something inside a new image — the TLS trust bundle at
`/opt/rds-ca.pem` is the standing example — **ship the image first, then apply**. The
reverse order points the live function at a file that does not exist yet, and it fails
closed.

## 8. Routine checks

Worth doing after each monthly run, and nowhere near often enough to automate:

```
terraform plan -detailed-exitcode          # 0 = reality matches the config
aws rds describe-db-instances --query 'length(DBInstances)'        # expect 1
aws rds describe-db-snapshots --snapshot-type manual --query 'length(DBSnapshots)'
aws cloudwatch describe-alarms --alarm-name-prefix dip- \
  --query 'MetricAlarms[?StateValue!=`OK`].AlarmName'              # expect empty
curl -s https://dkzfe4qh7ix68.cloudfront.net/api/health
```

A `terraform plan` that is not clean after a run means something moved that the config does
not know about — which is different from the two alarm dimensions and the two image tags,
all four of which are `ignore_changes` on purpose because the pipeline and CI own them.
