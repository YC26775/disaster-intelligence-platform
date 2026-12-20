# Database Design — Disaster Intelligence Platform

> **Scope.** This document is the schema: the entity model, the normalization
> argument, the relational definitions, and how each source field maps into them.
>
> It describes **what the schema is and why it has that shape**. It does *not* narrate
> the data defects that forced those shapes — that investigation log lives in
> [`data_integration_challenges.md`](data_integration_challenges.md), which is where the
> numbered corrections (#1–#33) referenced throughout this document are recorded.
>
> Related: [`architecture.md`](architecture.md) for the system diagram,
> [`api_design.md`](api_design.md) for the rules a query must respect.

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
        +varchar FipsSource
        +char5 SourceZone
        +boolean IsMarine [generated]
        +varchar CzTimezone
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
        +int DisasterNumber [PK, FK]
        +char5 FIPS [PK, FK]
        +boolean IhProgramDeclared
        +boolean IaProgramDeclared
        +boolean PaProgramDeclared
        +boolean HmProgramDeclared
    }
    class FemaAreaDesignation {
        +int DisasterNumber [PK, FK]
        +char2 StateFIPS [PK]
        +varchar5 PlaceCode [PK]
        +varchar AreaKind
        +varchar DesignatedArea
        +boolean IhProgramDeclared
        +boolean IaProgramDeclared
        +boolean PaProgramDeclared
        +boolean HmProgramDeclared
    }
    class NoaaStateCrosswalk {
        +char2 NoaaStateFIPS [PK]
        +char2 StateFIPS [FK]
        +varchar Note
    }
    class ZoneCountyCrosswalk {
        +char2 StateCode [PK, FK]
        +char3 Zone [PK]
        +char5 FIPS [PK, FK]
        +varchar ZoneName
        +date CrosswalkVintage
    }
    class StormEventCounty {
        +bigint EventID [PK, FK]
        +char5 FIPS [PK, FK]
        +decimal Allocation
        +varchar AllocationMethod
        +varchar ZoneResolution
    }
    class FemaDisasterCost {
        +int DisasterNumber [PK, FK]
        +int IaApprovedCount
        +decimal IhpApprovedUSD
        +decimal HaApprovedUSD
        +decimal OnaApprovedUSD
        +decimal PaObligatedUSD
        +decimal PaCatAbUSD
        +decimal PaCatC2gUSD
        +decimal HmgpObligatedUSD
        +date PaLoadDate
        +date IaLoadDate
        +datetime SourceRefresh
    }
    class FemaPaCountyObligation {
        +int DisasterNumber [PK, FK]
        +char5 FIPS [PK, FK]
        +int ProjectCount
        +decimal ProjectAmountUSD
        +decimal FederalShareUSD
        +decimal TotalObligatedUSD
        +decimal MitigationUSD
        +date FirstObligationDate
        +date LastObligationDate
    }
    class FemaPaStateObligation {
        +int DisasterNumber [PK, FK]
        +char2 StateFIPS [PK]
        +varchar ObligationScope [PK]
        +int ProjectCount
        +decimal ProjectAmountUSD
        +decimal FederalShareUSD
        +decimal TotalObligatedUSD
        +decimal MitigationUSD
    }
    State "1" --> "1..*" County : contains (1-to-Many)
    County "1" --> "0..*" CountyFipsCrosswalk : canonical target of (1-to-Many)
    County "1" --> "0..*" CountyDemographic : has population vintages (1-to-Many)
    County "1" --> "0..*" StormEvent : location of (1-to-Many)
    County "1" --> "0..*" FemaCountyDesignation : designated in (1-to-Many)
    EventType "1" --> "0..*" StormEvent : classifies (1-to-Many)
    StormEpisode "1" --> "1..*" StormEvent : groups (1-to-Many)
    FemaDisaster "1" --> "0..*" FemaCountyDesignation : designates counties (1-to-Many)
    FemaDisaster "1" --> "0..*" FemaAreaDesignation : designates non-county areas (1-to-Many)
    FemaDisaster "0..*" --> "0..*" County : affects via FemaCountyDesignation
    StormEvent "1" --> "0..*" StormEventCounty : attributed to counties (1-to-Many)
    County "1" --> "0..*" StormEventCounty : receives attribution (1-to-Many)
    County "1" --> "0..*" ZoneCountyCrosswalk : overlapped by zone (1-to-Many)
    State "1" --> "0..*" NoaaStateCrosswalk : canonical target of (1-to-Many)
    FemaDisaster "1" --> "0..1" FemaDisasterCost : has published financials (1-to-ZeroOrOne)
    FemaDisaster "1" --> "0..*" FemaPaCountyObligation : obligates dollars to counties (1-to-Many)
    FemaDisaster "1" --> "0..*" FemaPaStateObligation : obligates dollars with no county (1-to-Many)
    County "1" --> "0..*" FemaPaCountyObligation : receives federal dollars (1-to-Many)
    County "1" --> "0..*" CountyYearSummary : rolled up into (1-to-Many)
    StormEventCounty ..> CountyYearSummary : aggregated into (derived)
