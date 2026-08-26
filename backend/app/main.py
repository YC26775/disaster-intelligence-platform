"""Disaster Intelligence Platform -- read-only analytics API.

WHAT THIS SERVICE IS
--------------------
A thin HTTP layer over a Postgres database that has already done the hard
part. The value is not in this code -- it is in the 30 years of NOAA,
FEMA and Census data that were reconciled, crosswalked and verified
before any of it got here. This layer's job is to expose that work
WITHOUT re-opening the traps the database closed.

WHY IT IS THIN ON PURPOSE
-------------------------
docs/api_design.md §1 lists five rules a naive query violates silently --
reading storm_event.fips instead of the bridge, forgetting the allocation
weight, missing marine events, rounding too early, dividing by a missing
population. Every one produces a plausible, wrong number with no error.
Those rules are already applied inside county_year_summary, so analytics
endpoints read the ROLLUP and cannot get them wrong by omission.

The endpoints that must touch the facts (/events, nation-scope /trends)
say so in their own module docstring and apply the rules explicitly.
"""
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from . import db
from .routers import compare, counties, events, health, meta, rankings, trends


@asynccontextmanager
async def lifespan(app: FastAPI):
    db.open_pool()
    yield
    db.close_pool()


app = FastAPI(
    title="Disaster Intelligence Platform API",
    version="0.1.0",
    description=(
        "County-grain analytics over NOAA Storm Events, FEMA disaster declarations "
        "and obligations, and Census population, 1996-2026.\n\n"
        "**Every response that can mislead carries its own disclosure.** See the "
        "`disclosures` object on analytic endpoints, and `/meta/coverage` for what "
        "the county layer does and does not cover."
    ),
    lifespan=lifespan,
)

# Local dev only. In deployment the frontend is served from CloudFront and
# this should be narrowed to that origin.
app.add_middleware(
    CORSMiddleware,
    allow_origins=["http://localhost:5173", "http://localhost:3000"],
    allow_methods=["GET"],
    allow_headers=["*"],
)

for r in (health.router, meta.router, rankings.router, trends.router,
          events.router, counties.router, compare.router):
    app.include_router(r)


@app.get("/", tags=["meta"])
def root() -> dict:
    return {
        "service": "Disaster Intelligence Platform API",
        "docs": "/docs",
        "endpoints": ["/health", "/meta/coverage", "/meta/categories", "/meta/states",
                      "/rankings", "/trends", "/events", "/events/{id}",
                      "/counties/{fips}", "/compare"],
    }
