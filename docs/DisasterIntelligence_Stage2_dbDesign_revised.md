# CS411 Stage 2 Report — Disaster Intelligence Platform (Revised)

## Corrections applied in this revision

The original design was strong on normalization and correctly avoided a NOAA↔FEMA row-level join. The changes below fix places where a **single, static county-FIPS foreign key** was forced to carry geography it cannot represent (codes that change over time, supra-county events, and statewide declarations), plus the NULL-vs-zero damage issue.

| # | Issue | Severity | Correction |
| :-- | :-- | :-- | :-- |
| 1 | FIPS built by zero-pad + validated against a single-vintage `County` table; historical/renamed codes (CT planning regions, Shannon→Oglala Lakota `46113`→`46102`, Miami-Dade `12025`→`12086`, VA independent cities) would be silently quarantined as "FIPS failures." | **Critical** | Added `CountyFipsCrosswalk`. ETL resolves every raw code to a canonical FIPS **before** validation, so historical events resolve instead of being dropped. `County` is the canonical union dimension, not a one-vintage snapshot. |
| 2 | `DAMAGE_PROPERTY`/`DAMAGE_CROPS` empty string `""` disposition unspecified; columns `NOT NULL`. Parsing `""`→`0` conflates "not recorded" with "zero damage" and corrupts `AVG`/per-capita. | **Critical** | `PropertyDamageUSD`/`CropDamageUSD` are **nullable**; ETL maps `""`→`NULL`, keeping `NULL` distinct from `0`. |
| 3 | Zone events (`CZ_TYPE='Z'`) mapped to a single county FIPS, but a zone spans many counties and `EventID` is the sole PK (no fan-out possible) → one county absorbs 100% of a multi-county event's damage. | **Critical** | `StormEvent.FIPS` is **nullable**; populated only when `CZ_TYPE='C'`. Zone events retained with `NULL` FIPS + `SourceCZType`, excluded from county-level aggregates, with the coverage bias disclosed. |
| 4 | FEMA statewide designations (county code `000`) mapped to a "pseudo-county," polluting the `County` dimension and breaking the demographics join. | **Major** | `FemaCountyDesignation.FIPS` is **nullable** + an `IsStatewide` flag; natural key uses `DesignatedArea` (always populated). |
| 5 | NOAA scoped to 1996+, but ACS 5-year vintages only exist ~2009+, leaving per-capita undefined for 1996–2008. | **Major** | Documented per-capita coverage limit; `CountyDemographic` gains a `Source` discriminator so decennial census (2000/2010) can supplement ACS for earlier years. |
| 6 | `EpisodeID` as a `NOT NULL` FK fails to load any event missing an episode id. | **Minor** | `EpisodeID` is nullable. |
| 7 | FEMA range (1953+) vs NOAA range (1996+) mismatch for cross-source "declaration trigger" analysis. | **Minor** | Documented; cross-source features may filter FEMA to 1996+. |

**Unchanged because already correct:** the 3NF decomposition and its FD analysis; the absence of any direct NOAA↔FEMA join (they relate only through the shared `County` dimension and at aggregate grain); exclusion of derived aggregates from the normalized core; `AiQueryLog`; the "join on FIPS, never on names" principle; and the 1996 NOAA floor.

---