```

> `CountyFipsCrosswalk` is an ETL-support entity that maps every historical or variant FIPS code observed in NOAA/FEMA to the current canonical `County.FIPS`. `FemaAreaDesignation` holds the FEMA designations that have **no county** — statewide declarations and tribal/reservation areas — so that `FemaCountyDesignation.FIPS` can be `NOT NULL` and act as a true junction between `FemaDisaster` and `County`.
>
> **The three cost entities are deliberately separate from the designation entities.** A designation is an *administrative act* (this county was declared eligible); an obligation is *money actually committed*. They have different grains, different coverage and different refresh cycles, and the same disaster can designate 254 counties while obligating project dollars in 63 of them. Merging them would force NULL money columns onto every designation row and make "FEMA never published financials for this disaster" indistinguishable from "FEMA obligated nothing" — see corrections #30 and #33.
>
> **`FemaPaStateObligation` exists for the same structural reason as `FemaAreaDesignation`**: 52.9% of Public Assistance dollars are obligated at state scope and have no county. Holding them in `FemaPaCountyObligation` would force `FIPS` nullable, put NULLs in the natural key, and make the county grain unenforceable — and, far worse, it would invite attributing them to the county code FEMA supplies, which is the applicant's address rather than the damage location (correction #31).

## Assumptions

| Entity | Application Assumptions & Constraints | Why it is an Entity (Not an Attribute) |
| :-- | :-- | :-- |
| **State** | Represents a U.S. state or territory, identified by its two-letter postal code. We assume each state belongs to exactly one Census region, used for regional queries such as "the Midwest." | Must be an entity because `StateName` and `CensusRegion` depend on `StateCode`, not on the county's FIPS. Storing them on `County` would create a transitive dependency (FIPS → StateCode → StateName) and duplicate state facts across ~3,100 county rows. |
| **County** | Represents a U.S. county or county-equivalent (parish, borough, independent city), identified by its **current canonical** 5-digit FIPS. FIPS is the canonical join key across all three sources; names are never used for joins. We assume the `County` dimension is the **union of all counties referenced by any source across the full time range**, seeded from Census and reconciled through `CountyFipsCrosswalk`, so a county that was renamed or recoded over time resolves to exactly one canonical row. | Must be an entity because it is the central geographic anchor: storm events, FEMA designations, and demographics all reference counties, so county facts must be stored exactly once. |
| **CountyFipsCrosswalk** | Represents the mapping from any raw FIPS code seen in NOAA or FEMA (including retired or renamed codes) to the current canonical `County.FIPS`. We assume a small, curated set of known code changes (e.g., Shannon County SD `46113` → Oglala Lakota `46102` in 2015; Miami-Dade `12025` → `12086`; Connecticut's shift from counties to planning regions; Virginia independent cities). CountyFipsCrosswalk holds only the exceptions — codes that changed. Every code not in the crosswalk resolves to itself (identity). ETL resolves raw → canonical **before** validating against `County`; only genuinely unmappable codes are quarantined. | Must be an entity because FIPS is a **slowly-changing dimension**: the same physical county can carry different codes across the 1996–present range. A static zero-pad-and-validate would silently quarantine legitimate historical events. The mapping is a fact about a code, not about any event, so it lives in its own relation. |
| **CountyDemographic** | Represents a county's population for a given year and source vintage. We assume one population value per (county, year, source). Each Census PEP vintage restates its whole back-series, so **vintages own non-overlapping year ranges** and are never blended: `CO-99-10` (1996–1999), `PEP-V2010` (2000–2009), `PEP-V2020` (2010–2019), `PEP-V2025` (2020–2025) — **96,610 rows**, contiguous 1996→2025, zero `(FIPS, year)` collisions. **Per-capita is therefore defined for the full NOAA range from 1996**, superseding the earlier ACS-based limitation. **Puerto Rico is included** (2,340 rows from four PR-specific Census products, of which 234 are geometrically interpolated for 1996–1998 and tagged `PR-99-1-INT` — the only modelled values in the database; see corrections #22–#23). **Four disclosures remain** — island areas have no annual Census series at all; Connecticut's events and its post-2020 population sit on two geographies that never meet; two counties created mid-range receive events from before they existed; and the 1999→2000 boundary carries a real +2.9% national discontinuity because `CO-99-10` is the *postcensal* 1990s series. The first three are a closed set of 2,098 county-attributed rows (0.119%), asserted by `verify/noaa.sql` test 28. See **Known gaps** in Appendix A.3 for the full table. | Must be an entity rather than a `Population` attribute on `County` because population changes across vintages. A single county has many historical population records; storing one value on County would lose history or violate 1NF. |
| **EventType** | Represents NOAA's event classification. We assume the ~48 standardized NOAA labels (post-1996) each map to one analytical category (e.g., "Flash Flood," "Coastal Flood," "Flood" → "Flood") to support cross-type comparisons. | Must be an entity because the label→category mapping is a fact about the event type, not the individual event. Storing `NormalizedCategory` per event would duplicate the mapping millions of times and risk update anomalies. |
| **StormEpisode** | Represents an NWS storm episode — a single weather system producing multiple events (NOAA `EPISODE_ID`). Scope is 1996–present; we assume episode IDs are usually but not always populated, so the link from event to episode is optional. | Must be an entity because `EPISODE_NARRATIVE` depends on `EPISODE_ID`, not `EVENT_ID`. Keeping it on `StormEvent` would be a transitive dependency and duplicate long narrative text across every event in the episode. |
| **StormEvent** | Represents a single NOAA storm event record. Damage strings (`"10.00K"`, `"2.5M"`, `""`) are parsed in ETL to integer USD, with `""`→`NULL` (unknown), never `0`. Only `CZ_TYPE='C'` events receive a county FIPS on this relation; `CZ_TYPE='Z'` (forecast-zone) and `'M'` (marine) events keep `FIPS = NULL` with the original type in `SourceCZType`. **`StormEvent.FIPS` must never be read directly for county analysis** — zone events are no longer excluded, they reach counties through the `StormEventCounty` bridge at 1/N weight, and reading `FIPS` would silently drop them again. County-grain coverage is **94.9% of land events**; the remainder is quarantined with a reason rather than dropped. Marine events (`IsMarine`) are **out of scope**, not failures: open water is in no county, and they still count toward national damage and casualty totals. | Must be an entity because it is the core fact of the platform: one row per observed event, with its own identity (`EVENT_ID`), lifecycle dates, and measures. |
| **FemaDisaster** | Represents one federally declared disaster (unique `disasterNumber`). Disaster-level facts (type DR/EM/FM, incident type, title, dates) are identical across every county row of the raw file. FEMA declarations span 1953–present; cross-source "declaration trigger" analysis may restrict FEMA to 1996+ to match NOAA's window. | Must be an entity because the raw OpenFEMA dataset is denormalized: one disaster repeats its title, type, and dates across every designated county. Extracting disaster-level facts stores them once and removes partial dependencies. |
| **FemaCountyDesignation** | Represents the designation of **one county** under one disaster, with the assistance programs (IH/IA/PA/HM) activated for it. Grain is one row per (disaster, county); `FIPS` is `NOT NULL`. FEMA's raw file is *sub-county* — 1,627 rows across 204 disasters name townships, plantations and cities inside a county (disaster 4522 lists 111 separate areas inside Aroostook County, ME) — so the loader **collapses sub-county rows to their county and ORs the program flags**. This reduces 68,490 raw county-level rows to 67,649. **Known loss:** 48 (disaster, county) pairs have conflicting flags between their sub-areas, so a county where only one township received IA reads as "IA declared." Accepted because every downstream feature (rankings, per-capita, assistance analysis) operates at county grain; the sub-county detail remains recoverable from the raw landing table. | Modeled as a junction entity resolving the many-to-many between `FemaDisaster` and `County`. It carries its own attributes (program flags), so it cannot collapse into either parent. |
| **FemaAreaDesignation** | Represents a designation that has **no county** — either a genuine statewide declaration (`fipsCountyCode = '000' AND placeCode = '0'`, 464 rows) or a sub-state area (`fipsCountyCode = '000'` with a real place code, 1,134 rows across 358 distinct areas). `AreaKind` (`'statewide'` \| `'sub_state'`) names which. The sub-state rows are overwhelmingly tribal/reservation areas, but the value is deliberately not `'tribal'` — FEMA provides no area-level tribal flag, and a minority of these rows are non-tribal county-equivalents. `StateFIPS` is stored as the **raw 2-digit code with no FK to `State`**, because FEMA carries MH, FM and PW (Marshall Islands, Micronesia, Palau) which have no `State` row; it cannot be derived from `FIPS` here because there is none. | Must be a separate entity because these rows have no county and therefore cannot participate in the `FemaDisaster`↔`County` junction. Holding them in the same relation would force `FIPS` to be nullable, which in turn puts NULLs in the natural key and makes the county grain unenforceable. Splitting them is what lets `FemaCountyDesignation` have a clean composite PK. |
| **NoaaStateCrosswalk** | Maps NOAA's own **state** numbering to Census FIPS. NOAA numbers the territories its own way — PR = 99, VI = 96, AS = 97, GU = 98 — so every state-keyed lookup missed for them. Exceptions-only, like `CountyFipsCrosswalk`: 4 rows, with the identity mapping as the default. **The county code is deliberately NOT remapped** — NOAA's `CZ_FIPS` for Puerto Rico is an internal pseudo-zone number, so rebuilding `99011` as `72011` would yield a real but *wrong* municipio. The canonical state feeds only the evidence-based name lookup. | An ETL-support entity for the same reason as `CountyFipsCrosswalk`: source-specific coding quirks belong in a lookup, not hardcoded in a loader, so the exception list is inspectable and testable rather than buried in a `CASE`. |
| **FemaDisasterCost** | Represents the **money FEMA published for one disaster**, across every program (IHP/HA/ONA for households, PA for public infrastructure, HMGP for mitigation). Grain is one row per disaster; 3,975 of 5,214 disasters have one. We assume a missing row means *FEMA never published financials*, which is **not** the same as *FEMA obligated nothing* — so money columns are nullable and NULL is never coerced to 0. Coverage is uneven and must be disclosed: PA totals exist for 3,000 disasters (74.9%), IHP for only 615 (15.4%). `SourceRefresh` is a **disclosure column, not metadata**: obligations accrue for years, so every figure means *obligated as of that date*, never *final cost*. Money may be **negative** — deobligation after audit is real (disaster 3428, COVID-19, nets −$23,499,530.30). | A separate entity, not columns on `FemaDisaster`, because it has different coverage (3,975 vs 5,214), a different source file, and its own refresh cycle. Merging would put NULLs on 1,239 disasters and destroy the ability to express "not published" as an absent row. |
| **FemaPaCountyObligation** | Represents the **federal Public Assistance dollars obligated for one disaster in one county**, aggregated from 847,001 individual project worksheets. Grain is one row per (disaster, county); `FIPS` is `NOT NULL`. We assume FEMA's stated county is authoritative **only when its stated county NAME corroborates the code** — see correction #31. **No allocation model is involved**: unlike `StormEventCounty`, where a zone spans N counties and a weight must be invented, FEMA reports the county directly, so these are *reported* dollars, not modelled ones. Project-level detail (damage category, applicant, worksheet) is preserved in the raw landing table, not discarded. | A junction entity resolving the many-to-many between `FemaDisaster` and `County` for *money*, distinct from `FemaCountyDesignation`, which resolves the same pair for *eligibility*. It carries its own measures, so it cannot collapse into either parent — and it must not collapse into `FemaCountyDesignation`, whose rows exist for counties that received no dollars at all. |
| **FemaPaStateObligation** | Represents PA dollars that have **no county** — either FEMA explicitly scoped them `Statewide` (117,228 project rows, $142.1B) or supplied no county code (14,587 rows, $8.1B). `ObligationScope` names which, because the two carry different confidence: the first is a scope *declaration*, the second is *missing data*. `StateFIPS` is the raw 2-digit code with **no FK to `State`**, matching `FemaAreaDesignation`, because FEMA carries MH/FM/PW. | Must be separate: these rows have no county and cannot join `County`. More importantly, **52.9% of all PA money lands here**, so it is not an edge case — it is the majority of the dollars, and any county-grain ranking is built on the minority. |
| **CountyYearSummary** | The **serving layer**: NOAA measures pre-aggregated to one row per (county, year, category) — 389,536 rows. Derived and rebuildable; nothing here is a source of truth. It exists because `/rankings` and `/trends` would otherwise join 1.8M bridge rows on every request, and because the five rules of `api_design.md` §1 (read the bridge, weight by allocation, exclude marine, keep measures exact, leave population nullable) are applied **once here** instead of being re-remembered by every query. Carries **two** event counts — `EventCount` (whole events touching the county; correct for "how often is this county hit", sums HIGHER than the national total) and `EventCountWeighted` (sums to the true national total). Measures are unconstrained `NUMERIC`, because 1/N allocation makes them fractional and rounding to cents broke exact conservation by $0.32 across $390.7B. | A table rather than a view: it is rebuilt by the ETL and read thousands of times between rebuilds, which is the definition of a materialised aggregate. It is **not** part of the normalized core — it is a deliberate, documented denormalization for read performance, the same category as the summary tables noted under *Derived data* above. |

> **Derived data note.** Analytical aggregates (county-year damage totals, per-capita metrics, rankings) are intentionally **excluded** from the conceptual model, mirroring the removal of derived attributes for 3NF: they are computable from `StormEvent`, `FemaCountyDesignation`, and `CountyDemographic`. In implementation they are materialized as summary tables rebuilt by the ETL job — a deliberate, documented denormalization for read performance, not part of the normalized core.

## Relationships and Cardinalities

| Relationship | Cardinality | Description |
| :-- | :-- | :-- |
| State contains County | 1 to many | Every county belongs to exactly one state; a state contains at least one county (or county-equivalent). |
| County is canonical target of CountyFipsCrosswalk | 1 to many (0..*) | One canonical county may have several historical/variant codes mapping to it; each crosswalk row points to exactly one canonical county. |
| County has CountyDemographic | 1 to many (0..*) | A county has one population record per (vintage, source) loaded; each record belongs to exactly one county. |
| County is location of StormEvent | 1 to many (0..*) | A county can experience many county-coded events; each `CZ_TYPE='C'` event maps to exactly one county. Zone- and marine-coded events carry `NULL` FIPS here. **Zone events are no longer unattributed** — they reach counties through `StormEventCounty`; see the two rows below. `StormEvent.FIPS` must never be read directly for county analysis. |
| EventType classifies StormEvent | 1 to many (0..*) | Each event has exactly one NOAA event type; each type classifies many events. |
| StormEpisode groups StormEvent | 1 to many (0..*) | An episode produces one or more events; an event may optionally belong to one episode. |
| FemaDisaster designates FemaCountyDesignation | 1 to many (0..*) | A disaster designates zero or more counties (zero when it is statewide- or tribal-only); each designation belongs to exactly one disaster. |
| FemaDisaster designates FemaAreaDesignation | 1 to many (0..*) | A disaster designates zero or more non-county areas (statewide or tribal); each belongs to exactly one disaster. Every disaster has at least one designation across the two relations combined. |
| County designated in FemaCountyDesignation | 1 to many (0..*) | A county may be designated under many disasters; each designation references exactly one county. `FIPS` is `NOT NULL` — designations with no county live in `FemaAreaDesignation`. |
| FemaDisaster affects County | many to many | Implemented through the associative entity `FemaCountyDesignation`, whose composite PK `(DisasterNumber, FIPS)` *is* the junction. It carries per-county program flags (IH/IA/PA/HM). |
| StormEvent attributed to County via StormEventCounty | many to many | The bridge is the **only** county-grain access path, county-coded events included (weight 1.0), so no caller can forget the allocation. A zone event fans out to every county its zone overlaps at 1/N. 1,660,974 of 1,801,528 events are attributed; 51,373 are marine (`IsMarine`, no county by nature) and 89,181 are quarantined. |
| County overlapped by ZoneCountyCrosswalk | 1 to many (0..*) | One NWS forecast zone overlaps one or more counties; 89% overlap exactly one. `CrosswalkVintage` is load-bearing — the file is a current snapshot and NWS reuses zone numbers. |
| FemaDisaster has FemaDisasterCost | 1 to zero-or-one | A disaster has at most one published financial summary. **Absence is meaningful** and means *not published*, not *zero*. 3,975 of 5,214 disasters have one. |
| FemaDisaster obligates FemaPaCountyObligation | 1 to many (0..*) | A disaster obligates PA dollars in zero or more counties; each obligation belongs to exactly one disaster. Zero is common — only 1,626 disasters have county-level project detail at all. |
| FemaDisaster obligates FemaPaStateObligation | 1 to many (0..*) | A disaster obligates zero or more state-scoped amounts. Every PA dollar is in exactly one of the two obligation relations or quarantined; the three-way split reconciles to the cent. |
| County receives FemaPaCountyObligation | 1 to many (0..*) | A county may receive obligations under many disasters; each references exactly one county. |
| FemaDisaster funds County | many to many | Implemented through `FemaPaCountyObligation`. **Distinct from `FemaDisaster affects County`**: designation is eligibility, obligation is money. A county can be designated and receive nothing. |

## Normalization

**Twelve of the seventeen relations are in Boyce-Codd Normal Form** — every determinant is a superkey, which is strictly stronger than the 3NF this section originally claimed. Four carry a **documented partial or transitive dependency**, and one is a **derived aggregate** to which normal forms do not usefully apply. Each departure is named below with its measured redundancy and the reason it is kept; none is an oversight, and none affects correctness.

> **Why 3NF was the stated target, and why BCNF is the honest answer.** 3NF is the usual target because a lossless, *dependency-preserving* 3NF decomposition always exists, while a dependency-preserving BCNF decomposition sometimes does not — the classic case being overlapping candidate keys, as in `R(A,B,C)` with `AB → C` and `C → B`. That trade never arises in this schema: no relation here is in 3NF but not BCNF. Where a relation falls short it falls short of 3NF *or even 2NF*, for reasons of deliberate denormalization rather than dependency preservation. Claiming 3NF therefore both over-claimed (for four relations) and under-claimed (for the other twelve).

The two raw government sources are heavily denormalized flat files, so most of the design work is decomposition:

* The **NOAA details CSV** repeats state names on every row and repeats the episode narrative on every event of an episode. We extract `State`, `EventType`, and `StormEpisode` to remove these transitive dependencies.
* The **OpenFEMA declarations CSV** repeats disaster-level facts on every designated-county row. We decompose into `FemaDisaster` and `FemaCountyDesignation`.
* The **Census ACS/decennial** extract is keyed by (county, vintage, source), mapping directly to `CountyDemographic`.
* **FIPS code evolution** is isolated in `CountyFipsCrosswalk` so the fact tables reference only canonical codes.
* The **NWS Zone-County Correlation file** is a many-to-many overlap list; it becomes `ZoneCountyCrosswalk`, and the resulting event↔county multiplicity is resolved by the `StormEventCounty` bridge rather than by duplicating fact rows.
* The **OpenFEMA cost files** are decomposed by *grain*, not by entity: disaster-level totals become `FemaDisasterCost`, while 847,001 project worksheets aggregate into `FemaPaCountyObligation` (county-scoped) and `FemaPaStateObligation` (no county). Project-level detail stays in the raw landing table.

### State

```text
StateCode → StateFIPS, StateName, CensusRegion, CensusDivision
CensusDivision → CensusRegion                     -- transitive, 3NF violation
```

`StateFIPS` and `StateName` are also unique, so there are three candidate keys. But `CensusDivision` determines `CensusRegion` and is **not** a candidate key, so `StateCode → CensusDivision → CensusRegion` is a **transitive dependency** and the relation is in 2NF, not 3NF. Measured: all 9 Census divisions map to exactly one region, with 4–9 states each; zero counterexamples.

> **Why it is kept, deliberately.** The textbook fix is a `CensusDivision(Division → Region)` parent, which would store 9 rows to remove a value repeated across 50 states. The relation is a 56-row static dimension, loaded once from a fixed federal classification that has not changed since 1950 and is not expected to; there are no independent writers and the loader replaces the table wholesale, so the update anomaly 3NF protects against cannot arise. The cost of the join on every regional query is not repaid by any risk it removes. This is a conscious denormalization of a static lookup, not an oversight — but it *is* a 3NF violation and is recorded as one rather than asserted away.

### County

```text
FIPS → CountyName, StateCode
```

The canonical 5-digit FIPS uniquely identifies each county. `(CountyName, StateCode)` is also unique and so is a second candidate key; no non-key attribute determines any other. Every determinant is a superkey. **In BCNF.**

### CountyFipsCrosswalk

```text
RawFIPS → CanonicalFIPS, Note
```

Each raw/variant code maps to exactly one canonical FIPS. `CanonicalFIPS` and `Note` depend only on `RawFIPS`, which is the sole determinant and the key. **In BCNF.**

### CountyDemographic

```text
FIPS, VintageYear, Source → Population
```

`Population` depends on the full composite key: the same county has different populations across vintages, and a vintage/source pair alone does not determine population without the county — measured, 34 `(VintageYear, Source)` pairs carry more than one population, so the partial dependency is refuted by data, not assumed away. No partial or transitive dependencies; the key is the only determinant. **In BCNF.**

### EventType

```text
EventTypeID → NoaaLabel, NormalizedCategory
NoaaLabel → NormalizedCategory
```

`NoaaLabel` is `UNIQUE` and therefore a second candidate key. Both determinants are superkeys, so `NoaaLabel → NormalizedCategory` violates nothing. **In BCNF.**

### StormEpisode

```text
EpisodeID → EpisodeNarrative
```

Moving the narrative here eliminates the transitive dependency `EventID → EpisodeID → EpisodeNarrative`. `EpisodeID` is the only determinant. **In BCNF.**

### StormEvent

```text
EventID → EpisodeID, FIPS, EventTypeID, BeginDateTime, EndDateTime,
          InjuriesDirect, InjuriesIndirect, DeathsDirect, DeathsIndirect,
          PropertyDamageUSD, CropDamageUSD, Magnitude, MagnitudeType,
          TorFScale, FloodCause, SourceCZType, FipsSource, SourceZone,
          CzTimezone, BeginLat, BeginLon, EventNarrative

