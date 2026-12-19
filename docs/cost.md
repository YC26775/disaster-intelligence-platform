# What It Costs

Measured against the deployed account, not estimated from a pricing page. Every unit rate
below is **divided out of the actual bill** — a published list price can be wrong for an
account, and this one has credits, a non-legacy free tier, and a region-specific rate card.

Figures are AWS account `000000000000`, `us-east-1`, as of 2026-12-20.

---

## 1. The bill so far

**$2.74.** That is the whole lifetime list-price spend of the project, 1–20 December 2026,
and it was fully covered by credits — net paid, $0.00.

That number is small for an uninteresting reason: the serving database has only existed
since 19 December. It is not a steady-state figure and should not be read as one. §2 is
the number that matters.

Two things make Cost Explorer awkward to read on this account, and both tripped me up
before the figures above were right:

- **Default queries net credits against usage** and return zero. The per-service view needs
  `RECORD_TYPE=Usage` to show list price at all.
- **It lags 24–48 hours**, so the newest resources are missing entirely. A query run on
  20 December returned nothing for RDS.

## 2. Steady state, projected

One monthly pipeline run, one serving instance, the current data volume.

| item | rate | quantity | per month |
| :-- | :-- | --: | --: |
| RDS `db.t4g.micro` | $0.0160 / hr | 730 hr | **$11.68** |
| Public IPv4 address | $0.0050 / hr | 730 hr | **$3.65** |
| RDS gp3 storage | $0.1150 / GB-mo | 20 GB | **$2.30** |
| Secrets Manager | $0.3900 / secret-mo | 1 secret | $0.39 |
| ECR image storage | ~$0.10 / GB-mo | 1.84 GB | ≤ $0.18 |
| Fargate, one run | $0.0324 / vCPU-hr + $0.0036 / GB-hr | 1.33 hr × (1 vCPU + 2 GB) | $0.05 |
| S3, all three buckets | $0.0230 / GB-mo | 0.65 GB | $0.02 |
| RDS backup storage | $0.0950 / GB-mo beyond free | **0 GB billed** | $0.00 |
| Lambda, API Gateway, CloudFront, Step Functions, CloudWatch | — | see §4 | $0.00 |
| | | | **≈ $18.27** |

**RDS and the public address it carries are 96% of it** ($17.63 of $18.27). Everything else
put together is under 65 cents. Any cost conversation about this system that is not about
the database is a rounding error.

The ECR line is the one soft number here: 20 days of billing came to $0.0022, which implies
far less than $0.10/GB-mo, but the images are only days old and that is too short a window
to divide out honestly. $0.18 is the ceiling at the current 1.84 GB.

## 3. The rates, divided out of the bill

Useful because they are this account's actual rates, with the denominators attached.

| usage type | Dec 1–20 cost | quantity | derived rate |
| :-- | --: | --: | :-- |
| `InstanceUsage:db.t4g.micro` | $1.3692 | 85.57 hr | $0.0160 / hr |
| `USE1-PublicIPv4:InUseAddress` | $0.4900 | 98.00 hr | $0.0050 / hr |
| `USE1-Fargate-ARM-vCPU-Hours` | $0.3602 | 11.13 hr | $0.0324 / vCPU-hr |
| `RDS:GP3-Storage` | $0.2645 | 2.30 GB-mo | $0.1150 / GB-mo |
| `DataTransfer-Regional-Bytes` | $0.1260 | 13.60 GB | $0.0093 / GB |
| `USE1-Fargate-ARM-GB-Hours` | $0.0792 | 22.25 GB-hr | $0.0036 / GB-hr |
| `USE1-AWSSecretsManager-Secrets` | $0.0429 | 0.11 secret-mo | $0.3900 / secret-mo |
| `USE1-ApiGatewayHttpRequest` | $0.0006 | 584 requests | $1.03 / million |

The Fargate and data-transfer quantities are inflated by development: 11.13 vCPU-hours is
many manual runs, not one. A single run is 1h20m.

## 4. What costs nothing, and why that is not luck

