# Disaster Intelligence Platform — Final Architecture

The architecture below is the product of a layer-by-layer review. Its guiding principle throughout: **fit the mechanism to the workload, not to fashion.** Where the original scope oversold the system ("event-driven," "distributed big-data," "microservices," a Redis read cache), the right-sized choice turned out to be both cheaper and more defensible.

---

## Architecture diagram (Mermaid)

```mermaid
flowchart TD
    subgraph SRC["Data Sources — batch, pull-based"]
        NOAA["NOAA Storm Events<br/>1996+ · 31 annual CSVs<br/>only the current year is reissued"]
        FEMA["FEMA OpenFEMA<br/>3 files · each a FULL snapshot"]
        CENSUS["US Census PEP<br/>11 files across vintages<br/>closed vintages never reissued"]
    end

    subgraph ING["Ingestion — schedule-initiated"]
        SCHED["EventBridge Scheduler (cron)"]
        INC["Incremental Lambda<br/>per source · idempotent on EVENT_ID"]
        BACK["Backfill · one-shot Fargate/Glue<br/>human-initiated, in-cloud<br/>NOAA + Census only — FEMA's<br/>full-snapshot pull IS its backfill"]
    end

    NOAA --> INC
    FEMA --> INC
    CENSUS --> INC
    NOAA -. one-time backfill .-> BACK
    CENSUS -. one-time backfill .-> BACK
    SCHED --> INC

    subgraph LAKE["S3 Data Lake"]
        RAW["RAW zone — FILES, not rows<br/>ingest-partitioned · immutable · gzip<br/>every vintage kept forever: this is<br/>the only thing that makes replay possible"]
        CUR["CURATED zone — SOURCE OF TRUTH<br/>Parquet · year-partitioned<br/>NOAA events + zone→county bridge<br/>FEMA designations + $283.7bn obligations<br/>Census population · county×year rollups"]
        REJ["REJECTS zone — ROW grain<br/>two sub-grains: did-not-load<br/>vs loaded-with-NULL-attribute"]
        QUAR["QUARANTINE — FILE grain<br/>top-level prefix · file unreadable,<br/>so nothing reached RAW"]
    end

    INC --> RAW
    BACK ==> RAW
    INC -. bad files .-> QUAR

    RAW -->|"object-created event"| SF

    subgraph PROC["Processing — event-chained, orchestrated"]
        SF["Step Functions orchestrator<br/>owns retries, ordering, failure"]
        DDL["Migration step<br/>schema + seeds, idempotent"]
        ETL["AWS Glue job (Glue RUNS Spark —<br/>one service, not two) — deterministic<br/>FIPS SCD crosswalk · parse K/M/B<br/>zone→county BRIDGE · dyn. partition overwrite"]
        AGG["Aggregate stage · Spark<br/>independent facts joined at county×time grain"]
        VER["Verify step — 144 assertions<br/>books must close or the run FAILS"]
    end

    SF --> DDL
    DDL --> ETL
    ETL --> AGG
    ETL -. bad rows .-> REJ
    AGG --> CUR
    AGG --> VER

    CUR -->|"load stage"| DB
    REJ -->|"load stage"| ETLS

    subgraph SERVE["Serving store — Postgres · rebuildable projection of the lake"]
        DB[("public.* — CURATED, query-serving<br/>storm_event · storm_event_county<br/>femadisaster · femadisastercost<br/>countydemographic · county_year_summary<br/>Aurora Sv2 + Data API (rec.) or RDS")]
        ETLS[("etl.* — QUARANTINE, ROW grain<br/>reject_rows · unattributed<br/>exposed through /meta, so the<br/>failure counts are part of the API")]
        ROLE{{"read-only role on view layer<br/>statement_timeout · SELECT-only"}}
    end

    SF -. terminal steps .-> INVAL["Bump cache version<br/>+ warm hot endpoints"]

    subgraph READAPI["Read API — modular monolith"]
        CF["CloudFront — edge cache<br/>non-personalized GETs"]
        GW["API Gateway · HTTP API"]
        LAM["Lambda — Lambdalith<br/>in-process reference cache"]
    end

    CLIENT["React frontend · Leaflet choropleth"] --> CF
    CF --> GW
    GW --> LAM
    LAM --> DB
    LAM --> ETLS


    CLIENT --> GW
    ROLE --> DB

    INVAL -. invalidate .-> CF
```

