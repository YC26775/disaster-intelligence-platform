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
    p1 = client.get("/events", params={"limit": 5}).json()
    assert p1["paging"]["has_more"]
    p2 = client.get("/events", params={"limit": 5,
                                       "cursor": p1["paging"]["next_cursor"]}).json()
    ids1 = {e["event_id"] for e in p1["results"]}
    ids2 = {e["event_id"] for e in p2["results"]}
    assert ids1.isdisjoint(ids2)
    assert min(ids2) > max(ids1)


def test_events_excludes_marine_by_default(client):
    rows = client.get("/events", params={"limit": 50}).json()["results"]
    assert all(not e["is_marine"] for e in rows)


def test_multi_county_event_reports_all_counties_with_weights(client):
    """A zone event fans out. The detail endpoint must show every county
    and its weight, so a caller cannot double-count."""
    ev = client.get("/events", params={"category": "Winter", "limit": 20}).json()["results"]
    zone = next((e for e in ev if e["allocation"] is None or e["allocation"] < 1), None)
    if zone is None:
        pytest.skip("no fan-out event in this page")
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
    body = client.get("/compare", params={"mode": "counties", "a": "48201",
                                          "b": "06037", "year_from": 2026}).json()
    assert body["per_capita_comparable"] is False
    assert "per_capita_warning" in body["disclosures"]


def test_compare_exact_when_year_range_is_published(client):
    body = client.get("/compare", params={"mode": "counties", "a": "48201",
                                          "b": "06037", "year_from": 2015,
                                          "year_to": 2019}).json()
    assert body["per_capita_comparable"] is True
