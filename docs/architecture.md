# Disaster Intelligence Platform — Final Architecture

The architecture below is **deployed and running**, not proposed. Its guiding principle
throughout: **fit the mechanism to the workload, not to fashion.** Where the original scope
oversold the system ("event-driven," "distributed big-data," "microservices," a Redis read
cache), the right-sized choice turned out to be both cheaper and more defensible.

Building it applied that principle a second time, to this document's own answers: Glue and
Spark went the same way the Redis cache did, and for the same reason. §"What changed
between the design and the build" is the honest list. Operating it is
[runbook.md](runbook.md); what it costs is [cost.md](cost.md).

---

## Architecture diagram (Mermaid)

```mermaid
flowchart TD
    subgraph SRC["Sources — batch, pull-based"]
        NOAA["NOAA Storm Events<br/>31 annual CSVs · 1996+<br/>names DISCOVERED, never constructed:<br/>re-issue stamps change"]
        FEMA["FEMA OpenFEMA<br/>3 files · each a FULL snapshot"]
        CENSUS["US Census PEP<br/>11 files · closed vintages never reissued"]
        NWS["NWS zone shapefiles<br/>zone to county bridge"]
    end

    SCHED["EventBridge Scheduler<br/>cron(0 7 3 * ? *) — 07:00 UTC, 3rd of the month"]
    SCHED --> SFN

    subgraph SFN["Step Functions · dip-pipeline — 4 stages, ~1h20m"]
        direction TB
        S1["1 · INGEST — Lambda dip-ingest<br/>zip · python3.13 · 900s · OUTSIDE the VPC<br/>conditional GET on ETag + Last-Modified<br/>last run: 3 written, 43 unchanged"]
        S2["2 · PROVISION — Fargate ~13 min<br/>snapshot the serving instance,<br/>restore it as a NEW build instance<br/>the snapshot is kept as the rollback point"]
        S3["3 · REBUILD — Fargate ~60 min<br/>runs db/rebuild.sh — THE SAME SCRIPT<br/>a laptop runs — against the build instance<br/>migrations · seeds · load · rollup · VERIFY"]
        S4["4 · PROMOTE — Fargate ~90s<br/>SSM pointer, Lambda env, DB alarms,<br/>delete outgoing instance, sweep snapshots"]
        S1 --> S2 --> S3 --> S4
    end

    NOAA --> S1
    FEMA --> S1
    CENSUS --> S1
    NWS --> S1

    S1 --> RAW
    subgraph LAKE["S3 · dip-lake"]
        RAW["raw/&lt;source&gt;/year=NNNN/...<br/>verbatim · gzip · versioned<br/>STANDARD_IA after 30 days"]
        MAN["raw/_manifests/YYYY/MM/run-&lt;ts&gt;.json.gz<br/>THE ingest ledger: what was fetched, when,<br/>written vs unchanged, per source"]
    end
    S1 --> MAN

    S2 -.->|"restore from snapshot"| BUILD
    S3 -->|"COPY from s3 + SQL"| BUILD

    subgraph RDS["RDS PostgreSQL 16 · one instance at a time"]
        SERVE[("SERVING instance<br/>db.t4g.micro · 20 GB gp3<br/>tag dip:role=serving")]
        BUILD[("BUILD instance<br/>created per run, promoted or destroyed<br/>tag dip:role=build")]
    end
    S2 -.->|"snapshot"| SERVE
    S4 ==>|"build becomes serving"| SERVE

    S4 --> PTR["SSM Parameter Store<br/>/dip/db/serving-host<br/>the ONLY place the live endpoint lives"]
    PTR --> API
    SEC["Secrets Manager<br/>dip/db/master"] --> API
    SEC --> SFN

    subgraph READ["Read path"]
        API["Lambda dip-api<br/>container · arm64 · 512 MB · 30s<br/>pool max 1 · verify-full TLS<br/>statement_timeout 15s"]
        AGW["API Gateway HTTP API"]
        CF["CloudFront<br/>2 origins, 2 CloudFront Functions:<br/>dip-spa-router · dip-api-strip-prefix"]
        WEB["S3 dip-web — React + Leaflet<br/>private, reached only via OAC"]
    end
    SERVE --> API --> AGW --> CF
    WEB --> CF
    CF --> USER(["Browser"])

    subgraph OBS["Observability"]
        CW["9 CloudWatch alarms + 1 dashboard<br/>thresholds calibrated on the 2026-12-18 incident"]
        SNS["SNS dip-pipeline-alerts<br/>one confirmed email"]
        CW --> SNS
    end
    SFN -->|"Catch, then Cleanup, then Alert"| SNS
    SERVE -.-> CW
    API -.-> CW
    CF -.-> CW

    subgraph CICD["CI/CD — GitHub Actions, OIDC, no static keys"]
        PR["pull request<br/>pytest -m nodb · vitest build · shellcheck<br/>terraform plan via dip-gha-plan (read-only)"]
        MAIN["push to main<br/>build arm64 -> ECR -> UpdateFunctionCode<br/>-> 40 tests AGAINST the deployed API<br/>via dip-gha-deploy"]
    end
    MAIN --> ECR["ECR · dip-api, dip-pipeline"]
    ECR --> API
    ECR --> SFN
```