---

## Architecture diagram (ASCII fallback)

```
                    ┌───────────────────────────────────────────┐
                    │   BATCH SOURCES (pull-based, scheduled)     │
                    │   NOAA: 31 annual CSVs (current yr reissued)│
                    │   FEMA: 3 files, each a FULL snapshot        │
                    │   Census PEP: 11 files, closed vintages      │
                    └─────────────────────┬───────────────────────┘
                                          │
              EventBridge Scheduler (cron) ──── schedule-initiated
                                          │
          ┌───────────────────────────────┴────────────────────┐
          │                                                     │
   Incremental Lambda                              Backfill: one-shot
   (per source, idempotent                         Fargate/Glue job
    on EVENT_ID)                                   (human-initiated, in-cloud)
          │                                        NOAA + Census ONLY --
          │                                        FEMA's full-snapshot
          │                                        pull IS its backfill
          └───────────────────────┬─────────────────────────────┘
                                   ▼
                    ┌─────────────────────────────────┐
                    │  S3 RAW ZONE                     │
                    │  ingest-partitioned · immutable  │──▶ QUARANTINE
                    │  gzip, verbatim                  │    (FILE grain:
                    └───────────────┬─────────────────┘     unreadable file,
                                    │                        nothing reached RAW,
                                    │  object-created event   top-level prefix)
                                    ▼
              Step Functions (orchestrator) ──── event-chained
                 owns retries, ordering, failure
                                    │
                                    ▼
                    ┌─────────────────────────────────┐
                    │  MIGRATION STEP                  │
                    │  schema + seeds, idempotent      │
                    └───────────────┬─────────────────┘
                                    ▼
                    ┌─────────────────────────────────┐
                    │  AWS GLUE JOB (deterministic)    │
                    │  Glue RUNS Spark -- ONE service, │
                    │  not two. Glue = managed Spark   │
                    │  + catalog + scheduling.         │
                    │  · FIPS SCD crosswalk            │
                    │  · parse K/M/B, NULL ≠ 0         │──▶ REJECTS zone
                    │  · zone→county BRIDGE (1/N alloc)│    (ROW grain, two
                    │  · dynamic partition overwrite   │     sub-grains: did-
                    └───────────────┬─────────────────┘     not-load vs loaded-
                                    │                        with-NULL-attribute)
                                    ▼
                    ┌─────────────────────────────────┐
                    │  AGGREGATE STAGE (Spark)         │
                    │  independent facts joined at     │
                    │  county × time grain             │
                    │  (no row-level NOAA↔FEMA join)   │
                    └───────────────┬─────────────────┘
                                    ▼
                    ┌─────────────────────────────────┐
                    │  VERIFY STEP -- 144 assertions   │
                    │  the books must close, or the    │
                    │  whole run FAILS (no silent      │
                    │  publish of wrong numbers)       │
                    └───────────────┬─────────────────┘
                                    ▼
                    ┌─────────────────────────────────┐
                    │  S3 CURATED ZONE — SOURCE OF     │
                    │  TRUTH · Parquet · year-part'd   │
                    │  NOAA events + zone→county bridge│
                    │  FEMA desig. + $283.7bn obligat. │
                    │  Census pop. · county×year rollup│
                    └───────────────┬─────────────────┘
                                    │  load stage
                                    ▼
                    ┌─────────────────────────────────┐
                    │  SERVING DB — Postgres           │
                    │  Aurora Sv2 + Data API (rec.)    │
                    │  or RDS + reserved-concurrency   │
                    │  = rebuildable projection        │
                    └──────┬───────────────────┬───────┘
                           │  read-only role on the
                           │  view layer (statement_timeout)
                ┌──────────▼──────────┐
                │  READ API           │
                │  Lambda (Lambdalith)│
                │  + in-proc ref cache│
                └──────────┬──────────┘
                           │
                   API Gateway (HTTP API)
                           │
                   CloudFront (edge cache,
                   non-personalized GETs)
                           │
                           ▼
                 React frontend (Leaflet)

  Cache freshness: on ETL completion, a Step Functions terminal step
  bumps the cache version + warms hot endpoints, invalidating
  CloudFront.
```

