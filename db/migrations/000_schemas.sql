-- =====================================================================
-- 000_schemas.sql -- the three schemas and what each one is for.
--
-- The split exists so the security boundary is STRUCTURAL rather than a
-- list of table names someone has to remember to keep updated. The AI
-- analyst's read-only role is granted on a curated view layer in `public`
-- and nothing else -- it can never reach raw payloads or ETL internals,
-- and that stays true as new tables are added.
--
--   raw     Immutable mirrors of source files. Never edited, never fixed
--           in place. Stands in for the S3 raw lake. Everything else in
--           the database is rebuildable from here + db/.
--
--   etl     Operational plumbing: quarantine, load watermarks, batch
--           history. Derived and rebuildable, but never analytical -- no
--           API endpoint or AI query should ever read from it.
--
--   public  Dimensions, curated facts, views, rollups. All derived. Any
--           table here can be dropped and rebuilt.
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS raw;
CREATE SCHEMA IF NOT EXISTS etl;

COMMENT ON SCHEMA raw IS 'Immutable source-file mirrors. Never edited in place.';
COMMENT ON SCHEMA etl IS 'ETL operational tables (quarantine, watermarks). Not analytical.';
