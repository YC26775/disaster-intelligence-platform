# Disaster Intelligence Platform — Final Architecture

The architecture below is the product of a layer-by-layer review. Its guiding principle throughout: **fit the mechanism to the workload, not to fashion.** Where the original scope oversold the system ("event-driven," "distributed big-data," "microservices," a Redis read cache, frontier-model text-to-SQL), the right-sized choice turned out to be both cheaper and more defensible.

---

## Architecture diagram (Mermaid)

```mermaid
flowchart TD
    subgraph SRC["Data Sources — batch, pull-based"]
        NOAA["NOAA Storm Events<br/>1996+ · gzip CSV"]
        FEMA["FEMA OpenFEMA<br/>paginated REST API"]
        CENSUS["US Census<br/>county demographics"]
    end

    subgraph ING["Ingestion — schedule-initiated"]
        SCHED["EventBridge Scheduler (cron)"]
        INC["Incremental Lambda<br/>per source · idempotent on EVENT_ID"]
        BACK["Backfill · one-shot Fargate/Glue<br/>human-initiated, in-cloud"]
    end

    NOAA --> INC
    FEMA --> INC
    CENSUS --> INC
    NOAA -. one-time .-> BACK
    SCHED --> INC

    subgraph LAKE["S3 Data Lake"]
        RAW["RAW zone<br/>ingest-partitioned · immutable · gzip"]
        CUR["CURATED zone — SOURCE OF TRUTH<br/>Parquet · year-partitioned · facts + aggregates"]
        REJ["REJECTS zone<br/>row-level quarantine + reason codes"]
        QUAR["QUARANTINE — file-level<br/>top-level prefix"]
    end

    INC --> RAW
    BACK ==> RAW
    INC -. bad files .-> QUAR

    RAW -->|"object-created event"| SF

    subgraph PROC["Processing — event-chained, orchestrated"]
        SF["Step Functions orchestrator"]
        ETL["Glue / Spark ETL — deterministic<br/>FIPS SCD crosswalk · parse K/M/B · zone filter<br/>dynamic partition overwrite"]
        AGG["Aggregate stage · Spark<br/>independent facts joined at county×time grain"]
    end

    SF --> ETL
    ETL --> AGG
    ETL -. bad rows .-> REJ
    AGG --> CUR

    CUR -->|"load stage"| DB

    subgraph SERVE["Serving store"]
        DB[("Serving DB — Postgres<br/>Aurora Sv2 + Data API (recommended)<br/>or RDS + reserved-concurrency cap<br/>rebuildable projection of the lake")]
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

    subgraph AISVC["AI Disaster Analyst — separate service"]
        AILAM["AI Lambda · template-first router"]
        TMPL["Validated query templates"]
        FREE["Guarded free-form<br/>AST validation · view allowlist · forced LIMIT"]
        BED["Bedrock · VPC endpoint · no NAT<br/>right-sized model"]
        AICACHE[("AI result cache<br/>DynamoDB TTL + rate limit")]
    end

    CLIENT --> GW
    GW --> AILAM
    AILAM --> TMPL
    AILAM --> FREE
    AILAM <--> BED
    AILAM <--> AICACHE
    TMPL --> ROLE
    FREE --> ROLE
    ROLE --> DB

    INVAL -. invalidate .-> CF
    INVAL -. invalidate .-> AICACHE
```

---

## Architecture diagram (ASCII fallback)

