"""Liveness + readiness.

ROADMAP EPIC 4 AC: '/health returns 200 with DB connectivity check'.
A health check that does not touch the database is a lie -- the process
can be perfectly alive while every endpoint 500s.
"""
from fastapi import APIRouter
from .. import db

router = APIRouter(tags=["meta"])


@router.get("/health")
def health() -> dict:
    row = db.fetch_one("SELECT count(*) AS n FROM county_year_summary")
    return {
        "status": "ok",
        "database": "reachable",
        "summary_rows": row["n"] if row else 0,
    }