```mermaid
classDiagram
    class State {
        StateCode [PK]
        StateFIPS
        StateName
        CensusRegion
        CensusDivision
    }
    class County {
        +char5 FIPS [PK]
        +varchar CountyName
        +char2 StateCode [FK]
        CentroidLat
        CentroidLon
        IsHistorical
    }
    class CountyFipsCrosswalk {
        +char5 RawFIPS [PK]
        +char5 CanonicalFIPS [FK]
        +varchar ChangeType
        date CensusEffective
        date NoaaEffective
        +varchar Note
    }
    class CountyDemographic {
        +char5 FIPS [PK, FK]
        +int VintageYear [PK]
        +varchar Source [PK]
        +int Population
    }
    class EventType {
        +int EventTypeID [PK]
        +varchar NoaaLabel
        +varchar NormalizedCategory
    }
    class StormEpisode {
        +bigint EpisodeID [PK]
        +text EpisodeNarrative
    }
    class StormEvent {
        +bigint EventID [PK]
        +bigint EpisodeID [FK, nullable]
        +char5 FIPS [FK, nullable]
        +int EventTypeID [FK]
        +datetime BeginDateTime
        +datetime EndDateTime
        +int InjuriesDirect
        +int InjuriesIndirect
        +int DeathsDirect
        +int DeathsIndirect
        +bigint PropertyDamageUSD [nullable]
        +bigint CropDamageUSD [nullable]
        +decimal Magnitude
        +varchar MagnitudeType
        +varchar TorFScale
        +varchar FloodCause
        +char1 SourceCZType
        +decimal BeginLat
        +decimal BeginLon
        +text EventNarrative
    }
    class FemaDisaster {
        +int DisasterNumber [PK]
        +char2 DeclarationType
        +varchar IncidentType
        +varchar DeclarationTitle
        +date DeclarationDate
        +int FiscalYearDeclared
        +date IncidentBeginDate
        +date IncidentEndDate
    }
    class FemaCountyDesignation {
        +int DesignationID [PK]
        +int DisasterNumber [FK]
        +char5 FIPS [FK, nullable]
        +boolean IsStatewide
        +varchar DesignatedArea
        +boolean IhProgramDeclared
        +boolean IaProgramDeclared
        +boolean PaProgramDeclared
        +boolean HmProgramDeclared
    }
    class AiQueryLog {
        +int QueryID [PK]
        +text QuestionText
        +text GeneratedSQL
        +varchar Status
        +int LatencyMs
        +datetime CreatedAt
    }
    State "1" --> "1..*" County : contains (1-to-Many)
    County "1" --> "0..*" CountyFipsCrosswalk : canonical target of (1-to-Many)
    County "1" --> "0..*" CountyDemographic : has population vintages (1-to-Many)
    County "1" --> "0..*" StormEvent : location of (1-to-Many)
    County "1" --> "0..*" FemaCountyDesignation : designated in (1-to-Many)
    EventType "1" --> "0..*" StormEvent : classifies (1-to-Many)
    StormEpisode "1" --> "1..*" StormEvent : groups (1-to-Many)
    FemaDisaster "1" --> "1..*" FemaCountyDesignation : designates areas (1-to-Many)
    FemaDisaster "0..*" --> "0..*" County : affects via FemaCountyDesignation
```

> `AiQueryLog` is a standalone application entity (no FK relationships); it records every natural-language query submitted to the AI Disaster Analyst. `CountyFipsCrosswalk` is an ETL-support entity that maps every historical or variant FIPS code observed in NOAA/FEMA to the current canonical `County.FIPS`.

## Assumptions