> **Terraform applies are never automated.** CI plans on pull requests and deploys
> application code on `main`; infrastructure changes are a deliberate local `apply`. The
> pipeline image is the same: CI pushes it to ECR, but moving the task definition onto it
> means editing `deployed.auto.tfvars`. The pipeline is the only component that can destroy
> data, so it does not get to change itself.

## Architecture diagram (ASCII fallback)

```
  SOURCES (pull-based; there is no event to subscribe to)
  NOAA 31 CSVs · FEMA 3 full snapshots · Census 11 files · NWS zones
                                  │
       EventBridge Scheduler — cron(0 7 3 * ? *), 07:00 UTC monthly
                                  │
                                  ▼
  ╔═══════════════ STEP FUNCTIONS · dip-pipeline ════════════════════╗
  ║                                                                   ║
  ║  1 INGEST ── Lambda dip-ingest (zip, 900s, OUTSIDE the VPC)       ║
  ║     conditional GET on ETag/Last-Modified; streams to S3          ║
  ║            │                                                      ║
  ║            ├──▶ s3://dip-lake/raw/<source>/year=NNNN/*.gz         ║
  ║            └──▶ s3://dip-lake/raw/_manifests/YYYY/MM/run-*.json.gz║
  ║                 (the ingest ledger: fetched vs unchanged)         ║
  ║            │                                                      ║
  ║  2 PROVISION ── Fargate, ~13 min                                  ║
  ║     snapshot SERVING ──▶ restore as a NEW BUILD instance          ║
  ║     the snapshot is KEPT: it is the rollback point                ║
  ║            │                                                      ║
  ║  3 REBUILD ── Fargate, ~60 min, on the BUILD instance only        ║
  ║     runs db/rebuild.sh — the same script a laptop runs            ║
  ║     migrations → seeds → load → rollup → VERIFY (gate)            ║
  ║     a single FAIL row exits non-zero and nothing is promoted      ║
  ║            │                                                      ║
  ║  4 PROMOTE ── Fargate, ~90 s                                      ║
  ║     SSM pointer → Lambda env → repoint DB alarms →                ║
  ║     delete the outgoing instance → sweep old snapshots            ║
  ║                                                                   ║
  ║  on failure: Cleanup (Fargate) → Alert (SNS) → Fail               ║
  ╚═══════════════════════════════════════════════════════════════════╝
                                  │
            ┌─────────────────────┴──────────────────────┐
            │  RDS PostgreSQL 16 — ONE instance at a time │
            │  db.t4g.micro · 20 GB gp3 · rds.force_ssl=1 │
            │  build instance is promoted, not copied     │
            └─────────────────────┬──────────────────────┘
                                  │ endpoint published to
                                  ▼
                    SSM /dip/db/serving-host
                    (the only place the live endpoint lives;
                     NOT a CNAME — so TLS can be verify-full)
                                  │
                                  ▼
             Lambda dip-api (container, arm64, pool max 1,
             verify-full TLS, statement_timeout 15s)
                                  │
                        API Gateway HTTP API
                                  │
                   CloudFront ─── /api/*  → API Gateway
                              └── /*      → S3 dip-web (OAC, private)
                                  │        + 2 CloudFront Functions
                                  ▼
                         Browser (React + Leaflet)

  OBSERVABILITY     9 alarms + 1 dashboard → SNS → one confirmed email
  CI/CD             GitHub Actions via OIDC; two roles, no static keys
                    PR: tests + read-only terraform plan
                    main: build → ECR → UpdateFunctionCode → 40 tests
                          against the DEPLOYED API
  NOT AUTOMATED     terraform apply, and promoting the pipeline image
```

## What is deployed

**All of it.** The AWS envelope described above is running in a single AWS account,
`us-east-1`, managed by Terraform, since December 2026. The first full unattended run
(`fullchain-20261218-225433`) took 1h20m and promoted 394,984 county-year summary rows with
the site serving 200s throughout.

Read back from the serving database: 1,842,546 NOAA storm events, 5,299 FEMA disasters,
$135.6bn in county-attributable public-assistance obligations, 96,610 Census rows across
3,247 counties, and a verify gate that reported **140 PASS / 0 FAIL / 0 ERROR / 7 DRIFT**.

> An earlier draft of this line said $283.7bn. That figure is not reproducible from any
> column: county-grain obligations total $135.6bn, state-grain $150.8bn, and the two are
> not nested — the state table is *lower* than the county table for 1,312 of the 1,633
> disasters in both, so they are different program scopes and adding them is wrong. The
> county figure is the one the API serves.

### What changed between the design and the build

This document described a target architecture before any of it existed. Several of those
choices did not survive contact with the workload, and the diagrams above are the deployed
system, not the plan. The differences are worth stating plainly rather than quietly
editing out:

