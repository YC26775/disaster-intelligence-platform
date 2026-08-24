-- =====================================================================
-- rollup_01_county_year.sql -- rebuild county_year_summary from facts.
--
-- Runs LAST in rebuild.sh, after every fact loader, because it reads
-- their output. Fully idempotent: the table is emptied and rebuilt, so
-- re-running is a no-op on the result and there is no upsert to get
-- subtly wrong.
--
-- DELETE, not TRUNCATE: TRUNCATE takes an ACCESS EXCLUSIVE lock, which
-- would block readers on a database that is also serving the API. This
-- table is small enough (~390k rows) that DELETE inside the transaction
-- costs little and keeps concurrent reads working on the old rows until
-- the COMMIT swaps them.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- STEP 1 -- the population lookup, including the carry-forward.
--
-- The Census series ends in 2025; NOAA runs to 2026. Without this, every
-- 2026 row would have NULL population and a whole year would vanish from
-- every per-capita view -- 2,977 counties' worth. Carrying the last
-- published year forward keeps them visible, at the cost of an explicit
-- assumption, which is why it is LABELLED rather than blended.
--
-- The boundary year is DERIVED, not hardcoded: loading a 2026 Census
-- vintage next year automatically turns these rows back into 'vintage'
-- with no code change.
-- ---------------------------------------------------------------------
CREATE TEMP TABLE _maxpopyear ON COMMIT DROP AS
SELECT max(vintageyear) AS yr FROM countydemographic;

CREATE TEMP TABLE _pop ON COMMIT DROP AS
SELECT d.fips, d.vintageyear AS eventyear, d.population, 'vintage'::text AS basis
FROM countydemographic d
UNION ALL
-- carry the final published year forward across every later event year
SELECT d.fips, y.eventyear, d.population, 'carried-forward'
FROM countydemographic d
CROSS JOIN LATERAL (
    SELECT generate_series(m.yr + 1,
                           (SELECT max(EXTRACT(YEAR FROM begindatetime)::int)
                              FROM storm_event)) AS eventyear
    FROM _maxpopyear m
) y
WHERE d.vintageyear = (SELECT yr FROM _maxpopyear);

CREATE INDEX ON _pop (fips, eventyear);
ANALYZE _pop;

-- ---------------------------------------------------------------------
-- STEP 2 -- the rollup itself.
--
-- Every one of the five rules from migration 009 is applied here, once:
--   1. reads storm_event_county (the bridge), never storm_event.fips
--   2. every measure multiplied by b.allocation
--   3. NOT e.ismarine
--   4. results land in NUMERIC columns
--   5. population LEFT JOINed -- absent stays NULL, never 0
-- ---------------------------------------------------------------------
DELETE FROM county_year_summary;

INSERT INTO county_year_summary (
    fips, eventyear, eventcategory,
    eventcount, eventcountweighted,
    propertydamageusd, cropdamageusd,
    deathsdirect, deathsindirect, injuriesdirect, injuriesindirect,
    population, populationbasis)
SELECT
    b.fips,
    EXTRACT(YEAR FROM e.begindatetime)::smallint          AS eventyear,
    t.normalizedcategory                                  AS eventcategory,

    -- UNWEIGHTED: the event did touch this county, so it counts as one.
    count(DISTINCT b.eventid)                             AS eventcount,
    -- WEIGHTED: sums to the true national total.
    sum(b.allocation)                                     AS eventcountweighted,

    -- COALESCE on damage, NOT on the join: NULL damage means "not
    -- recorded" and must not become a NULL total for the whole group,
    -- but it must also not be counted as a recorded zero anywhere else.
    sum(COALESCE(e.propertydamageusd,0) * b.allocation)   AS propertydamageusd,
    sum(COALESCE(e.cropdamageusd,0)     * b.allocation)   AS cropdamageusd,
    sum(e.deathsdirect     * b.allocation)                AS deathsdirect,
    sum(e.deathsindirect   * b.allocation)                AS deathsindirect,
    sum(e.injuriesdirect   * b.allocation)                AS injuriesdirect,
    sum(e.injuriesindirect * b.allocation)                AS injuriesindirect,

    -- max() over a per-(fips,year) constant -- the LEFT JOIN gives one
    -- row at most, so this just carries it through the GROUP BY.
    max(p.population)                                     AS population,
    max(p.basis)                                          AS populationbasis
FROM storm_event_county b
JOIN storm_event e  ON e.eventid     = b.eventid
JOIN event_type  t  ON t.eventtypeid = e.eventtypeid
LEFT JOIN _pop   p  ON p.fips = b.fips
                   AND p.eventyear = EXTRACT(YEAR FROM e.begindatetime)::int
-- RULE 3. Marine events never reach the bridge anyway, so this is belt
-- and braces -- but it is stated explicitly so the rule is visible in the
-- query that depends on it rather than assumed from another file.
WHERE NOT e.ismarine
GROUP BY b.fips, EXTRACT(YEAR FROM e.begindatetime)::smallint, t.normalizedcategory;

COMMIT;

ANALYZE county_year_summary;
