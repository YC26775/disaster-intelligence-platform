"""Event search -- the only endpoint that reads the fact tables directly.

Two things worth understanding here:

1. KEYSET PAGINATION, not OFFSET. There are 1.8M events; OFFSET 100000
   makes Postgres walk and discard 100,000 rows on every page. Paginating
   on the primary key means every page costs the same as the first.

2. WHEN FILTERING BY COUNTY, join the bridge -- not storm_event.fips.
   Rule 1 in api_design.md.

   EventID is storm_event's PRIMARY KEY, so there is exactly one row per
   event -- an event is never duplicated. But an event can still COVER
   several counties, and only the bridge can express that:

     CZ_TYPE='C'  1,064,460 events, storm_event.fips populated,
                  ALWAYS exactly one county in the bridge (weight 1.0)
     CZ_TYPE='Z'    596,514 attributed, storm_event.fips is NULL;
                  531,067 still map to ONE county (89% of NWS zones
                  overlap a single county), but 65,447 genuinely span
                  2-10 counties
     CZ_TYPE='M'      7,513 marine, no county by nature

   So multi-county is a ZONE phenomenon only, and even then a minority.
   The response therefore reports the county context a row matched under
   plus its allocation weight, rather than pretending every event has one
   county -- allocation < 1.0 is the caller's signal not to double count.
"""
from fastapi import APIRouter, Query

from .. import db
from ..common import (ALLOCATION_NOTE, page_limit, validate_category,
                      validate_fips, validate_state, year_range)
from ..config import settings

router = APIRouter(tags=["events"])


@router.get("/events")
def list_events(
    state: str | None = None,
    fips: str | None = None,
    category: str | None = None,
    year_from: int | None = Query(None, ge=1996),
    year_to: int | None = Query(None, le=2100),
    min_damage: float | None = Query(None, ge=0),
    min_deaths: int | None = Query(None, ge=0),
    include_marine: bool = Query(False, description="marine events have no county"),
    cursor: int | None = Query(None, description="last event_id from the previous page"),
    limit: int = Query(50, ge=1),
) -> dict:
    state = validate_state(state)
    category = validate_category(category)
    lo, hi = year_range(year_from, year_to)
    limit = page_limit(limit, settings.max_page_size)

    params: dict = {"lo": lo, "hi": hi, "limit": limit,
                    "category": category, "min_damage": min_damage,
                    "min_deaths": min_deaths, "cursor": cursor}

    # county filtering goes through the BRIDGE
    join, where = "", [
        "EXTRACT(YEAR FROM e.begindatetime)::int BETWEEN %(lo)s AND %(hi)s",
        "(%(category)s::text IS NULL OR t.normalizedcategory = %(category)s)",
        "(%(min_damage)s::numeric IS NULL OR e.propertydamageusd >= %(min_damage)s)",
        "(%(min_deaths)s::int IS NULL OR (e.deathsdirect + e.deathsindirect) >= %(min_deaths)s)",
        "(%(cursor)s::bigint IS NULL OR e.eventid > %(cursor)s)",
    ]
    if fips:
        params["fips"] = validate_fips(fips)
        join = "JOIN storm_event_county b ON b.eventid = e.eventid AND b.fips = %(fips)s"
    elif state:
        params["state"] = state
        join = ("JOIN storm_event_county b ON b.eventid = e.eventid "
                "JOIN county c ON c.fips = b.fips AND c.statecode = %(state)s")
    if not include_marine:
        where.append("NOT e.ismarine")

    sql = f"""
        SELECT DISTINCT ON (e.eventid)
               e.eventid, e.begindatetime, e.enddatetime,
               t.noaalabel AS event_type, t.normalizedcategory AS category,
               e.propertydamageusd, e.cropdamageusd,
               e.deathsdirect, e.deathsindirect,
               e.injuriesdirect, e.injuriesindirect,
               e.sourcecztype, e.ismarine,
               {"b.fips, b.allocation, b.allocationmethod," if join else
                "e.fips, NULL::numeric AS allocation, NULL::text AS allocationmethod,"}
               e.eventnarrative
        FROM storm_event e
        JOIN event_type t ON t.eventtypeid = e.eventtypeid
        {join}
        WHERE {' AND '.join(where)}
        ORDER BY e.eventid
        LIMIT %(limit)s
    """
    rows = db.fetch_all(sql, params)

    out = []
    for r in rows:
        out.append({
            "event_id": r["eventid"],
            "begin": r["begindatetime"].isoformat() if r["begindatetime"] else None,
            "end": r["enddatetime"].isoformat() if r["enddatetime"] else None,
            "event_type": r["event_type"],
            "category": r["category"],
            "property_damage_usd": r["propertydamageusd"],
            "crop_damage_usd": r["cropdamageusd"],
            "deaths": r["deathsdirect"] + r["deathsindirect"],
            "injuries": r["injuriesdirect"] + r["injuriesindirect"],
            "fips": r["fips"],
            # allocation < 1 means this event was shared with other
            # counties -- the caller needs it to avoid double counting.
            "allocation": float(r["allocation"]) if r["allocation"] is not None else None,
            "allocation_method": r["allocationmethod"],
            "is_marine": r["ismarine"],
            "narrative": r["eventnarrative"],
        })
    return {
        "results": out,
        "paging": {
            "limit": limit,
            "next_cursor": out[-1]["event_id"] if len(out) == limit else None,
            "has_more": len(out) == limit,
        },
        "disclosures": {"allocation": ALLOCATION_NOTE},
    }


@router.get("/events/{event_id}")
def get_event(event_id: int) -> dict:
    ev = db.fetch_one(
        """SELECT e.*, t.noaalabel, t.normalizedcategory
           FROM storm_event e JOIN event_type t ON t.eventtypeid = e.eventtypeid
           WHERE e.eventid = %(id)s""",
        {"id": event_id},
    )
    if ev is None:
        from fastapi import HTTPException
        raise HTTPException(404, f"no event {event_id}")

    # ALL counties this event was attributed to, with weights.
    counties = db.fetch_all(
        """SELECT b.fips, c.countyname, c.statecode, b.allocation,
                  b.allocationmethod, b.zoneresolution
           FROM storm_event_county b JOIN county c ON c.fips = b.fips
           WHERE b.eventid = %(id)s ORDER BY c.statecode, c.countyname""",
        {"id": event_id},
    )
    return {
        "event_id": ev["eventid"],
        "begin": ev["begindatetime"].isoformat() if ev["begindatetime"] else None,
        "event_type": ev["noaalabel"],
        "category": ev["normalizedcategory"],
        "property_damage_usd": ev["propertydamageusd"],
        "deaths": ev["deathsdirect"] + ev["deathsindirect"],
        "injuries": ev["injuriesdirect"] + ev["injuriesindirect"],
        "source_cz_type": ev["sourcecztype"],
        "is_marine": ev["ismarine"],
        "narrative": ev["eventnarrative"],
        "counties": [
            {"fips": c["fips"], "county": c["countyname"], "state": c["statecode"],
             "allocation": float(c["allocation"]),
             "allocation_method": c["allocationmethod"],
             "zone_resolution": c["zoneresolution"]}
            for c in counties
        ],
        "disclosures": {"allocation": ALLOCATION_NOTE},
    }