---

## What is built vs. what is designed

**Built and running:** everything from the sources through the curated facts and the serving
Postgres, plus the read API and frontend — implemented locally as SQL under `db/`, driven by
`db/rebuild.sh` against Postgres in Docker. 1.8M NOAA events, 5,214 FEMA disasters,
$283.7bn in PA obligations, 96,610 Census rows, 144 passing assertions.

**Designed, not deployed:** the AWS envelope — S3 zones, EventBridge, Lambda, Step Functions,
Glue, CloudFront. The diagrams above are the target architecture.

This distinction matters when describing the project: the *data engineering* is real and
measurable; the *cloud topology* is a design with a defensible rationale per layer. Say which
is which.

---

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

In the cloud diagram above the `raw.*` role is played by the RAW zone read directly by the
Glue job, which is why the serving Postgres there holds only `public.*` and `etl.*`. The
diagram below is what `rebuild.sh` actually builds, on one machine, in one database.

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

`rebuild.sh` does **not** appear in the diagrams, and that is deliberate — it is not a
component, it is the **local stand-in for the whole orchestration layer**. In the cloud its
stages become separate Step Functions states. Nothing "runs rebuild.sh" in AWS.

| `rebuild.sh` stage | becomes, in the cloud | why it splits out |
| :-- | :-- | :-- |
| `TRUNCATE` + `COPY` of `raw.*` | **Ingestion Lambda / backfill job → S3 RAW** | The file-to-landing-zone copy is the only part that touches the outside world. |
| `migrations/000–012` | **Migration step** (one Step Functions state) | Schema changes must be ordered and idempotent, and must not re-run per data file. |
| `seeds/001–005` | same migration step | Hand-curated rows with no source file; versioned with the schema, not the data. |
| `load/*.sql` | **Glue job (Spark)** | The actual raw→curated transform. The one stage that scales with data volume. |
| `load/rollup_01_county_year.sql` | **Aggregate stage (Spark)** | Separate because it reads *all* facts, so it cannot run per-file. |
| `verify/*.sql` (144 assertions) | **Verify step — a gate, not a log** | On failure the state machine stops and nothing is published. Locally this is `rebuild.sh` exiting non-zero. |
| the shell script's own sequencing | **Step Functions itself** | Ordering, retries and failure handling are exactly what the orchestrator replaces. |

So the chain is: **EventBridge → Lambda → S3 RAW → (object-created) → Step Functions →
migration step → Glue/Spark → aggregate → verify → load into Postgres.** `rebuild.sh` is the
single-machine compression of the middle five boxes, and it exists so the pipeline is
testable in seconds without any cloud account.

> **The design constraint this imposes.** Every stage is a SQL file that is idempotent and
> order-independent given its inputs, because that is what lets the same logic run as one
> shell script locally *or* as seven orchestrated states remotely. The idempotency was not
> written for the cloud — it was written because re-running the loader had to be safe — and
> it is what makes the cloud version a deployment change rather than a rewrite.

---

## Backfill is per-source, because the sources differ

The one-time backfill arrow touches **NOAA and Census, not FEMA.** That is a property of how
each publisher ships data, not an oversight:

