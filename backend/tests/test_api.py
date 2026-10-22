"""Integration tests -- run against the real local Postgres.

These are NOT unit tests with fixtures. The whole risk in this API is
whether it reads the database CORRECTLY, and a mock would happily return
whatever the wrong query asked for. Several tests below assert the exact
traps documented in docs/api_design.md.
"""
import pytest
from fastapi.testclient import TestClient

from app.main import app


@pytest.fixture(scope="session")
def client():
    with TestClient(app) as c:
        yield c


# ---------------------------------------------------------------- basics
def test_health(client):
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json()["status"] == "ok"
    assert r.json()["summary_rows"] > 0


def test_coverage_reports_the_gap(client):
    cov = client.get("/meta/coverage").json()["events"]
    # api_design.md §3: attributed + marine + unattributed accounts for all
    assert cov["total"] == (cov["attributed_to_counties"]
                            + cov["excluded_marine"]
                            + cov["excluded_unattributed"])
    assert 90 < cov["county_coverage_pct"] < 100


# ------------------------------------------------------- validation rules
def test_fips_zero_padding_is_applied_not_ignored(client):
    """api_design.md §6: '6001' must not pass through unchanged."""
    r = client.get("/counties/6001")
    assert r.status_code == 200
    assert r.json()["county"]["fips"] == "06001"   # Alameda County, CA


def test_bad_fips_is_422_not_500(client):
    assert client.get("/counties/abc").status_code == 422


def test_unknown_state_rejected(client):
    assert client.get("/rankings", params={"state": "ZZ"}).status_code == 422


def test_unknown_metric_rejected(client):
    assert client.get("/rankings", params={"metric": "bogus"}).status_code == 422


def test_retired_fips_resolves_through_crosswalk(client):
    """Shannon County SD (46113) became Oglala Lakota (46102) in 2015.
    A caller using the old code must get the county, not a 404."""
    r = client.get("/counties/46113")
    assert r.status_code == 200
    assert r.json()["county"]["fips"] == "46102"


# ------------------------------------------------------- the five rules
def test_rankings_include_zone_coded_categories(client):
    """RULE 1. Drought is ~100% zone-coded. If the API read
    storm_event.fips instead of the bridge, this would be empty."""
    rows = client.get("/rankings", params={"category": "Drought", "limit": 5}).json()["results"]
    assert len(rows) > 0, "Drought empty => reading storm_event.fips, not the bridge"


def test_no_marine_events_in_county_rankings(client):
    """RULE 3. A county ranking must never contain open water."""
    rows = client.get("/rankings", params={"limit": 100}).json()["results"]
    assert all(r["fips"][:2] not in ("81", "82", "83", "84", "85") for r in rows)


def test_per_capita_excludes_null_population(client):
    """RULE 5 + §6. Island areas have no population, ever. They must be
    EXCLUDED from a per-capita ranking, not sorted as zero."""
    body = client.get("/rankings", params={"metric": "damage_per_capita", "limit": 50}).json()
    assert all(r["population"] is not None for r in body["results"])
    assert body["disclosures"]["excluded_counties_without_population"] > 0


def test_island_area_has_events_but_null_per_capita(client):
    """Guam: real events, permanently undefined per-capita."""
    body = client.get("/counties/66010").json()
    assert body["storms"]["event_count"] > 0
    assert body["county"]["latest_population"] is None


# --------------------------------------------------------- scope rule §3
def test_nation_totals_exceed_sum_of_counties(client):
    """§3. National figures read storm_event and include marine +
    unattributed events, so they MUST be larger than the county rollup."""
    nation = client.get("/trends", params={"scope": "nation", "year_from": 2017,
                                           "year_to": 2017}).json()["series"][0]
    state = client.get("/trends", params={"scope": "state", "state": "TX",
                                          "year_from": 2017, "year_to": 2017}).json()["series"][0]
    assert nation["event_count"] > state["event_count"]


