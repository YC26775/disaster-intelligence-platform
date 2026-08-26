"""Yearly time series.

THE SCOPE RULE (api_design.md §3): nation-level figures come from
storm_event DIRECTLY, not from summing counties. Summing counties gives
the ATTRIBUTED subset and understates the national total by the marine +
unattributed events. This is the endpoint most likely to be got wrong,
so the two paths are written separately and both are labelled.
"""
from fastapi import APIRouter, HTTPException, Query

from .. import db
from ..common import (ALLOCATION_NOTE, COUNTY_SCOPE_NOTE, NOT_MARINE,
                      validate_category, validate_fips, validate_state, year_range)

router = APIRouter(tags=["analytics"])


@router.get("/trends")
def trends(
    scope: str = Query("nation", pattern="^(nation|state|county)$"),
    state: str | None = None,
    fips: str | None = None,
    category: str | None = None,
    year_from: int | None = Query(None, ge=1996),
    year_to: int | None = Query(None, le=2100),
    group_by_category: bool = False,
) -> dict:
    category = validate_category(category)
    lo, hi = year_range(year_from, year_to)
    params: dict = {"lo": lo, "hi": hi, "category": category}

    if scope == "nation":
        # ---------------------------------------------------------------
        # NATION -- read the facts, not the rollup.
        #
        # Marine events ARE included: they are real events that happened,
        # they just have no county. Excluding them here would make the
        # national total disagree with NOAA's own published counts.
        # Unattributed zone events are included for the same reason.
        # ---------------------------------------------------------------
        grp = ", t.normalizedcategory" if group_by_category else ""
        sql = f"""
            SELECT EXTRACT(YEAR FROM e.begindatetime)::int AS year
                   {', t.normalizedcategory AS category' if group_by_category else ''},
                   count(*)                                  AS event_count,
                   sum(COALESCE(e.propertydamageusd,0))      AS damage_usd,
                   sum(e.deathsdirect + e.deathsindirect)    AS deaths,
                   sum(e.injuriesdirect + e.injuriesindirect) AS injuries
            FROM storm_event e
            JOIN event_type t ON t.eventtypeid = e.eventtypeid
            WHERE EXTRACT(YEAR FROM e.begindatetime)::int BETWEEN %(lo)s AND %(hi)s
              AND (%(category)s::text IS NULL OR t.normalizedcategory = %(category)s)
            GROUP BY 1{grp}
            ORDER BY 1
        """
        note = ("National figures read storm_event directly and include marine and "
                "unattributed events, so they are LARGER than the sum of county rows.")

    else:
        # ---------------------------------------------------------------
        # STATE / COUNTY -- read the rollup. These are inherently the
        # attributed subset, because a state total can only be assembled
        # from counties.
        # ---------------------------------------------------------------
        where = ["m.eventyear BETWEEN %(lo)s AND %(hi)s",
                 "(%(category)s::text IS NULL OR m.eventcategory = %(category)s)"]
        if scope == "state":
            if not state:
                raise HTTPException(422, "scope=state requires ?state=XX")
            params["state"] = validate_state(state)
            where.append("c.statecode = %(state)s")
        else:
            if not fips:
                raise HTTPException(422, "scope=county requires ?fips=NNNNN")
            params["fips"] = validate_fips(fips)
            where.append("m.fips = %(fips)s")

        grp = ", m.eventcategory" if group_by_category else ""
        sql = f"""
            SELECT m.eventyear AS year
                   {', m.eventcategory AS category' if group_by_category else ''},
                   sum(m.eventcount)                          AS event_count,
                   sum(m.propertydamageusd)                   AS damage_usd,
                   sum(m.deathsdirect + m.deathsindirect)     AS deaths,
                   sum(m.injuriesdirect + m.injuriesindirect) AS injuries,
                   max(m.population)                          AS population,
                   bool_and(m.populationbasis = 'vintage')     AS population_exact
            FROM county_year_summary m
            JOIN county c ON c.fips = m.fips
            WHERE {' AND '.join(where)}
            GROUP BY 1{grp}
            ORDER BY 1
        """
        note = COUNTY_SCOPE_NOTE

    rows = db.fetch_all(sql, params)
    for r in rows:                      # NUMERIC -> float for JSON
        for k in ("damage_usd", "deaths", "injuries", "event_count"):
            if r.get(k) is not None:
                r[k] = float(r[k])
    return {
        "scope": scope,
        "filters": {"state": state, "fips": params.get("fips"), "category": category,
                    "year_from": lo, "year_to": hi if hi != 2100 else None},
        "series": rows,
        "disclosures": {"scope": note, "allocation": ALLOCATION_NOTE},
    }
