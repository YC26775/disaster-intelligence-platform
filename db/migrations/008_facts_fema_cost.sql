-- =====================================================================
-- 008_facts_fema_cost.sql -- FEDERAL DOLLARS: what FEMA actually paid.
--
-- ---------------------------------------------------------------------
-- WHY THIS IS NOT A DUPLICATE OF NOAA DAMAGE
-- ---------------------------------------------------------------------
-- StormEvent.PropertyDamageUSD and these columns look interchangeable and
-- are not. They measure different quantities:
--
--                  NOAA damage              FEMA obligations
--   measures       total economic loss      the FEDERAL SHARE of
--                  to everyone              ELIGIBLE costs
--   includes       insured + uninsured,     public infrastructure, debris,
--                  private + public         emergency work (PA); capped
--                                           household grants (IA)
--   excludes       --                       INSURED losses (FEMA is payer
--                                           of last resort) and most
--                                           private loss
--   coverage       all 1.8M events          only DECLARED disasters
--   timing         estimated at event time  accrues for YEARS afterwards
--
-- So a $10B hurricane whose losses were mostly insured produces modest
-- federal obligations, and that gap is not an error -- it is the
-- difference between what was lost and what the federal government paid
-- for. Quantifying it (which counties absorb large physical damage
-- WITHOUT corresponding federal assistance) is a question neither source
-- can answer alone. Never sum the two, and never present one as a
-- validation of the other.
--
-- ---------------------------------------------------------------------
-- TWO TABLES BECAUSE FEMA PUBLISHES TWO GRAINS
-- ---------------------------------------------------------------------
-- Disaster-level totals cover 3,000 disasters; project-level detail
-- covers 1,783. Neither is a subset of the other, so both are loaded and
-- kept separate rather than reconciled into one number.
--
-- CRITICALLY, they do NOT agree, and that is not staleness -- both files
-- carry the same lastRefresh. Measured over the 1,782 disasters in both:
--     summary total   $284,319,624,247
--     project total   $283,685,402,984
--     shortfall         $634,221,264   (0.22%)
-- with the summary higher in 661 disasters and lower in only 12. The
-- project file does not break out every obligation. County figures are
-- therefore a SLIGHT UNDERCOUNT of the disaster total, by construction.
-- =====================================================================

BEGIN;