| service | why it is $0 |
| :-- | :-- |
| **CloudWatch alarms** | 9 of them; the first 10 are free. A tenth alarm starts a bill. |
| **CloudWatch dashboards** | 1; the first 3 are free. |
| **CloudWatch Logs** | 0.18 MB stored across all five groups, all with retention set (14 or 30 days). Retention is why this stays true. |
| **Lambda** | 1,587 GB-seconds in December against a 400,000 GB-second free allowance. |
| **CloudFront** | well inside the perpetual 1 TB / 10M-request allowance. |
| **Step Functions** | 11 state transitions in December; 4,000/month are free. Four stages × one run is 4. |
| **RDS backups** | the free allotment is 100% of provisioned storage — 20 GB — and `TotalBackupStorageBilled` reads **0.00 GB**. `pg_database_size` is 4.2 GB and `rollback_snapshots_kept` is 1, so there is real headroom here, not a near miss. |
| **NAT Gateway** | there isn't one. It would be ~$32/month, nearly tripling the bill. The Lambda sits in subnets with no default route because it only ever needs RDS. |
| **Interface VPC endpoints** | none. ~$7.20/month each. |
| **Load balancer** | none. API Gateway HTTP API bills per request instead, at 584 requests in December. |

The last three are the ones worth noticing. A conventional VPC layout for this shape of
application — private subnets, a NAT Gateway for egress, interface endpoints for the AWS
APIs — would cost **more than twice the entire current bill** and buy nothing this workload
uses.

## 5. Credits, and 2027-01-23

Credits have absorbed every dollar so far. **They expire 2027-01-23**, and this account has
no legacy 12-month free tier behind them — it was opened in 2026, after that programme
ended. So the bill does not taper: it goes from $0 to roughly its full value on that date.

At ~$18.27/month, the practical question on 2027-01-23 is whether an always-on database is
worth $18 a month for a dataset that changes once a month. Two honest answers:

- **Keep it.** It is a live portfolio system; a cold start is a bad demo.
- **Stop the instance between runs.** RDS auto-starts a stopped instance after **7 days**,
  so this is not a set-and-forget saving — it needs the pipeline to stop it again, and the
  site is down while it is stopped. Storage and the public IP keep billing regardless, so
  the saving is $11.68, not $18.27.

## 6. The one material saving available today

**Turn off `publicly_accessible` on the database: $3.65/month, 20% of the bill.**

The public address exists for exactly one consumer — direct `psql` from the operator's
laptop, allowed by a single `/32` in the security group. Everything automated is already
inside the VPC and resolves the endpoint privately:

| consumer | path to the database |
| :-- | :-- |
| `dip-api` Lambda | in-VPC, private IP |
| `dip-rebuild` Fargate task | in-VPC, security-group reference |
| operator laptop | **the public address** |

So the $3.65 buys hands-on access, and the cost of removing it is needing a bastion or an
SSM session to run a query by hand — including during the rollback in
[runbook.md](runbook.md) §5. That is a real tradeoff and not obviously worth 20%, which is
why it is written down here rather than already done.

## 7. What would change the number

| change | effect |
| :-- | :-- |
| a failed run leaving an instance behind | **+$14/month, silently**, until someone deletes it — see [runbook.md](runbook.md) §4 |
| raising `rollback_snapshots_kept` above 1 | free until total backup storage passes 20 GB, then $0.095/GB-mo |
| growing past 20 GB of data | storage scales at $0.115/GB-mo, and the backup free allotment rises with it |
| a 10th CloudWatch alarm | leaves the free tier |
| moving off `db.t4g.micro` | the dominant line item; everything else is noise |

### Burst credits are a time cost, not a money cost

`CPUCreditBalance` sits at **0 for the entire rebuild**, which is most of why the rebuild
takes an hour — the instance spends it throttled to baseline. It is tempting to read that
as a hidden charge. It is not: `CPUSurplusCreditsCharged` is **0.00**, because the instance
is in standard mode and throttles rather than billing. The cost of a drained credit balance
is paid in minutes.