IsMarine = f(SourceCZType, SourceZone)          -- GENERATED, not stored input
```

`EventID` is NOAA's globally unique event identifier. State facts (→ `State` via `County`), event-type label/category (→ `EventType`), and episode narrative (→ `StormEpisode`) are removed; derivable columns (`YEAR`, `MONTH_NAME`, `STATE_FIPS`) are dropped. `FIPS` is nullable (NULL for zone and marine events) and `PropertyDamageUSD`/`CropDamageUSD` are nullable (NULL for unrecorded damage). Every remaining non-key attribute depends only on `EventID`, and no non-key attribute determines another — the two plausible candidates were tested and refuted (`SourceZone → CzTimezone`, 187 counterexamples; `EpisodeID → FIPS`, 83,766). **In BCNF.**

> **`IsMarine` is a computed column and no normal form is violated.** It is a strict function of two attributes of the same row and is declared `GENERATED ALWAYS ... STORED`, so the database derives it — no writer can set it, and it cannot disagree with its inputs. It exists because the predicate is non-obvious and safety-critical: `SourceCZType='M'` alone misses 43,860 `'Z'` rows filed under marine pseudo-states (`GULF OF MEXICO`, `LAKE ERIE`), which are the **larger** group by nearly 6:1. Leaving it to each caller means the Gulf of Mexico eventually appears in a county ranking. See correction #29.
>
> Marine events are **out of scope**, not rejected: they are complete, correct rows that simply cannot have a county, and they still count toward national damage and casualty totals. Recording them in `reject_rows` instead — the first attempt — cost 78 MB of duplicated payload conveying nothing derivable and made "correct by nature" the largest entry in the quarantine (correction #29a). They belong in **neither** quarantine table: not a load failure, not an attribution failure (correction #34).

### NoaaStateCrosswalk

```text
NoaaStateFIPS → StateFIPS, Note
```

Keyed on the code as NOAA writes it; `StateFIPS` is the canonical Census code and `Note` documents the single mapping. Both depend only on the key, which is the sole determinant. **In BCNF.**

> Exceptions-only, exactly like `CountyFipsCrosswalk`: the table holds **4 rows**, not 57, because the resolver defaults to the identity mapping (`COALESCE(x.StateFIPS, raw_code)`). A full state-to-state table would have to be kept in sync with `State` forever and would hide the four rows that actually matter. A `CHECK (NoaaStateFIPS <> StateFIPS)` enforces that no identity row can be inserted, so the table cannot silently grow into the thing it was designed not to be.

### ZoneCountyCrosswalk

```text
StateCode, Zone, FIPS → ZoneName, CrosswalkVintage
```

The key is all three components because a zone is a many-to-many between the NWS zone grid and counties: one zone overlaps several counties, and one county is overlapped by several zones. `ZoneName` is functionally dependent on `(StateCode, Zone)` alone, not on the whole key — a **partial dependency**, and therefore a 2NF violation on a strict reading.

> **Why it is kept anyway, deliberately.** Decomposing into a `Zone(StateCode, Zone → ZoneName, CrosswalkVintage)` parent plus a `ZoneCounty(StateCode, Zone, FIPS)` child would be textbook-correct and buys nothing here: the crosswalk is a small (4,807-row), fully-derived, rebuilt-from-file ETL support table with no independent writers, so the update anomalies 2NF protects against cannot arise — the loader replaces the whole table or nothing. The redundancy is bounded (each zone name repeats once per overlapped county, and 89% of zones overlap exactly one). This is a conscious, documented denormalization of a support relation, in the same category as the summary tables noted under Assumptions, not an oversight.

### StormEventCounty

```text
EventID, FIPS → Allocation, AllocationMethod, ZoneResolution
EventID → Allocation, AllocationMethod, ZoneResolution   -- partial, 2NF violation
```

The bridge that resolves the many-to-many between `StormEvent` and `County`. **All three non-key attributes are determined by `EventID` alone** — a proper subset of the key — so all three are **partial dependencies** and the relation is in 1NF, not 2NF.

> **An earlier version of this document claimed the opposite**, arguing that "`Allocation` is 1.0 for a county-coded event and 1/N for a zone event, so neither the event alone nor the county alone determines it." That reasoning refutes itself: `N` is the count of counties the *event's* zone overlaps, so `1/N` is a function of the event alone. Every row for a given event carries the same allocation, the same method and the same resolution tier. Measured across all **1,660,974** attributed events: **zero** events carry more than one distinct value of any of the three.

> **Why it is kept, deliberately.** The 2NF-correct form moves all three attributes onto `StormEvent`, leaving a pure `(EventID, FIPS)` bridge. The redundancy that remains is small and bounded — 1,791,657 bridge rows against 1,660,974 events, **1.08 rows per event**, because 89% of zones overlap exactly one county — so the duplication costs roughly 131,000 repeated triples, not millions. Against that, keeping the provenance beside the attribution it describes means a consumer reading the bridge never has to join back to `StormEvent` to learn how much confidence a row deserves, which is precisely the filter correction #28 exists to enable (`ZoneResolution <> 'renumbered'`). The loader writes every row of an event in a single `INSERT ... SELECT`, so the copies cannot diverge.
>
> **This is the weakest of the four documented departures.** Unlike `State` and `ZoneCountyCrosswalk`, which are small static support relations, this is the largest relation in the schema and the redundancy grows with the data. If the allocation model is ever changed from equal weighting to area- or population-weighting, `Allocation` becomes genuinely `(EventID, FIPS)`-dependent and the violation disappears on its own — which is the likeliest future and a reason not to restructure now.

> **Why a bridge and not a fan-out of `StormEvent`.** `EventID` is `StormEvent`'s primary key, so N rows cannot share it — and copying the damage to N counties would make the national total N times too large. Putting the multiplicity in a relationship table keeps `StormEvent` one row per event with its measures stored exactly once, and makes the allocation an explicit, swappable number rather than an accident of row duplication.
>
> **Why two provenance columns rather than one.** `AllocationMethod` records how the **weight** was derived (`'exact'` | `'equal'`); `ZoneResolution` records how the zone **key** was resolved (`NULL` | `'direct'` | `'normalized'` | `'renumbered'`). These are different questions and the second carries the risk: `'renumbered'` re-keys an event onto a zone that carries its name under a new number, so it rests on the name alone. Keeping them apart lets an analysis that wants only direct evidence filter `ZoneResolution <> 'renumbered'` without losing the ability to see what it excluded. See correction #28.

### FemaDisaster

```text
DisasterNumber → DeclarationType, IncidentType, DeclarationTitle,
                 DeclarationDate, FiscalYearDeclared,
                 IncidentBeginDate, IncidentEndDate
