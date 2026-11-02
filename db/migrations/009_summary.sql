-- =====================================================================
-- 009_summary.sql -- precomputed county rollup: the serving layer.
--
-- ---------------------------------------------------------------------
-- WHY THIS TABLE EXISTS AT ALL
-- ---------------------------------------------------------------------
-- This is the project's cache tier, in table form. The design drops
-- Redis/ElastiCache deliberately: ElastiCache needs a VPC, a VPC forces
-- the Lambdas into it, and that forces a NAT Gateway (~$32/mo) just so
-- they can reach the internet again. Precomputing the aggregates gets the
-- same read latency for $0 of extra infrastructure, and every /rankings
-- and /trends request becomes an indexed scan of ~390k narrow rows
-- instead of a 1.8M-row join through the bridge.
--
-- It is DERIVED and REBUILDABLE. Nothing here is a source of truth;
-- load/rollup_01_county_year.sql can recreate every row from the facts.
--
-- ---------------------------------------------------------------------
-- THE FIVE RULES THIS TABLE ENCODES SO CALLERS CANNOT GET THEM WRONG
-- ---------------------------------------------------------------------
-- Each of these is a silently-wrong answer if a consumer forgets it, so
-- the rollup applies them ONCE, here, rather than trusting every future
-- query to remember. See docs/api_design.md for the full rationale.
--
--   1. Read storm_event_county, never storm_event.fips. Reading .fips
--      drops ~596k zone-attributed events.
--   2. Weight by allocation. SUM(measure * allocation), never
--      SUM(measure) -- the latter multiplies a zone event's damage by the
--      number of counties its zone covers.
--   3. Exclude marine (ismarine). Open water is in no county.
--   4. Measures are FRACTIONAL after weighting, hence NUMERIC, not
--      BIGINT. Round at presentation, never here.
--   5. Population is NOT always available, so per-capita is NOT always
--      defined. NULL, never 0.
-- =====================================================================

BEGIN;

CREATE TABLE IF NOT EXISTS county_year_summary (
    fips              CHAR(5)      NOT NULL REFERENCES county(fips),
    eventyear         SMALLINT     NOT NULL,
    eventcategory     VARCHAR(30)  NOT NULL,

    -- -----------------------------------------------------------------
    -- TWO event counts, because "how many events hit this county" and
    -- "how many events were there nationally" are DIFFERENT QUESTIONS and
    -- a single column cannot answer both.
    --
    --   eventcount           whole events that touched this county. A
    --                        blizzard over 5 counties counts as 1 in each.
    --                        Correct for "how often is this county hit".
    --                        SUMS TO MORE THAN THE NATIONAL TOTAL -- never
    --                        add this across counties.
    --   eventcountweighted   the same blizzard as 0.2 in each. Sums to the
    --                        true national total. Correct for national or
    --                        state rollups, meaningless for one county.
    --
    -- Storing both is what stops the classic double-count: a developer
    -- with one column will use it for both and be wrong in one of them.
    -- -----------------------------------------------------------------
    eventcount        INTEGER NOT NULL,
    eventcountweighted NUMERIC NOT NULL,

    -- Weighted measures. NUMERIC because 1/N allocation makes them
    -- fractional -- including casualties. A zone event with 3 deaths over
    -- 5 counties contributes 0.6 deaths to each. Fractional deaths read
    -- oddly but they are the honest consequence of equal allocation, and
    -- they are what makes the national total reconcile exactly. Round for
    -- display; never round here.
    --
    -- UNCONSTRAINED NUMERIC, deliberately -- no precision, no scale.
    -- A first version used NUMERIC(20,2) and conservation failed by
    -- -$0.32 across $390.7 BILLION: each of ~390k rows rounded to cents,
    -- and the rounding accumulated. Nothing was lost, but the test could
    -- no longer tell rounding from a real defect, which defeats the point
    -- of having it. Bare NUMERIC is exact arbitrary precision, so the sum
    -- of the parts equals the whole EXACTLY and any nonzero residual is a
    -- genuine bug. Rounding is a presentation concern; it belongs in the
    -- API, not in the store.
    propertydamageusd NUMERIC NOT NULL,
    cropdamageusd     NUMERIC NOT NULL,
    deathsdirect      NUMERIC NOT NULL,
    deathsindirect    NUMERIC NOT NULL,
    injuriesdirect    NUMERIC NOT NULL,
    injuriesindirect  NUMERIC NOT NULL,

    -- -----------------------------------------------------------------
    -- POPULATION IS STORED; PER-CAPITA IS NOT.
    --
    -- The original plan specified damage_per_capita and events_per_100k as
    -- stored columns. Storing the DENOMINATOR instead is strictly better:
    --   * a Census vintage revision silently invalidates a stored ratio,
    --     but never invalidates a stored population;
    --   * per-capita must be NULL where population is undefined, and a
    --     stored NULL ratio loses WHY it was undefined;
    --   * one population column serves per-capita, per-100k, and any
    --     future denominator without another migration.
    -- The ratios live in county_year_metrics (below), which is pure
    -- arithmetic over this table -- no join, no measurable cost.
    --
    -- populationbasis is the provenance flag, same pattern as
    -- storm_event.fipssource and storm_event_county.zoneresolution:
    --   'vintage'         a real published Census figure for THIS year
    --   'carried-forward' the latest available year's figure reused,
    --                     because the Census series ends before the event
    --                     data does. Currently affects 2026 (2,977
    --                     counties): population runs to 2025, NOAA to
    --                     2026. Carrying forward keeps 2026 events
    --                     visible in per-capita views instead of
    --                     silently dropping a whole year -- but it is an
    --                     ASSUMPTION and must be labelled as one in the
    --                     UI, not blended into the real figures.
    --   NULL              no population exists at all. The 13 island-area
    --                     county-equivalents (AS/GU/MP/VI) are never
    --                     surveyed annually by Census, so per-capita is
    --                     PERMANENTLY undefined for them -- not missing,
    --                     undefined. Surface as "unavailable", never 0.
    -- -----------------------------------------------------------------
    population        INTEGER,
    populationbasis   VARCHAR(16),

    PRIMARY KEY (fips, eventyear, eventcategory),

    CONSTRAINT county_year_summary_popbasis_chk
        CHECK (populationbasis IS NULL OR populationbasis IN ('vintage','carried-forward')),
    -- population and its provenance must appear and disappear together
    CONSTRAINT county_year_summary_pop_agrees_chk
        CHECK ((population IS NULL     AND populationbasis IS NULL)
            OR (population IS NOT NULL AND populationbasis IS NOT NULL)),
    CONSTRAINT county_year_summary_pop_positive_chk
        CHECK (population IS NULL OR population > 0),
    CONSTRAINT county_year_summary_count_chk
        CHECK (eventcount > 0 AND eventcountweighted > 0)
);