```
                    ┌───────────────────────────────────────────┐
                    │   BATCH SOURCES (pull-based, scheduled)     │
                    │   NOAA (1996+)    FEMA API    Census         │
                    └─────────────────────┬───────────────────────┘
                                          │
              EventBridge Scheduler (cron) ──── schedule-initiated
                                          │
          ┌───────────────────────────────┴────────────────────┐
          │                                                     │
   Incremental Lambda                              Backfill: one-shot
   (per source, idempotent                         Fargate/Glue job
    on EVENT_ID)                                   (human-initiated, in-cloud)
          │                                                     │
          └───────────────────────┬─────────────────────────────┘
                                   ▼
                    ┌─────────────────────────────────┐
                    │  S3 RAW ZONE                     │
                    │  ingest-partitioned · immutable  │──▶ QUARANTINE
                    │  gzip, verbatim                  │    (bad files,
                    └───────────────┬─────────────────┘     top-level prefix)
                                    │  object-created event
                                    ▼
              Step Functions (orchestrator) ──── event-chained
                                    │
                                    ▼
                    ┌─────────────────────────────────┐
                    │  GLUE / SPARK ETL (deterministic)│
                    │  · FIPS SCD crosswalk            │
                    │  · parse K/M/B, NULL ≠ 0         │──▶ REJECTS zone
                    │  · zone (cz_type) filter         │    (bad rows + reason)
                    │  · dynamic partition overwrite   │
                    └───────────────┬─────────────────┘
                                    ▼
                    ┌─────────────────────────────────┐
                    │  AGGREGATE STAGE (Spark)         │
                    │  independent facts joined at     │
                    │  county × time grain             │
                    │  (no row-level NOAA↔FEMA join)   │
                    └───────────────┬─────────────────┘
                                    ▼
                    ┌─────────────────────────────────┐
                    │  S3 CURATED ZONE — SOURCE OF     │
                    │  TRUTH · Parquet · year-part'd   │
                    │  facts + precomputed aggregates  │
                    └───────────────┬─────────────────┘
                                    │  load stage
                                    ▼
                    ┌─────────────────────────────────┐
                    │  SERVING DB — Postgres           │
                    │  Aurora Sv2 + Data API (rec.)    │
                    │  or RDS + reserved-concurrency   │
                    │  = rebuildable projection        │
                    └──────┬───────────────────┬───────┘
                           │                   │  read-only role on
              ┌────────────┘                   │  view layer
              │                                │  (statement_timeout)
   ┌──────────▼──────────┐          ┌──────────▼──────────────┐
   │  READ API           │          │  AI DISASTER ANALYST    │
   │  Lambda (Lambdalith)│          │  (separate service)     │
   │  + in-proc ref cache│          │  template-first router  │
   └──────────┬──────────┘          │  → templates | free-form│
              │                     │  → AST validation       │
       API Gateway (HTTP API) ──────┤  Bedrock (VPC, no NAT)  │
              │                     │  DynamoDB-TTL cache +   │
       CloudFront (edge cache,      │  rate limit             │
       non-personalized GETs)       └──────────┬──────────────┘
              │                                │
              └────────────────┬────────────────┘
                               ▼
                    React frontend (Leaflet)

  Cache freshness: on ETL completion, a Step Functions terminal step
  bumps the cache version + warms hot endpoints, invalidating both
  CloudFront and the AI result cache.
```

---

## Key decisions, by layer