| source | files | what a refresh reissues | needs a one-time backfill? |
| :-- | --: | :-- | :-- |
| **NOAA** | 31 annual CSVs | the current year, plus occasional corrections to old years | **Yes.** 31 files on first load vs ~1 per refresh. Per-object events for all 31 would be a thundering herd; one coordinated job is correct. |
| **Census PEP** | 11 files across vintages | only the current vintage (`co-est2025-*`) | **Yes.** Closed vintages — `CO-99-10.txt` (1990s), `co-est00int-tot.csv` (2000s), the PR series — are **never republished**. They load once and are then historical. |
| **FEMA** | 3 files | **the entire file, every time** | **No.** OpenFEMA republishes each file complete, so the loader is `TRUNCATE` + `COPY` and the first run and the thousandth are the same operation. Backfill ≡ incremental; a separate job would be duplicated code. |

The general rule: **a source needs a distinct backfill path only when its history is
immutable and arrives separately from its updates.** A publisher that hands you the whole
dataset on every pull has no backfill problem — which is also why FEMA's loader is the
simplest of the three.

---

## Key decisions, by layer

| Layer | Decision | Why (the one-line defense) |
|---|---|---|
| **1 · Ingestion** | Schedule-*initiated*, event-*chained*. Cron pulls; every stage after is triggered by an S3 object landing, orchestrated by Step Functions. | Sources are pull-based — there's no event to subscribe to — so the trigger is honestly a clock, but the pipeline downstream is genuinely event-driven and decoupled. |
| **1 · Ingestion** | Split backfill (one-shot in-cloud bulk job) from incremental (Lambda) — for **NOAA and Census only**. | Reprocessing decades via per-object events causes a thundering herd; backfill is one coordinated job, increments are one-file-one-run. FEMA is exempt because OpenFEMA republishes every file complete, so its incremental pull already *is* a full reload. |
| **1 · Ingestion** | Floor NOAA at **1996**; optionally quarantine legacy in an excluded partition. | 1996 is NOAA's own taxonomy-standardization boundary; mixing eras manufactures fake trends and corrupts the headline analytics. |
| **1 · Ingestion** | Idempotent upsert on each source's natural key — NOAA `EVENT_ID`, FEMA `disasterNumber` (+ designated area), PA `gmProjectId`. | NOAA reissues corrected files and backfill/incremental overlap; append-only would double-count damage. Implemented as `ON CONFLICT … DO UPDATE` in the curated loaders, and as `TRUNCATE` + `COPY` in the raw layer where the source ships a full snapshot. |
| **2 · Raw lake** | Partition raw by **ingest timestamp**, immutable/append-only; keep gzipped. | Raw is a replay ledger of "what the source sent, when"; event-date partitioning would let corrections overwrite the audit record. |
| **2 · Raw lake** | Quarantine as a **top-level** prefix, not under `raw/`. | A reprocess glob over `raw/**` would re-ingest quarantined files forever — an infinite loop. This is the *file*-grain quarantine: a truncated gzip or an HTML error page served instead of a CSV never enters RAW, because RAW's value is that replaying it reproduces the database. |
| **2 · Raw lake** | Intelligent-Tiering / delayed Glacier, not immediate deep archive. | Raw's whole value is fast replay; deep-archiving it defeats the purpose. Catalog *curated*, never raw. |
| **3 · ETL** | ETL is a **deterministic, idempotent, pure function** raw→curated. | It's what makes the replayable raw zone worth having; no wall-clock, no hidden state. |
| **3 · ETL** | **Glue, which *is* Spark.** "Glue / Spark" in the diagrams is one service, not a choice between two: AWS Glue is managed serverless Spark plus a data catalog and job scheduling. Step Functions triggers the Glue job; Glue runs Spark inside it. | Nothing here needs a long-lived cluster, so EMR's control plane is pure cost. Writing the same PySpark against EMR later is a deployment change, not a rewrite. |
| **3 · ETL** | **Quarantine at two grains: file and row** — and within rows, did-not-load vs loaded-with-a-NULL-attribute. | A file that isn't valid gzip cannot be dumped into RAW without poisoning every future replay, so the ingestion Lambda must judge *files*; only the ETL can judge *rows*. Collapsing the grains makes "it was rejected" ambiguous — see `etl.reject_rows` vs `etl.unattributed` in the database design. |
| **3 · ETL** | FIPS via a **slowly-changing-dimension crosswalk**, not a zero-pad join. | FIPS codes change over time (CT planning regions, Oglala Lakota, VA independent cities); a naive join silently drops whole counties. |
| **3 · ETL** | **No row-level NOAA↔FEMA join.** Independent facts, related only at county×time aggregate grain. | No key links a weather event to a federal declaration, and they're different grains; a declaration is an administrative act, not a function of physical severity. |
| **3 · ETL** | Parse damage K/M/B → numeric, keep **NULL distinct from 0**. | `""`→`0` corrupts averages and per-capita. |
| **3 · ETL** | **Zone events are bridged, not excluded.** A `StormEventCounty` bridge with `1/N` allocation weights replaces the original "filter `cz_type='C'` and disclose the bias" plan. | Excluding them dropped ~40% of events, and the excluded types are not random (marine, winter, heat), so the bias was structural. Fanning them out instead would multiply national damage by the county count — the allocation column is what makes both safe. **Supersedes the original design.** |
| **3 · ETL** | Coalesce to ~128MB–1GB files; dynamic partition overwrite; row rejects → `rejects/` with reason codes + alarm. | Avoids small-files penalty, makes single-year reprocessing safe, and surfaces upstream schema drift early. |
| **4 · Store** | **Single store.** Dropped Athena; curated lake stays the **source of truth**, Postgres is a rebuildable projection. | At a few GB / tens of millions of rows, one Postgres serves API + analytics; Athena can be added later without touching the API contract. |
| **4 · Store** | Load-bearing aggregates computed in **Spark → lake → Postgres**; cheap convenience views as MVs. | Keeps Postgres fully rebuildable and transformation logic in one place. |
| **5 · API** | **Modular monolith / Lambdalith** on API Gateway **HTTP API**. | One developer gains nothing from microservices' costs; a single function is the right granularity at this scale. |
| **5 · Cache** | Caching hierarchy: **precomputed rollups → CloudFront edge cache → in-process reference cache.** No Redis on the read path. | Read responses are non-personalized, slowly-changing GETs — the cheapest query is one that never reaches the backend. Redis is an always-on cost for a mostly-idle app. |
| **5 · Cache** | **Event-driven invalidation** via cache versioning; warm hot endpoints as the pipeline's final step. | Data changes in discrete ETL batches, so invalidation is easy: bump a version token on completion, no key enumeration, no stale window, no stampede. |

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

