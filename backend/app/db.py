"""Database access.

One pool for the process, opened on startup and closed on shutdown.
Every query in this app is PARAMETERIZED -- no endpoint ever interpolates
user input into SQL. Where a caller must influence SQL *structure*
(which column to sort by), the value is mapped through a whitelist dict
in the router and never reaches the query as text.
"""
from contextlib import contextmanager
from typing import Any

from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

from .config import settings

_pool: ConnectionPool | None = None


def open_pool() -> None:
    global _pool
    if _pool is None:
        _pool = ConnectionPool(settings.dsn, min_size=settings.pool_min,
                               max_size=settings.pool_max,
                               timeout=settings.pool_timeout, open=True,
                               # Ping before handing a connection out.
                               # A pooled connection outlives the request
                               # that opened it, so anything that closes it
                               # server-side -- an RDS failover, a restart,
                               # or the monthly promotion in
                               # pipeline/swap.sh, which terminates every
                               # session on the serving database -- leaves a
                               # dead handle in the pool. Without this the
                               # next request gets that handle and returns
                               # 500; measured, not theorised. The check is
                               # one round-trip inside the VPC.
                               check=ConnectionPool.check_connection)


def close_pool() -> None:
    global _pool
    if _pool is not None:
        _pool.close()
        _pool = None


@contextmanager
def cursor():
    if _pool is None:
        raise RuntimeError("connection pool is not open")
    with _pool.connection() as conn:
        # Read-only by construction: the API never writes. Declaring it
        # means a stray INSERT/UPDATE fails loudly instead of mutating the
        # serving database.
        conn.read_only = True
        with conn.cursor(row_factory=dict_row) as cur:
            yield cur


def fetch_all(sql: str, params: dict[str, Any] | None = None) -> list[dict]:
    with cursor() as cur:
        cur.execute(sql, params or {})
        return cur.fetchall()


def fetch_one(sql: str, params: dict[str, Any] | None = None) -> dict | None:
    with cursor() as cur:
        cur.execute(sql, params or {})
        return cur.fetchone()