# ------------------------------------------------------------ pagination
def test_keyset_pagination_advances_and_does_not_repeat(client):
    """Direction-aware: the default sort is event_id DESC, so page 2 holds
    SMALLER ids. Asserting ascending hardcoded one direction."""
    for order, advances in (("desc", lambda a, b: max(b) < min(a)),
                            ("asc",  lambda a, b: min(b) > max(a))):
        p1 = client.get("/events", params={"limit": 5, "order": order}).json()
        assert p1["paging"]["mode"] == "keyset"
        assert p1["paging"]["has_more"]
        p2 = client.get("/events", params={"limit": 5, "order": order,
                                           "cursor": p1["paging"]["next_cursor"]}).json()
        ids1 = {e["event_id"] for e in p1["results"]}
        ids2 = {e["event_id"] for e in p2["results"]}
        assert ids1.isdisjoint(ids2), f"{order}: pages overlap"
        assert advances(ids1, ids2), f"{order}: cursor did not advance"


def test_events_excludes_marine_by_default(client):
    rows = client.get("/events", params={"limit": 50}).json()["results"]
    assert all(not e["is_marine"] for e in rows)


def test_multi_county_event_reports_all_counties_with_weights(client):
    """A zone event fans out. The detail endpoint must show every county
    and its weight, so a caller cannot double-count."""
    ev = client.get("/events", params={"category": "Winter", "limit": 50}).json()["results"]
    # allocation None now means "no county at all" (unattributed zone
    # event), which is NOT a fan-out. A share strictly between 0 and 1 is.
    zone = next((e for e in ev if e["allocation"] is not None and e["allocation"] < 1), None)
    if zone is None:
        pytest.skip("no fan-out event in this page")
    assert zone["county_count"] and zone["county_count"] > 1
    detail = client.get(f"/events/{zone['event_id']}").json()
    assert len(detail["counties"]) >= 1
    total = sum(c["allocation"] for c in detail["counties"])
    assert abs(total - 1.0) < 1e-6, "allocations must sum to 1.0 per event"


# ------------------------------------------------------------ FEMA rules
def test_county_profile_never_sums_noaa_and_fema(client):
    body = client.get("/counties/48201").json()          # Harris County, TX
    assert "storms" in body and "fema" in body
    assert "no_combined_total" in body["disclosures"]
    # no key anywhere that merges the two
    assert not any("total_cost" in k for k in body)


def test_fema_money_disclosure_present(client):
    body = client.get("/counties/22071").json()          # Orleans Parish, LA
    assert "fema_money" in body["disclosures"]


# -------------------------------------------------------------- compare
def test_compare_flags_incomparable_per_capita(client):
    """§6. 2026 uses a carried-forward denominator."""
    body = client.get("/compare", params=[("mode", "counties"), ("sides", "48201"),
                                          ("sides", "06037"), ("year_from", 2026)]).json()
    assert body["per_capita_comparable"] is False
    assert "per_capita_warning" in body["disclosures"]


def test_compare_exact_when_year_range_is_published(client):
    body = client.get("/compare", params=[("mode", "counties"), ("sides", "48201"),
                                          ("sides", "06037"), ("year_from", 2015),
                                          ("year_to", 2019)]).json()
    assert body["per_capita_comparable"] is True


def test_meta_counties_cascade(client):
    """Explorer filter panel needs state -> county."""
    body = client.get("/meta/counties", params={"state": "RI"}).json()
    assert body["count"] == 5                      # Rhode Island has 5 counties
    assert all(c["state"] == "RI" for c in body["counties"])


def test_meta_counties_excludes_historical_by_default(client):
    """A dropdown must not offer a retired code next to its successor."""
    ct = client.get("/meta/counties", params={"state": "CT"}).json()
    assert all(not c["ishistorical"] for c in ct["counties"])
    with_hist = client.get("/meta/counties",
                           params={"state": "CT", "include_historical": True}).json()
    assert with_hist["count"] > ct["count"]


