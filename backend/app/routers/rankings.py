"""County rankings, over EITHER of two sources.

NOAA metrics read county_year_summary, which already has api_design.md's
five rules baked in (bridge, allocation weight, marine excluded, NUMERIC
measures, nullable population), so they cannot be violated by omission.

FEMA metrics read femacountydesignation / femapacountyobligation
directly. No rollup: ranking all 3,235 counties by declaration count
measures ~17 ms, so a summary table would optimise something already
free (see ROADMAP on why county_fema_summary is deliberately not built).

WHY `source` IS A SEPARATE PARAMETER AND NOT JUST MORE METRICS
-------------------------------------------------------------
The two sources DO NOT CROSS-REFERENCE. There is no event-to-disaster
link anywhere in this database -- they meet only through County, at
aggregate grain -- and they cover different periods:

    NOAA events            1996-2026   (pre-1996 has no standard taxonomy)
    FEMA declarations      1959-2026
    FEMA PA obligations    1998-2026

Putting both in one metric dropdown invites reading a NOAA rank and a
FEMA rank as if they were the same measurement of the same thing. An
explicit source switch keeps that boundary visible, and lets each source
declare its own valid year range instead of inheriting NOAA's.
"""
from fastapi import APIRouter, HTTPException, Query

from .. import db
from ..common import (COUNTY_SCOPE_NOTE, FEMA_MONEY_NOTE, PER_CAPITA_NOTE,
                      page_limit, validate_category, validate_state, year_range)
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


# FEMA metrics. Same whitelist discipline as NOAA: the value picks a SQL
# expression, so it changes query structure and can never be a parameter.
#
# avg_pa_per_declaration exists because COUNT ALONE IS MISLEADING, and
# measurably so: Los Angeles County ranks #1 by declarations (88) but
# #5 by dollars, averaging $26M each, while New York County ranks #1,104
# by count (23) and #1 by dollars, averaging $691M. St. Martin Parish LA
# has 54 declarations averaging $100k. Frequency and magnitude are
# different questions and a single number answers neither.
FEMA_METRICS: dict[str, str] = {
    "fema_declarations":          "count(DISTINCT d.disasternumber)",
    "fema_pa_obligated":          "COALESCE(sum(o.federalshareusd), 0)",
    "fema_avg_pa_per_declaration": (
        "CASE WHEN count(DISTINCT o.disasternumber) > 0 "
        "     THEN COALESCE(sum(o.federalshareusd),0) "
        "          / count(DISTINCT o.disasternumber) END"),
}

# PA project detail begins in 1998; declarations in 1959. An average that
# divides 1998+ dollars by 1959+ declarations understates every county
# with a long history, so the average uses the OBLIGATION disaster count
# as its denominator (above), not the declaration count.
FEMA_YEAR_MIN = 1959


@router.get("/rankings/fema")
def fema_rankings(
    metric: str = Query("fema_declarations", description=f"one of: {', '.join(FEMA_METRICS)}"),
    state: str | None = Query(None),
    incident_type: str | None = Query(None, description="FEMA incident type, e.g. Hurricane"),
    year_from: int | None = Query(None, ge=FEMA_YEAR_MIN),
    year_to: int | None = Query(None, le=2100),
    limit: int = Query(25, ge=1, le=4000),
) -> dict:
    """FEMA-sourced county rankings. Deliberately a separate path from
    /rankings so the two sources cannot be silently interleaved."""
    if metric not in FEMA_METRICS:
        raise HTTPException(422, f"unknown metric {metric!r}; expected one of {sorted(FEMA_METRICS)}")
    state = validate_state(state)
    lo = year_from if year_from is not None else FEMA_YEAR_MIN
    hi = year_to if year_to is not None else 2100
    if lo > hi:
        raise HTTPException(422, "year_from must be <= year_to")

    expr = FEMA_METRICS[metric]
    params: dict = {"lo": lo, "hi": hi, "limit": limit, "state": state,
                    "incident": incident_type}

    # LEFT JOIN to obligations: a county can be declared many times and
    # still have no project-level dollars (PA detail covers 1,626 of
    # 4,602 declared disasters). Those counties must still rank by count
    # rather than vanish, so the dollar columns come back 0 / NULL.
    sql = f"""
        SELECT c.fips, c.countyname, c.statecode, c.centroidlat, c.centroidlon,
               {expr}                                    AS value,
               count(DISTINCT d.disasternumber)          AS declarations,
               COALESCE(sum(o.federalshareusd), 0)       AS pa_obligated,
               count(DISTINCT o.disasternumber)          AS disasters_with_dollars,
               count(DISTINCT d.disasternumber) FILTER (WHERE d.iaprogramdeclared) AS ia_declared,
               min(EXTRACT(YEAR FROM fd.declarationdate))::int AS first_year,
               max(EXTRACT(YEAR FROM fd.declarationdate))::int AS last_year,
               (SELECT dm.population FROM countydemographic dm
                 WHERE dm.fips = c.fips ORDER BY dm.vintageyear DESC LIMIT 1) AS population
        FROM femacountydesignation d
        JOIN femadisaster fd ON fd.disasternumber = d.disasternumber
        JOIN county c        ON c.fips = d.fips
        LEFT JOIN femapacountyobligation o
               ON o.fips = d.fips AND o.disasternumber = d.disasternumber
        WHERE EXTRACT(YEAR FROM fd.declarationdate)::int BETWEEN %(lo)s AND %(hi)s
          AND (%(state)s::char(2) IS NULL OR c.statecode = %(state)s)
          AND (%(incident)s::text IS NULL OR fd.incidenttype = %(incident)s)
        GROUP BY c.fips, c.countyname, c.statecode, c.centroidlat, c.centroidlon
        HAVING {expr} IS NOT NULL AND {expr} <> 0
        ORDER BY value DESC
        LIMIT %(limit)s
    """
    rows = db.fetch_all(sql, params)
    return {
        "source": "FEMA",
        "metric": metric,
        "filters": {"state": state, "incident_type": incident_type,
                    "year_from": lo, "year_to": hi if hi != 2100 else None},
        "results": [
            {"rank": i + 1, "fips": r["fips"], "county": r["countyname"], "state": r["statecode"],
             "value": float(r["value"]) if r["value"] is not None else None,
             "declarations": int(r["declarations"]),
             "pa_obligated": float(r["pa_obligated"]),
             "disasters_with_dollars": int(r["disasters_with_dollars"]),
             "ia_declared": int(r["ia_declared"]),
             "first_year": r["first_year"], "last_year": r["last_year"],
             "population": r["population"],
             "lat": float(r["centroidlat"]) if r["centroidlat"] is not None else None,
             "lon": float(r["centroidlon"]) if r["centroidlon"] is not None else None}
            for i, r in enumerate(rows)
        ],
        "disclosures": {
            "fema_money": FEMA_MONEY_NOTE,
            "source_boundary":
                "FEMA and NOAA figures do not cross-reference: this database contains no "
                "event-to-disaster link, so a county's FEMA rank and its NOAA rank measure "
                "different things over different periods and must not be compared directly.",
            "count_vs_magnitude":
                "A declaration is binary -- it records that federal aid was authorised, not "
                "how much. Counties with many small declarations can outrank counties with "
                "few catastrophic ones. Compare 'Declarations' against 'PA obligated' and "
                "'Average PA per declaration' rather than reading any one alone.",
            "pa_coverage":
                "Project-level dollars exist for 1,626 of 4,602 declared disasters (1998 "
                "onward). A county showing $0 may simply predate that detail. Separately, "
                "52.9% of all PA money is obligated at state scope and has no county at all.",
        },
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