-- ---------------------------------------------------------------------
-- TIER 1 -- one row per disaster. A pure 1:1 extension of femadisaster,
-- deliberately NOT merged into it: femadisaster is one row per declared
-- disaster and always exists, whereas cost is present for only 4,003 of
-- 5,214 and is refreshed on its own schedule. A separate table lets
-- "FEMA never published financials for this disaster" stay expressible as
-- a MISSING ROW rather than a table full of NULL columns.
--
-- Every money column is NULLABLE and NULL is NEVER coerced to 0: "not
-- digitised" and "obligated nothing" are different facts. Populated
-- shares are low and must be disclosed, not silently read as zero --
--     paobligatedusd    3,000 / 4,003  (74.9%)
--     hmgpobligatedusd  2,897 / 4,003  (72.4%)
--     ihpapprovedusd      615 / 4,003  (15.4%)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS femadisastercost (
    disasternumber    INTEGER PRIMARY KEY REFERENCES femadisaster(disasternumber),

    -- Individual Assistance: money to households.
    iaapprovedcount   INTEGER,           -- applications approved
    ihpapprovedusd    NUMERIC(16,2),     -- Individuals & Households Program
    haapprovedusd     NUMERIC(16,2),     -- Housing Assistance   (subset of IHP)
    onaapprovedusd    NUMERIC(16,2),     -- Other Needs Assistance (subset of IHP)

    -- Public Assistance: money to rebuild public infrastructure.
    paobligatedusd    NUMERIC(16,2),
    pacatabusd        NUMERIC(16,2),     -- cats A-B: debris + emergency work
    pacatc2gusd       NUMERIC(16,2),     -- cats C-G: permanent work
    hmgpobligatedusd  NUMERIC(16,2),     -- Hazard Mitigation Grant Program

    paloaddate        DATE,
    ialoaddate        DATE,

    -- THE DISCLOSURE COLUMN, not metadata. Obligations accrue for years
    -- (Katrina's row was still being refreshed in 2023), so every figure
    -- here means "obligated AS OF this date", never "final cost". Any UI
    -- or report that omits this is overstating the certainty of the
    -- number it is showing.
    sourcerefresh     TIMESTAMPTZ,

    -- MONEY IS DELIBERATELY NOT CONSTRAINED NON-NEGATIVE. A first version
    -- of this table asserted it and immediately failed on disaster 3428
    -- (COVID-19), whose PA total is -$23,499,530.30.
    --
    -- That is not corruption, it is DEOBLIGATION: FEMA reverses money
    -- after audit or closeout, and a disaster can net negative once
    -- recoveries exceed what remained obligated. It is common at project
    -- grain -- 3,725 project rows carry a negative total_obligated,
    -- 960 a negative federal share, -$515M in all, the largest single
    -- reversal -$372,687,108.
    --
    -- So a county CAN legitimately show a negative federal share. Any UI
    -- must render that as a recovery, not suppress it as an error, and
    -- must not clamp it to zero -- clamping would break the reconciliation
    -- against FEMA's own published totals.
    --
    -- COUNTS, by contrast, genuinely cannot be negative.
    CONSTRAINT femadisastercost_count_chk CHECK (COALESCE(iaapprovedcount,0) >= 0)
);

-- Re-runnable against a database created by the first version of this file.
ALTER TABLE femadisastercost DROP CONSTRAINT IF EXISTS femadisastercost_nonneg_chk;

-- ---------------------------------------------------------------------
-- TIER 2 -- federal dollars per disaster PER COUNTY.
--
-- NO ALLOCATION MODEL IS NEEDED, and that is the whole point of using
-- this file. Unlike the NOAA zone bridge -- where a zone spans N counties
-- and a weight has to be invented -- FEMA states the county on the
-- project row itself. These are reported dollars, not modelled ones, so
-- there is no storm_event_county-style bridge here and no allocation
-- column to disclose.
--
-- Aggregated to (disaster, county) from 847,001 project rows. The project
-- grain, including damage category and applicant, stays in
-- raw.fema_pa_projects; it is preserved, not discarded, but the curated
-- layer serves the county grain the platform actually asks questions at.
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS femapacountyobligation (
    disasternumber      INTEGER NOT NULL REFERENCES femadisaster(disasternumber),
    fips                CHAR(5) NOT NULL REFERENCES county(fips),

    projectcount        INTEGER       NOT NULL,
    projectamountusd    NUMERIC(16,2) NOT NULL,  -- total project cost
    federalshareusd     NUMERIC(16,2) NOT NULL,  -- the FEDERAL portion
    totalobligatedusd   NUMERIC(16,2) NOT NULL,
    mitigationusd       NUMERIC(16,2) NOT NULL,

    firstobligationdate DATE,
    lastobligationdate  DATE,

    PRIMARY KEY (disasternumber, fips),
    CONSTRAINT femapacountyobligation_count_chk CHECK (projectcount > 0)
);

CREATE INDEX IF NOT EXISTS femapacountyobligation_fips_idx
    ON femapacountyobligation (fips);

-- ---------------------------------------------------------------------
-- TIER 2b -- the PA dollars that have NO county, kept so the books close.
--
-- THIS TABLE EXISTS BECAUSE OF A $140 BILLION TRAP.
--
-- 112,689 project rows carry county = 'Statewide' AND a real, resolvable
-- county code. The code is NOT where the damage was -- it is the
-- APPLICANT's location, and for a state agency that is the capital:
--
--     WV 54039 -> Kanawha County        (Charleston)
--     LA 22033 -> East Baton Rouge      (Baton Rouge)
--     FL 12073 -> Leon County           (Tallahassee)
--     NY 36001 -> Albany County         (Albany)
--     TX 48453 -> Travis County         (Austin)
--
-- Trusting the code would have attributed $140,705,518,033 -- roughly
-- HALF of all PA money ever obligated -- to about twenty capital
-- counties. Kanawha County WV would appear to have received billions in
-- disaster aid it never saw, and every ranking and per-capita figure
-- built on it would be wrong in a way that looks entirely plausible:
-- the codes resolve, the counties are real, nothing errors.
--
-- This is the Oklahoma silent-mis-resolution failure again, three orders
-- of magnitude larger. The rule that catches it is the same one used
-- throughout this codebase: a code that resolves is NECESSARY BUT NOT
-- SUFFICIENT -- the NAME has to corroborate it. Here the name says
-- 'Statewide', so the scope is the state, whatever the code claims.
--
-- obligationscope keeps the two reasons apart because they carry
-- different confidence:
--   'statewide'  FEMA explicitly named the scope Statewide (112,689 rows)
--   'nocounty'   no county code was supplied at all         (19,126 rows)
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS femapastateobligation (
    disasternumber      INTEGER NOT NULL REFERENCES femadisaster(disasternumber),
    -- raw 2-digit code with NO FK to state, exactly like
    -- femaareadesignation: FEMA carries MH/FM/PW, which have no state row.
    statefips           CHAR(2) NOT NULL,
    obligationscope     VARCHAR(10) NOT NULL,

    projectcount        INTEGER       NOT NULL,
    projectamountusd    NUMERIC(16,2) NOT NULL,
    federalshareusd     NUMERIC(16,2) NOT NULL,
    totalobligatedusd   NUMERIC(16,2) NOT NULL,
    mitigationusd       NUMERIC(16,2) NOT NULL,

    PRIMARY KEY (disasternumber, statefips, obligationscope),
    CONSTRAINT femapastateobligation_scope_chk
        CHECK (obligationscope IN ('statewide','nocounty')),
    CONSTRAINT femapastateobligation_count_chk CHECK (projectcount > 0)
);

COMMIT;