# ------------------------------------------------- regressions from UI review
def test_compare_accepts_up_to_five_sides(client):
    r = client.get("/compare", params=[("mode", "categories"), ("sides", "Flood"),
                                       ("sides", "Tornado"), ("sides", "Hail"),
                                       ("sides", "Winter"), ("sides", "Heat")])
    assert r.status_code == 200
    assert len(r.json()["sides"]) == 5


def test_compare_rejects_six_sides_and_duplicates(client):
    six = [("mode", "categories")] + [("sides", c) for c in
           ["Flood", "Tornado", "Hail", "Winter", "Heat", "Wind"]]
    assert client.get("/compare", params=six).status_code == 422
    dup = [("mode", "categories"), ("sides", "Flood"), ("sides", "Flood")]
    assert client.get("/compare", params=dup).status_code == 422


def test_compare_categories_state_scope_actually_filters(client):
    """REGRESSION: the state scope was accepted by the UI but ignored by
    the API, so every state returned the identical national figure."""
    def flood(state):
        return client.get("/compare", params=[("mode", "categories"), ("sides", "Flood"),
                                              ("sides", "Tornado"), ("state", state),
                                              ("year_from", 2015), ("year_to", 2020)]
                          ).json()["sides"][0]["event_count"]
    tx, ca, fl = flood("TX"), flood("CA"), flood("FL")
    assert len({tx, ca, fl}) == 3, f"state scope ignored: {tx=} {ca=} {fl=}"


def test_events_sort_is_server_side_not_page_local(client):
    """REGRESSION: sorting used to apply only to the loaded page, so the
    'costliest' event was the costliest of 50 arbitrary rows."""
    top = client.get("/events", params={"sort": "damage", "order": "desc", "limit": 5}).json()
    assert top["sort"]["server_side"] is True
    vals = [e["property_damage_usd"] or 0 for e in top["results"]]
    assert vals == sorted(vals, reverse=True)
    # and it must beat anything on the unsorted first page
    first = client.get("/events", params={"limit": 50}).json()
    assert max(vals) > max((e["property_damage_usd"] or 0) for e in first["results"])


def test_events_rejects_unknown_sort_and_deep_offset(client):
    assert client.get("/events", params={"sort": "bogus"}).status_code == 422
    assert client.get("/events", params={"sort": "damage", "offset": 99999}).status_code == 422


def test_events_include_county_names(client):
    rows = client.get("/events", params={"state": "TX", "limit": 10}).json()["results"]
    named = [r for r in rows if r["fips"]]
    assert named, "expected at least one attributed event"
    assert all(r["county_name"] and r["county_state"] for r in named)


def test_rankings_can_return_every_county(client):
    body = client.get("/rankings", params={"metric": "damage", "limit": 4000}).json()
    assert len(body["results"]) > 3000


def test_rankings_include_centroids_for_the_map(client):
    rows = client.get("/rankings", params={"metric": "damage", "limit": 50}).json()["results"]
    assert all("lat" in r and "lon" in r for r in rows)
    assert sum(1 for r in rows if r["lat"] is not None) > 40


def test_county_breakdown_has_all_four_measures(client):
    cats = client.get("/counties/48201").json()["storms"]["by_category"]
    for c in cats:
        assert {"category", "event_count", "damage_usd", "deaths", "injuries"} <= set(c)


def test_unattributed_event_reports_no_county_rather_than_vanishing(client):
    """An event whose zone could not be verified still appears in /events;
    it simply has no county. allocation None means exactly that."""
    rows = client.get("/events", params={"sort": "damage", "order": "desc",
                                         "limit": 20}).json()["results"]
    orphans = [e for e in rows if e["fips"] is None]
    if orphans:
        assert all(e["county_name"] is None and e["allocation"] is None for e in orphans)