| designed | built | why it changed |
| :-- | :-- | :-- |
| **AWS Glue (Spark)** for raw→curated | **SQL on Fargate**, one container running `db/rebuild.sh` | the transform is joins and aggregates over a few GB. Spark's distribution buys nothing at this size, and Glue would have meant maintaining a second implementation of logic that already existed as tested SQL. |
| separate **Aggregate (Spark)** stage | the same container, the same SQL run | it reads all facts, but "all facts" is one Postgres instance. |
| **S3 curated zone (Parquet) as source of truth** | **Postgres is the source of truth**; S3 holds `raw/` only | a curated lake earns its keep when several consumers read it. There is one consumer. |
| **Migration** and **Verify** as their own Step Functions states | both inside the Rebuild stage | they are steps of `rebuild.sh`, and splitting them would have meant three containers passing a database between them for no gain in observability. |
| **S3 rejects/ and quarantine/ zones** | `etl.reject_rows` and `etl.unattributed` **tables** | the rejects are queryable rows that the verify suite asserts against; in S3 they would be files nothing reads. The two grains survive — see `database_design.md`. |
| raw partitioned by **ingest timestamp** | raw partitioned by **`<source>/year=NNNN`**, with a per-run manifest at `raw/_manifests/` | the manifest is the ingest ledger, which is what timestamp partitioning was for; partitioning the data that way too would have made replay-by-year awkward for no benefit. |
| Step Functions triggered by **S3 object-created** | Scheduler invokes the **state machine directly** | the ingest stage is a step of the pipeline, not a separate system to chain from. One trigger, one execution, one thing to watch. |
| **Intelligent-Tiering / delayed Glacier** | **STANDARD_IA after 30 days** | 0.65 GB. The tiering decision is a rounding error either way; IA is the simpler rule. |
| **Aurora Serverless v2 + Data API** (recommended) | **RDS `db.t4g.micro`** | see §"The decision that was open". |
| **in-process reference cache** in the API | not built | warm p99 is ~0.23s without it. Unbuilt, not rejected. |
| **cache versioning + endpoint warming** as the pipeline's last step | not built; promotion does not invalidate CloudFront | `/api/*` is not edge-cached, so there is nothing to invalidate. If it ever is, this becomes necessary. |
| **reserved concurrency** below `max_connections` | not set — the account's total Lambda quota is **10** | the cap exists, it just is not ours to set. `DIP_POOL_MAX=1` does the same job and survives a quota increase. |

Two things in the original were **added rather than changed**, and are the parts that
matter most operationally: the **blue/green instance promotion** (nothing in the design
anticipated that rebuilding in place would take the site down — see
[runbook.md](runbook.md) §6), and the **CI/CD and observability layer**, which did not
exist in the design at all.

## Every AWS service, and why it is here

**Forty distinct Terraform resource types across sixteen services**, every one of them in
`infrastructure/`. Grouped below by what they are for, with the reason each is present
rather than absent — the absences are as deliberate as the presences, and §"What costs
nothing" in [cost.md](cost.md) covers the three that save the most money.

| | |
| :-- | :-- |
| **Pipeline** | EventBridge Scheduler · Step Functions · ECS/Fargate · Lambda · S3 |
| **Serving** | RDS · Lambda · API Gateway · CloudFront (+ Functions, OAC) · S3 |
| **State, secrets, identity** | SSM Parameter Store · Secrets Manager · IAM (+ OIDC) · ECR |
| **Operations** | CloudWatch (alarms, dashboard, logs) · SNS · Budgets · VPC |

### Pipeline

| service | what it does here | why not something else |
| :-- | :-- | :-- |
| **EventBridge Scheduler** | one cron rule, `cron(0 7 3 * ? *)`, target = the state machine | the sources are pull-based, so the trigger is honestly a clock. Scheduler rather than an EventBridge rule: it is the service meant for schedules and supports a one-shot target with no bus. |
| **Step Functions** | owns ordering, retries, timeouts and the failure path for 4 stages | the alternative is sequencing in a shell script, which gives no per-stage timeout, no catch, and nothing to look at when it fails at 03:00. |
| **ECS on Fargate** | runs the rebuild container; 1 vCPU / 2 GB, ARM64 | the rebuild takes 60 minutes, so Lambda's 15-minute ceiling rules it out. Fargate because there is no cluster worth managing for 80 minutes a month. |
| **Lambda** (`dip-ingest`) | mirrors four upstream sources into S3; zip, python3.13, 900s, **outside the VPC** | its dependencies are `urllib` and `boto3`, both in the managed runtime, so a zip is smaller and colder-starts faster than a container. Outside the VPC because it needs the internet and has no business near the database. |
| **S3** (`dip-lake`) | the raw zone and the run manifests | the replay ledger. Everything downstream is reproducible from it. |

### Serving

