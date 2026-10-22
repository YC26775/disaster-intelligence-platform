"""County rankings.

Reads county_year_metrics ONLY -- never the fact tables. That view has
api_design.md's five rules already baked in (bridge, allocation weight,
marine excluded, NUMERIC measures, population nullable), so this endpoint
cannot violate them by omission.
"""
from fastapi import APIRouter, Query

from .. import db
from ..common import (COUNTY_SCOPE_NOTE, PER_CAPITA_NOTE, page_limit,
                      validate_category, validate_state, year_range)
from ..config import settings

router = APIRouter(tags=["analytics"])

# WHITELIST, not string interpolation. `metric` decides which column to
# ORDER BY, so it influences SQL STRUCTURE and can never be passed as a
# parameter. Mapping it through a dict means an unknown key is a 422,
# not an injection.
#
# Note eventcount, NOT eventcountweighted: "how often was this county
# hit" counts a multi-county storm once for each county it hit. The
# weighted column is for summing ACROSS counties and would understate a
# single county's exposure. See migration 009.
METRICS: dict[str, tuple[str, bool]] = {
    #  key                      -> (sql expression, requires population)
    "damage":                   ("sum(propertydamageusd)", False),
    "crop_damage":              ("sum(cropdamageusd)", False),
    "deaths":                   ("sum(deathsdirect + deathsindirect)", False),
    "injuries":                 ("sum(injuriesdirect + injuriesindirect)", False),
    "events":                   ("sum(eventcount)", False),
    "damage_per_capita":        ("sum(propertydamageusd) / max(population)", True),
    "events_per_100k":          ("sum(eventcount) * 100000.0 / max(population)", True),
    "deaths_per_100k":          ("sum(deathsdirect + deathsindirect) * 100000.0 / max(population)", True),
}


@router.get("/rankings")
def rankings(
    metric: str = Query("damage", description=f"one of: {', '.join(METRICS)}"),
    state: str | None = Query(None, description="two-letter state code"),
    category: str | None = Query(None, description="normalized event category"),
    year_from: int | None = Query(None, ge=1996),
    year_to: int | None = Query(None, le=2100),
    limit: int = Query(20, ge=1, le=4000,
                       description="max 4000 -- above every county that exists (3,223)"),
    exact_population_only: bool = Query(
        False,
        description="exclude rows whose population was carried forward from the "
                    "last published Census vintage",
    ),
) -> dict:
    if metric not in METRICS:
        from fastapi import HTTPException
        raise HTTPException(422, f"unknown metric {metric!r}; expected one of {sorted(METRICS)}")

    expr, needs_pop = METRICS[metric]
    state = validate_state(state)
    category = validate_category(category)
    lo, hi = year_range(year_from, year_to)
    limit = page_limit(limit, settings.max_page_size)

    where = ["m.eventyear BETWEEN %(lo)s AND %(hi)s"]
    params: dict = {"lo": lo, "hi": hi, "limit": limit}
    if state:
        where.append("c.statecode = %(state)s")
        params["state"] = state
    if category:
        where.append("m.eventcategory = %(category)s")
        params["category"] = category
    if needs_pop:
        # api_design.md §6: a per-capita ranking must EXCLUDE null
        # population, not sort it as zero -- otherwise Guam and the
        # Virgin Islands silently rank last on every per-capita board and
        # look like the safest places in America.
        where.append("m.population IS NOT NULL")
    if exact_population_only:
        where.append("m.populationbasis = 'vintage'")

    sql = f"""
        SELECT c.fips, c.countyname, c.statecode,
               c.centroidlat, c.centroidlon,
               {expr}                                   AS value,
               sum(m.eventcount)                        AS event_count,
               sum(m.propertydamageusd)                 AS damage_usd,
               sum(m.deathsdirect + m.deathsindirect)   AS deaths,
               max(m.population)                        AS population,
               -- if ANY year in range was carried forward, the aggregate
               -- is not exact; say so rather than average the flags away
               bool_and(m.populationbasis = 'vintage')  AS population_exact
        FROM county_year_summary m
        JOIN county c ON c.fips = m.fips
        WHERE {' AND '.join(where)}
        GROUP BY c.fips, c.countyname, c.statecode, c.centroidlat, c.centroidlon
        HAVING {expr} IS NOT NULL
        ORDER BY value DESC NULLS LAST
        LIMIT %(limit)s
    """
    rows = db.fetch_all(sql, params)

    # How many counties the per-capita filter removed. Reporting it turns
    # a silent omission into a visible, explainable one.
    excluded = 0
    if needs_pop:
        ex = db.fetch_one(
            """SELECT count(DISTINCT m.fips) AS n
               FROM county_year_summary m JOIN county c ON c.fips = m.fips
               WHERE m.eventyear BETWEEN %(lo)s AND %(hi)s
                 AND m.population IS NULL
                 AND (%(state)s::text IS NULL OR c.statecode = %(state)s)""",
            {"lo": lo, "hi": hi, "state": state},
        )
        excluded = ex["n"] if ex else 0

    return {
        "metric": metric,
        "filters": {"state": state, "category": category,
                    "year_from": lo, "year_to": hi if hi != 2100 else None},
        "results": [
            {
                "rank": i + 1,
                "fips": r["fips"],
                "county": r["countyname"],
                "state": r["statecode"],
                "value": float(r["value"]) if r["value"] is not None else None,
                "event_count": int(r["event_count"]),
                "damage_usd": float(r["damage_usd"]),
                "deaths": float(r["deaths"]),
                "population": r["population"],
                "population_exact": r["population_exact"],
                # Centroids come from the Census Gazetteer and exist for
                # 3,222 of 3,235 counties -- the 13 island areas have
                # none, so a map must tolerate nulls rather than assume.
                "lat": float(r["centroidlat"]) if r["centroidlat"] is not None else None,
                "lon": float(r["centroidlon"]) if r["centroidlon"] is not None else None,
            }
            for i, r in enumerate(rows)
        ],
        "disclosures": {
            "county_scope": COUNTY_SCOPE_NOTE,
            **({"per_capita": PER_CAPITA_NOTE,
                "excluded_counties_without_population": excluded} if needs_pop else {}),
        },
    }