```

Extracting these disaster-level facts (which would be partial dependencies under the raw composite key) into a relation keyed by `DisasterNumber` stores each disaster once. `DisasterNumber` is the only determinant. **In BCNF.**

### FemaCountyDesignation

```text
DisasterNumber, FIPS → IhProgramDeclared, IaProgramDeclared,
                       PaProgramDeclared, HmProgramDeclared
```

The composite key `(DisasterNumber, FIPS)` is the primary key — **no surrogate**. The program flags describe the specific disaster–county pair and depend on the whole key: neither the disaster alone nor the county alone determines them. Measured, not assumed — 771 disasters carry more than one distinct flag combination across their counties, refuting `DisasterNumber → flags`. **In BCNF.**

> **Why no surrogate `DesignationID`.** A surrogate would guarantee only *row* uniqueness, leaving *semantic* uniqueness unenforced — a dedup bug could store Aroostook County twice under disaster 4522 and silently inflate every "counties designated" count. Making the natural key the PK is how the stated grain ("one row per disaster per county") becomes a constraint the database enforces rather than a sentence in a document. It also gives the loader a conflict target for idempotent upsert (`ON CONFLICT (DisasterNumber, FIPS) DO UPDATE`).
>
> **Why the earlier `(DisasterNumber, DesignatedArea)` key was wrong.** It assumed `DesignatedArea` identifies an area within a disaster. It does not — 21 groups violate it, because township names repeat across counties. `DesignatedArea` is also long free text; keeping it out of the key means a cosmetic FEMA restatement updates a row instead of inserting a phantom one.

### FemaAreaDesignation

```text
DisasterNumber, StateFIPS, PlaceCode → AreaKind, DesignatedArea,
                                       IhProgramDeclared, IaProgramDeclared,
                                       PaProgramDeclared, HmProgramDeclared
```

`PlaceCode` is unique only within a state, so `StateFIPS` is part of the key rather than redundant. All three components are `NOT NULL` in the source, so the key contains no NULLs — verified, zero violations across all 70,088 raw rows.

But two non-key attributes depend on proper subsets of that key, so the relation is in 1NF, not 2NF:

```text
PlaceCode → AreaKind                        -- partial, 2NF violation
StateFIPS, PlaceCode → DesignatedArea       -- partial, 2NF violation
```

`DesignatedArea` is a property of the place, not of the disaster that designated it — measured zero counterexamples across 423 distinct `(StateFIPS, PlaceCode)` pairs, with one area name repeating **up to 103 times** ("Navajo Nation", designated under 103 disasters).

> **`AreaKind` was the second partial dependency and is now resolved.** It is a pure function of `PlaceCode` (`'0'` → statewide, else sub_state) and used to be a plain column the loader filled in, so nothing prevented a future writer from storing `AreaKind = 'statewide'` on a tribal place code — the exact failure correction #9 fixed in the *data* while leaving the *rule* unenforced. Migration `011_areakind_generated.sql` makes it `GENERATED ALWAYS ... STORED`, the same mechanism as `StormEvent.IsMarine`: the database computes it, `load/fema_01_facts.sql` no longer writes it, and both `INSERT` and `UPDATE` of the column are now rejected by Postgres. Values are unchanged (464 statewide / 1,134 sub_state). A generated column is derived rather than stored-and-asserted, so it is no longer a dependency the relation has to answer for.

> **Why the remaining dependency is kept, deliberately.** The relation holds 1,598 rows describing 423 distinct areas, so the duplicated free text is on the order of a few hundred repeated strings in a table that is rebuilt wholesale from one file. The 2NF-correct form is a `DesignatedPlace(StateFIPS, PlaceCode → DesignatedArea)` parent plus a designation child carrying only the program flags — worth doing if this relation ever gains independent writers, and not before.

### FemaDisasterCost

```text
DisasterNumber → IaApprovedCount, IhpApprovedUSD, HaApprovedUSD, OnaApprovedUSD,
                 PaObligatedUSD, PaCatAbUSD, PaCatC2gUSD, HmgpObligatedUSD,
                 PaLoadDate, IaLoadDate, SourceRefresh
```

Every attribute is a fact about one disaster's published financials and depends only on `DisasterNumber`, the sole determinant. **In BCNF.**

> **Is this a 1:1 split that should have been merged into `FemaDisaster`?** No, and the reason is semantic rather than structural. The two relations have different **coverage** (3,975 vs 5,214), different **sources**, and different **refresh cycles**. Merging would put NULLs on 1,239 disasters and — the decisive point — would make *"FEMA never published financials"* indistinguishable from *"FEMA obligated nothing"*, because both would read as NULL columns on a row that exists. Keeping them apart lets **absence of a row** carry the first meaning unambiguously.
>
> **`HaApprovedUSD` and `OnaApprovedUSD` are components of `IhpApprovedUSD`**, so they are partially redundant with it. They are retained because FEMA publishes them independently and they do not always sum exactly (populated on 559 and 613 disasters respectively against IHP's 615), so deriving one from the others would fabricate precision the source does not have. Same reasoning for `PaCatAbUSD`/`PaCatC2gUSD` against `PaObligatedUSD`.

### FemaPaCountyObligation

```text
DisasterNumber, FIPS → ProjectCount, ProjectAmountUSD, FederalShareUSD,
                       TotalObligatedUSD, MitigationUSD,
                       FirstObligationDate, LastObligationDate
```

The composite natural key is the primary key, no surrogate — the same argument as `FemaCountyDesignation`. Each measure describes the specific disaster–county pair and depends on the whole key; measured, 1,518 disasters carry more than one distinct `TotalObligatedUSD` across their counties, refuting `DisasterNumber → measures`. **In BCNF.**

> **This is an aggregate, and that is a deliberate grain choice.** The source publishes 847,001 rows at *project worksheet* grain, keyed by `gmProjectId`, carrying damage category, applicant and project status. That detail is preserved in `raw.fema_pa_projects` and is not discarded; the curated relation serves the county grain the platform actually queries at. Storing project grain in the analytical layer would multiply row count 32× to answer no question the platform asks, and would push the aggregation into every consumer.
>
> **No allocation column, unlike `StormEventCounty`.** FEMA states the county on the project row, so these dollars are *reported*, not *modelled*. Adding a weight would imply an estimate where none was made.
>
> **Money is not constrained non-negative.** Deobligation is real — 3,725 project rows carry a negative `TotalObligated`, −$515M in all — so a county can legitimately net negative. Only `ProjectCount` is checked positive. See correction #32.

### FemaPaStateObligation

```text
DisasterNumber, StateFIPS, ObligationScope → ProjectCount, ProjectAmountUSD,
                                             FederalShareUSD, TotalObligatedUSD,
                                             MitigationUSD
```

`ObligationScope` (`'statewide'` | `'nocounty'`) is part of the key, not an attribute of `(DisasterNumber, StateFIPS)`: the same disaster in the same state can have both an explicit statewide amount and a separate amount whose county code was simply missing, and the two must stay distinguishable because they carry different confidence. With it in the key, every non-key attribute depends on the whole key and no proper subset. **In BCNF.**

> **This relation is where the design earns its keep.** 52.9% of all Public Assistance dollars land here — $150.1B against $133.4B county-scoped. It exists because 112,689 project rows carry `county = 'Statewide'` **and** a real, resolvable county code that is the applicant state agency's address, i.e. the state capital. Routing on the code would have moved $142,071,185,309 onto roughly twenty capital counties with no error raised anywhere. See correction #31.

### CountyYearSummary

```text
FIPS, EventYear, EventCategory → EventCount, EventCountWeighted,
                                 PropertyDamageUSD, CropDamageUSD,
                                 DeathsDirect, DeathsIndirect,
                                 InjuriesDirect, InjuriesIndirect,
                                 Population, PopulationBasis