| service | what it does here | why not something else |
| :-- | :-- | :-- |
| **RDS PostgreSQL 16** | the serving database, one `db.t4g.micro` at a time | see the decision section below. |
| **Lambda** (`dip-api`) | the read API, a container on arm64 | a container because `psycopg[binary]` ships a compiled libpq that must match the runtime; building that as a zip layer means building it in a container anyway. |
| **API Gateway (HTTP API)** | fronts the function | HTTP API, not REST API: ~1/3 the price and this API needs none of REST's extras. Not an ALB, which bills by the hour whether or not anyone visits. |
| **CloudFront** | one distribution, two origins — `/api/*` to API Gateway, everything else to S3 | it is also the only public entry point: the web bucket is private and reachable only through OAC. |
| **CloudFront Functions** | `dip-spa-router` rewrites deep links to `/index.html`; `dip-api-strip-prefix` removes `/api` before the origin sees it | viewer-request rewrites measured in microseconds. Lambda@Edge would be the heavyweight answer to a two-line problem. |
| **S3** (`dip-web`) | the built React bundle | private; no website endpoint, no public bucket policy. |

### State, secrets, identity

| service | what it does here | why not something else |
| :-- | :-- | :-- |
| **SSM Parameter Store** | `/dip/db/serving-host` — the single place the live endpoint is written, plus two build-time pointers | deliberately **not** a Route 53 CNAME: the RDS certificate covers the real endpoint, and an alias would have made `sslmode=verify-full` impossible. Parameter Store is free at this volume; Secrets Manager would be $0.40/month for a non-secret. |
| **Secrets Manager** | `dip/db/master`, resolved by the ECS agent and never present in a task definition, in Terraform state for the task, or in the console | the password is the one value that must not appear in Step Functions execution history, which is logged. |
| **IAM + OIDC provider** | 8 roles; GitHub Actions federates in with no static keys | two separate CI roles — `dip-gha-plan` is read-only and trusted from any branch, `dip-gha-deploy` can write and is trusted only from `refs/heads/main`. |
| **ECR** | two repositories, `dip-api` and `dip-pipeline`, lifecycle-capped | images are built by CI on native arm64 runners. |

### Operations

| service | what it does here | why not something else |
| :-- | :-- | :-- |
| **CloudWatch Alarms** | 9, calibrated against a real incident | 9 of 10 free. The tenth starts a bill, which is itself a useful constraint on alarm sprawl. |
| **CloudWatch Dashboard** | 1; RDS panels use `SEARCH()` so they follow the instance across a promotion with no apply | a pinned identifier would go blank every month. |
| **CloudWatch Logs** | 5 groups, every one with explicit retention (14 or 30 days) | retention is why the logs line is $0.00 and stays that way. |
| **SNS** | `dip-pipeline-alerts`, one confirmed email | the name is narrower than its job — it predates the API alarms, and renaming it would force the subscription to be confirmed again. |
| **AWS Budgets** | two: `dip-gross-monthly` and `dip-net-payable` | gross catches a runaway before credits hide it; net catches what will actually be charged. One without the other is blind in one eye. |
| **VPC** | the default VPC's subnets, three security groups, no NAT Gateway, no interface endpoints | the API Lambda sits in subnets with no default route because it only ever needs RDS. A NAT Gateway would be ~$32/month — nearly triple the entire bill — for egress nothing needs. |

### The network, rule by rule

Three security groups, five rules. Everything unlisted is denied, and security groups have
no deny rules to write — an unmatched packet simply never arrives.

| group | dir | port | source / destination | why |
| :-- | :-- | :-- | :-- | :-- |
| `dip-db` | in | 5432 | one operator `/32` | A single address, for psql and the verify suites. Set through `var.db_allowed_cidr` and never written into the repo. A home ISP address is dynamic, so when it changes psql *hangs* rather than refusing: the packet is dropped, not rejected. |
| `dip-db` | in | 5432 | `sg-dip-lambda` | The read API. Referencing a group rather than a CIDR is what lets the function have no fixed address and still be the only other thing that can connect. |
| `dip-db` | in | 5432 | `sg-dip-pipeline` | The rebuild task. It needs the serving instance to snapshot it and the build instance to load it, and both carry this group. |
| `dip-db` | out | — | *none* | No egress rule at all. Terraform grants none by default, unlike the console, and a database that initiates nothing outbound needs none. |
| `dip-lambda` | out | 5432 | `sg-dip-db` | The function's only destination. Narrowing egress to one group is what makes "no NAT needed" structural rather than incidental. |
| `dip-pipeline` | out | all | `0.0.0.0/0` | The rebuild task pulls its image, reads S3 and calls the RDS and SSM APIs, so unlike the function it genuinely needs the internet. It runs in a public subnet under a task-scoped role, for about 80 minutes a month. |

The asymmetry is the point. The API function is locked to a single destination port on a
single group, which is what lets the VPC have no NAT Gateway at all. The pipeline task is
the one component that needs general egress, and it is also the one component that exists
for roughly 0.2% of the month.

> The operator rule is the only internet-facing path into the database and the only one a
> person uses. It can be removed entirely whenever nobody is loading data by hand; the
> pipeline and the API both reach the database by security-group reference, not by address.

## Inside the database — the three schemas

"Raw" names two different things, and the collision causes real confusion, so be explicit
about which one is meant:

| | **S3 RAW zone** | **`raw.*` landing schema** |
| :-- | :-- | :-- |
| holds | the source **files** | typed **rows** |
| vintages | **all of them, forever** | the current best only |
| grows | unbounded | stays ~1.8M |
| time axis | ingest date | none |
| job | the time machine (replay) | give SQL something to read |

