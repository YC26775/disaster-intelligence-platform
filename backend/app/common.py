"""Shared validation and disclosure helpers.

Everything here exists because docs/api_design.md says the database
encodes rules a naive query violates silently. Putting them in one module
means an endpoint cannot forget one by accident -- it has to skip an
import to get it wrong.
"""
import re
from fastapi import HTTPException, Query

from . import db

FIPS_RE = re.compile(r"^\d{5}$")

# api_design.md §1 Rule 3 -- the marine predicate. Written once; every
# query that touches storm_event directly pastes THIS constant rather
# than retyping it, because `sourcecztype <> 'M'` looks right and misses
# 43,860 rows.
NOT_MARINE = "NOT e.ismarine"


def validate_fips(fips: str) -> str:
    """Validate and canonicalise a county FIPS.

    api_design.md §6: '6001' must be rejected or padded, never passed
    through. We pad, because a 4-digit code is an unambiguous
    leading-zero loss (California is state 06) -- the exact bug that
    corrupted the NOAA loader before LPAD was added.

    Then resolve through countyfipscrosswalk, so a caller using a
    RETIRED code (Shannon County SD 46113, Miami-Dade 12025) gets the
    modern county instead of a 404.
    """
    raw = (fips or "").strip()
    if raw.isdigit() and len(raw) == 4:
        raw = raw.zfill(5)
    if not FIPS_RE.match(raw):
        raise HTTPException(422, f"fips must be 5 digits, got {fips!r}")

    row = db.fetch_one(
        """
        SELECT COALESCE(x.canonicalfips, c.fips) AS fips
        FROM (SELECT %(f)s::char(5) AS f) i
        LEFT JOIN countyfipscrosswalk x ON x.rawfips = i.f
        LEFT JOIN county c              ON c.fips    = i.f
        WHERE x.canonicalfips IS NOT NULL OR c.fips IS NOT NULL
        """,
        {"f": raw},
    )
    if row is None:
        raise HTTPException(404, f"no county with FIPS {raw}")
    return row["fips"]


def validate_state(state: str | None) -> str | None:
    if state is None:
        return None
    s = state.strip().upper()
    if not db.fetch_one("SELECT 1 FROM state WHERE statecode = %(s)s", {"s": s}):
        raise HTTPException(422, f"unknown state code {state!r}")
    return s


def validate_category(category: str | None) -> str | None:
    if category is None:
        return None
    row = db.fetch_one(
        "SELECT normalizedcategory FROM event_type "
        "WHERE lower(normalizedcategory) = lower(%(c)s) LIMIT 1",
        {"c": category.strip()},
    )
    if row is None:
        raise HTTPException(422, f"unknown category {category!r}")
    return row["normalizedcategory"]


def year_range(year_from: int | None, year_to: int | None) -> tuple[int, int]:
    lo = year_from if year_from is not None else 1996
    hi = year_to if year_to is not None else 2100
    if lo > hi:
        raise HTTPException(422, "year_from must be <= year_to")
    return lo, hi


def page_limit(limit: int, maximum: int) -> int:
    if limit < 1:
        raise HTTPException(422, "limit must be >= 1")
    return min(limit, maximum)


# --------------------------------------------------------------------
# Disclosures attached to responses.
#
# api_design.md §3-§5 list facts that make a figure misleading if the
# reader does not know them. Rather than trust a frontend developer to
# have read the doc, the API SHIPS THE CAVEAT WITH THE NUMBER.
# --------------------------------------------------------------------
COUNTY_SCOPE_NOTE = (
    "County figures cover the attributed subset only: marine events have no county, "
    "and events whose NWS zone could not be corroborated are quarantined rather than "
    "guessed. Summing counties therefore understates the national total -- use "
    "scope=nation for national figures."
)

ALLOCATION_NOTE = (
    "Zone-coded events are shared equally (1/N) across the counties their NWS forecast "
    "zone overlaps, so county measures are fractional and are weighted, not duplicated. "
    "National totals are unaffected."
)

PER_CAPITA_NOTE = (
    "Per-capita is undefined (null, never 0) where population is unavailable: the 13 "
    "island-area county-equivalents are never surveyed annually; counties outside their "
    "own lifespan (e.g. Broomfield CO before 2001, historical Connecticut counties after "
    "2019) have no published population. Rows after the last Census vintage use a "
    "carried-forward denominator, flagged per row by population_basis."
)

FEMA_MONEY_NOTE = (
    "FEMA obligations are the FEDERAL SHARE of ELIGIBLE costs and exclude insured losses; "
    "they are not comparable to, and must never be summed with, NOAA damage estimates. "
    "Amounts are 'obligated as of' the source refresh date, not final, and may be "
    "negative where FEMA deobligated funds after audit."
)
