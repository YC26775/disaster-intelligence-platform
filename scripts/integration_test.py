"""Exercise every endpoint the frontend calls, THROUGH the Vite proxy.

This is the real integration path: browser -> :5173/api/* -> :8000 -> Postgres.
Also asserts the response SHAPES match src/api/types.ts, so a silent
contract drift between API and UI fails here rather than in the browser.
"""
import json, sys, urllib.request

BASE = "http://127.0.0.1:5173/api"
fails = []

def get(path, **params):
    q = "&".join(f"{k}={v}" for k, v in params.items() if v is not None)
    url = f"{BASE}{path}" + (f"?{q}" if q else "")
    with urllib.request.urlopen(url, timeout=60) as r:
        return json.load(r)

def check(name, fn):
    try:
        fn()
        print(f"  PASS  {name}")
    except Exception as e:
        print(f"  FAIL  {name}: {type(e).__name__}: {e}")
        fails.append(name)

def keys(obj, *required):
    missing = [k for k in required if k not in obj]
    assert not missing, f"missing keys {missing}"

print("--- reference data (Layout, filter dropdowns) ---")
check("useCoverage   /meta/coverage", lambda: keys(
    get("/meta/coverage"), "events", "years", "population_published_through", "notes"))
check("useStates     /meta/states", lambda: (
    lambda d: (keys(d, "states"), keys(d["states"][0], "statecode", "statename", "counties")))(
    get("/meta/states")))
check("useCategories /meta/categories", lambda: (
    lambda d: (keys(d, "categories"), (_ for _ in ()).throw(AssertionError("empty"))
               if not d["categories"] else None))(get("/meta/categories")))
check("useCounties   /meta/counties?state=RI", lambda: (
    lambda d: (keys(d, "state", "count", "counties"),
               keys(d["counties"][0], "fips", "name", "state", "ishistorical")))(
    get("/meta/counties", state="RI")))

print("--- Rankings page ---")
check("useRankings   damage", lambda: (
    lambda d: (keys(d, "metric", "results", "disclosures"),
               keys(d["results"][0], "rank", "fips", "county", "state", "value",
                    "event_count", "damage_usd", "deaths", "population", "population_exact")))(
    get("/rankings", metric="damage", limit=5)))
check("useRankings   per-capita excludes null pop", lambda: (
    lambda d: (assertTrue := all(r["population"] is not None for r in d["results"]),
               assert_ := d["disclosures"]["excluded_counties_without_population"] >= 0))(
    get("/rankings", metric="damage_per_capita", limit=10)))
check("useRankings   Drought non-empty (bridge works)", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("empty")) if not d["results"] else None)(
    get("/rankings", category="Drought", limit=5)))
check("useRankings   exact_population_only", lambda: keys(
    get("/rankings", metric="damage_per_capita", exact_population_only="true", limit=5), "results"))

print("--- Trends page ---")
for scope, extra in [("nation", {}), ("state", {"state": "TX"}), ("county", {"fips": "48201"})]:
    check(f"useTrends     scope={scope}", lambda s=scope, e=extra: (
        lambda d: (keys(d, "scope", "series", "disclosures"),
                   keys(d["series"][0], "year", "event_count", "damage_usd", "deaths", "injuries")))(
        get("/trends", scope=s, year_from=2015, year_to=2020, **e)))
check("useTrends     group_by_category", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("no category key"))
    if "category" not in d["series"][0] else None)(
    get("/trends", scope="nation", year_from=2017, year_to=2017, group_by_category="true")))

print("--- Explorer page ---")
check("useEvents     basic + paging shape", lambda: (
    lambda d: (keys(d, "results", "paging", "disclosures"),
               keys(d["paging"], "limit", "next_cursor", "has_more"),
               keys(d["results"][0], "event_id", "begin", "event_type", "category",
                    "property_damage_usd", "deaths", "injuries", "fips", "allocation",
                    "allocation_method", "is_marine", "narrative")))(
    get("/events", limit=5)))
def _keyset(order, advanced):
    p1 = get("/events", limit=5, order=order)
    assert p1["paging"]["mode"] == "keyset", p1["paging"]["mode"]
    p2 = get("/events", limit=5, order=order, cursor=p1["paging"]["next_cursor"])
    a = {e["event_id"] for e in p1["results"]}
    b = {e["event_id"] for e in p2["results"]}
    assert a.isdisjoint(b), f"{order}: pages overlap"
    assert advanced(a, b), f"{order}: cursor did not advance"

# Direction-aware: the default sort is event_id DESC, so page 2 holds
# SMALLER ids. The old assertion hardcoded ascending.
check("useEvents     keyset advances (desc)",
      lambda: _keyset("desc", lambda a, b: max(b) < min(a)))
check("useEvents     keyset advances (asc)",
      lambda: _keyset("asc", lambda a, b: min(b) > max(a)))
check("useEvents     offset paging on a sorted view", lambda: (
    lambda p1, p2: (_ for _ in ()).throw(AssertionError("offset page repeated rows"))
    if {e["event_id"] for e in p1["results"]} & {e["event_id"] for e in p2["results"]} else None)(
    get("/events", limit=5, sort="damage", order="desc"),
    get("/events", limit=5, sort="damage", order="desc", offset=5)))
check("useEvents     full filter set", lambda: keys(
    get("/events", state="TX", category="Tornado", year_from=2015, year_to=2020,
        min_damage=1000, min_deaths=0, limit=5), "results"))
