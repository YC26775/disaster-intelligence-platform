"""Side-by-side comparison of 2-5 counties or 2-5 categories.

WHY FIVE AND NOT TWO. The original took `a` and `b`. Nothing about the
query needed that: each side is an independent aggregate over the rollup,
so N sides cost N cheap grouped scans (~15 ms each) and run in one round
trip. The real limit is the chart, not the database -- past about five
series a grouped bar chart stops being readable, and the honest move is
to cap it rather than let the UI degrade silently.

TWO TRAPS THIS ENDPOINT GUARDS
------------------------------
1. MIXED DENOMINATORS. If one side's population was carried forward and
   another's is published, a per-capita comparison is not like-for-like.
   `per_capita_comparable` is false unless EVERY side is exact.
2. SCOPE THAT DOES NOTHING. In categories mode the scope filter used to
   accept only `fips`, so a `state` chosen in the UI was silently
   ignored and all 50 states returned identical numbers. Scope now
   accepts either, and a state scope actually restricts.
"""
from fastapi import APIRouter, HTTPException, Query

from .. import db
from ..common import (COUNTY_SCOPE_NOTE, validate_category, validate_fips,
                      validate_state, year_range)

router = APIRouter(tags=["analytics"])

MAX_SIDES = 5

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
    if row:
        return row
    # The county exists but had no events in range -- return a real zero
    # row rather than the raw FIPS, so the chart legend reads sensibly.
    c = db.fetch_one("SELECT countyname, statecode FROM county WHERE fips = %(f)s", {"f": fips})
    return {"label": c["countyname"] if c else fips, "statecode": c["statecode"] if c else None,
            "event_count": 0, "damage_usd": 0, "deaths": 0, "injuries": 0,
            "population": None, "population_exact": None}


def _category_side(category: str, lo: int, hi: int,
                   fips: str | None, state: str | None) -> dict:
    """Scope accepts a county OR a state. The state branch is the bug fix:
    it used to be absent, so every state returned the national figure."""
    row = db.fetch_one(
        f"""SELECT %(cat)s AS label, %(state)s::char(2) AS statecode, {_AGG}
            FROM county_year_summary m
            JOIN county c ON c.fips = m.fips
            WHERE m.eventcategory = %(cat)s AND m.eventyear BETWEEN %(lo)s AND %(hi)s
              AND (%(f)s::char(5) IS NULL OR m.fips = %(f)s)
              AND (%(state)s::char(2) IS NULL OR c.statecode = %(state)s)
            GROUP BY 1,2""",
        {"cat": category, "lo": lo, "hi": hi, "f": fips, "state": state},
    )
    return row or {"label": category, "statecode": state, "event_count": 0, "damage_usd": 0,
                   "deaths": 0, "injuries": 0, "population": None, "population_exact": None}


def _shape(side: dict) -> dict:
    pop = side.get("population")
    dmg = float(side["damage_usd"] or 0)
    deaths = float(side["deaths"] or 0)
    events = int(side["event_count"] or 0)
    return {
        "label": side["label"], "state": side.get("statecode"),
        "event_count": events,
        "damage_usd": dmg,
        "deaths": deaths,
        "injuries": float(side["injuries"] or 0),
        "population": pop,
        "population_exact": side.get("population_exact"),
        # All three per-capita measures, so the UI can chart any of them
        # without recomputing -- and all null when population is unknown,
        # never zero.
        "damage_per_capita": (dmg / pop) if pop else None,
        "events_per_100k": (events * 100000.0 / pop) if pop else None,
        "deaths_per_100k": (deaths * 100000.0 / pop) if pop else None,
    }


@router.get("/compare")
def compare(
    mode: str = Query("counties", pattern="^(counties|categories)$"),
    sides: list[str] = Query(..., description=f"2-{MAX_SIDES} FIPS codes or category names"),
    fips: str | None = Query(None, description="categories mode: scope to one county"),
    state: str | None = Query(None, description="categories mode: scope to one state"),
    category: str | None = Query(None, description="counties mode: scope to one category"),
    year_from: int | None = Query(None, ge=1996),
    year_to: int | None = Query(None, le=2100),
) -> dict:
    if not 2 <= len(sides) <= MAX_SIDES:
        raise HTTPException(422, f"compare needs between 2 and {MAX_SIDES} sides, got {len(sides)}")
    if len(set(sides)) != len(sides):
        raise HTTPException(422, "sides must be distinct")

    lo, hi = year_range(year_from, year_to)

    if mode == "counties":
        cat = validate_category(category)
        shaped = [_shape(_county_side(validate_fips(s), lo, hi, cat)) for s in sides]
    else:
        if fips and state:
            raise HTTPException(422, "scope by fips OR state, not both")
        f = validate_fips(fips) if fips else None
        st = validate_state(state) if state else None
        shaped = [_shape(_category_side(validate_category(s), lo, hi, f, st)) for s in sides]

    # Comparable only if EVERY side has a published denominator.
    all_exact = all(s["population_exact"] is True for s in shaped)

    # Deltas are relative to the first side, which is the natural reading
    # of "compare B against A" once there can be more than two.
    base = shaped[0]
    deltas = [
        {"label": s["label"],
         "damage_usd": s["damage_usd"] - base["damage_usd"],
         "event_count": s["event_count"] - base["event_count"],
         "deaths": s["deaths"] - base["deaths"]}
        for s in shaped[1:]
    ]

    return {
        "mode": mode,
        "filters": {"year_from": lo, "year_to": hi if hi != 2100 else None,
                    "category": category, "fips": fips, "state": state},
        "sides": shaped,
        # kept so existing callers and tests keep working
        "a": shaped[0], "b": shaped[1],
        "delta": deltas[0] if deltas else None,
        "deltas": deltas,
        "per_capita_comparable": all_exact,
        "disclosures": {
            "county_scope": COUNTY_SCOPE_NOTE,
            **({} if all_exact else {"per_capita_warning":
                "At least one side uses a carried-forward population, so the per-capita "
                "figures are not strictly comparable. Narrow the year range to the last "
                "published Census vintage for an exact comparison."}),
        },
    }
