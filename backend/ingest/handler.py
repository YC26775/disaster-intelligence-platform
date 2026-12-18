"""Mirror the three upstream source datasets into the S3 raw zone.

Invoked monthly by EventBridge Scheduler with ``{"sources": [...]}``, or
by hand for a backfill. Runs outside the VPC: it needs the internet and
has no business touching the database.

Three decisions shape this file.

**Nothing is written twice.** Every object records the upstream ETag,
Last-Modified and byte length as S3 metadata. A later run re-reads that
and skips the download when the upstream validators are unchanged. The
first full mirror moves ~1.8 GB; a typical month after that moves almost
nothing, because only NOAA's current year and the FEMA files actually
change.

**NOAA filenames are discovered, never constructed.** The bulk directory
embeds a re-issue stamp in each name (``_c20261119``), NOAA republishes
corrected files for past years, and more than one stamp for the same
data year is live at once -- when this was written both 2024 and 2025
had two. Guessing a name yields a 404; the only correct move is to list
the directory and keep the newest stamp per year.

**Files stream.** Nothing is buffered to /tmp (512 MB by default, and
the FEMA project file alone is 277 MB) and nothing is read into memory.
The HTTP response object is handed straight to ``upload_fileobj``, which
multiparts anything large.
"""

from __future__ import annotations

import gzip
import json
import logging
import os
import re
import urllib.request
from datetime import datetime, timezone
from typing import Iterator

import boto3
from botocore.exceptions import ClientError

log = logging.getLogger()
log.setLevel(logging.INFO)

s3 = boto3.client("s3")

BUCKET = os.environ["DIP_LAKE_BUCKET"]
PREFIX = os.environ.get("DIP_RAW_PREFIX", "raw")

# A plain urllib default User-Agent gets refused by some government
# sites. This names the project generically -- no personal details.
UA = "disaster-intelligence-platform/1.0 (+automated dataset mirror)"

NOAA_DIR = "https://www.ncei.noaa.gov/pub/data/swdi/stormevents/csvfiles/"
NOAA_FIRST_YEAR = 1996

# Note the version split: FemaWebDisasterSummaries is v1 and 404s on v2,
# while the other two are v2. Verified against the live API.
FEMA_FILES = {
    "DisasterDeclarationsSummaries.csv":
        "https://www.fema.gov/api/open/v2/DisasterDeclarationsSummaries.csv",
    "FemaWebDisasterSummaries.csv":
        "https://www.fema.gov/api/open/v1/FemaWebDisasterSummaries.csv",
    "PublicAssistanceFundedProjectsDetails.csv":
        "https://www.fema.gov/api/open/v2/PublicAssistanceFundedProjectsDetails.csv",
}

# Paths mirror datasets/README.md so a loader can point at either the
# local tree or this prefix without a mapping table.
#
# EVERY URL BELOW WAS VERIFIED TO RETURN 200. The Census documents
# landing pages rather than direct links, so these were resolved by
# probing -- and the paths are not guessable: `co-99-10.txt` is
# lowercase upstream although the README (and the local tree) spell it
# `CO-99-10.txt`, and the Puerto Rico files live under `municipios/`,
# not a `puerto-rico/` directory.
CENSUS_BASE = "https://www2.census.gov/programs-surveys/popest/datasets"
CENSUS_TABLES = "https://www2.census.gov/programs-surveys/popest/tables"
CENSUS_FILES = {
    # codes2020/, NOT geo/docs/reference/state.txt. Both return 200 and
    # both carry the same 57 states -- but the columns are in a
    # DIFFERENT ORDER (state.txt is STATE|STUSAB|STATE_NAME|STATENS;
    # this is STATE|STATEFP|STATENS|STATE_NAME, which is what the
    # pipe-delimited positional COPY in census_00_staging.sql expects).
    # Loading the wrong one puts the state name in the GNIS column and
    # fails a check constraint several stages later.
    "relations/state/national_state2020.txt":
        "https://www2.census.gov/geo/docs/reference/codes2020/national_state2020.txt",
    # Served zipped; the raw zone keeps bytes exactly as delivered, so
    # the key says .zip and unzipping belongs to the processing stage.
    "relations/county/2025_Gaz_counties_national.zip":
        "https://www2.census.gov/geo/docs/maps-data/data/gazetteer/2025_Gazetteer/2025_Gaz_counties_national.zip",
    "relations/countydemographic/co-99-10.txt":
        f"{CENSUS_BASE}/1990-2000/counties/asrh/co-99-10.txt",
    "relations/countydemographic/co-est00int-tot.csv":
        f"{CENSUS_BASE}/2000-2010/intercensal/county/co-est00int-tot.csv",
    "relations/countydemographic/co-est2020-alldata.csv":
        f"{CENSUS_BASE}/2010-2020/counties/totals/co-est2020-alldata.csv",
    "relations/countydemographic/co-est2025-alldata.csv":
        f"{CENSUS_BASE}/2020-2025/counties/totals/co-est2025-alldata.csv",
    "relations/countydemographic/PR/prm-est00int-agesex-5yr.csv":
        f"{CENSUS_BASE}/2000-2010/intercensal/puerto-rico/prm-est00int-agesex-5yr.csv",
    "relations/countydemographic/PR/PRM-EST2020.csv":
        f"{CENSUS_BASE}/2010-2020/municipios/totals/PRM-EST2020.csv",
    # Puerto Rico is simply state FIPS 72 among the county age/sex files
    # -- there is no municipios/ directory under 2020-2025 at all.
    "relations/countydemographic/PR/cc-est2025-agesex-72.csv":
        f"{CENSUS_BASE}/2020-2025/counties/asrh/cc-est2025-agesex-72.csv",
    # Under tables/, not datasets/: this is a published 1999 report
    # rather than an estimates dataset.
    "relations/countydemographic/PR/pr-99-1.txt":
        f"{CENSUS_TABLES}/1990-2000/municipios/totals/pr-99-1.txt",
    # The local tree holds state-geocodes-v2025.CSV, but no CSV exists
    # upstream -- it is a hand conversion of this spreadsheet, which
    # still sits beside it in datasets/.../state/raw/. The raw zone
    # mirrors what Census actually publishes; converting to CSV is the
    # processing stage's job.
    "relations/state/state-geocodes-v2025.xlsx":
        "https://www2.census.gov/programs-surveys/popest/geographies/2025/state-geocodes-v2025.xlsx",
}

