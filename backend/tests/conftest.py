"""One client fixture, two very different things behind it.

Unset, the fixture is a Starlette TestClient wrapping the app IN
PROCESS, which talks to whatever DIP_DB_* points at -- locally, the
Postgres in docker-compose. That is the suite this file was written for
and the one that catches a wrong query.

With DIP_TEST_BASE_URL set, the same tests run over HTTP against a
DEPLOYED API instead. Nothing about the assertions changes; what changes
is that the thing under test is Lambda + RDS behind CloudFront rather
than an app object. CI uses this after a deploy, because a hosted runner
has no route to the database -- the security group allows one address --
and a Postgres service container would need the real dataset to satisfy
assertions like "90 < county_coverage_pct < 100".

httpx is already present: Starlette's TestClient is built on it.
"""
import os

import httpx
import pytest


@pytest.fixture(scope="session")
def client():
    base = os.environ.get("DIP_TEST_BASE_URL", "").rstrip("/")
    if base:
        # Generous timeout: the first request may land on a cold Lambda,
        # which has measured ~7s while it imports fastapi and psycopg.
        with httpx.Client(base_url=base, timeout=30.0,
                          follow_redirects=True) as c:
            yield c
    else:
        from fastapi.testclient import TestClient

        from app.main import app

        with TestClient(app) as c:
            yield c
