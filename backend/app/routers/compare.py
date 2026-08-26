"""Side-by-side comparison of two counties or two categories.

The trap this endpoint guards (api_design.md §6): if one side's
population was carried forward and the other's is a published figure, a
per-capita comparison is comparing a modelled denominator against a real
one. Rather than hide that, the response reports population_exact for
BOTH sides and sets comparable=false when they differ.
"""
from fastapi import APIRouter, HTTPException, Query

from .. import db
from ..common import (COUNTY_SCOPE_NOTE, validate_category, validate_fips,
                      year_range)

router = APIRouter(tags=["analytics"])

_AGG = """
    sum(m.eventcount)                          AS event_count,
    sum(m.propertydamageusd)                   AS damage_usd,
    sum(m.deathsdirect + m.deathsindirect)     AS deaths,
    sum(m.injuriesdirect + m.injuriesindirect) AS injuries,
    max(m.population)                          AS population,
    bool_and(m.populationbasis = 'vintage')    AS population_exact
"""


def _county_side(fips: str, lo: int, hi: int, category: str | None) -> dict:
    row = db.fetch_one(
        f"""SELECT c.countyname AS label, c.statecode, {_AGG}
            FROM county_year_summary m JOIN county c ON c.fips = m.fips
            WHERE m.fips = %(f)s AND m.eventyear BETWEEN %(lo)s AND %(hi)s
              AND (%(cat)s::text IS NULL OR m.eventcategory = %(cat)s)
            GROUP BY 1,2""",
        {"f": fips, "lo": lo, "hi": hi, "cat": category},
    )
    return row or {"label": fips, "statecode": None, "event_count": 0, "damage_usd": 0,
                   "deaths": 0, "injuries": 0, "population": None, "population_exact": None}


def _category_side(category: str, lo: int, hi: int, fips: str | None) -> dict:
    row = db.fetch_one(
        f"""SELECT %(cat)s AS label, NULL::char(2) AS statecode, {_AGG}
            FROM county_year_summary m
            WHERE m.eventcategory = %(cat)s AND m.eventyear BETWEEN %(lo)s AND %(hi)s
              AND (%(f)s::char(5) IS NULL OR m.fips = %(f)s)
            GROUP BY 1,2""",
        {"cat": category, "lo": lo, "hi": hi, "f": fips},
    )
    return row or {"label": category, "statecode": None, "event_count": 0, "damage_usd": 0,
                   "deaths": 0, "injuries": 0, "population": None, "population_exact": None}


def _shape(side: dict) -> dict:
    pop = side.get("population")
    dmg = float(side["damage_usd"] or 0)
    return {
        "label": side["label"], "state": side.get("statecode"),
        "event_count": int(side["event_count"] or 0),
        "damage_usd": dmg,
        "deaths": float(side["deaths"] or 0),
        "injuries": float(side["injuries"] or 0),
        "population": pop,
        "population_exact": side.get("population_exact"),
        "damage_per_capita": (dmg / pop) if pop else None,
    }


@router.get("/compare")
def compare(
    mode: str = Query("counties", pattern="^(counties|categories)$"),
    a: str = Query(..., description="fips (mode=counties) or category (mode=categories)"),
    b: str = Query(..., description="the other side"),
    fips: str | None = Query(None, description="mode=categories: scope to one county"),
    category: str | None = Query(None, description="mode=counties: scope to one category"),
    year_from: int | None = Query(None, ge=1996),
    year_to: int | None = Query(None, le=2100),
) -> dict:
    lo, hi = year_range(year_from, year_to)
    if mode == "counties":
        cat = validate_category(category)
        left, right = (_county_side(validate_fips(a), lo, hi, cat),
                       _county_side(validate_fips(b), lo, hi, cat))
    else:
        scope = validate_fips(fips) if fips else None
        left, right = (_category_side(validate_category(a), lo, hi, scope),
                       _category_side(validate_category(b), lo, hi, scope))

    L, R = _shape(left), _shape(right)
    both_exact = bool(L["population_exact"]) and bool(R["population_exact"])
    return {
        "mode": mode,
        "filters": {"year_from": lo, "year_to": hi if hi != 2100 else None,
                    "category": category, "fips": fips},
        "a": L, "b": R,
        "delta": {
            "damage_usd": L["damage_usd"] - R["damage_usd"],
            "event_count": L["event_count"] - R["event_count"],
            "deaths": L["deaths"] - R["deaths"],
        },
        "per_capita_comparable": both_exact,
        "disclosures": {
            "county_scope": COUNTY_SCOPE_NOTE,
            **({} if both_exact else {"per_capita_warning":
                "At least one side uses a carried-forward population, so the per-capita "
                "figures are not strictly comparable. Narrow the year range to the last "
                "published Census vintage for an exact comparison."}),
        },
    }