# Every file in datasets/README.md now resolves to a verified direct
# URL. Kept as an explicit empty mapping rather than deleted: the next
# source that cannot be resolved belongs here, where it shows up in
# every run manifest instead of being quietly absent.
CENSUS_UNRESOLVED: dict[str, str] = {}

NWS_ZONE_PAGE = "https://www.weather.gov/gis/ZoneCounty"
NWS_HOST = "https://www.weather.gov"

# bp<DD><mon><YY>.dbx, where <mon> is a two-letter abbreviation that is
# NOT sortable as text: "ap" < "mr" alphabetically, but April is later
# than March. The newest file must be chosen by parsed date.
NWS_MONTHS = {"ja": 1, "fe": 2, "mr": 3, "ap": 4, "my": 5, "jn": 6,
              "jl": 7, "au": 8, "se": 9, "oc": 10, "no": 11, "de": 12}


def _request(url: str, method: str = "GET") -> urllib.request.Request:
    return urllib.request.Request(url, method=method, headers={"User-Agent": UA})


def _head(url: str) -> dict[str, str]:
    """Upstream validators, or {} if the server will not say.

    Some endpoints (FEMA's CSV export is generated per request) send no
    ETag and no length. Those simply always re-download; the skip logic
    degrades rather than guessing wrong.
    """
    try:
        with urllib.request.urlopen(_request(url, "HEAD"), timeout=60) as r:
            return {
                k: v for k, v in {
                    "upstream-etag": r.headers.get("ETag", ""),
                    "upstream-last-modified": r.headers.get("Last-Modified", ""),
                    "upstream-length": r.headers.get("Content-Length", ""),
                }.items() if v
            }
    except Exception as exc:                      # noqa: BLE001
        log.warning("HEAD failed for %s: %s", url, exc)
        return {}


def _stored_metadata(key: str) -> dict[str, str] | None:
    try:
        return s3.head_object(Bucket=BUCKET, Key=key).get("Metadata", {})
    except ClientError as exc:
        if exc.response["Error"]["Code"] in ("404", "NoSuchKey", "NotFound"):
            return None
        raise


def _unchanged(stored: dict[str, str] | None, upstream: dict[str, str]) -> bool:
    """Only skip on positive evidence of sameness.

    Requires an ETag or a Last-Modified to match. An empty upstream dict
    (server sent no validators) can never satisfy this, so an
    unverifiable file is always re-fetched rather than assumed current.
    """
    if not stored or not upstream:
        return False
    for field in ("upstream-etag", "upstream-last-modified"):
        if upstream.get(field) and stored.get(field) == upstream[field]:
            return True
    return False