The landing schema is not redundant with the lake. It earns its place three ways: it is the
**type boundary** (in a CSV, `damage_property` is still the string `"2.5K"`); it is the
**duplicate detector** (`event_id` carries a unique index, so a reissued file containing a
row twice fails loudly instead of silently double-counting); and it is the **denominator**
every reconciliation is measured against — `raw = curated + reject_rows` has nothing to
compare to without it.

This used to say that in the cloud the `raw.*` role is played by the S3 raw zone read
directly by a Glue job, so the serving Postgres holds only `public.*` and `etl.*`. That is
not what was built: the Rebuild stage runs `rebuild.sh`, which `COPY`s the S3 files into
`raw.*` on the build instance, so **all three schemas exist in the deployed database
exactly as they do locally**. The diagram below is therefore the cloud database too, not
only the laptop one.

```mermaid
flowchart LR
    subgraph FILES["Source files"]
        F1["StormEvents_details_dYYYY_cYYYYMMDD.csv<br/>31 years · a year is REISSUED under<br/>a later c-stamp, old file kept"]
        F2["FEMA · 3 CSVs, each a FULL snapshot"]
        F3["Census PEP · 11 files, 5 vintages"]
        F4["bpNNDDYY.dbx · NWS zone↔county"]
    end

    subgraph LAND["raw.* — LANDING schema · typed, nothing cleaned"]
        R1["raw.storm_events<br/>UNIQUE event_id · idx year<br/>DELETE WHERE year=$yr, then COPY<br/>= dynamic partition overwrite"]
        R2["raw.fema_declarations<br/>raw.fema_disaster_summaries<br/>raw.fema_pa_projects<br/>TRUNCATE + COPY — full snapshots"]
        R3["raw.nws_zone_county"]
        R4["staging_* · UNLOGGED<br/>Census only · dropped after load"]
    end

    subgraph PUB["public.* — CURATED schema"]
        P1["storm_event<br/>ON CONFLICT (eventid) DO UPDATE"]
        P2["storm_event_county — BRIDGE<br/>allocation sums to 1.0 per event<br/>CASCADEs from storm_event"]
        P3["femadisaster · femadisastercost<br/>femacountydesignation · femaareadesignation"]
        P4["county · state · countydemographic"]
        P5["county_year_summary<br/>rollup at county×year grain"]
    end

    subgraph QUAR["etl.* — QUARANTINE schema · two grains"]
        Q1["etl.reject_rows<br/>did NOT load · absent from public"]
        Q2["etl.unattributed<br/>DID load · one attribute NULL"]
    end

    F1 --> R1
    F2 --> R2
    F3 --> R4
    F4 --> R3

    R1 ==>|"noaa_01_facts.sql"| P1
    R1 -. "UNMAPPED_FIPS<br/>NAME_CODE_MISMATCH" .-> Q1
    R1 -. "UNPARSEABLE_DAMAGE" .-> Q2
    P1 ==>|"noaa_02_zone_bridge.sql"| P2
    R3 --> P2
    P1 -. "ZONE_UNMAPPED<br/>ZONE_NAME_MISMATCH" .-> Q2
    R2 ==>|"fema_01/03"| P3
    R2 -. parse failures .-> Q1
    R4 ==>|"census_01..03b"| P4
    P2 --> P5
    P3 --> P5
    P4 --> P5

    INV>"MEASURED, not enforced:<br/>storm_event ⊆ raw.storm_events<br/>verify test 1d · 0 orphans, every run"]
    R1 --- INV
    P1 --- INV
```

Three things in that picture are worth saying out loud:

- **The bridge is fed from `public.storm_event`, not from raw.** `noaa_02_zone_bridge.sql`
  reads the already-curated events, which is why a county allocation can never exist for an
  event that failed to load.
- **The two quarantine tables sit at different grains**, and the arrows show it: a failure
  routed from `raw.storm_events` means the row never became an event, while one routed from
  `public.storm_event` means the event exists and is missing a facet.
- **`storm_event` and `raw.storm_events` must agree exactly on `eventid`.** Not approximately,
  and not "the totals add up" — set equality. The next section is about why that needs
  enforcing rather than assuming.

---

## Deletes: the direction an upsert cannot express

A NOAA year reissue brings three change types in one file: inserts, updates, and **deletes** —
an event could be withdrawn after being reclassified, merged into another episode, or found
spurious. `ON CONFLICT (eventid) DO UPDATE` handles the first two and **silently ignores the
third**, because it only ever visits eventids present in the incoming file. Two out of three,
no error, no warning.

So the layers do not all behave the same way:

| layer | mechanism | a withdrawn event would be |
| :-- | :-- | :-- |
| `raw.storm_events` | `DELETE WHERE year = $yr` + `COPY` | **gone** ✅ |
| `storm_event_county` | `DELETE WHERE allocationmethod='equal'` + rebuild | **gone** ✅ (rebuilt wholesale) |
| `storm_event` | upsert only | **left behind** ❌ |

