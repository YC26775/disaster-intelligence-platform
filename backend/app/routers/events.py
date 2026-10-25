"""Event search -- the only endpoint that reads the fact tables directly.

Two things worth understanding here:

1. PAGINATION DEPENDS ON THE SORT, and the two modes are different on
   purpose:

     sort=event_id (default)  KEYSET on the primary key. Every page costs
                              the same as the first, to any depth. There
                              are 1.8M events, so OFFSET 100000 would make
                              Postgres walk and discard 100,000 rows.
     any other sort           OFFSET, capped at MAX_SORTED_OFFSET. A
                              composite keyset on (sort value, event_id)
                              would page a sorted view to unlimited depth,
                              but it has to thread two cursor values
                              through every link, and nobody pages 200
                              screens deep in a UI -- they narrow the
                              filters. Capping is honest; pretending
                              OFFSET is free is not.

   Sorting is SERVER-SIDE either way. It used to be client-side within
   the loaded page, which looks identical and silently answers a
   different question ("costliest of these 50" vs "costliest overall").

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
from fastapi import APIRouter, HTTPException, Query

from .. import db
from ..common import (ALLOCATION_NOTE, page_limit, validate_category,
                      validate_fips, validate_state, year_range)
from ..config import settings

router = APIRouter(tags=["events"])

# WHITELIST, like /rankings. `sort` picks an ORDER BY expression, so it
# changes SQL structure and can never be a bound parameter.
#
# event_id is the only key that supports keyset paging, because it is the
# primary key and therefore unique; the others need a tiebreaker, which
# is why each expression below is paired with e.eventid in the ORDER BY.
SORTS: dict[str, str] = {
    "event_id": "e.eventid",
    "begin":    "e.begindatetime",
    "damage":   "e.propertydamageusd",
    "deaths":   "(e.deathsdirect + e.deathsindirect)",
}

# 200 pages at 50/row. Past this the user needs a filter, not a Next button.
MAX_SORTED_OFFSET = 10_000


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
    cursor: int | None = Query(None, description="keyset cursor; only used when sort=event_id"),
    offset: int = Query(0, ge=0, description="used when sort is not event_id"),
    sort: str = Query("event_id", description=f"one of: {', '.join(SORTS)}"),
    order: str = Query("desc", pattern="^(asc|desc)$"),
    limit: int = Query(50, ge=1),
) -> dict:
    if sort not in SORTS:
        raise HTTPException(422, f"unknown sort {sort!r}; expected one of {sorted(SORTS)}")
    if offset > MAX_SORTED_OFFSET:
        raise HTTPException(
            422,
            f"offset above {MAX_SORTED_OFFSET} is not supported on a sorted view; "
            "narrow the filters instead",
        )
    state = validate_state(state)
    category = validate_category(category)
    lo, hi = year_range(year_from, year_to)
    limit = page_limit(limit, settings.max_page_size)

    keyset = sort == "event_id"
    params: dict = {"lo": lo, "hi": hi, "limit": limit,
                    "category": category, "min_damage": min_damage,
                    "min_deaths": min_deaths,
                    "cursor": cursor if keyset else None,
                    "offset": 0 if keyset else offset}

    # ------------------------------------------------------------------
    # County filtering uses EXISTS, NOT a JOIN.
    #
    # A zone event covers several counties, so joining the bridge
    # multiplies the event row and forces DISTINCT ON to collapse it --
    # and DISTINCT ON demands that its own expression lead ORDER BY,
    # which makes a real "costliest first" sort impossible without an
    # outer wrapper. An earlier version did exactly that and sorted only
    # the rows LIMIT had already chosen by event_id: the client-side
    # page-sort bug, faithfully reproduced on the server.
    #
    # EXISTS filters without duplicating, so ORDER BY and LIMIT apply to
    # the whole filtered set, which is what "sort" has to mean.
    # ------------------------------------------------------------------
    where = [
        "EXTRACT(YEAR FROM e.begindatetime)::int BETWEEN %(lo)s AND %(hi)s",
        "(%(category)s::text IS NULL OR t.normalizedcategory = %(category)s)",
        "(%(min_damage)s::numeric IS NULL OR e.propertydamageusd >= %(min_damage)s)",
        "(%(min_deaths)s::int IS NULL OR (e.deathsdirect + e.deathsindirect) >= %(min_deaths)s)",
    ]
    if fips:
        params["fips"] = validate_fips(fips)
        where.append("EXISTS (SELECT 1 FROM storm_event_county b "
                     "WHERE b.eventid = e.eventid AND b.fips = %(fips)s)")
    elif state:
        params["state"] = state
        where.append("EXISTS (SELECT 1 FROM storm_event_county b JOIN county c ON c.fips = b.fips "
                     "WHERE b.eventid = e.eventid AND c.statecode = %(state)s)")
    if not include_marine:
        where.append("NOT e.ismarine")
    if keyset and cursor is not None:
        where.append("e.eventid > %(cursor)s" if order == "asc" else "e.eventid < %(cursor)s")

    dir_ = "DESC" if order == "desc" else "ASC"
    # NULLS LAST in both directions: unrecorded damage is unknown, not
    # "cheapest", so it is buried rather than ranked.
    order_by = (f"e.eventid {dir_}" if sort == "event_id"
                else f"{SORTS[sort]} {dir_} NULLS LAST, e.eventid {dir_}")

    # The county shown with each row. LATERAL, so it adds a column
    # instead of multiplying rows: it prefers the county the user
    # filtered on, otherwise the event's largest share.
    county_pick = """
        LEFT JOIN LATERAL (
            SELECT c2.countyname, c2.statecode, b2.fips, b2.allocation, b2.allocationmethod,
                   (SELECT count(*) FROM storm_event_county b3 WHERE b3.eventid = e.eventid) AS n_counties
            FROM storm_event_county b2
            JOIN county c2 ON c2.fips = b2.fips
            WHERE b2.eventid = e.eventid
              AND (%(fips)s::char(5) IS NULL OR b2.fips = %(fips)s)
              AND (%(state)s::char(2) IS NULL OR c2.statecode = %(state)s)
            ORDER BY b2.allocation DESC, b2.fips
            LIMIT 1
        ) cn ON TRUE
    """
    params.setdefault("fips", None)
    params.setdefault("state", None)

    sql = f"""
        SELECT e.eventid, e.begindatetime, e.enddatetime,
               t.noaalabel AS event_type, t.normalizedcategory AS category,
               e.propertydamageusd, e.cropdamageusd,
               e.deathsdirect, e.deathsindirect,
               e.injuriesdirect, e.injuriesindirect,
               e.sourcecztype, e.ismarine, e.eventnarrative,
               cn.fips, cn.countyname AS county_name, cn.statecode AS county_state,
               cn.allocation, cn.allocationmethod, cn.n_counties
        FROM storm_event e
        JOIN event_type t ON t.eventtypeid = e.eventtypeid
        {county_pick}
        WHERE {' AND '.join(where)}
        ORDER BY {order_by}
        LIMIT %(limit)s OFFSET %(offset)s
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
            "county_name": r["county_name"],
            "county_state": r["county_state"],
            # allocation < 1 means this event was shared with other
            # counties -- the caller needs it to avoid double counting.
            "allocation": float(r["allocation"]) if r["allocation"] is not None else None,
            "allocation_method": r["allocationmethod"],
            "county_count": r["n_counties"],
            "is_marine": r["ismarine"],
            "narrative": r["eventnarrative"],
        })
    return {
        "results": out,
        "sort": {"key": sort, "order": order, "server_side": True},
        "paging": {
            "limit": limit,
            "mode": "keyset" if keyset else "offset",
            "offset": offset if not keyset else None,
            # only meaningful in keyset mode; null tells the UI to page by offset
            "next_cursor": (out[-1]["event_id"] if keyset and len(out) == limit else None),
            "has_more": len(out) == limit,
            "max_offset": None if keyset else MAX_SORTED_OFFSET,
        },
        "disclosures": {"allocation": ALLOCATION_NOTE},
    }