def _mirror(url: str, key: str) -> dict:
    """Stream one URL to S3 unless it is already there unchanged."""
    full_key = f"{PREFIX}/{key}"
    upstream = _head(url)

    if _unchanged(_stored_metadata(full_key), upstream):
        log.info("unchanged, skipping: %s", key)
        return {"key": key, "status": "unchanged"}

    log.info("fetching %s", url)
    with urllib.request.urlopen(_request(url), timeout=600) as resp:
        # Validators from the GET, not the HEAD: with a file that is
        # being re-issued right now, the HEAD could describe a different
        # object than the one actually downloaded. Recording the GET's
        # headers keeps the metadata honest about these exact bytes.
        meta = {
            k: v for k, v in {
                "upstream-etag": resp.headers.get("ETag", ""),
                "upstream-last-modified": resp.headers.get("Last-Modified", ""),
                "upstream-length": resp.headers.get("Content-Length", ""),
                "upstream-url": url,
                "fetched-at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            }.items() if v
        }
        s3.upload_fileobj(
            resp, BUCKET, full_key,
            ExtraArgs={"Metadata": meta},
            Config=boto3.s3.transfer.TransferConfig(multipart_chunksize=8 * 1024 * 1024),
        )

    size = s3.head_object(Bucket=BUCKET, Key=full_key)["ContentLength"]
    log.info("wrote %s (%s bytes)", full_key, size)
    return {"key": key, "status": "written", "bytes": size}


def _noaa_latest_per_year() -> Iterator[tuple[str, str]]:
    """Newest re-issue of each NOAA details file, as (filename, url).

    The listing carries several stamps for the same data year. Sorting
    by the stamp and keeping the last gives the current issue. The
    'details' file is the only one the schema loads -- fatalities and
    locations are deliberately not mirrored.
    """
    with urllib.request.urlopen(_request(NOAA_DIR), timeout=120) as r:
        listing = r.read().decode("utf-8", "replace")

    pattern = re.compile(
        r"StormEvents_details-ftp_v1\.0_d(\d{4})_c(\d{8})\.csv\.gz")
    newest: dict[str, str] = {}
    for year, stamp in pattern.findall(listing):
        if int(year) < NOAA_FIRST_YEAR:
            continue
        if year not in newest or stamp > newest[year]:
            newest[year] = stamp

    for year in sorted(newest):
        name = f"StormEvents_details-ftp_v1.0_d{year}_c{newest[year]}.csv.gz"
        yield name, f"{NOAA_DIR}{name}"


def _ingest_noaa() -> list[dict]:
    results = []
    for name, url in _noaa_latest_per_year():
        # Partitioned by data year so a reprocessing run can read one
        # year without listing thirty.
        year = re.search(r"_d(\d{4})_", name).group(1)
        results.append(_mirror(url, f"noaa/year={year}/{name}"))
    return results


def _ingest_fema() -> list[dict]:
    return [_mirror(url, f"fema/{name}") for name, url in FEMA_FILES.items()]


def _ingest_census() -> list[dict]:
    return [_mirror(url, f"census/{path}") for path, url in CENSUS_FILES.items()]


def _ingest_nws() -> list[dict]:
    """Newest NWS zone-county correlation file.

    Without this bridge, zone-coded events (hurricanes, winter storms,
    heat) load but attribute to no county, and county analytics silently
    lose roughly 600k events -- entire categories read as zero. It is
    marked optional in the README only because rebuild.sh degrades
    rather than stopping; the result is not a complete database.

    Like NOAA, the filename is discovered. The page lists several
    issues, and they must be ranked by parsed date, not string order.
    """
    with urllib.request.urlopen(_request(NWS_ZONE_PAGE), timeout=120) as r:
        page = r.read().decode("utf-8", "replace")

    found = re.findall(r'(/source/gis/Shapefiles/County/bp'
                       r'(\d{2})([a-z]{2})(\d{2})\.dbx)', page, re.I)
    if not found:
        raise RuntimeError(f"no bp*.dbx link found on {NWS_ZONE_PAGE}")

    def issued(item):
        _, dd, mon, yy = item
        return (2000 + int(yy), NWS_MONTHS.get(mon.lower(), 0), int(dd))

    path = max(found, key=issued)[0]
    name = path.rsplit("/", 1)[-1]
    return [_mirror(f"{NWS_HOST}{path}", f"nws/{name}")]


SOURCES = {"noaa": _ingest_noaa, "fema": _ingest_fema,
           "census": _ingest_census, "nws": _ingest_nws}


def handler(event, context):
    requested = (event or {}).get("sources") or list(SOURCES)
    unknown = [s for s in requested if s not in SOURCES]
    if unknown:
        raise ValueError(f"unknown sources: {unknown}; expected {sorted(SOURCES)}")

    run_at = datetime.now(timezone.utc)
    results: dict[str, list[dict]] = {}
    errors: dict[str, str] = {}

    for source in requested:
        try:
            results[source] = SOURCES[source]()
        except Exception as exc:                  # noqa: BLE001
            # One source failing must not lose the others' work. FEMA
            # being down should not prevent a NOAA re-issue landing.
            log.exception("source %s failed", source)
            errors[source] = f"{type(exc).__name__}: {exc}"

    written = sum(1 for r in sum(results.values(), []) if r["status"] == "written")
    manifest = {
        "run_at": run_at.isoformat(timespec="seconds"),
        "requested": requested,
        "written": written,
        "unchanged": sum(1 for r in sum(results.values(), []) if r["status"] == "unchanged"),
        "errors": errors,
        "unresolved_sources": CENSUS_UNRESOLVED,
        "results": results,
    }

    # The manifest is what step 7 reads to decide whether there is
    # anything to reprocess, so it is written even when a source failed.
    s3.put_object(
        Bucket=BUCKET,
        Key=f"{PREFIX}/_manifests/{run_at:%Y/%m}/run-{run_at:%Y%m%dT%H%M%SZ}.json",
        Body=gzip.compress(json.dumps(manifest, indent=2).encode()),
        ContentType="application/json",
        ContentEncoding="gzip",
    )

    if errors:
        # Fail the invocation so the schedule retries and the failure is
        # visible as a Lambda error metric, not buried in a log line.
        raise RuntimeError(f"ingest finished with errors: {errors}")

    return manifest