An orphan in `storm_event` has no raw backing and is invisible to a totals check, because
`raw = curated + reject_rows` compares **counts** — one withdrawn row left behind is masked by
one newly loaded row while the rows themselves are wrong.

**The decision: measure it, do not fix it yet.** The fix is an anti-join delete, about two
lines. It is deliberately **not** in the loader, because there is no evidence the problem
exists. The archive ships one file per year, so there is no second vintage of a year to diff
against, and the orphan count measures **0**. Writing a fix for an unobserved failure buys
nothing and has to be reasoned about forever afterwards. So `verify/noaa.sql` **test 1d**
measures `curated_events_not_in_raw` on every run instead. If NOAA ever does withdraw an
event, that test fails loudly and the fix gets written with evidence in hand. Detect first;
fix when the problem is real.

**The adjacent case, which IS already covered.** A reissue is far more likely to *change* an
event than to withdraw it — and if it changes `cz_name` or `cz_fips` enough that the loader's
verdict flips to `unmapped`, the event stays in `raw.storm_events` while the stale curated row
survives and the event *also* lands in `etl.reject_rows`. An anti-join delete would not catch
that either, since the event is still in raw. **Verify test 1b** does: it asserts that nothing
in `reject_rows` is present in `storm_event`, and it fails the build. Measured directly —
injecting that exact state produces `rejected_yet_loaded = 1 | FAIL`.

So the honest summary of this layer: the likely reissue failure is **caught**, the unlikely one
is **measured**, and neither is auto-repaired.

**One thing found while deciding this, worth keeping.** A year-scoped delete — restrict the
cleanup to the years just refreshed — cannot be written correctly, and the reason is a genuine
data defect: `raw.year` is the year of the **file**, not of the event. Eight events dated
January 1996 ship inside the **1997** file (eventids 5585735–5586840, `begin_yearmonth`
199601), so "years present in raw" and "years present in curated" are not the same set of
rows. Any future fix here has to be unscoped, and an unscoped delete is only safe when raw is
**complete** — which is a precondition worth asserting at the time, not assuming.

---

## `rebuild.sh` ↔ the cloud architecture

This section used to say that `rebuild.sh` is "the local stand-in for the whole
orchestration layer" and that **"Nothing runs rebuild.sh in AWS."** The deployed system
inverted that sentence: the Rebuild stage runs `db/rebuild.sh`, unmodified, with
`DIP_TARGET=direct` pointing it at RDS instead of the compose container.

That is not a shortcut taken under time pressure. It is the single most valuable property
the pipeline has, because it means the 84 verify expressions keep their meaning in the
cloud. A reimplementation in PySpark would have had to re-earn every assertion, and the
ones that matter are precisely the ones that are hard to re-derive — the FIPS crosswalk,
the zone-to-county `1/N` allocation, `NULL` kept distinct from `0`.

| `rebuild.sh` stage | where it runs in AWS | |
| :-- | :-- | :-- |
| `TRUNCATE` + `COPY` of `raw.*` | **Rebuild stage**, reading from S3 over `aws s3 cp` | the Ingest stage put the files there; this stage loads them |
| `migrations/000–012` | **Rebuild stage** | ordered and idempotent, as they always were |
| `seeds/001–005` | **Rebuild stage** | versioned with the schema, not the data |
| `load/*.sql` | **Rebuild stage** | this is the raw→curated transform. It was going to be Glue |
| `load/rollup_01_county_year.sql` | **Rebuild stage** | it reads all facts; all facts are one instance |
| `verify/*.sql` | **Rebuild stage — still a gate** | a FAIL row exits non-zero, the stage fails, and Promote never runs |
| the script's own sequencing | **still the script's own sequencing** | Step Functions sequences the four *stages*, not the steps inside the rebuild |

So the real chain is: **Scheduler → Step Functions → (Ingest Lambda → S3) → Provision →
Rebuild (`rebuild.sh` on an isolated instance) → Promote.** Step Functions owns what it is
actually good at — retries, per-stage timeouts, and the failure path — and does not own the
ordering of SQL files, which a shell script already does correctly.

> **The design constraint this imposes, restated.** Every stage is a SQL file that is
> idempotent and order-independent given its inputs. That was written because re-running
> the loader had to be safe, not for the cloud. It is why the cloud version turned out to
> be a *deployment* change rather than a rewrite — and, unexpectedly, why the cloud version
> is the local version.

---

## Key decisions, by layer