@router.get("/events/{event_id}")
def get_event(event_id: int) -> dict:
    # The NWS zone NAME is joined in so the UI can say "Eastern Monmouth"
    # rather than just "NJ014".
    #
    # This is what makes two otherwise identical-looking rows legible:
    # Monmouth County NJ is split into EASTERN and WESTERN forecast
    # zones, so Hurricane Sandy produced two Coastal Flood events on the
    # same day in the same county, each with its own $5.00B estimate.
    # Without the zone name they read as a duplicated record.
    #
    # Taken from zone_county_crosswalk, so it reflects the SAME snapshot
    # the attribution used -- reading it from anywhere else could show a
    # name that disagrees with how the event was actually mapped.
    ev = db.fetch_one(
        """SELECT e.*, t.noaalabel, t.normalizedcategory,
                  z.zonename, z.crosswalkvintage
           FROM storm_event e
           JOIN event_type t ON t.eventtypeid = e.eventtypeid
           LEFT JOIN LATERAL (
               SELECT min(x.zonename) AS zonename, min(x.crosswalkvintage) AS crosswalkvintage
               FROM zone_county_crosswalk x
               WHERE e.sourcezone IS NOT NULL
                 AND x.statecode = left(e.sourcezone, 2)
                 AND x.zone      = right(e.sourcezone, 3)
           ) z ON TRUE
           WHERE e.eventid = %(id)s""",
        {"id": event_id},
    )
    if ev is None:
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
        # NULL for county-coded and marine events -- only forecast-zone
        # events have a zone.
        "source_zone": (ev["sourcezone"] or "").strip() or None,
        "source_zone_name": ev["zonename"],
        "zone_vintage": ev["crosswalkvintage"].isoformat() if ev["crosswalkvintage"] else None,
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