```

Every measure depends on the whole key — a damage total is meaningless without all three of
county, year and category. **In BCNF** *as a relation*.

> **But it is a derived aggregate, and normal forms are the wrong lens.** Every value here is
> computable from `StormEventCounty` ⋈ `StormEvent` ⋈ `EventType`, so by the standard
> applied to the rest of this schema it should not exist at all. It exists because the
> alternative is re-deriving it on every request over 1.8M bridge rows, and because
> centralising the five correctness rules in one rebuild is far safer than trusting each
> consumer to apply them. That trade is recorded rather than hidden.
>
> **`Population` is stored; per-capita is not.** The ratio lives in the
> `CountyYearMetrics` view, so a Census revision cannot invalidate a stored ratio and
> per-capita can be `NULL` — which it must be for the island areas, for counties outside
> their own lifespan, and wherever `PopulationBasis` cannot be established.
> `PopulationBasis` (`'vintage'` | `'carried-forward'`) is the provenance flag, following
> the same pattern as `StormEvent.FipsSource` and `StormEventCounty.ZoneResolution`.

### Summary — normal form by relation

Every entry below was verified by querying the loaded database for counterexamples, not reasoned from the schema. A relation is listed as BCNF only when every determinant found is a superkey.

| Relation | Form | Offending dependency | Redundancy, measured |
| :-- | :-- | :-- | :-- |
| County | **BCNF** | — | — |
| CountyFipsCrosswalk | **BCNF** | — | — |
| CountyDemographic | **BCNF** | — | — |
| EventType | **BCNF** | — | — |
| StormEpisode | **BCNF** | — | — |
| StormEvent | **BCNF** | — | — |
| NoaaStateCrosswalk | **BCNF** | — | — |
| FemaDisaster | **BCNF** | — | — |
| FemaCountyDesignation | **BCNF** | — | — |
| FemaDisasterCost | **BCNF** | — | — |
| FemaPaCountyObligation | **BCNF** | — | — |
| FemaPaStateObligation | **BCNF** | — | — |
| **State** | 2NF | `CensusDivision → CensusRegion` (transitive) | 1 region value across 4–9 states per division; 56 rows total |
| **ZoneCountyCrosswalk** | 1NF | `(StateCode, Zone) → ZoneName` (partial) | 4,807 rows / 4,039 zones; name repeats up to 10× |
| **FemaAreaDesignation** | 1NF | `(StateFIPS, PlaceCode) → DesignatedArea` (partial) — `PlaceCode → AreaKind` resolved by migration 011 | 1,598 rows / 423 areas; one name repeats 103× |
| **StormEventCounty** | 1NF | `EventID → Allocation, AllocationMethod, ZoneResolution` (partial) | 1,791,657 rows / 1,660,974 events = 1.08 rows per event |
| CountyYearSummary | BCNF as a relation | — | wholly derived; see note above |

**No relation in this schema is in 3NF but not BCNF.** The dependency-preservation trade that motivates choosing 3NF over BCNF therefore never arises here: the twelve clean relations reach BCNF without cost, and the four departures are denormalizations chosen for other reasons, each reversible without losing a functional dependency.

> **One known consequence of the `ZoneCountyCrosswalk` redundancy.** Because the zone name is stored once per overlapped county, two rows for the same zone can disagree — and in the NWS source they do, twice: `CO 065` carries both `Saguache` and `Saquache`, and `CO 072` carries both `Sangre de Cristo` and `Sangre de Christo`. Both are typos in the federal file, not loader defects; the rows are byte-faithful to `bp16ap26.dbx` (the NWS snapshot; not in the repo — see
> [`../datasets/README.md`](../datasets/README.md)) — lines 3857–3858 for `Saquache`, line 3879 for `Christo`, against 23 correct `Cristo` spellings elsewhere in the same file.
>
> They cost zero events, but until recently only by accident of two mechanisms. `load/noaa_02_zone_bridge.sql` used to collapse each zone to one name with `min(zonename)`, and tier A also accepts an 8-character prefix match. For `CO 072`, `min()` selected the **misspelled** variant as the zone's canonical key, and all 270 of its events attributed successfully only because the first eight characters (`NORTHERN`) are unaffected. Had either typo fallen inside the first eight characters, tier A would have failed for the whole zone and the events would have been quarantined as `ZONE_NAME_MISMATCH` with no error raised — correctness resting on where in the string a federal typo happened to land.
>
> **Fixed.** The loader now builds `_zone_name`, holding every *distinct* spelling a zone is written under, and all three tiers accept a match against **any** of them instead of one chosen by `min()`. The rule is strictly more permissive than before, so it can only recover events, never lose them: re-running the bridge changed nothing (1,791,657 rows, 1,660,974 events, tiers 577,844 / 3,552 / 15,118 — identical). What changed is the failure mode. `CO 072` now matches the correct spelling **exactly** rather than surviving on the `NORTHERN` prefix, so a future typo anywhere in the string can no longer silently delete a zone's events. Cost: 4,041 rows instead of 4,039, because exactly two zones carry more than one spelling.
>
> The residual argument for splitting out a `Zone` parent is now about *visibility* rather than correctness — a parent relation could assert one name per zone and fail loudly on disagreement, turning an NWS typo into a reportable test failure instead of something the loader absorbs.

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
    VintageYear: SMALLINT [PK],
    Source: VARCHAR(12) [PK],          -- 'CO-99-10'|'PEP-V2010'|'PEP-V2020'|'PEP-V2025'
                                       -- PR: 'PR-99-1' (published 1999)
                                       -- PR: 'PR-99-1-INT' (1996-98 INTERPOLATED)
    Population: INT NOT NULL
    -- Vintages own non-overlapping year ranges: 1996-1999 / 2000-2009 / 2010-2019 / 2020-2025.
    -- Never let two sources write the same (FIPS, VintageYear).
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
    FIPS: CHAR(5) [FK to County.FIPS, NULLABLE],   -- NULL unless SourceCZType = 'C';
                                                   -- NEVER read this for county
                                                   -- analysis -- use StormEventCounty
    EventTypeID: INT [FK to EventType.EventTypeID],
    BeginDateTime: TIMESTAMP,                      -- LOCAL time, per CzTimezone
    EndDateTime: TIMESTAMP,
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
    SourceCZType: CHAR(1),                         -- 'C' | 'Z' | 'M' (marine)
    FipsSource: VARCHAR(6),                        -- 'code' | 'name' | 'none'
    SourceZone: CHAR(5),                           -- 'NM201'; NULL unless CZ_TYPE='Z'
                                                   -- AND the state resolves, so NULL
                                                   -- also marks a marine pseudo-state
    -- SCOPE, not a defect. Marine events are complete and correct, still
    -- count toward national totals, and simply cannot have a county.
    -- County analysis filters WHERE NOT IsMarine. GENERATED so it cannot
    -- drift or be forgotten by a future loader; the second clause catches
    -- 43,860 'Z' rows filed under GULF OF MEXICO / LAKE ERIE etc., which
    -- outnumber the explicit 'M' rows nearly 6:1.
    IsMarine: BOOLEAN GENERATED ALWAYS AS (
                  SourceCZType = 'M'
               OR (SourceCZType = 'Z' AND SourceZone IS NULL)) STORED,
    CzTimezone: VARCHAR(10),                       -- local zone of the timestamps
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

-- Grain: one row per disaster per county. FIPS is NOT NULL, so the PK has no NULLs
-- and the grain is enforced, not merely documented.
FemaCountyDesignation(
    DisasterNumber: INT     NOT NULL [FK to FemaDisaster.DisasterNumber],
    FIPS: CHAR(5)           NOT NULL [FK to County.FIPS],
    IhProgramDeclared: BOOLEAN NOT NULL,
    IaProgramDeclared: BOOLEAN NOT NULL,
    PaProgramDeclared: BOOLEAN NOT NULL,
    HmProgramDeclared: BOOLEAN NOT NULL,
    PRIMARY KEY (DisasterNumber, FIPS)
)

-- Designations with no county: statewide declarations and tribal/reservation areas.
-- StateFIPS is the RAW 2-digit code with no FK -- FEMA carries MH/FM/PW, which have
-- no State row. PlaceCode is unique only within a state, hence both are in the key.
FemaAreaDesignation(
    DisasterNumber: INT      NOT NULL [FK to FemaDisaster.DisasterNumber],
    StateFIPS: CHAR(2)       NOT NULL,
    PlaceCode: VARCHAR(5)    NOT NULL,          -- variable length 1-5; never NULL/empty
    AreaKind: VARCHAR(10)    NOT NULL,          -- 'statewide' | 'sub_state'
    DesignatedArea: VARCHAR(120) NOT NULL,
    IhProgramDeclared: BOOLEAN NOT NULL,
    IaProgramDeclared: BOOLEAN NOT NULL,
    PaProgramDeclared: BOOLEAN NOT NULL,
    HmProgramDeclared: BOOLEAN NOT NULL,
    PRIMARY KEY (DisasterNumber, StateFIPS, PlaceCode)
)

-- NOAA's territory state codes -> Census FIPS. EXCEPTIONS ONLY (4 rows);
-- the resolver defaults to the identity mapping. The CHECK is what stops
-- this from silently growing into a full 57-row state table.
NoaaStateCrosswalk(
    NoaaStateFIPS: CHAR(2) [PK],                   -- as NOAA writes it: 99, 96, 97, 98
    StateFIPS: CHAR(2) NOT NULL [FK to State.StateFIPS],
    Note: VARCHAR(120),
    CHECK (NoaaStateFIPS <> StateFIPS)             -- no identity rows
)

-- Zone -> county overlap, from the NWS Zone-County Correlation file.
-- CrosswalkVintage is load-bearing: the file is a CURRENT snapshot and NWS
-- reuses zone numbers, so every zone-derived figure must be able to state
-- which snapshot produced it.
ZoneCountyCrosswalk(
    StateCode: CHAR(2) [PK, FK to State.StateCode],
    Zone: CHAR(3) [PK],
    FIPS: CHAR(5) [PK, FK to County.FIPS],
    ZoneName: VARCHAR(200),      -- 200, not 80: longest observed is 131 chars
    CrosswalkVintage: DATE
)

-- THE county-grain access path. A zone event fans out here, NOT in
-- StormEvent -- EventID is StormEvent's PK and duplicating the row would
-- multiply its damage by N. Weights make the attribution explicit.
StormEventCounty(
    EventID: BIGINT [PK, FK to StormEvent.EventID],
    FIPS: CHAR(5) [PK, FK to County.FIPS],
    Allocation: DECIMAL(12,10),                    -- sums to 1.0 per event
    AllocationMethod: VARCHAR(8),                  -- 'exact' | 'equal'
    -- How the zone KEY was resolved -- a different question from how the
    -- WEIGHT was derived, and the one that carries the risk.
    --   NULL          county-coded event, no zone involved
    --   'direct'      zone number found, NOAA's name agrees verbatim
    --   'normalized'  same, after expanding abbreviations ('S & SE GRAND'
    --                 vs 'South and Southeast Grand')
    --   'renumbered'  zone number ABSENT; name maps to exactly ONE zone in
    --                 that state -- weaker, rests on the name alone
    ZoneResolution: VARCHAR(12)
)

-- ---------------------------------------------------------------------
-- FEDERAL DOLLARS. Distinct from the designation tables above: a
-- designation is an administrative act (this county was declared
-- eligible), an obligation is money actually committed. A county can be
-- designated and receive nothing.
--
-- NEVER sum these against StormEvent.PropertyDamageUSD. NOAA measures
-- total economic loss to everyone; FEMA measures the federal share of
-- eligible costs, with insured losses excluded because FEMA is payer of
-- last resort. The GAP between them is the interesting quantity.
-- ---------------------------------------------------------------------

-- Grain: one row per disaster. A 1:1 extension of FemaDisaster, kept
-- separate so that a MISSING ROW can mean "FEMA never published
-- financials" -- which is not the same as "FEMA obligated nothing".
-- Money columns are nullable and NULL is never coerced to 0.
FemaDisasterCost(
    DisasterNumber: INT [PK, FK to FemaDisaster.DisasterNumber],
    IaApprovedCount:  INT,             -- approved IA registrations
    IhpApprovedUSD:   DECIMAL(16,2),   -- Individuals & Households Program
    HaApprovedUSD:    DECIMAL(16,2),   -- Housing Assistance    (component of IHP)
    OnaApprovedUSD:   DECIMAL(16,2),   -- Other Needs Assistance (component of IHP)
    PaObligatedUSD:   DECIMAL(16,2),   -- Public Assistance obligated
    PaCatAbUSD:       DECIMAL(16,2),   -- cats A-B: debris + emergency work
    PaCatC2gUSD:      DECIMAL(16,2),   -- cats C-G: permanent work
    HmgpObligatedUSD: DECIMAL(16,2),   -- Hazard Mitigation Grant Program
    PaLoadDate:       DATE,
    IaLoadDate:       DATE,
    -- DISCLOSURE COLUMN, not metadata. Obligations accrue for years, so
    -- every figure means "obligated AS OF this date", never "final cost".
    SourceRefresh:    DATETIME
    -- NO non-negativity constraint on money: deobligation after audit is
    -- real. Disaster 3428 (COVID-19) nets -$23,499,530.30. Only counts
    -- are checked >= 0.
)

-- Grain: one row per disaster per county, aggregated from 847,001 project
-- worksheets. NO ALLOCATION MODEL -- unlike StormEventCounty, FEMA states
-- the county on the project row, so these are REPORTED dollars.
FemaPaCountyObligation(
    DisasterNumber: INT     NOT NULL [FK to FemaDisaster.DisasterNumber],
    FIPS: CHAR(5)           NOT NULL [FK to County.FIPS],
    ProjectCount:       INT           NOT NULL,
    ProjectAmountUSD:   DECIMAL(16,2) NOT NULL,   -- total project cost
    FederalShareUSD:    DECIMAL(16,2) NOT NULL,   -- the FEDERAL portion
    TotalObligatedUSD:  DECIMAL(16,2) NOT NULL,
    MitigationUSD:      DECIMAL(16,2) NOT NULL,
    FirstObligationDate: DATE,
    LastObligationDate:  DATE,
    PRIMARY KEY (DisasterNumber, FIPS)
)

-- PA dollars that have NO county -- 52.9% of all PA money.
-- ObligationScope is in the KEY because the same disaster in the same
-- state can carry both an explicit statewide amount and a separate amount
-- whose county code was merely missing; they must stay distinguishable.
-- StateFIPS is the RAW code with no FK, matching FemaAreaDesignation.
FemaPaStateObligation(
    DisasterNumber: INT       NOT NULL [FK to FemaDisaster.DisasterNumber],
    StateFIPS: CHAR(2)        NOT NULL,
    ObligationScope: VARCHAR(10) NOT NULL,   -- 'statewide' | 'nocounty'
    ProjectCount:      INT           NOT NULL,
    ProjectAmountUSD:  DECIMAL(16,2) NOT NULL,
    FederalShareUSD:   DECIMAL(16,2) NOT NULL,
    TotalObligatedUSD: DECIMAL(16,2) NOT NULL,
    MitigationUSD:     DECIMAL(16,2) NOT NULL,
    PRIMARY KEY (DisasterNumber, StateFIPS, ObligationScope)
)

-- THE SERVING LAYER. Derived, rebuilt by the ETL, read by every analytic
-- endpoint. 389,536 rows. Applies api_design.md §1's five rules once, so
-- no consumer can violate them by omission.
CountyYearSummary(
    FIPS: CHAR(5)              NOT NULL [FK to County.FIPS],
    EventYear: SMALLINT        NOT NULL,
    EventCategory: VARCHAR(30) NOT NULL,
    -- TWO counts, because "how often is this county hit" and "how many
    -- events nationally" are different questions. EventCount sums HIGHER
    -- than the national total; EventCountWeighted sums to it exactly.
    EventCount: INT            NOT NULL,
    EventCountWeighted: NUMERIC NOT NULL,
    -- Unconstrained NUMERIC, not NUMERIC(20,2): 1/N allocation makes these
    -- fractional, and rounding each row to cents lost $0.32 across $390.7B,
    -- which destroyed the exact-conservation test.
    PropertyDamageUSD: NUMERIC NOT NULL,
    CropDamageUSD: NUMERIC     NOT NULL,
    DeathsDirect: NUMERIC      NOT NULL,
    DeathsIndirect: NUMERIC    NOT NULL,
    InjuriesDirect: NUMERIC    NOT NULL,
    InjuriesIndirect: NUMERIC  NOT NULL,
    -- Population is STORED; per-capita is COMPUTED by CountyYearMetrics.
    -- NULL where undefined -- never 0.
    Population: INT,
    PopulationBasis: VARCHAR(16),   -- 'vintage' | 'carried-forward'
    PRIMARY KEY (FIPS, EventYear, EventCategory),
    CHECK ((Population IS NULL     AND PopulationBasis IS NULL)
        OR (Population IS NOT NULL AND PopulationBasis IS NOT NULL))
)

-- A VIEW, not a table: pure arithmetic on one row, so materialising it
-- would add a second thing to keep in sync for no gain.
CountyYearMetrics = VIEW OVER CountyYearSummary(
    ... all columns, plus
    DamagePerCapita   = PropertyDamageUSD / NULLIF(Population, 0),
    EventsPer100k     = EventCount * 100000.0 / NULLIF(Population, 0),
    DeathsPer100k     = (DeathsDirect+DeathsIndirect) * 100000.0 / NULLIF(Population, 0),
    PerCapitaIsExact  = (PopulationBasis = 'vintage')
)

-- =====================================================================
-- ETL instrumentation. Not curated relations -- these describe the
-- LOADER, not the world, so the normal-form table above excludes them.
--
-- TWO tables because there are two grains, and one name cannot be
-- honest about both (correction #34). The test is a single question:
-- is the row in the curated fact table?
--
--   reject_rows   it is NOT. The row did not load; nothing downstream
--                 can see it.                     grain: a SOURCE row
--   unattributed  it IS. The row loaded; ONE attribute is NULL.
--                 It still counts in every aggregate that does not
--                 need that attribute.            grain: a CURATED row
--
-- Both are DERIVED, like every table downstream of raw: each loader
-- DELETEs its own rows before rebuilding, so both describe the CURRENT
-- rules rather than the union of every rule that ever ran. An
-- append-only quarantine is a log of past bugs; a rebuilt one is a
-- statement of current health, and only the second can shrink when a
-- rule improves.
--
-- Marine events are in NEITHER: open water is in no county, which is
-- SCOPE (StormEvent.IsMarine), not failure at either grain.
-- =====================================================================

etl.reject_rows(
    RejectID     BIGSERIAL   PRIMARY KEY,
    SourceSystem VARCHAR(20) NOT NULL,       -- 'NOAA' | 'FEMA' | 'FEMA_PA'
    SourceKey    TEXT        NOT NULL,       -- natural id of the row that did NOT load
    ReasonCode   VARCHAR(40) NOT NULL,
    RawPayload   JSONB       NOT NULL,       -- the whole source row, so the
                                             -- loss is reversible and the
                                             -- dollars remain countable
    LoadedAt     TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (SourceSystem, SourceKey, ReasonCode)
)

etl.unattributed(
    UnattributedID BIGSERIAL   PRIMARY KEY,
    SourceSystem   VARCHAR(20) NOT NULL,
    SourceKey      TEXT        NOT NULL,     -- key of the row that DID load
    Attribute      VARCHAR(20) NOT NULL,     -- WHICH attribute is unresolved:
                                             -- 'county' | 'damage'
    ReasonCode     VARCHAR(40) NOT NULL,     -- why it could not be resolved
    RawPayload     JSONB       NOT NULL,
    LoadedAt       TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (SourceSystem, SourceKey, ReasonCode),
    CHECK (Attribute IN ('county','damage'))
)
-- Attribute exists so consumers filter on ONE column instead of each
-- keeping a copy of the reason-code list -- five copies existed before,
-- and every one would have silently omitted a code added later. It is
-- load-bearing, not cosmetic: UNPARSEABLE_DAMAGE sits in this table but
-- 48 of its 50 events ARE county-attributed, so "events with no county"
-- read as the whole table would double-count them.

```