| Layer | Decision | Why (the one-line defense) |
|---|---|---|
| **1 · Ingestion** | Schedule-*initiated*, event-*chained*. Cron pulls; every stage after is triggered by an S3 object landing, orchestrated by Step Functions. | Sources are pull-based — there's no event to subscribe to — so the trigger is honestly a clock, but the pipeline downstream is genuinely event-driven and decoupled. |
| **1 · Ingestion** | Split backfill (one-shot in-cloud bulk job) from incremental (Lambda). | Reprocessing decades via per-object events causes a thundering herd; backfill is one coordinated job, increments are one-file-one-run. |
| **1 · Ingestion** | Floor NOAA at **1996**; optionally quarantine legacy in an excluded partition. | 1996 is NOAA's own taxonomy-standardization boundary; mixing eras manufactures fake trends and corrupts the headline analytics. |
| **1 · Ingestion** | Idempotent upsert on `EVENT_ID`. | NOAA reissues corrected files and backfill/incremental overlap; append-only would double-count damage. |
| **2 · Raw lake** | Partition raw by **ingest timestamp**, immutable/append-only; keep gzipped. | Raw is a replay ledger of "what the source sent, when"; event-date partitioning would let corrections overwrite the audit record. |
| **2 · Raw lake** | Quarantine as a **top-level** prefix, not under `raw/`. | A reprocess glob over `raw/**` would re-ingest quarantined files forever — an infinite loop. |
| **2 · Raw lake** | Intelligent-Tiering / delayed Glacier, not immediate deep archive. | Raw's whole value is fast replay; deep-archiving it defeats the purpose. Catalog *curated*, never raw. |
| **3 · ETL** | ETL is a **deterministic, idempotent, pure function** raw→curated. | It's what makes the replayable raw zone worth having; no wall-clock, no hidden state. |
| **3 · ETL** | FIPS via a **slowly-changing-dimension crosswalk**, not a zero-pad join. | FIPS codes change over time (CT planning regions, Oglala Lakota, VA independent cities); a naive join silently drops whole counties. |
| **3 · ETL** | **No row-level NOAA↔FEMA join.** Independent facts, related only at county×time aggregate grain. | No key links a weather event to a federal declaration, and they're different grains; a declaration is an administrative act, not a function of physical severity. |
| **3 · ETL** | Parse damage K/M/B → numeric, keep **NULL distinct from 0**; filter zone events and disclose the resulting bias. | `""`→`0` corrupts averages and per-capita; zone-coded event types (marine, winter, heat) bias the type distribution if excluded silently. |
| **3 · ETL** | Coalesce to ~128MB–1GB files; dynamic partition overwrite; row rejects → `rejects/` with reason codes + alarm. | Avoids small-files penalty, makes single-year reprocessing safe, and surfaces upstream schema drift early. |
| **4 · Store** | **Single store.** Dropped Athena; curated lake stays the **source of truth**, Postgres is a rebuildable projection. | At a few GB / tens of millions of rows, one Postgres serves API + analytics; Athena can be added later without touching the API contract. |
| **4 · Store** | Load-bearing aggregates computed in **Spark → lake → Postgres**; cheap convenience views as MVs. | Keeps Postgres fully rebuildable and transformation logic in one place. |
| **5 · API** | **Modular monolith / Lambdalith** on API Gateway **HTTP API**; AI split off as a separate service. | One developer gains nothing from microservices' costs; the AI path is the one real fault/resource seam worth isolating. |
| **5 · Cache** | Caching hierarchy: **precomputed rollups → CloudFront edge cache → in-process reference cache → DynamoDB-TTL for AI only.** No Redis on the read path. | Read responses are non-personalized, slowly-changing GETs — the cheapest query is one that never reaches the backend. Redis is an always-on cost for a mostly-idle app. |
| **5 · Cache** | **Event-driven invalidation** via cache versioning; warm hot endpoints as the pipeline's final step. | Data changes in discrete ETL batches, so invalidation is easy: bump a version token on completion, no key enumeration, no stale window, no stampede. |
| **6 · AI** | **Template-first router** with a guarded free-form fallback. | Templates encode the layer-3/4 domain correctness; free-form LLM SQL confidently rediscovers those landmines wrong and looks authoritative doing it. |
| **6 · AI** | Security boundary = **locked-down read-only role on the view layer**; AST validation is defense-in-depth on top. | Assume every layer above the DB is eventually bypassed; permissions make prompt injection's blast radius zero. |
| **6 · AI** | **Bedrock via VPC endpoint** (no NAT Gateway), right-sized model. | Avoids the ~$32/mo NAT line item that would defeat the scale-to-zero cost strategy; keeps data in-account; the task is small and doesn't need a frontier model. |
| **6 · AI** | Return data immediately, **stream** the narrative; explicit failure taxonomy; deterministic chart spec. | Two LLM calls + a query is multi-second; the narration step must **never** run on a failed/empty query and invent a statistic. |
| **6 · AI** | **Golden question set** run in CI; cost *budget*, not just a rate limit. | Text-to-SQL silently regresses; you should be able to state worst-case daily spend and benchmark accuracy. |

---

## Correctness invariants (the load-bearing domain logic)

These are baked into the curated **view layer** so that both the API and the AI are correct *by construction* — they can't be gotten wrong by a hand-written query or a generated one:

- County identity resolves through the **canonical FIPS crosswalk** (SCD), never raw FIPS.
- County-level analytics include **only** `cz_type = 'C'` events; zone events are excluded and the bias is disclosed.
- Damage **NULL ≠ 0** — unknown and known-zero are distinct.
- Per-capita joins population on the **matching event year**, never a single fixed year.
- NOAA and FEMA relate **only at county × time-window aggregate grain**, never row-to-row.

---

## The one decision still open

The serving-DB *flavor* was left undecided and is worth closing deliberately, because it's coupled to how the Lambda↔Postgres connection problem gets solved:

- **Aurora Serverless v2 + RDS Data API (recommended).** Scale-to-zero idle cost *and* an HTTP data interface with **no persistent connections to exhaust** — the connection problem simply doesn't exist. Trade-off: cold-start latency on the first request after idle, ~10GB storage floor. The coherent serverless-native stack.
- **RDS `t4g.micro` + reserved-concurrency cap.** Flat, predictable low bill and consistently warm latency. Cap Lambda concurrency below `max_connections` so exhaustion is impossible by construction (excess requests throttle rather than crash the DB). Trade-off: throttling under load you'll likely never hit at portfolio scale; RDS Proxy would remove that but ~doubles the idle bill.

Pick on which you value more — minimal idle cost (Aurora Sv2) or warm predictable latency (RDS micro). Both are honest; just retire the reasoning "Aurora is too expensive," which is false for this bursty, mostly-idle traffic shape.

---

## The through-line

At every layer the same discipline did the work: the honest, right-sized answer was consistently **cheaper *and* more defensible** than the impressive-sounding one. A strong reviewer isn't testing whether you can name the fancy pattern — they're testing whether you can tell when you don't need it. This system's strongest asset is that for every component, you can say why it's there and when you'd drop it.