## The one decision still open

The serving-DB *flavor* was left undecided and is worth closing deliberately, because it's coupled to how the Lambda↔Postgres connection problem gets solved:

- **Aurora Serverless v2 + RDS Data API (recommended).** Scale-to-zero idle cost *and* an HTTP data interface with **no persistent connections to exhaust** — the connection problem simply doesn't exist. Trade-off: cold-start latency on the first request after idle, ~10GB storage floor. The coherent serverless-native stack.
- **RDS `t4g.micro` + reserved-concurrency cap.** Flat, predictable low bill and consistently warm latency. Cap Lambda concurrency below `max_connections` so exhaustion is impossible by construction (excess requests throttle rather than crash the DB). Trade-off: throttling under load you'll likely never hit at portfolio scale; RDS Proxy would remove that but ~doubles the idle bill.

Pick on which you value more — minimal idle cost (Aurora Sv2) or warm predictable latency (RDS micro). Both are honest; just retire the reasoning "Aurora is too expensive," which is false for this bursty, mostly-idle traffic shape.

---

## The through-line

At every layer the same discipline did the work: the honest, right-sized answer was consistently **cheaper *and* more defensible** than the impressive-sounding one. A strong reviewer isn't testing whether you can name the fancy pattern — they're testing whether you can tell when you don't need it. This system's strongest asset is that for every component, you can say why it's there and when you'd drop it.