| Entity | Application Assumptions & Constraints | Why it is an Entity (Not an Attribute) |
| :-- | :-- | :-- |
| **State** | Represents a U.S. state or territory, identified by its two-letter postal code. We assume each state belongs to exactly one Census region, used for regional queries such as "the Midwest." | Must be an entity because `StateName` and `CensusRegion` depend on `StateCode`, not on the county's FIPS. Storing them on `County` would create a transitive dependency (FIPS → StateCode → StateName) and duplicate state facts across ~3,100 county rows. |
| **County** | Represents a U.S. county or county-equivalent (parish, borough, independent city), identified by its **current canonical** 5-digit FIPS. FIPS is the canonical join key across all three sources; names are never used for joins. We assume the `County` dimension is the **union of all counties referenced by any source across the full time range**, seeded from Census and reconciled through `CountyFipsCrosswalk`, so a county that was renamed or recoded over time resolves to exactly one canonical row. | Must be an entity because it is the central geographic anchor: storm events, FEMA designations, and demographics all reference counties, so county facts must be stored exactly once. |
| **CountyFipsCrosswalk** | Represents the mapping from any raw FIPS code seen in NOAA or FEMA (including retired or renamed codes) to the current canonical `County.FIPS`. We assume a small, curated set of known code changes (e.g., Shannon County SD `46113` → Oglala Lakota `46102` in 2015; Miami-Dade `12025` → `12086`; Connecticut's shift from counties to planning regions; Virginia independent cities). CountyFipsCrosswalk holds only the exceptions — codes that changed. Every code not in the crosswalk resolves to itself (identity). ETL resolves raw → canonical **before** validating against `County`; only genuinely unmappable codes are quarantined. | Must be an entity because FIPS is a **slowly-changing dimension**: the same physical county can carry different codes across the 1996–present range. A static zero-pad-and-validate would silently quarantine legitimate historical events. The mapping is a fact about a code, not about any event, so it lives in its own relation. |
| **CountyDemographic** | Represents a county's population for a given vintage and source (e.g., ACS 5-year 2023 estimate `B01003_001E`, or a decennial census year). We assume one population value per (county, vintage, source), and that per-capita metrics use the closest available vintage to the event year. **Per-capita is only defined for years with coverage: ACS 5-year begins ~2009, so 1996–2008 events require decennial supplementation or are excluded from per-capita.** | Must be an entity rather than a `Population` attribute on `County` because population changes across vintages. A single county has many historical population records; storing one value on County would lose history or violate 1NF. |
| **EventType** | Represents NOAA's event classification. We assume the ~48 standardized NOAA labels (post-1996) each map to one analytical category (e.g., "Flash Flood," "Coastal Flood," "Flood" → "Flood") to support cross-type comparisons. | Must be an entity because the label→category mapping is a fact about the event type, not the individual event. Storing `NormalizedCategory` per event would duplicate the mapping millions of times and risk update anomalies. |
| **StormEpisode** | Represents an NWS storm episode — a single weather system producing multiple events (NOAA `EPISODE_ID`). Scope is 1996–present; we assume episode IDs are usually but not always populated, so the link from event to episode is optional. | Must be an entity because `EPISODE_NARRATIVE` depends on `EPISODE_ID`, not `EVENT_ID`. Keeping it on `StormEvent` would be a transitive dependency and duplicate long narrative text across every event in the episode. |
| **StormEvent** | Represents a single NOAA storm event record. Damage strings (`"10.00K"`, `"2.5M"`, `""`) are parsed in ETL to integer USD, with `""`→`NULL` (unknown), never `0`. Only `CZ_TYPE='C'` events receive a county FIPS; `CZ_TYPE='Z'` (forecast-zone) events are retained with `FIPS = NULL` and the original type in `SourceCZType`, and are excluded from county-level aggregation because a zone spans multiple counties and cannot be attributed to one without distorting totals. This exclusion introduces a known coverage bias (some marine/winter/heat event types are disproportionately zone-coded), which is disclosed in analytics. | Must be an entity because it is the core fact of the platform: one row per observed event, with its own identity (`EVENT_ID`), lifecycle dates, and measures. |
| **FemaDisaster** | Represents one federally declared disaster (unique `disasterNumber`). Disaster-level facts (type DR/EM/FM, incident type, title, dates) are identical across every county row of the raw file. FEMA declarations span 1953–present; cross-source "declaration trigger" analysis may restrict FEMA to 1996+ to match NOAA's window. | Must be an entity because the raw OpenFEMA dataset is denormalized: one disaster repeats its title, type, and dates across every designated county. Extracting disaster-level facts stores them once and removes partial dependencies. |
| **FemaCountyDesignation** | Represents the designation of one area under one disaster, including which assistance programs (IH/IA/PA/HM) were activated *for that area*. Program flags vary by area within a disaster. **Statewide/special designations (raw county code `000`) are stored with `FIPS = NULL` and `IsStatewide = true`, not mapped to a pseudo-county**, so they never contaminate county-level rankings or the demographics join. | Modeled as a junction entity resolving the many-to-many between `FemaDisaster` and `County`. It carries its own attributes (program flags, area text), so it cannot collapse into either parent. |
| **AiQueryLog** | Represents one natural-language question to the AI Disaster Analyst, with generated SQL, execution status (`ok` / `blocked` / `error`), and latency. We assume anonymous usage (no user accounts in MVP). | Must be an entity because each query is an independent application fact with its own lifecycle and identity, required for observability, guardrail auditing, and NL→SQL evaluation. |

> **Derived data note.** Analytical aggregates (county-year damage totals, per-capita metrics, rankings) are intentionally **excluded** from the conceptual model, mirroring the removal of derived attributes for 3NF: they are computable from `StormEvent`, `FemaCountyDesignation`, and `CountyDemographic`. In implementation they are materialized as summary tables rebuilt by the ETL job — a deliberate, documented denormalization for read performance, not part of the normalized core.

## Relationships and Cardinalities

| Relationship | Cardinality | Description |
| :-- | :-- | :-- |
| State contains County | 1 to many | Every county belongs to exactly one state; a state contains at least one county (or county-equivalent). |
| County is canonical target of CountyFipsCrosswalk | 1 to many (0..*) | One canonical county may have several historical/variant codes mapping to it; each crosswalk row points to exactly one canonical county. |
| County has CountyDemographic | 1 to many (0..*) | A county has one population record per (vintage, source) loaded; each record belongs to exactly one county. |
| County is location of StormEvent | 1 to many (0..*) | A county can experience many county-coded events; each `CZ_TYPE='C'` event maps to exactly one county. Zone-coded events carry `NULL` FIPS and are not attributed to any county. |
| EventType classifies StormEvent | 1 to many (0..*) | Each event has exactly one NOAA event type; each type classifies many events. |
| StormEpisode groups StormEvent | 1 to many (0..*) | An episode produces one or more events; an event may optionally belong to one episode. |
| FemaDisaster designates FemaCountyDesignation | 1 to many (1..*) | A declared disaster designates at least one area; each designation belongs to exactly one disaster. |
| County designated in FemaCountyDesignation | 1 to many (0..*) | A county may be designated under many disasters; each *county-level* designation references exactly one county. Statewide designations carry `NULL` FIPS. |
| FemaDisaster affects County | many to many | Implemented through the associative entity `FemaCountyDesignation`. The junction carries per-area program flags (IH/IA/PA/HM). |
| AiQueryLog | — | Standalone application entity; no relationships in the MVP (anonymous querying). |

## Normalization

The database is normalized to Third Normal Form (3NF): every non-key attribute depends on the key, the whole key, and nothing but the key. The two raw government sources are heavily denormalized flat files, so most of the design work is decomposition:

* The **NOAA details CSV** repeats state names on every row and repeats the episode narrative on every event of an episode. We extract `State`, `EventType`, and `StormEpisode` to remove these transitive dependencies.
* The **OpenFEMA declarations CSV** repeats disaster-level facts on every designated-county row. We decompose into `FemaDisaster` and `FemaCountyDesignation`.
* The **Census ACS/decennial** extract is keyed by (county, vintage, source), mapping directly to `CountyDemographic`.
* **FIPS code evolution** is isolated in `CountyFipsCrosswalk` so the fact tables reference only canonical codes.

### State

```text
StateCode → StateName, CensusRegion
```

`StateName` and `CensusRegion` depend only on the two-letter code. State is in 3NF.

### County

```text
FIPS → CountyName, StateCode
```

The canonical 5-digit FIPS uniquely identifies each county. No non-key attribute depends on another non-key attribute. County is in 3NF.

### CountyFipsCrosswalk

```text
RawFIPS → CanonicalFIPS, Note
```

Each raw/variant code maps to exactly one canonical FIPS. `CanonicalFIPS` and `Note` depend only on `RawFIPS`. In 3NF.

### CountyDemographic

```text
FIPS, VintageYear, Source → Population
```

`Population` depends on the full composite key: the same county has different populations across vintages, and a vintage/source pair alone does not determine population without the county. No partial or transitive dependencies. In 3NF.

### EventType

```text
EventTypeID → NoaaLabel, NormalizedCategory
NoaaLabel → NormalizedCategory
```

`NoaaLabel` is unique and therefore a candidate key, so `NoaaLabel → NormalizedCategory` does not violate 3NF. In 3NF.

### StormEpisode

```text
EpisodeID → EpisodeNarrative
```

Moving the narrative here eliminates the transitive dependency `EventID → EpisodeID → EpisodeNarrative`. In 3NF.

### StormEvent

```text
EventID → EpisodeID, FIPS, EventTypeID, BeginDateTime, EndDateTime,
          InjuriesDirect, InjuriesIndirect, DeathsDirect, DeathsIndirect,
          PropertyDamageUSD, CropDamageUSD, Magnitude, MagnitudeType,
          TorFScale, FloodCause, SourceCZType, BeginLat, BeginLon,
          EventNarrative
```

`EventID` is NOAA's globally unique event identifier. State facts (→ `State` via `County`), event-type label/category (→ `EventType`), and episode narrative (→ `StormEpisode`) are removed; derivable columns (`YEAR`, `MONTH_NAME`, `STATE_FIPS`) are dropped. `FIPS` is nullable (NULL for zone events) and `PropertyDamageUSD`/`CropDamageUSD` are nullable (NULL for unrecorded damage). Every remaining non-key attribute depends only on `EventID`. In 3NF.

### FemaDisaster

```text
DisasterNumber → DeclarationType, IncidentType, DeclarationTitle,
                 DeclarationDate, FiscalYearDeclared,
                 IncidentBeginDate, IncidentEndDate
```

Extracting these disaster-level facts (which would be partial dependencies under the raw composite key) into a relation keyed by `DisasterNumber` stores each disaster once. In 3NF.

### FemaCountyDesignation

```text
DesignationID → DisasterNumber, FIPS, IsStatewide, DesignatedArea,
                IhProgramDeclared, IaProgramDeclared,
                PaProgramDeclared, HmProgramDeclared
DisasterNumber, DesignatedArea → (all program flags, FIPS, IsStatewide)
```

`DesignationID` is a surrogate key; the natural key `(DisasterNumber, DesignatedArea)` is enforced with a UNIQUE constraint. `DesignatedArea` is always populated (unlike `FIPS`, which is NULL for statewide rows), so it — not `FIPS` — anchors the natural key, avoiding NULLs in the uniqueness constraint. The program flags describe the specific disaster–area pair, depending on the full natural key. In 3NF.

### AiQueryLog

```text
QueryID → QuestionText, GeneratedSQL, Status, LatencyMs, CreatedAt
```

All attributes are facts about a single query and depend only on the key. In 3NF.

## Relational Schema

```text
State (
    StateCode      CHAR(2)      PRIMARY KEY,          -- USPS postal, e.g. 'TX'
    StateFIPS      CHAR(2)      NOT NULL UNIQUE,      -- numeric FIPS, e.g. '48'  <-- the bridge
    StateName      VARCHAR(50)  NOT NULL,
    CensusRegion   VARCHAR(20),                       -- NULL for PR/territories
    CensusDivision VARCHAR(30)                        -- NULL for PR/territories
)

County(
    FIPS         CHAR(5)      PRIMARY KEY,   -- current canonical 5-digit code
    CountyName   VARCHAR(100) NOT NULL,
    StateCode    CHAR(2)      NOT NULL REFERENCES State(StateCode),
    CentroidLat  DECIMAL(9,6),              -- optional, from Gazetteer
    CentroidLon  DECIMAL(9,6),
    IsHistorical BOOLEAN      NOT NULL DEFAULT FALSE  -- TRUE for retired split/merged codes kept for lineage
)

CountyFipsCrosswalk(
    RawFIPS            CHAR(5)     PRIMARY KEY,        
    CanonicalFIPS      CHAR(5)     NOT NULL REFERENCES County(FIPS),
    ChangeType         VARCHAR(10) NOT NULL,           
    CensusEffective    DATE,                           
    NoaaEffective      DATE,                           
    Note               VARCHAR(120)
)

CountyDemographic(
    FIPS: CHAR(5) [PK, FK to County.FIPS],
    VintageYear: INT [PK],
    Source: VARCHAR(10) [PK],          -- 'ACS5' | 'Decennial'
    Population: INT
)

EventType(
    EventTypeID: INT [PK],
    NoaaLabel: VARCHAR(50) [UNIQUE],
    NormalizedCategory: VARCHAR(30)
)

StormEpisode(
    EpisodeID: BIGINT [PK],
    EpisodeNarrative: TEXT
)

StormEvent(
    EventID: BIGINT [PK],
    EpisodeID: BIGINT [FK to StormEpisode.EpisodeID, NULLABLE],
    FIPS: CHAR(5) [FK to County.FIPS, NULLABLE],   -- NULL when SourceCZType = 'Z'
    EventTypeID: INT [FK to EventType.EventTypeID],
    BeginDateTime: DATETIME,
    EndDateTime: DATETIME,
    InjuriesDirect: INT,
    InjuriesIndirect: INT,
    DeathsDirect: INT,
    DeathsIndirect: INT,
    PropertyDamageUSD: BIGINT [NULLABLE],          -- NULL = unrecorded, distinct from 0
    CropDamageUSD: BIGINT [NULLABLE],              -- NULL = unrecorded, distinct from 0
    Magnitude: DECIMAL(10,2),
    MagnitudeType: VARCHAR(10),
    TorFScale: VARCHAR(5),
    FloodCause: VARCHAR(50),
    SourceCZType: CHAR(1),                         -- 'C' or 'Z'
    BeginLat: DECIMAL(9,4),
    BeginLon: DECIMAL(9,4),
    EventNarrative: TEXT
)

FemaDisaster(
    DisasterNumber: INT [PK],
    DeclarationType: CHAR(2),
    IncidentType: VARCHAR(40),
    DeclarationTitle: VARCHAR(120),
    DeclarationDate: DATE,
    FiscalYearDeclared: INT,
    IncidentBeginDate: DATE,
    IncidentEndDate: DATE
)

FemaCountyDesignation(
    DesignationID: INT [PK],
    DisasterNumber: INT [FK to FemaDisaster.DisasterNumber],
    FIPS: CHAR(5) [FK to County.FIPS, NULLABLE],   -- NULL when IsStatewide = true
    IsStatewide: BOOLEAN,
    DesignatedArea: VARCHAR(120),
    IhProgramDeclared: BOOLEAN,
    IaProgramDeclared: BOOLEAN,
    PaProgramDeclared: BOOLEAN,
    HmProgramDeclared: BOOLEAN,
    UNIQUE(DisasterNumber, DesignatedArea)
)

AiQueryLog(
    QueryID: INT [PK],
    QuestionText: TEXT,
    GeneratedSQL: TEXT,
    Status: VARCHAR(10),                           -- 'ok' | 'blocked' | 'error'
    LatencyMs: INT,
    CreatedAt: DATETIME
)
```

---

## Appendix A — Source-to-Schema Mapping (Data Source Verification)

### A.1 NOAA Storm Events — `StormEvents_details-ftp_v1.0_dYYYY_*.csv.gz`

Bulk yearly files; scoped to **1996–present** (48 standardized event types, populated episode IDs). One row = one event.

| Raw column(s) | Disposition | Target |
| :-- | :-- | :-- |
| `EVENT_ID` | Keep — natural PK | `StormEvent.EventID` |
| `EPISODE_ID`, `EPISODE_NARRATIVE` | Keep — narrative moved to episode level (3NF); `EpisodeID` FK is nullable for events lacking one | `StormEpisode` |
| `STATE`, `STATE_FIPS` | Used in ETL to build/resolve FIPS, then dropped (recoverable via County→State) | `County.FIPS` join |
| `CZ_TYPE`, `CZ_FIPS`, `CZ_NAME` | When `CZ_TYPE='C'`: FIPS = `STATE_FIPS` + zero-padded `CZ_FIPS`, then resolved through `CountyFipsCrosswalk` to canonical. When `CZ_TYPE='Z'`: `FIPS` left **NULL** (a zone spans multiple counties and cannot be attributed to one); `SourceCZType` records the original type. | `StormEvent.FIPS`, `StormEvent.SourceCZType` |
| `EVENT_TYPE` | Keep — normalized to lookup | `EventType` |
| `BEGIN_DATE_TIME`, `END_DATE_TIME`, `CZ_TIMEZONE` | Keep — parsed to UTC datetimes | `StormEvent.BeginDateTime/EndDateTime` |
| `BEGIN_YEARMONTH/DAY/TIME`, `END_*`, `YEAR`, `MONTH_NAME` | Drop — derivable from datetimes | — |
| `INJURIES_DIRECT/INDIRECT`, `DEATHS_DIRECT/INDIRECT` | Keep (0 is a real recorded value; `NOT NULL`) | casualty columns |
| `DAMAGE_PROPERTY`, `DAMAGE_CROPS` | Keep — strings (`"10.00K"`, `"2.5M"`, `""`) parsed to integer USD; **`""`→`NULL`, kept distinct from `0`** | `PropertyDamageUSD`, `CropDamageUSD` (nullable) |
| `MAGNITUDE`, `MAGNITUDE_TYPE`, `TOR_F_SCALE`, `FLOOD_CAUSE`, `CATEGORY` | Keep magnitude/scale/cause; drop `CATEGORY` (sparse) | event detail columns |
| `TOR_LENGTH/WIDTH`, `TOR_OTHER_*` | Drop for MVP | — |
| `SOURCE`, `WFO`, `DATA_SOURCE` | Drop — reporting metadata | — |
| `BEGIN_LAT/LON` | Keep (mapping); `END_LAT/LON` dropped for MVP | `BeginLat`, `BeginLon` |
| `BEGIN/END_RANGE/AZIMUTH/LOCATION` | Drop — relative-location text | — |
| `EVENT_NARRATIVE` | Keep — event-level text | `StormEvent.EventNarrative` |

### A.2 OpenFEMA Disaster Declarations Summaries v2 — `/api/open/v2/DisasterDeclarationsSummaries`

One row = one disaster × one designated area. Declarations 1953–present; types `DR`/`EM`/`FM`. Cross-source features may restrict to 1996+ to match NOAA.

| Raw field(s) | Disposition | Target |
| :-- | :-- | :-- |
| `disasterNumber` | Keep — disaster PK | `FemaDisaster.DisasterNumber` |
| `declarationType`, `incidentType`, `declarationTitle`, `declarationDate`, `fyDeclared`, `incidentBeginDate`, `incidentEndDate` | Keep — disaster-level (deduplicated across area rows) | `FemaDisaster` |
| `fipsStateCode`, `fipsCountyCode` | County code `≠ 000`: zero-pad + concatenate → resolve via `CountyFipsCrosswalk` → canonical FIPS, `IsStatewide=false`. County code `= 000`: `FIPS=NULL`, `IsStatewide=true`. | `FemaCountyDesignation.FIPS`, `IsStatewide` |
| `designatedArea`, `placeCode` | Keep area text (natural key); drop `placeCode` after dedup | `DesignatedArea` |
| `ihProgramDeclared`, `iaProgramDeclared`, `paProgramDeclared`, `hmProgramDeclared` | Keep — vary per designated area | program flag columns |
| `femaDeclarationString`, `state` | Drop — derivable | — |
| `declarationRequestNumber`, `disasterCloseoutDate`, `lastIAFilingDate`, `tribalRequest`, `region`, `id`, `hash`, `lastRefresh` | Drop for MVP | — |

### A.3 Census — ACS 5-Year (`api.census.gov/data/{vintage}/acs/acs5`) + Decennial for pre-2009

Query: `get=NAME,B01003_001E&for=county:*`. One row = one county per vintage. Decennial (2000, 2010) supplements the 1996–2008 gap where ACS 5-year is unavailable.

| Raw field | Disposition | Target |
| :-- | :-- | :-- |
| `state` + `county` (2-digit + 3-digit) | Concatenated → 5-digit FIPS (canonical; seeds `County`) | `CountyDemographic.FIPS` |
| `B01003_001E` (Total Population) | Keep | `CountyDemographic.Population` |
| `NAME` ("Travis County, Texas") | Used once to seed `County.CountyName` / validate FIPS, then dropped | `County.CountyName` |
| vintage (from request URL) | Keep | `CountyDemographic.VintageYear` |
| source (ACS5 / Decennial) | Keep — discriminates overlapping vintages | `CountyDemographic.Source` |

**Cross-source join strategy:** all three sources meet on the **canonical** 5-digit county FIPS — never on names. `County` and `State` are seeded from Census (most complete current authority) as the canonical set; every NOAA/FEMA raw code is resolved through `CountyFipsCrosswalk` **before** validation, so historical/renamed codes map to their canonical county instead of failing. Only codes with no canonical mapping are quarantined to an ETL reject table for review — reducing false quarantines to genuinely unknown geography rather than legitimate historical events.
```
