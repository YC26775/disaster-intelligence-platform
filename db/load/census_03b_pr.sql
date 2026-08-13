-- =====================================================================
-- census_03b_pr.sql -- Puerto Rico municipio population
--
-- PR had ZERO demographic rows because Census publishes municipios in
-- separate products from the 50-state county files, and the mainland
-- loaders read only the latter. Per-capita was undefined for all 78
-- municipios across every year.
--
-- Vintage ownership matches the mainland exactly, so no year is ever
-- written twice for the same FIPS:
--
--   1996-1998  PR-99-1-INT  INTERPOLATED (see below)     3 x 78 =   234
--   1999       PR-99-1      published July 1999 estimate  1 x 78 =    78
--   2000-2009  PEP-V2010    prm-est00int-agesex-5yr      10 x 78 =   780
--   2010-2019  PEP-V2020    PRM-EST2020                  10 x 78 =   780
--   2020-2025  PEP-V2025    cc-est2025-agesex-72          6 x 78 =   468
--                                                        total    2,340
--
-- ---------------------------------------------------------------------
-- THE 1996-1998 PROBLEM, AND WHY THESE ROWS ARE TAGGED DIFFERENTLY
-- ---------------------------------------------------------------------
-- Census publishes NO annual PR municipio series for the 1990s. Verified:
-- popest/tables/1990-2000/municipios/totals/ contains exactly one file
-- (pr-99-1.txt), and the intercensal county files under
-- 1990-2000/intercensal/st-co/ stop at FIPS 56 -- there is no 72.
-- pr-99-1.txt carries only two columns of population: the April 1 1990
-- census and the July 1 1999 estimate.
--
-- So 1999 is a PUBLISHED figure and needs no modelling. 1996, 1997 and
-- 1998 do not exist and are GEOMETRICALLY INTERPOLATED between the two
-- endpoints, per municipio:
--
--     pop(t) = pop1990 * (pop1999 / pop1990) ^ ((t - 1990.25) / 9.25)
--
-- Geometric, not linear, because populations compound; it also cannot
-- produce a negative. 1990.25 and 9.25 are the real date offsets: the
-- census is April 1 (0.25 into 1990) and the estimate is July 1 1999.
--
-- These rows carry Source = 'PR-99-1-INT' so a modelled value is NEVER
-- indistinguishable from a measured one. Every other row in this table is
-- a published government estimate; these three years are not, and any
-- consumer can exclude them with
--     WHERE source NOT LIKE '%-INT'
-- Accuracy check: the interpolated 1996 PR total lands ~0.4% below the
-- Census state-level 1996 estimate, so the error is small but real.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- 1996-1999 from pr-99-1.txt.
-- Layout: name, then July-1999 estimate, then April-1990 census, then
-- components of change. Names have spaces ("Aguas Buenas"), numbers have
-- thousands separators, so the split is on 2+ spaces and commas are
-- stripped. The "Puerto Rico" total line is excluded by the join to
-- county -- it matches no municipio.
-- ---------------------------------------------------------------------
WITH parsed AS (
    SELECT btrim(regexp_replace(line, '\s{2,}.*$', ''))                    AS muni,
           replace((regexp_match(line, '\s{2,}([0-9,]+)\s+([0-9,]+)'))[1], ',', '')::numeric AS pop1999,
           replace((regexp_match(line, '\s{2,}([0-9,]+)\s+([0-9,]+)'))[2], ',', '')::numeric AS pop1990
    FROM staging_pr_9099_raw
    WHERE line ~ '^[A-Za-z]' AND line ~ '[0-9],[0-9]'
),
resolved AS (
    SELECT c.fips, p.pop1990, p.pop1999
    FROM parsed p
    JOIN county c ON c.statecode = 'PR'
                 AND etl.county_name_keys(c.countyname) && etl.county_name_keys(p.muni)
    WHERE p.pop1990 > 0
)
INSERT INTO countydemographic (fips, vintageyear, source, population)
SELECT r.fips, y.yr,
       CASE WHEN y.yr = 1999 THEN 'PR-99-1' ELSE 'PR-99-1-INT' END,
       CASE WHEN y.yr = 1999 THEN round(r.pop1999)::int
            ELSE round(r.pop1990 * power(r.pop1999 / r.pop1990,
                                         ((y.yr + 0.5) - 1990.25) / 9.25))::int
       END
FROM resolved r
CROSS JOIN (VALUES (1996),(1997),(1998),(1999)) AS y(yr)
ON CONFLICT (fips, vintageyear, source) DO UPDATE
    SET population = EXCLUDED.population;

-- ---------------------------------------------------------------------
-- 2000-2009 -- PEP-V2010 (prm-est00int-agesex-5yr.csv)
-- Host-side filter already keeps only SEX=0 / AGEGRP=0 (all ages, both
-- sexes). The file also carries 2010; excluded -- PEP-V2020 owns it.
-- ---------------------------------------------------------------------
INSERT INTO countydemographic (fips, vintageyear, source, population)
SELECT '72' || LPAD(btrim(c.municipio),3,'0'), v.year, 'PEP-V2010', v.pop::int
FROM staging_pr_v2010 c
CROSS JOIN LATERAL (VALUES
    (2000,c.pop2000),(2001,c.pop2001),(2002,c.pop2002),(2003,c.pop2003),
    (2004,c.pop2004),(2005,c.pop2005),(2006,c.pop2006),(2007,c.pop2007),
    (2008,c.pop2008),(2009,c.pop2009)
) AS v(year, pop)
WHERE btrim(c.sumlev)::int = 50
ON CONFLICT (fips, vintageyear, source) DO UPDATE
    SET population = EXCLUDED.population;

-- ---------------------------------------------------------------------
-- 2010-2019 -- PEP-V2020 (PRM-EST2020.csv)
-- File also carries 2020; excluded -- PEP-V2025 owns it.
-- ---------------------------------------------------------------------
INSERT INTO countydemographic (fips, vintageyear, source, population)
SELECT '72' || LPAD(btrim(c.county),3,'0'), v.year, 'PEP-V2020', v.pop::int
FROM staging_pr_v2020 c
CROSS JOIN LATERAL (VALUES
    (2010,c.pop2010),(2011,c.pop2011),(2012,c.pop2012),(2013,c.pop2013),
    (2014,c.pop2014),(2015,c.pop2015),(2016,c.pop2016),(2017,c.pop2017),
    (2018,c.pop2018),(2019,c.pop2019)
) AS v(year, pop)
WHERE btrim(c.sumlev)::int = 50
ON CONFLICT (fips, vintageyear, source) DO UPDATE
    SET population = EXCLUDED.population;

-- ---------------------------------------------------------------------
-- 2020-2025 -- PEP-V2025 (cc-est2025-agesex-72.csv)
-- YEAR is a CODE: 1 = April 2020 census base, 2 = Jul 2020 ... 7 = Jul
-- 2025. Code 1 is dropped -- it is a census base, not a July estimate, so
-- including it would put a differently-measured value in the same column
-- as the mainland's July figures.
-- ---------------------------------------------------------------------
INSERT INTO countydemographic (fips, vintageyear, source, population)
SELECT '72' || LPAD(btrim(c.municipio),3,'0'),
       2020 + (btrim(c.yearcode)::int - 2),
       'PEP-V2025',
       btrim(c.popestimate)::int
FROM staging_pr_v2025 c
WHERE btrim(c.sumlev)::int = 50
  AND btrim(c.yearcode)::int BETWEEN 2 AND 7
ON CONFLICT (fips, vintageyear, source) DO UPDATE
    SET population = EXCLUDED.population;

COMMIT;