-- Re-runnable against a database created by the first version of this
-- file, which used NUMERIC(20,2)/(12,4) and lost exact conservation.
-- The view below reads these columns, and Postgres refuses to retype a
-- column a view depends on. Dropping it first is safe: it is recreated
-- unconditionally at the end of this file, and it holds no data.
DROP VIEW IF EXISTS county_year_metrics;

DO $do$
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.columns
                WHERE table_name = 'county_year_summary'
                  AND column_name = 'propertydamageusd'
                  AND numeric_precision IS NOT NULL) THEN
        ALTER TABLE county_year_summary
            ALTER COLUMN propertydamageusd  TYPE NUMERIC,
            ALTER COLUMN cropdamageusd      TYPE NUMERIC,
            ALTER COLUMN deathsdirect       TYPE NUMERIC,
            ALTER COLUMN deathsindirect     TYPE NUMERIC,
            ALTER COLUMN injuriesdirect     TYPE NUMERIC,
            ALTER COLUMN injuriesindirect   TYPE NUMERIC,
            ALTER COLUMN eventcountweighted TYPE NUMERIC;
    END IF;
END $do$;

-- Rankings filter by year+category then sort by a measure; trends filter
-- by fips then scan years. These two cover both access patterns.
CREATE INDEX IF NOT EXISTS county_year_summary_year_cat_idx
    ON county_year_summary (eventyear, eventcategory);
CREATE INDEX IF NOT EXISTS county_year_summary_fips_year_idx
    ON county_year_summary (fips, eventyear);

-- ---------------------------------------------------------------------
-- The ratio layer. A VIEW, not a table: it is arithmetic on columns that
-- are already in one row, so materialising it would buy nothing and add
-- a second thing to keep in sync.
--
-- NULLIF guards the division. Where population is NULL the ratio is NULL
-- -- which is the correct answer for the island areas, and the reason
-- the API must render "unavailable" rather than 0.
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW county_year_metrics AS
SELECT s.*,
       s.propertydamageusd / NULLIF(s.population, 0)              AS damagepercapita,
       s.eventcount * 100000.0 / NULLIF(s.population, 0)          AS eventsper100k,
       (s.deathsdirect + s.deathsindirect) * 100000.0
           / NULLIF(s.population, 0)                              AS deathsper100k,
       -- Lets a caller exclude modelled denominators in one predicate
       -- instead of re-deriving the rule.
       (s.populationbasis = 'vintage')                            AS percapitaisexact
FROM county_year_summary s;

COMMIT;
