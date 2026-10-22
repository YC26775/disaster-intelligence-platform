"""County profile -- storm history + FEMA history, side by side but NEVER summed.

api_design.md §5.1: NOAA damage and FEMA obligations measure different
quantities. This endpoint is the most likely place someone would add them
together, so they are returned in separate objects with the disclosure
attached, and the response deliberately contains no combined total.
"""
from fastapi import APIRouter, Query

from .. import db
from ..common import (ALLOCATION_NOTE, FEMA_MONEY_NOTE, PER_CAPITA_NOTE,
                      validate_fips)

router = APIRouter(tags=["counties"])


@router.get("/counties/{fips}")
def county_profile(fips: str, top_events: int = Query(5, ge=0, le=50)) -> dict:
    fips = validate_fips(fips)

    profile = db.fetch_one(
        """SELECT c.fips, c.countyname, c.statecode, s.statename, c.ishistorical,
                  c.centroidlat, c.centroidlon,
                  (SELECT d.population FROM countydemographic d
                    WHERE d.fips = c.fips ORDER BY d.vintageyear DESC LIMIT 1) AS latest_population,
                  (SELECT max(d.vintageyear) FROM countydemographic d
                    WHERE d.fips = c.fips) AS latest_population_year
           FROM county c JOIN state s ON s.statecode = c.statecode
           WHERE c.fips = %(f)s""",
        {"f": fips},
    )

    storm = db.fetch_one(
        """SELECT sum(eventcount)                          AS event_count,
                  sum(propertydamageusd)                   AS damage_usd,
                  sum(cropdamageusd)                       AS crop_damage_usd,
                  sum(deathsdirect + deathsindirect)       AS deaths,
                  sum(injuriesdirect + injuriesindirect)   AS injuries,
                  min(eventyear) AS first_year, max(eventyear) AS last_year
           FROM county_year_summary WHERE fips = %(f)s""",
        {"f": fips},
    )

    by_cat = db.fetch_all(
        """SELECT eventcategory AS category,
                  sum(eventcount)                          AS event_count,
                  sum(propertydamageusd)                   AS damage_usd,
                  sum(cropdamageusd)                       AS crop_damage_usd,
                  sum(deathsdirect + deathsindirect)       AS deaths,
                  sum(injuriesdirect + injuriesindirect)   AS injuries
           FROM county_year_summary WHERE fips = %(f)s
           GROUP BY 1 ORDER BY 3 DESC""",
        {"f": fips},
    )

    events = db.fetch_all(
        """SELECT e.eventid, e.begindatetime, t.noaalabel, t.normalizedcategory,
                  e.propertydamageusd, b.allocation,
                  e.deathsdirect + e.deathsindirect AS deaths
           FROM storm_event_county b
           JOIN storm_event e ON e.eventid = b.eventid
           JOIN event_type t  ON t.eventtypeid = e.eventtypeid
           WHERE b.fips = %(f)s AND e.propertydamageusd IS NOT NULL
           ORDER BY e.propertydamageusd * b.allocation DESC
           LIMIT %(n)s""",
        {"f": fips, "n": top_events},
    )

    # FEMA: declarations (eligibility) and dollars (money) are DIFFERENT
    # questions and are reported separately -- see api_design.md §5.5.
    fema_decl = db.fetch_one(
        """SELECT count(*) AS declaration_count,
                  count(*) FILTER (WHERE d.iaprogramdeclared) AS ia_declared,
                  count(*) FILTER (WHERE d.paprogramdeclared) AS pa_declared,
                  min(fd.declarationdate) AS first_declaration,
                  max(fd.declarationdate) AS last_declaration
           FROM femacountydesignation d
           JOIN femadisaster fd ON fd.disasternumber = d.disasternumber
           WHERE d.fips = %(f)s""",
        {"f": fips},
    )
    fema_money = db.fetch_one(
        """SELECT count(*) AS disasters_with_obligations,
                  sum(o.federalshareusd)  AS federal_share_usd,
                  sum(o.projectcount)     AS project_count,
                  max(o.lastobligationdate) AS last_obligation_date
           FROM femapacountyobligation o WHERE o.fips = %(f)s""",
        {"f": fips},
    )

    return {
        "county": {
            "fips": profile["fips"], "name": profile["countyname"],
            "state": profile["statecode"], "state_name": profile["statename"],
            "is_historical": profile["ishistorical"],
            "latitude": float(profile["centroidlat"]) if profile["centroidlat"] else None,
            "longitude": float(profile["centroidlon"]) if profile["centroidlon"] else None,
            "latest_population": profile["latest_population"],
            "latest_population_year": profile["latest_population_year"],
        },
        "storms": {
            "event_count": int(storm["event_count"] or 0),
            "property_damage_usd": float(storm["damage_usd"] or 0),
            "crop_damage_usd": float(storm["crop_damage_usd"] or 0),
            "deaths": float(storm["deaths"] or 0),
            "injuries": float(storm["injuries"] or 0),
            "first_year": storm["first_year"], "last_year": storm["last_year"],
            "by_category": [
                # All four measures, so the UI can switch the breakdown
                # chart between damage / events / deaths / injuries
                # without another round trip.
                {"category": r["category"],
                 "event_count": int(r["event_count"]),
                 "damage_usd": float(r["damage_usd"]),
                 "crop_damage_usd": float(r["crop_damage_usd"]),
                 "deaths": float(r["deaths"]),
                 "injuries": float(r["injuries"])} for r in by_cat
            ],
            "top_events": [
                {"event_id": r["eventid"],
                 "date": r["begindatetime"].isoformat() if r["begindatetime"] else None,
                 "event_type": r["noaalabel"], "category": r["normalizedcategory"],
                 "property_damage_usd": r["propertydamageusd"],
                 "allocation": float(r["allocation"]), "deaths": r["deaths"]}
                for r in events
            ],
        },
        "fema": {
            "declarations": {
                "count": fema_decl["declaration_count"],
                "individual_assistance": fema_decl["ia_declared"],
                "public_assistance": fema_decl["pa_declared"],
                "first": fema_decl["first_declaration"].isoformat() if fema_decl["first_declaration"] else None,
                "last": fema_decl["last_declaration"].isoformat() if fema_decl["last_declaration"] else None,
            },
            "obligations": {
                "disasters_with_obligations": fema_money["disasters_with_obligations"],
                "federal_share_usd": float(fema_money["federal_share_usd"]) if fema_money["federal_share_usd"] is not None else None,
                "project_count": fema_money["project_count"],
                "last_obligation_date": fema_money["last_obligation_date"].isoformat() if fema_money["last_obligation_date"] else None,
            },
        },
        "disclosures": {
            "allocation": ALLOCATION_NOTE,
            "per_capita": PER_CAPITA_NOTE,
            "fema_money": FEMA_MONEY_NOTE,
            "no_combined_total":
                "NOAA damage and FEMA obligations are reported separately and are NOT "
                "summed anywhere in this response. The GAP between them -- damage absorbed "
                "without federal assistance -- is meaningful; their sum is not.",
        },
    }
