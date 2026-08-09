-- =====================================================================
-- census_03_demographics.sql -- staging -> countydemographic
--
-- Expected: 94,270 rows, contiguous 1996-2025, zero (fips,year) collisions
--   CO-99-10  1996-1999  12,556   (3,139 counties x 4)
--   PEP-V2010 2000-2009  31,420   (3,142 x 10)
--   PEP-V2020 2010-2019  31,430   (3,143 x 10)
--   PEP-V2025 2020-2025  18,864   (3,144 x 6)
--
-- TWO rules apply to every vintage:
--
--  1. CROSSWALK RESOLUTION. Older vintages predate code changes, so raw
--     codes are resolved with COALESCE(canonicalfips, raw) before insert.
--
--  2. MERGE COLLAPSE -- GROUP BY + SUM. A pre-merge vintage contains BOTH
--     halves of a later merge (1996 has 51005 Alleghany AND 51560 Clifton
--     Forge). Both resolve to 51005, which would violate the PK. Because
--     the grain is one population per (county, year), the correct fix is
--     to SUM them: 12,200 + 4,407 = 16,607.
--     This is specific to demographics. Events are keyed by EventID and
--     simply coexist under a resolved county -- never aggregate those.
--
-- Applied unconditionally: on a vintage with no collisions the GROUP BY
-- sums a single row, which is the identity.
--
-- KNOWN GAPS (documented, not bugs):
--   * Puerto Rico has no rows in ANY vintage -> per-capita undefined for
--     all 78 municipios.
--   * CO-99-10 is the POSTCENSAL 1990s series, so the 1999->2000 boundary
--     carries a real +2.9% national discontinuity (~9.5M). The Census
--     intercensal 1990s revision would reduce it.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- 1996-1999 -- CO-99-10 (fixed-layout TXT)
-- Layout: Year FIPS then 8 race x Hispanic-origin columns.
-- Total population = the sum of all 8; there is no total column.
-- ---------------------------------------------------------------------
INSERT INTO countydemographic (fips, vintageyear, source, population)
SELECT COALESCE(x.canonicalfips, p.raw_fips),
       p.year,
       'CO-99-10',
       SUM(p.total_pop)::INT
FROM (
    SELECT arr[1]::INT AS year,
           arr[2]      AS raw_fips,
           arr[3]::INT + arr[4]::INT + arr[5]::INT + arr[6]::INT
         + arr[7]::INT + arr[8]::INT + arr[9]::INT + arr[10]::INT AS total_pop
    FROM (
        SELECT regexp_split_to_array(btrim(line, E' \r\t'), '\s+') AS arr
        FROM staging_co9910_raw
        WHERE line ~ '^\s*199[6-9]\s'          -- skips banner lines and 1990-1995
    ) s
) p
LEFT JOIN countyfipscrosswalk x ON x.rawfips = p.raw_fips
GROUP BY COALESCE(x.canonicalfips, p.raw_fips), p.year
ON CONFLICT (fips, vintageyear, source) DO UPDATE
    SET population = EXCLUDED.population;

-- ---------------------------------------------------------------------
-- 2000-2009 -- PEP-V2010 (co-est00int-tot.csv)
-- The file also carries 2010; deliberately excluded -- PEP-V2020 owns it.
-- ---------------------------------------------------------------------
INSERT INTO countydemographic (fips, vintageyear, source, population)
SELECT COALESCE(x.canonicalfips, raw.fips), raw.year, 'PEP-V2010', SUM(raw.pop)::INT
FROM (
    SELECT LPAD(btrim(c.state),2,'0') || LPAD(btrim(c.county),3,'0') AS fips,
           v.year, v.pop::INT AS pop
    FROM staging_pep_v2010 c
    CROSS JOIN LATERAL (VALUES
        (2000,c.pop2000),(2001,c.pop2001),(2002,c.pop2002),(2003,c.pop2003),
        (2004,c.pop2004),(2005,c.pop2005),(2006,c.pop2006),(2007,c.pop2007),
        (2008,c.pop2008),(2009,c.pop2009)
    ) AS v(year, pop)
    WHERE btrim(c.sumlev)::INT = 50               -- 50 = county; 40 = state rollup
) raw
LEFT JOIN countyfipscrosswalk x ON x.rawfips = raw.fips
GROUP BY COALESCE(x.canonicalfips, raw.fips), raw.year
ON CONFLICT (fips, vintageyear, source) DO UPDATE
    SET population = EXCLUDED.population;

-- ---------------------------------------------------------------------
-- 2010-2019 -- PEP-V2020 (co-est2020-alldata.csv)
-- The file also carries 2020; deliberately excluded -- PEP-V2025 owns it.
-- Letting both write 2020 is exactly the overlap the design forbids.
-- ---------------------------------------------------------------------
INSERT INTO countydemographic (fips, vintageyear, source, population)
SELECT COALESCE(x.canonicalfips, raw.fips), raw.year, 'PEP-V2020', SUM(raw.pop)::INT
FROM (
    SELECT LPAD(btrim(c.state),2,'0') || LPAD(btrim(c.county),3,'0') AS fips,
           v.year, v.pop::INT AS pop
    FROM staging_pep_v2020 c
    CROSS JOIN LATERAL (VALUES
        (2010,c.pop2010),(2011,c.pop2011),(2012,c.pop2012),(2013,c.pop2013),
        (2014,c.pop2014),(2015,c.pop2015),(2016,c.pop2016),(2017,c.pop2017),
        (2018,c.pop2018),(2019,c.pop2019)
    ) AS v(year, pop)
    WHERE btrim(c.sumlev)::INT = 50
) raw
LEFT JOIN countyfipscrosswalk x ON x.rawfips = raw.fips
GROUP BY COALESCE(x.canonicalfips, raw.fips), raw.year
ON CONFLICT (fips, vintageyear, source) DO UPDATE
    SET population = EXCLUDED.population;

-- ---------------------------------------------------------------------
-- 2020-2025 -- PEP-V2025 (co-est2025-alldata.csv)
-- First vintage using CT planning regions (09110-09190) instead of the
-- 8 legacy counties -- which is why CT county-year series break at 2020.
-- ---------------------------------------------------------------------
INSERT INTO countydemographic (fips, vintageyear, source, population)
SELECT COALESCE(x.canonicalfips, raw.fips), raw.year, 'PEP-V2025', SUM(raw.pop)::INT
FROM (
    SELECT LPAD(btrim(c.state),2,'0') || LPAD(btrim(c.county),3,'0') AS fips,
           v.year, v.pop::INT AS pop
    FROM staging_pep_v2025 c
    CROSS JOIN LATERAL (VALUES
        (2020,c.pop2020),(2021,c.pop2021),(2022,c.pop2022),
        (2023,c.pop2023),(2024,c.pop2024),(2025,c.pop2025)
    ) AS v(year, pop)
    WHERE btrim(c.sumlev)::INT = 50
) raw
LEFT JOIN countyfipscrosswalk x ON x.rawfips = raw.fips
GROUP BY COALESCE(x.canonicalfips, raw.fips), raw.year
ON CONFLICT (fips, vintageyear, source) DO UPDATE
    SET population = EXCLUDED.population;

COMMIT;