---

## Appendix A — Source-to-Schema Mapping (Data Source Verification)

### A.1 NOAA Storm Events — `StormEvents_details-ftp_v1.0_dYYYY_*.csv.gz`

Bulk yearly files; scoped to **1996–2026** (48 standardized event types, populated episode IDs). One row = one event. All 31 years loaded: **1,803,985 raw rows → 1,801,528 events**.

> NOAA documents 48 standardized types, but **66 distinct `EVENT_TYPE` labels appear across the 31 years** — spelling and pluralisation drift between eras. All 66 are seeded into `EventType` and mapped to 15 normalized categories; verify test 5 asserts none is left `Unclassified`.

| Raw column(s) | Disposition | Target |
| :-- | :-- | :-- |
| `EVENT_ID` | Keep — natural PK | `StormEvent.EventID` |
| `EPISODE_ID`, `EPISODE_NARRATIVE` | Keep — narrative moved to episode level (3NF); `EpisodeID` FK is nullable for events lacking one | `StormEpisode` |
| `STATE`, `STATE_FIPS` | Used in ETL to build/resolve FIPS, then dropped (recoverable via County→State). **`STATE_FIPS` is resolved through `NoaaStateCrosswalk` first**: NOAA numbers territories its own way (PR = 99, VI = 96, AS = 97, GU = 98), so every state-keyed lookup missed for 5,194 Puerto Rico events before this. `STATE` also carries **marine pseudo-states** (`GULF OF MEXICO`, `LAKE ERIE`, `ATLANTIC NORTH`) that are not states at all — these resolve to no state, which is exactly what makes `SourceZone` NULL and drives `IsMarine`. | `County.FIPS` join, `StormEvent.IsMarine` |
| `CZ_TYPE`, `CZ_FIPS`, `CZ_NAME` | **`CZ_TYPE='C'`** — FIPS = `LPAD(STATE_FIPS,2)` + `LPAD(CZ_FIPS,3)` (**always `LPAD` — `STATE_FIPS` is an INT, so states `01`–`09` lose their leading zero otherwise**), resolved through `CountyFipsCrosswalk` to canonical, **then a code↔name agreement check**: if `CZ_NAME` does not match `County.CountyName` for the resolved FIPS, quarantine as `NAME_CODE_MISMATCH` rather than load. A zone number can collide with a real county FIPS and resolve to the *wrong* county silently — Georgia is the worst case at 58 events across 47 counties. Where the code fails but the name is unambiguous within the state, the name wins (`FipsSource = 'name'`, 257 events rescued). **`CZ_TYPE='Z'`** — `FIPS` stays NULL, but the event is **no longer lost**: `SourceZone` is built as `StateCode` + `LPAD(CZ_FIPS,3)` (the NWS `STATE_ZONE` form, e.g. `NM201`) and attributed to counties through `ZoneCountyCrosswalk` → `StormEventCounty`. **`CZ_TYPE='M'`** — marine; `FIPS` stays NULL permanently and `IsMarine` is TRUE. | `StormEvent.FIPS`, `SourceCZType`, `FipsSource`, `SourceZone`, `IsMarine` |
| `EVENT_TYPE` | Keep — normalized to lookup | `EventType` |
| `BEGIN_YEARMONTH/DAY/TIME`, `END_*` | **Keep — these build the timestamps.** The integer parts are unambiguous; `BEGIN_DATE_TIME`'s 2-digit year (`29-OCT-96`) is not, across a 1996–2025 range. Verified identical on all 48,534 rows of 1996. | `StormEvent.BeginDateTime/EndDateTime` |
| `BEGIN_DATE_TIME`, `END_DATE_TIME` | Drop — redundant with, and weaker than, the integer parts | — |
| `CZ_TIMEZONE` | Keep. Timestamps are stored as **local** time, not UTC: the column is a bare abbreviation (`CST`) in older files and offset-bearing (`CST-6`) in newer ones, with no DST indicator, so a UTC conversion would bake in an unverifiable assumption. Lossless — UTC stays derivable — and it makes "events in 1996" match NOAA's own counts. | `StormEvent.CzTimezone` |
| `YEAR`, `MONTH_NAME` | Drop — derivable from the timestamps | — |
| `INJURIES_DIRECT/INDIRECT`, `DEATHS_DIRECT/INDIRECT` | Keep (0 is a real recorded value; `NOT NULL`) | casualty columns |
| `DAMAGE_PROPERTY`, `DAMAGE_CROPS` | Keep — strings (`"10.00K"`, `"2.5M"`, `"0"`, `""`) parsed to integer USD. **`"" → NULL`** (not recorded) and **`"0" → 0`** (recorded zero) — the rule runs in both directions; 324 property and 845 crop rows carry a bare `"0"`. Suffixes `K`/`M`/`B` → ×10³/10⁶/10⁹. Unparseable values (e.g. the one observed `"0T"`) are **quarantined, never coerced**. | `PropertyDamageUSD`, `CropDamageUSD` (nullable) |
| `MAGNITUDE`, `MAGNITUDE_TYPE`, `TOR_F_SCALE`, `FLOOD_CAUSE`, `CATEGORY` | Keep magnitude/scale/cause; drop `CATEGORY` (sparse) | event detail columns |
| `TOR_LENGTH/WIDTH`, `TOR_OTHER_*` | Drop for MVP | — |
| `SOURCE`, `WFO`, `DATA_SOURCE` | Drop — reporting metadata | — |
| `BEGIN_LAT/LON` | Keep (mapping); `END_LAT/LON` dropped for MVP | `BeginLat`, `BeginLon` |
| `BEGIN/END_RANGE/AZIMUTH/LOCATION` | Drop — relative-location text | — |
| `EVENT_NARRATIVE` | Keep — event-level text | `StormEvent.EventNarrative` |

