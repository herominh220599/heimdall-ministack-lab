"""Connection pool plus per-query metrics.

Every statement goes through Heimdall. Queries run in autocommit mode (one implicit
transaction each), which is what lets Heimdall route plain SELECTs to a reader; anything
inside `async with db.tx()` is an explicit transaction and stays on the writer.
"""
import asyncio
import contextvars
import time
from contextlib import asynccontextmanager

from prometheus_client import Counter, Gauge, Histogram
from psycopg.rows import dict_row
from psycopg_pool import AsyncConnectionPool

from . import config

QUERIES = Counter("shop_db_queries_total", "Statements sent to the database via Heimdall", ["op", "name"])
QUERY_SECS = Histogram("shop_db_query_seconds", "Client-side latency of a statement (includes Heimdall)", ["name"],
                       buckets=(.0005, .001, .002, .004, .008, .016, .032, .064, .128, .256, .512, 1, 2.5))
POOL_GAUGES = {k: Gauge(f"shop_db_pool_{k}", f"psycopg pool stat: {k}") for k in
               ("size", "available", "waiting", "min", "max")}
POOL_WAIT = Counter("shop_db_pool_wait_seconds_total", "Total time requests spent waiting for a pooled connection")
POOL_ERRORS = Counter("shop_db_pool_connection_errors_total", "Failed attempts to open a database connection")

# Statements executed during the current HTTP request (read by the middleware for the
# X-DB-Queries response header, which the load generator sums into queries/second).
request_counter: contextvars.ContextVar = contextvars.ContextVar("request_counter", default=None)

_OPS = {"select": "select", "insert": "insert", "update": "update", "delete": "delete", "with": "select"}


async def _run(conn, name, sql, args, mode):
    op = _OPS.get(sql.lstrip()[:6].split(" ", 1)[0].lower(), "other")
    started = time.perf_counter()
    try:
        cur = await conn.execute(sql, args)
        if mode == "all":
            return await cur.fetchall()
        if mode == "one":
            return await cur.fetchone()
        return cur.rowcount
    finally:
        QUERY_SECS.labels(name).observe(time.perf_counter() - started)
        QUERIES.labels(op, name).inc()
        counter = request_counter.get()
        if counter is not None:
            counter[0] += 1


class Tx:
    """Statements inside one explicit transaction (same API as DB)."""

    def __init__(self, conn):
        self._conn = conn

    async def all(self, name, sql, args=None):
        return await _run(self._conn, name, sql, args, "all")

    async def one(self, name, sql, args=None):
        return await _run(self._conn, name, sql, args, "one")

    async def exec(self, name, sql, args=None):
        return await _run(self._conn, name, sql, args, "rowcount")


class DB:
    def __init__(self):
        self.pool = AsyncConnectionPool(
            config.CONNINFO, min_size=config.POOL_MIN, max_size=config.POOL_MAX, open=False,
            timeout=15, max_lifetime=900, num_workers=2,
            kwargs={"autocommit": True, "prepare_threshold": None if config.DB_PREPARE < 0 else config.DB_PREPARE,
                    "row_factory": dict_row},
        )
        self._stats_task = None

    async def open(self):
        await self.pool.open(wait=True, timeout=60)
        self._stats_task = asyncio.create_task(self._export_stats())

    async def close(self):
        if self._stats_task:
            self._stats_task.cancel()
        await self.pool.close()

    async def _export_stats(self):
        last_wait = last_err = 0
        while True:
            s = self.pool.get_stats()
            POOL_GAUGES["size"].set(s.get("pool_size", 0))
            POOL_GAUGES["available"].set(s.get("pool_available", 0))
            POOL_GAUGES["waiting"].set(s.get("requests_waiting", 0))
            POOL_GAUGES["min"].set(s.get("pool_min", 0))
            POOL_GAUGES["max"].set(s.get("pool_max", 0))
            wait = s.get("requests_wait_ms", 0) / 1000
            POOL_WAIT.inc(max(0, wait - last_wait)); last_wait = wait
            err = s.get("connections_errors", 0)
            POOL_ERRORS.inc(max(0, err - last_err)); last_err = err
            await asyncio.sleep(2)

    async def all(self, name, sql, args=None):
        async with self.pool.connection() as conn:
            return await _run(conn, name, sql, args, "all")

    async def one(self, name, sql, args=None):
        async with self.pool.connection() as conn:
            return await _run(conn, name, sql, args, "one")

    async def exec(self, name, sql, args=None):
        async with self.pool.connection() as conn:
            return await _run(conn, name, sql, args, "rowcount")

    @asynccontextmanager
    async def tx(self):
        async with self.pool.connection() as conn:
            async with conn.transaction():
                yield Tx(conn)
