"""Coverage and vocabulary.

/meta/coverage exists so the FRONTEND CAN RENDER THE CAVEATS instead of
hardcoding them. Every number here is computed live, so a reload that
changes coverage changes the disclosure automatically -- the alternative
is a footnote that silently goes stale.
"""
from fastapi import APIRouter

from .. import db
from ..common import (ALLOCATION_NOTE, COUNTY_SCOPE_NOTE, PER_CAPITA_NOTE,
                      validate_state)

router = APIRouter(prefix="/meta", tags=["meta"])


@router.get("/coverage")
def coverage() -> dict:
    """What the county layer does and does not cover -- api_design.md §3."""
    row = db.fetch_one(
        """
        SELECT
          (SELECT count(*) FROM storm_event)                                AS events_total,
          (SELECT count(*) FROM storm_event WHERE ismarine)                 AS events_marine,
          -- etl.unattributed: events that LOADED but have no county.
          -- Filtered on attribute, not on a hardcoded reason-code list,
          -- so a new zone-resolution failure mode is counted here the
          -- day it is added instead of silently dropping out.
          (SELECT count(DISTINCT sourcekey) FROM etl.unattributed
            WHERE sourcesystem = 'NOAA' AND attribute = 'county')           AS events_unattributed,
          (SELECT count(DISTINCT eventid) FROM storm_event_county)          AS events_attributed,
          (SELECT min(eventyear) FROM county_year_summary)                  AS year_min,
          (SELECT max(eventyear) FROM county_year_summary)                  AS year_max,
          (SELECT max(vintageyear) FROM countydemographic)                  AS population_through
        """
    )
    total = row["events_total"] or 1
    return {
        "events": {
            "total": row["events_total"],
            "attributed_to_counties": row["events_attributed"],
            "excluded_marine": row["events_marine"],
            "excluded_unattributed": row["events_unattributed"],
            "county_coverage_pct": round(100.0 * row["events_attributed"] / total, 2),
        },
        "years": {"min": row["year_min"], "max": row["year_max"]},
        "population_published_through": row["population_through"],
        "notes": {
            "county_scope": COUNTY_SCOPE_NOTE,
            "allocation": ALLOCATION_NOTE,
            "per_capita": PER_CAPITA_NOTE,
        },
    }


@router.get("/categories")
def categories() -> dict:
    rows = db.fetch_all(
        "SELECT DISTINCT normalizedcategory AS category FROM event_type ORDER BY 1"
    )
    return {"categories": [r["category"] for r in rows]}


@router.get("/states")
def states() -> dict:
    rows = db.fetch_all(
        """SELECT s.statecode, s.statename,
                  count(c.fips) FILTER (WHERE NOT c.ishistorical) AS counties
           FROM state s LEFT JOIN county c ON c.statecode = s.statecode
           GROUP BY 1,2 ORDER BY 1"""
    )
    return {"states": rows}


@router.get("/counties")
def counties(state: str | None = None, include_historical: bool = False) -> dict:
    """Counties, optionally scoped to one state -- the state->county cascade.

    Added for the Event Explorer filter panel, which
    needs the county list for a chosen state.

    include_historical defaults to FALSE because these feed a *filter UI*
    for present-day geography. The retired codes are still queryable
    directly -- /counties/{fips} resolves them through the crosswalk --
    but offering "Shannon County SD" in a dropdown alongside its own
    successor "Oglala Lakota County" would just confuse the user.
    """
    state = validate_state(state)
    rows = db.fetch_all(
        """SELECT c.fips, c.countyname AS name, c.statecode AS state, c.ishistorical
           FROM county c
           WHERE (%(s)s::char(2) IS NULL OR c.statecode = %(s)s)
             AND (%(hist)s OR NOT c.ishistorical)
           ORDER BY c.statecode, c.countyname""",
        {"s": state, "hist": include_historical},
    )
    return {"state": state, "count": len(rows), "counties": rows}


@router.get("/incident-types")
def incident_types() -> dict:
    """FEMA incident types, for the FEMA-source filter.

    Deliberately NOT mapped to NOAA's normalizedcategory. The two
    taxonomies are lossy in both directions -- FEMA 'Biological' (COVID,
    6,465 county designations) has no NOAA equivalent, and NOAA Hail and
    Thunderstorm are almost never declared on their own -- so a bridge
    would invite comparisons the data cannot support.
    """
    rows = db.fetch_all(
        """SELECT fd.incidenttype AS incident_type,
                  count(DISTINCT fd.disasternumber) AS disasters
           FROM femadisaster fd
           WHERE EXISTS (SELECT 1 FROM femacountydesignation d
                          WHERE d.disasternumber = fd.disasternumber)
           GROUP BY 1 ORDER BY 2 DESC""")
    return {"incident_types": [r["incident_type"] for r in rows],
            "detail": rows}