### A.1b NWS Zone-County Correlation — `bp<DDmmmYY>.dbx`

Fixed-width file from <https://www.weather.gov/gis/ZoneCounty>. One row = one (zone, county) overlap. **4,875 raw rows → 4,807 crosswalk rows.** This file is what makes `CZ_TYPE='Z'` events reachable at county grain — without it, 729,555 events (41%) are invisible to every county query.

| Raw field(s) | Disposition | Target |
| :-- | :-- | :-- |
| `STATE`, `ZONE` | Keep — joined as `StateCode` + `LPAD(ZONE,3)` to match `StormEvent.SourceZone` | `ZoneCountyCrosswalk.StateCode`, `.Zone` |
| `FIPS` | Zero-pad to 5 → `County.FIPS` | `ZoneCountyCrosswalk.FIPS` |
| `NAME` (zone name) | **Keep — this is the corroborating evidence, not decoration.** The file is a *current* snapshot and NWS reuses zone numbers after a redraw, so a matching number alone proves nothing; the name is what distinguishes "still the same zone" from "renumbered". `VARCHAR(200)` — longest observed 131 chars | `ZoneCountyCrosswalk.ZoneName` |
| (filename stamp) | Parsed to a date (`bp16ap26` → 2026-04-16). **Load-bearing, not metadata**: every zone-derived figure must be able to state which snapshot produced it | `ZoneCountyCrosswalk.CrosswalkVintage` |
| centroid lat/lon, time zone, county type | Drop for MVP | — |

**68 raw rows do not survive**, both by design: 27 are duplicate `(state, zone, FIPS)` triples — a zone made of several disjoint polygons gets one row per polygon, differing only in centroid — collapsed by `GROUP BY`; 41 carry FIPS in `64*`/`68*`/`70*` (Micronesia, Marshall Islands, Palau), sovereign nations out of scope by design with no `County` row to reference.

> **The vintage problem, and how far it is solved.** NWS publishes only a *current* file with **no archive**, so applying it to a 1996 event assumes the zone meant the same thing then. Two things were measured rather than assumed: coverage does **not** decay with age (1996 resolves better than 2017), and drift is **partly detectable** via the zone name. The gate is three-tier — `direct` / `normalized` / `renumbered`, recorded in `StormEventCounty.ZoneResolution` — and events whose name disagrees even after normalisation are quarantined rather than mis-attributed. Residual unfixable case: a zone redrawn while *keeping* its name. See corrections #21 and #28.

### A.2 OpenFEMA Disaster Declarations Summaries v2 — `/api/open/v2/DisasterDeclarationsSummaries`

One row = one disaster × one designated area. Declarations 1953–present; types `DR`/`EM`/`FM`. Cross-source features may restrict to 1996+ to match NOAA.

| Raw field(s) | Disposition | Target |
| :-- | :-- | :-- |
| `disasterNumber` | Keep — disaster PK | `FemaDisaster.DisasterNumber` |
| `declarationType`, `incidentType`, `declarationTitle`, `declarationDate`, `fyDeclared`, `incidentBeginDate`, `incidentEndDate` | Keep — disaster-level (deduplicated across area rows) | `FemaDisaster` |
| `fipsStateCode`, `fipsCountyCode` | County code `≠ 000`: zero-pad + concatenate → resolve via `CountyFipsCrosswalk` → canonical FIPS → **`FemaCountyDesignation`**. County code `= 000`: → **`FemaAreaDesignation`**, with `AreaKind = 'statewide'` when `placeCode = '0'` and `'sub_state'` otherwise. Codes resolving to no `County` row (349 rows: VI, GU, AS, MP, MH, FM, PW) are **quarantined**, not force-matched. | `FemaCountyDesignation.FIPS` / `FemaAreaDesignation.StateFIPS` |
| `designatedArea`, `placeCode` | **Both kept, but only on `FemaAreaDesignation`.** For county-level rows `placeCode` is a `99`+county sentinel meaning "the entire county" and is 97.6% redundant (66,863 of 68,490 rows), so neither column reaches `FemaCountyDesignation`. Sub-county rows (1,627 across 204 disasters) are collapsed to their county with program flags OR'd; the area text survives only in the raw landing table. | `FemaAreaDesignation.DesignatedArea`, `PlaceCode` |
| `ihProgramDeclared`, `iaProgramDeclared`, `paProgramDeclared`, `hmProgramDeclared` | Keep. Verified constant within (disaster, area), so the collapse to county grain is a well-defined OR — with the documented 48-pair loss noted in Assumptions. | program flag columns |
| `femaDeclarationString` | Drop — derivable | — |
| `state` | **Kept as `StateFIPS` on `FemaAreaDesignation` only.** For county rows it is derivable from `FIPS`; for statewide/tribal rows there is no `FIPS`, so dropping it would lose which state the declaration applies to. | `FemaAreaDesignation.StateFIPS` |
| `declarationRequestNumber`, `disasterCloseoutDate`, `lastIAFilingDate`, `tribalRequest`, `region`, `id`, `hash`, `lastRefresh` | Drop for MVP | — |

### A.2b OpenFEMA FEMA Web Disaster Summaries v1 — `FemaWebDisasterSummaries.csv`

One row = one disaster's published financials. **4,003 rows**, unique on `disasterNumber`. This is where FEMA's dollar amounts live — `DisasterDeclarationsSummaries` (A.2) is the *declaration registry* and carries no money at all.

