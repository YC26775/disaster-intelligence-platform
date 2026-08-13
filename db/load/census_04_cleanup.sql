-- =====================================================================
-- census_04_cleanup.sql -- drop the Census staging tables
--
-- Staging is scratch. The dimensions are the artifact; keeping staging
-- around invites someone querying it as if it were real.
-- Skip this step if you are debugging a load.
-- =====================================================================

DROP TABLE IF EXISTS staging_state_ansi;
DROP TABLE IF EXISTS staging_state_geocodes;
DROP TABLE IF EXISTS staging_gazetteer_county;
DROP TABLE IF EXISTS staging_co9910_raw;
DROP TABLE IF EXISTS staging_pep_v2010;
DROP TABLE IF EXISTS staging_pep_v2020;
DROP TABLE IF EXISTS staging_pep_v2025;
DROP TABLE IF EXISTS staging_pr_9099_raw;
DROP TABLE IF EXISTS staging_pr_v2010;
DROP TABLE IF EXISTS staging_pr_v2020;
DROP TABLE IF EXISTS staging_pr_v2025;