| Layer | Decision | Why (the one-line defense) |
|---|---|---|
| **1 · Ingestion** | Schedule-*initiated*, event-*chained*. Cron pulls; every stage after is triggered by an S3 object landing, orchestrated by Step Functions. | Sources are pull-based — there's no event to subscribe to — so the trigger is honestly a clock, but the pipeline downstream is genuinely event-driven and decoupled. |
| **1 · Ingestion** | Split backfill (one-shot in-cloud bulk job) from incremental (Lambda) — for **NOAA and Census only**. | Reprocessing decades via per-object events causes a thundering herd; backfill is one coordinated job, increments are one-file-one-run. FEMA is exempt because OpenFEMA republishes every file complete, so its incremental pull already *is* a full reload. |
| **1 · Ingestion** | Floor NOAA at **1996**; optionally quarantine legacy in an excluded partition. | 1996 is NOAA's own taxonomy-standardization boundary; mixing eras manufactures fake trends and corrupts the headline analytics. |
| **1 · Ingestion** | Idempotent upsert on each source's natural key — NOAA `EVENT_ID`, FEMA `disasterNumber` (+ designated area), PA `gmProjectId`. | NOAA reissues corrected files and backfill/incremental overlap; append-only would double-count damage. Implemented as `ON CONFLICT … DO UPDATE` in the curated loaders, and as `TRUNCATE` + `COPY` in the raw layer where the source ships a full snapshot. |
| **2 · Raw lake** | ~~Partition raw by **ingest timestamp**~~ — **built as `<source>/year=NNNN` plus a run manifest.** Immutable, append-only and gzipped as designed; the manifest at `raw/_manifests/` is what carries the "what arrived when" record. | Raw is a replay ledger of "what the source sent, when"; event-date partitioning would let corrections overwrite the audit record. |
| **2 · Raw lake** | ~~Quarantine as a **top-level** prefix~~ — **not built.** The reasoning still holds, so if file-grain quarantine is ever added it goes here, outside `raw/`. | A reprocess glob over `raw/**` would re-ingest quarantined files forever — an infinite loop. This is the *file*-grain quarantine: a truncated gzip or an HTML error page served instead of a CSV never enters RAW, because RAW's value is that replaying it reproduces the database. |
| **2 · Raw lake** | ~~Intelligent-Tiering / delayed Glacier~~ — **built as STANDARD_IA at 30 days.** At 0.65 GB the choice is a rounding error; IA is the simpler rule. | Raw's whole value is fast replay; deep-archiving it defeats the purpose. Catalog *curated*, never raw. |
| **3 · ETL** | ETL is a **deterministic, idempotent, pure function** raw→curated. | It's what makes the replayable raw zone worth having; no wall-clock, no hidden state. |
| **3 · ETL** | ~~**Glue, which *is* Spark.**~~ **Superseded — built as SQL on Fargate.** The reasoning below is sound and the conclusion was still wrong: it argued Glue over EMR, when the real question was Spark over SQL at all. At a few GB, it is SQL. "Glue / Spark" in the diagrams is one service, not a choice between two: AWS Glue is managed serverless Spark plus a data catalog and job scheduling. Step Functions triggers the Glue job; Glue runs Spark inside it. | Nothing here needs a long-lived cluster, so EMR's control plane is pure cost. Writing the same PySpark against EMR later is a deployment change, not a rewrite. |
| **3 · ETL** | **Quarantine at two grains: file and row** — and within rows, did-not-load vs loaded-with-a-NULL-attribute. | A file that isn't valid gzip cannot be dumped into RAW without poisoning every future replay, so the ingestion Lambda must judge *files*; only the ETL can judge *rows*. Collapsing the grains makes "it was rejected" ambiguous — see `etl.reject_rows` vs `etl.unattributed` in the database design. |
| **3 · ETL** | FIPS via a **slowly-changing-dimension crosswalk**, not a zero-pad join. | FIPS codes change over time (CT planning regions, Oglala Lakota, VA independent cities); a naive join silently drops whole counties. |
| **3 · ETL** | **No row-level NOAA↔FEMA join.** Independent facts, related only at county×time aggregate grain. | No key links a weather event to a federal declaration, and they're different grains; a declaration is an administrative act, not a function of physical severity. |
| **3 · ETL** | Parse damage K/M/B → numeric, keep **NULL distinct from 0**. | `""`→`0` corrupts averages and per-capita. |
| **3 · ETL** | **Zone events are bridged, not excluded.** A `StormEventCounty` bridge with `1/N` allocation weights replaces the original "filter `cz_type='C'` and disclose the bias" plan. | Excluding them dropped ~40% of events, and the excluded types are not random (marine, winter, heat), so the bias was structural. Fanning them out instead would multiply national damage by the county count — the allocation column is what makes both safe. **Supersedes the original design.** |
| **3 · ETL** | Coalesce to ~128MB–1GB files; dynamic partition overwrite; row rejects → `rejects/` with reason codes + alarm. | Avoids small-files penalty, makes single-year reprocessing safe, and surfaces upstream schema drift early. |
| **4 · Store** | **Single store.** Dropped Athena. ~~Curated lake is the source of truth~~ — **superseded: there is no curated lake.** Postgres is the source of truth and S3 holds `raw/`, which is what makes it rebuildable. | At a few GB / tens of millions of rows, one Postgres serves API + analytics; Athena can be added later without touching the API contract. |
| **4 · Store** | ~~Aggregates in **Spark → lake → Postgres**~~ — **superseded.** Aggregates are SQL in `load/rollup_01_county_year.sql`, computed in the same pass as everything else. | Keeps Postgres fully rebuildable and transformation logic in one place. |
| **5 · API** | **Modular monolith / Lambdalith** on API Gateway **HTTP API**. | One developer gains nothing from microservices' costs; a single function is the right granularity at this scale. |
| **5 · Cache** | Caching hierarchy: **precomputed rollups → CloudFront edge cache → ~~in-process reference cache~~.** No Redis on the read path. Built: the rollups, and CloudFront for the static bundle. Not built: the in-process cache, and `/api/*` is not edge-cached at all. | Read responses are non-personalized, slowly-changing GETs — the cheapest query is one that never reaches the backend. Redis is an always-on cost for a mostly-idle app. |
| **5 · Cache** | ~~**Event-driven invalidation** via cache versioning; warm hot endpoints~~ — **not built.** `/api/*` is not edge-cached, so there is nothing to invalidate. Necessary the moment it is. | Data changes in discrete ETL batches, so invalidation is easy: bump a version token on completion, no key enumeration, no stale window, no stampede. |