| Raw field(s) | Disposition | Target |
| :-- | :-- | :-- |
| `disasterNumber` | Keep — PK and FK to `FemaDisaster` | `FemaDisasterCost.DisasterNumber` |
| `totalNumberIaApproved` | Keep — count of approved IA registrations | `IaApprovedCount` |
| `totalAmountIhpApproved` | Keep. Populated on only **615 / 4,003 (15.4%)** — coverage must be disclosed, never read as zero | `IhpApprovedUSD` |
| `totalAmountHaApproved`, `totalAmountOnaApproved` | Keep, though both are **components of IHP**. Retained because FEMA publishes them independently and they do not always sum exactly (559 and 613 populated vs IHP's 615); deriving them would fabricate precision | `HaApprovedUSD`, `OnaApprovedUSD` |
| `totalObligatedAmountPa` | Keep. Populated on **3,000 / 4,003 (74.9%)** | `PaObligatedUSD` |
| `totalObligatedAmountCatAb`, `totalObligatedAmountCatC2g` | Keep — PA split by category group (A–B emergency, C–G permanent) | `PaCatAbUSD`, `PaCatC2gUSD` |
| `totalObligatedAmountHmgp` | Keep. Populated on **2,897 / 4,003 (72.4%)** | `HmgpObligatedUSD` |
| `paLoadDate`, `iaLoadDate` | Keep — when FEMA last loaded each program's figures | `PaLoadDate`, `IaLoadDate` |
| `lastRefresh` | **Keep, and promote to a disclosure column.** Obligations accrue for years, so every amount means *obligated as of this date*, never *final* | `SourceRefresh` |
| `hash`, `id` | Drop — FEMA's internal row identity, no analytical use | — |

> **Money is NOT constrained non-negative.** Disaster 3428 (COVID-19) carries `totalObligatedAmountPa` = **−$23,499,530.30**. This is deobligation — FEMA reversing funds after audit or closeout — not corruption. See correction #32.
>
> **28 rows quarantine as `COST_ORPHAN_DISASTER`**: disasters present here but absent from `DisasterDeclarationsSummaries`, which is an older download. This is a **file-vintage mismatch** — all three FEMA files should be downloaded together.

### A.2c OpenFEMA Public Assistance Funded Projects Details v2 — `PublicAssistanceFundedProjectsDetails.csv`

One row = one **project worksheet**. **847,001 rows**, unique on `gmProjectId`, spanning 1,783 disasters (1998–present), 277 MB. This is the only FEMA source that carries **county-level dollars**.

| Raw field(s) | Disposition | Target |
| :-- | :-- | :-- |
| `disasterNumber` | Keep — FK to `FemaDisaster`; part of the aggregate key | both obligation relations |
| `county` | **Kept as corroborating EVIDENCE, not stored.** Two jobs: (1) `'Statewide'` is a **scope declaration that outranks the county code** — see the warning below; (2) otherwise it must agree with the code, after splitting at the comma to undo FEMA's inversion (`"Baltimore, City of"` vs Census `"Baltimore city"`), which alone resolves 4,379 of 4,991 apparent conflicts | — (evidence only) |
| `countyCode` | Zero-pad to 3 and concatenate to the resolved state FIPS. **Arrives WITHOUT leading zeros** — lengths 1/2/3 (`'9'`, `'89'`, `'145'`) — so `LPAD` in the transform is mandatory; padding in the landing table would edit the source | `FemaPaCountyObligation.FIPS` |
| `stateAbbreviation` | **Preferred over `stateNumberCode` for resolving state FIPS.** The numeric column is unreliable: 828 Northern Marianas rows carry `1001` (not a FIPS at all) and 55 rows carry `0`; the abbreviation is correct on every one. One lookup through `State.StateCode` fixes both defects with no exception list | (resolves `StateFIPS`) |
| `stateNumberCode` | Fallback only, when the abbreviation is unknown | `FemaPaStateObligation.StateFIPS` |
| `projectAmount`, `federalShareObligated`, `totalObligated`, `mitigationAmount` | **SUM** to the aggregate grain. Negatives preserved — 3,725 rows carry a negative `totalObligated` (−$515M in all, largest single reversal −$372,687,108) | the four USD columns |
| `firstObligationDate`, `lastObligationDate` | `MIN` / `MAX` to the aggregate grain | `FirstObligationDate`, `LastObligationDate` |
| (row count) | `COUNT(*)` — how many worksheets the aggregate covers | `ProjectCount` |
| `damageCategoryCode`, `damageCategoryDescrip` | Drop from the curated layer, **retained in raw**. Nine categories (A debris … Z management). Keeping them would need a `(disaster, county, category)` grain — 5× the rows to answer no question the platform currently asks | — (raw only) |
| `pwNumber`, `applicationTitle`, `applicantId`, `gmApplicantId`, `projectSize`, `projectProcessStep`, `incidentType`, `declarationDate` | Drop — project/applicant administrative detail, retained in raw | — (raw only) |
| `projectStatus` | Drop. 846,651 of 847,001 are `Eligible`; the other 350 (`Ineligible`/`Withdrawn`/`Pending`) still carry obligations totalling $156M, and **including them reproduces FEMA's own disaster totals more closely than excluding them**, so no filter is applied | — |
| `gmProjectId` | Not stored — used as the quarantine `sourcekey`, since it is globally unique | `etl.reject_rows.sourcekey` |
| `lastRefresh`, `hash` | Drop — FEMA's internal row identity | — |

> ### ⚠️ The `Statewide` trap — the single most dangerous field mapping in this schema
>
> **112,689 rows carry `county = 'Statewide'` AND a real, resolvable `countyCode`.** That code is the **applicant's** address, and for a state agency it is the **state capital**:
>
> | state | built FIPS | resolves to | capital |
> | :-- | :-- | :-- | :-- |
> | WV | 54039 | Kanawha County | Charleston |
> | LA | 22033 | East Baton Rouge Parish | Baton Rouge |
> | FL | 12073 | Leon County | Tallahassee |
> | NY | 36001 | Albany County | Albany |
> | TX | 48453 | Travis County | Austin |
> | PR | 72127 | San Juan Municipio | San Juan |
>
> Mapping on the code would have attributed **$142,071,185,309 — roughly half of all PA money ever obligated — to about twenty capital counties**, and **nothing would have errored**: the codes resolve, the counties are real, every join succeeds. This is the Oklahoma silent-mis-resolution failure (correction #17) three orders of magnitude larger, and it is caught by the same rule — *a code that resolves is necessary but not sufficient; the name must corroborate it.* See correction #31.

> **Reconciliation between A.2b and A.2c.** The two files **do not agree**, and it is not staleness — they share a `lastRefresh`. Across the 1,782 disasters in both, the disaster-level total is higher in 721 and lower in 11, a net **$752,672,211** the project file does not break out. County figures are therefore a structural **undercount**. Use A.2b for *"what did this disaster cost"* and A.2c only for *relative geographic distribution*.

### A.3 Census — Population Estimates Program (PEP) county files

ACS 5-Year was **not** used: it begins ~2009, which would leave 1996–2008 without per-capita. The PEP county time-series files cover the full NOAA range. Each vintage restates its entire back-series, so vintages are assigned **non-overlapping** year ranges and never blended. `County`/`State` are seeded separately from the Census Gazetteer and ANSI files, not from these.

| Vintage file | Owns years | `Source` tag | Rows |
| :-- | :-- | :-- | :-- |
| `CO-99-10.txt` (whitespace-delimited; population = sum of 8 race × Hispanic-origin columns) | 1996–1999 | `CO-99-10` | 12,556 |
| `co-est00int-tot.csv` **+** `PR/prm-est00int-agesex-5yr.csv` | 2000–2009 | `PEP-V2010` | 32,200 |
| `co-est2020-alldata.csv` (`SUMLEV = 50`) **+** `PR/PRM-EST2020.csv` | 2010–2019 | `PEP-V2020` | 32,210 |
| `co-est2025-alldata.csv` (`SUMLEV = 50`) **+** `PR/cc-est2025-agesex-72.csv` | 2020–2025 | `PEP-V2025` | 19,332 |
| `PR/pr-99-1.txt` (published July 1999 estimate) | 1999 | `PR-99-1` | 78 |
| `PR/pr-99-1.txt` (geometrically interpolated 1990→1999) | 1996–1998 | `PR-99-1-INT` | 234 |
| | | **total** | **96,610** |

Puerto Rico ships in **separate Census products**, so each mainland vintage is paired with a
PR file that owns the same years; the `Source` tag is shared because the *era* is what owns a
year, not the file. `PR-99-1-INT` is the only modelled data in the database.

| Raw field | Disposition | Target |
| :-- | :-- | :-- |
| `STATE` + `COUNTY` (2-digit + 3-digit) | `LPAD` + concatenate → 5-digit FIPS, then **resolved through `CountyFipsCrosswalk`** for pre-change vintages | `CountyDemographic.FIPS` |
| `POPESTIMATE{year}` (one column per year) | Unpivoted to one row per (county, year) | `CountyDemographic.Population` |
| year (from the unpivoted column) | Keep | `CountyDemographic.VintageYear` |
| vintage (from the file) | Keep — discriminates the era that owns the year | `CountyDemographic.Source` |

**Merge collapse.** Pre-change vintages contain both halves of a later merge (e.g. 1996 has `51005` Alleghany *and* `51560` Clifton Forge). Because the grain is unique per (county, year), the loader must `GROUP BY canonical_fips, year` and **`SUM(population)`** — verified: 12,200 + 4,407 = 16,607 for `51005`/1996. Events are never summed this way; they are keyed by `EventID` and simply coexist under the resolved county.

**Known gaps.** Puerto Rico is **no longer a gap** — it is fully loaded, 78 municipios × 1996–2025, from the four PR-specific products above (see corrections #22–#23). Four disclosures remain, and every one of them must be surfaced wherever a per-capita or trend result crosses it:

| # | Gap | Scope | Why |
| :-- | :-- | :-- | :-- |
| 1 | **Island areas have no population in any year** | 13 county-equivalents (AS/GU/MP/VI); **481** bridge rows (GU 302 + VI 179) | Census runs the Island Areas Censuses decennially only — no ACS, no PEP, so no annual series exists to load. |
| 2 | **Connecticut has no population for 2020+ on the geography its events actually use** | 8 legacy counties; **1,466** bridge rows, 2020–2025 | NOAA/NWS still code CT events to the 8 legacy counties, but from 2020 Census publishes only the 9 planning regions. The two geographies never meet — see the Connecticut note below. |
| 3 | **Counties created mid-range have no population before they existed** | `08014` Broomfield CO (2001), `02105` Hoonah-Angoon AK (2007); **151** bridge rows, 1996–1997 | The NWS zone→county file is *present-day* geography, so a zone event predating a county's creation still attributes to it. The land existed; the county did not. |
| 4 | **The 1999→2000 vintage seam** | national, +2.9% (~9.5M) | `CO-99-10` is the *postcensal* 1990s series; the 2000 census revised it upward. The Census intercensal 1990s revision would reduce the step. PR shows the same seam at −2.0%, in the opposite direction. |

Gaps 1–3 together are **2,098 of 1,766,965** county-attributed rows for 1996–2025 — **0.119%**. They are asserted as an exact, closed set by `verify/noaa.sql` test 28, so any *growth* in per-capita blindness fails the build rather than silently widening.

**Connecticut is a structural split, not just a filter footgun.** All **6,542** CT events land on the 8 legacy counties (`IsHistorical = TRUE`); the 9 planning regions receive **zero** events. Population runs the other way: legacy counties are covered 1996–2019, planning regions 2020–2025. So `WHERE NOT IsHistorical` erases Connecticut from every ranking, and a per-capita join returns `NULL` for CT from 2020 on. Closing this needs the Census town→planning-region relationship file (out of MVP scope); until then CT must be reported as a disclosed exception rather than a zero.

**Cross-source join strategy:** all three sources meet on the **canonical** 5-digit county FIPS — never on names. `County` and `State` are seeded from Census (most complete current authority) as the canonical set; every NOAA/FEMA raw code is resolved through `CountyFipsCrosswalk` **before** validation, so historical/renamed codes map to their canonical county instead of failing. Only codes with no canonical mapping are quarantined for review — reducing false quarantines to genuinely unknown geography rather than legitimate historical events. The quarantine is **two tables at two grains** (correction #34): `etl.reject_rows` for source rows that did not load at all, `etl.unattributed` for rows that loaded with one attribute left `NULL`.