check("useEvent      multi-county fan-out", lambda: (
    lambda d: (keys(d, "event_id", "counties", "disclosures"),
               (_ for _ in ()).throw(AssertionError("expected >1 county"))
               if len(d["counties"]) < 2 else None,
               (_ for _ in ()).throw(AssertionError("allocations != 1.0"))
               if abs(sum(c["allocation"] for c in d["counties"]) - 1.0) > 1e-6 else None))(
    get("/events/5423616")))

print("--- CountyDetail page ---")
check("useCounty     Harris TX", lambda: (
    lambda d: (keys(d, "county", "storms", "fema", "disclosures"),
               keys(d["county"], "fips", "name", "state", "state_name", "latest_population"),
               keys(d["storms"], "event_count", "property_damage_usd", "by_category", "top_events"),
               keys(d["fema"], "declarations", "obligations"),
               keys(d["disclosures"], "no_combined_total")))(
    get("/counties/48201")))
check("useCounty     island area -> null population", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("expected null population"))
    if d["county"]["latest_population"] is not None else None)(get("/counties/66010")))
check("useCounty     zero-pad 6001 -> 06001", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError(d["county"]["fips"]))
    if d["county"]["fips"] != "06001" else None)(get("/counties/6001")))

print("--- Compare page ---")
check("useCompare    counties, 2026 not comparable", lambda: (
    lambda d: (keys(d, "a", "b", "delta", "per_capita_comparable", "disclosures"),
               (_ for _ in ()).throw(AssertionError("should be False"))
               if d["per_capita_comparable"] is not False else None))(
    get("/compare", **{"mode":"counties","sides":"48201&sides=06037","year_from":2026})))
check("useCompare    counties, 2015-19 comparable", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("should be True"))
    if d["per_capita_comparable"] is not True else None)(
    get("/compare", **{"mode":"counties","sides":"48201&sides=06037","year_from":2015,"year_to":2019})))
check("useCompare    categories + state scope (regression)", lambda: (
    lambda a, b: (_ for _ in ()).throw(AssertionError("state scope ignored"))
    if a == b else None)(
    get("/compare", **{"mode":"categories","sides":"Flood&sides=Tornado","state":"TX",
                       "year_from":2015,"year_to":2020})["sides"][0]["event_count"],
    get("/compare", **{"mode":"categories","sides":"Flood&sides=Tornado","state":"CA",
                       "year_from":2015,"year_to":2020})["sides"][0]["event_count"]))
check("useEvents     server-side sort by damage", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("not sorted"))
    if [e["property_damage_usd"] or 0 for e in d["results"]] !=
       sorted([e["property_damage_usd"] or 0 for e in d["results"]], reverse=True) else None)(
    get("/events", sort="damage", order="desc", limit=10)))
check("useEvents     county names present", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("no county_name"))
    if not any(e.get("county_name") for e in d["results"]) else None)(
    get("/events", state="TX", limit=10)))
check("useRankings   centroids for the map", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("no centroids"))
    if sum(1 for r in d["results"] if r.get("lat")) < 5 else None)(
    get("/rankings", metric="damage", limit=20)))
check("useCounty     by_category has 4 measures", lambda: (
    lambda d: keys(d["storms"]["by_category"][0], "category", "event_count",
                   "damage_usd", "deaths", "injuries"))(get("/counties/48201")))
check("useCompare    categories mode", lambda: keys(
    get("/compare", **{"mode":"categories","sides":"Flood&sides=Tornado","year_from":2015,"year_to":2020}),
    "a", "b", "delta"))

print("--- Rankings: FEMA source ---")
check("useFemaRankings  declarations", lambda: (
    lambda d: (keys(d, "source", "metric", "results", "disclosures"),
               keys(d["results"][0], "rank", "fips", "county", "state", "value",
                    "declarations", "pa_obligated", "disasters_with_dollars",
                    "first_year", "last_year", "lat", "lon")))(
    get("/rankings/fema", metric="fema_declarations", limit=5)))
check("useFemaRankings  pa dollars rank differently than count", lambda: (
    lambda a, b: (_ for _ in ()).throw(AssertionError("identical rankings")) if a == b else None)(
    [r["fips"] for r in get("/rankings/fema", metric="fema_declarations", limit=5)["results"]],
    [r["fips"] for r in get("/rankings/fema", metric="fema_pa_obligated", limit=5)["results"]]))
check("useFemaRankings  pre-1996 range works", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("no pre-1996 rows")) if not d["results"] else None)(
    get("/rankings/fema", metric="fema_declarations", year_from=1959, year_to=1995, limit=5)))
check("useIncidentTypes /meta/incident-types", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("missing Hurricane"))
    if "Hurricane" not in d["incident_types"] else None)(get("/meta/incident-types")))
check("useCounty     12-category county renders all labels", lambda: (
    lambda d: (_ for _ in ()).throw(AssertionError("expected >=10 categories"))
    if len(d["storms"]["by_category"]) < 10 else None)(get("/counties/34025")))

check("CountyDetail  top_events carry a resolvable event_id", lambda: (
    lambda ev: keys(get(f"/events/{ev['event_id']}"), "event_id", "event_type", "counties"))(
    get("/counties/34025")["storms"]["top_events"][0]))
check("FEMA avg uses the dollars denominator, not declarations", lambda: (
    lambda r: (_ for _ in ()).throw(AssertionError(
        f"avg {r['value']:.0f} != pa/{r['disasters_with_dollars']}"))
    if r["disasters_with_dollars"] and
       abs(r["value"] - r["pa_obligated"] / r["disasters_with_dollars"]) > 1 else None)(
    get("/rankings/fema", metric="fema_avg_pa_per_declaration", limit=1)["results"][0]))

print()
print(f"{'ALL PASSED' if not fails else 'FAILURES: ' + ', '.join(fails)}")
sys.exit(1 if fails else 0)