---

## Correctness invariants (the load-bearing domain logic)

These are baked into the curated **view layer** so that the API is correct *by construction* — they can't be gotten wrong by a hand-written query or a generated one:

- County identity resolves through the **canonical FIPS crosswalk** (SCD), never raw FIPS.
- **A resolving code is necessary but not sufficient.** Every county attribution requires the code *and* a corroborating name. FEMA's `county = 'Statewide'` rows carry a real, resolvable county code — the applicant state agency's address, i.e. the capital — and trusting it would put **$142bn, about half of all PA money, onto ~20 capital counties** with every foreign key passing. 112,689 rows, caught by name corroboration.
- Zone-coded events reach counties through the **`StormEventCounty` bridge** with explicit `1/N` allocation weights, **not** by fan-out and **not** by exclusion. 596,514 of 729,555 zone events are attributed; allocations sum to exactly `1.0` per event, so national damage totals are conserved rather than multiplied by the county count.
- **Marine events are out of scope, not failures.** 51,373 events over open water can never have a county; carried by a `GENERATED` column (`StormEvent.IsMarine`), counted by predicate, never quarantined.
- **Derived values are `GENERATED`, not loaded** (`IsMarine`, `FemaAreaDesignation.AreaKind`). A value that is a function of its own row is computed by the database, so a future writer cannot store a value that contradicts the row. Postgres rejects the write.
- Damage **NULL ≠ 0** — unknown and known-zero are distinct.
- Per-capita joins population on the **matching event year**, never a single fixed year.
- NOAA and FEMA relate **only at county × time-window aggregate grain**, never row-to-row.
- **A load is three change types, and only two are handled.** An upsert expresses inserts and updates; a NOAA year reissue could also **withdraw** an event, which `ON CONFLICT` would never visit because it only touches keys present in the file. Nothing in the loader deletes the resulting orphan — deliberately, since there is no evidence NOAA does this. Instead verify **test 1d** *measures* it (`curated_events_not_in_raw`, 0 every run), because a totals check cannot see one withdrawn row masked by one newly loaded one. The fix is ~2 lines and gets written if that test ever fails.
- **The books must close.** `attributed + unattributed + out-of-scope = loaded`, unaccounted `= 0`; and for money, raw = county-scoped + state-scoped + quarantined to **$0.00**. Asserted, not assumed — a run that cannot balance fails rather than publishing.

---

## The decision that was open, and how it closed

The serving-DB flavour was left undecided here, between Aurora Serverless v2 with the Data
API and RDS `db.t4g.micro` with a reserved-concurrency cap. **RDS won, and for a reason
that was not on the original list.**

The argument as written was idle cost versus warm latency. What settled it was that the
account's **total Lambda concurrency quota is 10** — new accounts get far less than the
usual 1000. That makes the connection-exhaustion problem that Aurora's Data API exists to
solve arithmetically impossible: 10 environments × `DIP_POOL_MAX=1` is 10 connections
against a `max_connections` of 79. The expensive solution was unnecessary because the
constraint it addresses was already enforced somewhere else.

The reserved-concurrency cap in the original plan turned out to be unavailable for the
same reason — AWS refuses any reservation that leaves fewer than 10 unreserved, and there
are exactly 10. So the cap lives in the pool size instead, which is the better place
anyway: it stays correct if the quota is ever raised.

What the decision actually cost, measured: **$11.68/month** for the instance plus **$2.30**
for storage, which with the public IPv4 address is 96% of the bill. See
[cost.md](cost.md) §2. Aurora Serverless v2's floor would not have been cheaper at this
duty cycle, and the "Aurora is too expensive" reasoning the original section asked to
retire stays retired — it just was not the deciding factor either way.

### The decision that is open now

Whether to keep an always-on database after the credits expire on **2027-01-23**. Stopping
the instance between monthly runs saves $11.68 of the $18.27, but RDS auto-starts a stopped
instance after 7 days, so it is not a set-and-forget change — it needs the pipeline to stop
it again, and the site is down while it is stopped. [cost.md](cost.md) §5.

---

## The through-line

At every layer the same discipline did the work: the honest, right-sized answer was consistently **cheaper *and* more defensible** than the impressive-sounding one. A strong reviewer isn't testing whether you can name the fancy pattern — they're testing whether you can tell when you don't need it. This system's strongest asset is that for every component, you can say why it's there and when you'd drop it.
