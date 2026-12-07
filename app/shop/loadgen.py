"""Load generator for the shop API.

    python -m shop.loadgen --rate 500 --ramp 30

Open loop: requests are launched on a fixed schedule whether or not earlier ones finished, so a
slow database shows up as latency and dropped requests instead of silently lowering the rate.

Besides the background mix it runs two verifiers that look for the things a cache or a lagging
replica can get wrong:

  product_after_price_change   edit a hot product's price, then read it straight back.
                               A cached copy that was not invalidated shows an older version.
  order_*_after_*              place an order, pay it, then read it back (and list the
                               customer's orders). A reader that is behind the primary shows
                               a missing order or an old status (read-after-write violation).
"""
import argparse
import asyncio
import bisect
import collections
import itertools
import os
import random
import signal
import socket
import time
import uuid

import aiohttp
import orjson
from prometheus_client import Counter, Gauge, Histogram, start_http_server

REQS = Counter("loadgen_requests_total", "Requests sent", ["op", "status"])
LAT = Histogram("loadgen_request_seconds", "End-to-end request latency", ["op"],
                buckets=(.002, .005, .01, .02, .04, .08, .16, .32, .64, 1.3, 2.5, 5, 10))
DBQ = Counter("loadgen_db_queries_total", "Database statements issued on our behalf (X-DB-Queries)", ["op"])
VERIFY = Counter("loadgen_verify_total", "Consistency checks", ["check", "result"])
DROPPED = Counter("loadgen_dropped_total", "Requests not sent because the in-flight limit was reached")
TARGET = Gauge("loadgen_target_rps", "Requests per second currently being scheduled")
INFLIGHT = Gauge("loadgen_inflight", "Requests in flight")

ADJ = ["Alpha", "Bravo", "Cobalt", "Delta", "Echo", "Fusion", "Gamma", "Helix", "Ion", "Jade", "Kilo", "Lumen"]
NOUN = ["Widget", "Gadget", "Gizmo", "Sprocket", "Bracket", "Coupler", "Adapter", "Module", "Sensor", "Cable"]
PREFIXES = ADJ + [f"{a} {n[:3]}" for a in ADJ for n in NOUN[:5]]     # 72 distinct, repeated searches


class Zipf:
    """Skewed key popularity: a small hot set gets most of the traffic (what makes caching worthwhile)."""

    def __init__(self, n, s, seed):
        self.cum = list(itertools.accumulate(1 / (i + 1) ** s for i in range(n)))
        self.ids = list(range(1, n + 1))
        random.Random(seed).shuffle(self.ids)          # hot ids are scattered, not 1..k
        self.hot = self.ids[:50]

    def sample(self):
        return self.ids[min(bisect.bisect_left(self.cum, random.random() * self.cum[-1]), len(self.ids) - 1)]


class Gen:
    def __init__(self, a):
        self.a = a
        self.sessions = []
        self.inflight = 0
        self.win = []                                   # (latency) of the current 5 s window
        self.win_counts = collections.Counter()
        self.pending = collections.deque(maxlen=5000)   # orders we created and not yet paid/cancelled
        self.recent = collections.deque(maxlen=5000)
        self.tasks = set()                              # strong refs: the loop only keeps weak ones

    def spawn(self, coro):
        t = asyncio.create_task(coro)
        self.tasks.add(t)
        t.add_done_callback(self.tasks.discard)
        return t

    # ── plumbing ─────────────────────────────────────────────────────────────
    async def setup(self):
        urls = [u for u in os.environ.get("API_URLS", "").split(",") if u]
        if not urls:
            host, port = a_host_port(self.a.api)
            ips = sorted({i[4][0] for i in socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)})
            urls = [f"http://{ip}:{port}" for ip in ips]
        for u in urls:
            conn = aiohttp.TCPConnector(limit=self.a.concurrency, keepalive_timeout=60)
            self.sessions.append(aiohttp.ClientSession(u, connector=conn, timeout=aiohttp.ClientTimeout(total=30),
                                                       json_serialize=lambda o: orjson.dumps(o).decode()))
        print(f"targets: {urls}", flush=True)
        for _ in range(120):                            # wait for the API to be ready
            try:
                st, _ = await self.call("ready", "GET", "/readyz", count=False)
                if st == 200:
                    break
            except Exception:
                pass
            await asyncio.sleep(1)
        _, m = await self.call("meta", "GET", "/meta", count=False)
        self.n_prod, self.n_cust, self.n_ord, self.n_cat = m["products"], m["customers"], m["orders"], m["categories"]
        print(f"data: {self.n_prod} products, {self.n_cust} customers, {self.n_ord} orders", flush=True)
        self.prod = Zipf(self.n_prod, self.a.skew, 1)
        self.cust = Zipf(self.n_cust, 0.7, 2)
        self.cat = Zipf(self.n_cat, 1.0, 3)

    async def call(self, op, method, path, json=None, count=True):
        t = time.perf_counter()
        status = 0
        try:
            s = random.choice(self.sessions)
            async with s.request(method, path, json=json) as r:
                status = r.status
                body = await r.read()
                dbq = r.headers.get("X-DB-Queries")
            data = orjson.loads(body) if body and status < 400 else None
            if count:
                if dbq:
                    DBQ.labels(op).inc(int(dbq))
                    self.win_counts["db"] += int(dbq)
            return status, data
        except Exception:
            status = -1
            return status, None
        finally:
            if count:
                dt = time.perf_counter() - t
                REQS.labels(op, str(status) if status > 0 else "error").inc()
                LAT.labels(op).observe(dt)
                self.win.append(dt)
                self.win_counts["req"] += 1
                if status >= 500 or status < 0:
                    self.win_counts["err"] += 1
                elif status == 409:
                    self.win_counts["conflict"] += 1

    # ── background operations ────────────────────────────────────────────────
    async def product_get(self):
        await self.call("product_get", "GET", f"/products/{self.prod.sample()}")

    async def product_page(self):
        await self.call("product_page", "GET", f"/products/{self.prod.sample()}/page")

    async def availability(self):
        await self.call("availability", "GET", f"/products/{self.prod.sample()}/availability")

    async def category_list(self):
        page = random.choices([0, 1, 2, 3], [70, 15, 10, 5])[0]
        await self.call("product_list", "GET", f"/products?category_id={self.cat.sample()}&page={page}&size=20")

    async def search(self):
        await self.call("product_search", "GET", f"/products/search?q={random.choice(PREFIXES)}")

    async def categories(self):
        await self.call("categories", "GET", "/categories")

    async def customer_get(self):
        await self.call("customer_get", "GET", f"/customers/{self.cust.sample()}")

    async def customer_orders(self):
        await self.call("customer_orders", "GET", f"/customers/{self.cust.sample()}/orders")

    async def order_get(self):
        oid = random.choice(self.recent) if self.recent and random.random() < 0.6 else random.randint(1, self.n_ord)
        await self.call("order_get", "GET", f"/orders/{oid}")

    async def top_products(self):
        await self.call("report_top_products", "GET", "/reports/top-products")

    async def category_report(self):
        await self.call("report_categories", "GET", "/reports/categories")

    async def create_order(self):
        lines = [{"product_id": self.prod.sample(), "qty": random.randint(1, 3)} for _ in range(random.choice([1, 2, 2, 3, 4]))]
        st, d = await self.call("order_create", "POST", "/orders", {"customer_id": self.cust.sample(), "items": lines})
        if st == 201:
            self.pending.append(d["id"])
            self.recent.append(d["id"])

    async def pay(self):
        if self.pending:
            await self.call("order_pay", "POST", f"/orders/{self.pending.popleft()}/pay")

    async def cancel(self):
        if self.pending:
            await self.call("order_cancel", "POST", f"/orders/{self.pending.pop()}/cancel")

    async def price_change(self):
        await self.call("price_change", "PUT", f"/products/{self.prod.sample()}/price",
                        {"price_cents": random.randint(500, 50_000)})

    async def restock(self):
        await self.call("restock", "POST", f"/products/{self.prod.sample()}/restock", {"qty": random.randint(50, 500)})

    async def register(self):
        await self.call("customer_register", "POST", "/customers",
                        {"email": f"lg-{uuid.uuid4().hex[:16]}@example.test", "name": "Load Test"})

    async def profile(self):
        await self.call("customer_update", "PUT", f"/customers/{self.cust.sample()}", {"name": f"Customer {random.randint(1, 10**6)}"})

    # ── verifiers ────────────────────────────────────────────────────────────
    async def verify_product(self):
        pid = random.choice(self.prod.hot)              # hot, so it is surely cached
        await self.call("verify_read", "GET", f"/products/{pid}")
        price = random.randint(500, 50_000)
        st, put = await self.call("verify_write", "PUT", f"/products/{pid}/price", {"price_cents": price})
        if st != 200:
            return
        st, got = await self.call("verify_read", "GET", f"/products/{pid}")
        ok = st == 200 and (got["version"] > put["version"] or (got["version"] == put["version"] and got["price_cents"] == price))
        if ok:
            VERIFY.labels("product_after_price_change", "ok").inc()
            return
        VERIFY.labels("product_after_price_change", "stale").inc()
        self.win_counts["stale"] += 1
        await asyncio.sleep(1)                          # does it heal on its own (TTL / replication catch-up)?
        st, got = await self.call("verify_read", "GET", f"/products/{pid}")
        healed = st == 200 and got["version"] >= put["version"]
        VERIFY.labels("product_stale_after_1s", "healed" if healed else "still_stale").inc()

    async def verify_order(self):
        cust = self.cust.sample()
        st, o = await self.call("verify_write", "POST", "/orders",
                                {"customer_id": cust, "items": [{"product_id": self.prod.sample(), "qty": 1}]})
        if st != 201:
            return
        oid = o["id"]

        def check(name, ok):
            VERIFY.labels(name, "ok" if ok else "stale").inc()
            if not ok:
                self.win_counts["stale"] += 1

        st, got = await self.call("verify_read", "GET", f"/orders/{oid}")
        check("order_visible_after_create", st == 200)
        st, _ = await self.call("verify_write", "POST", f"/orders/{oid}/pay")
        if st != 200:
            return
        st, got = await self.call("verify_read", "GET", f"/orders/{oid}")
        check("order_status_after_pay", st == 200 and got["order"]["status"] == "PAID")
        st, lst = await self.call("verify_read", "GET", f"/customers/{cust}/orders")
        check("customer_orders_after_pay",
              st == 200 and any(x["id"] == oid and x["status"] == "PAID" for x in lst["orders"]))

    async def verifier_loop(self):
        gap = 1 / self.a.verify_rate
        nxt = time.monotonic()
        sem = asyncio.Semaphore(30)

        async def one(fn):
            async with sem:
                await fn()

        for fn in itertools.cycle([self.verify_product, self.verify_order]):
            nxt += gap
            self.spawn(one(fn))
            await asyncio.sleep(max(0, nxt - time.monotonic()))

    # ── scheduler ────────────────────────────────────────────────────────────
    def build_mix(self):
        reads = [("product_get", 28, self.product_get), ("product_page", 9, self.product_page),
                 ("availability", 8, self.availability), ("category_list", 10, self.category_list),
                 ("search", 7, self.search), ("categories", 7, self.categories),
                 ("customer_get", 4, self.customer_get), ("customer_orders", 6, self.customer_orders),
                 ("order_get", 5, self.order_get), ("top_products", 3, self.top_products),
                 ("category_report", 3, self.category_report)]
        writes = [("create_order", 40, self.create_order), ("pay", 25, self.pay), ("cancel", 5, self.cancel),
                  ("price_change", 7, self.price_change), ("restock", 12, self.restock),
                  ("register", 7, self.register), ("profile", 4, self.profile)]
        wp = self.a.write_pct
        scaled = [(n, w / sum(x[1] for x in reads) * (100 - wp), f) for n, w, f in reads] + \
                 [(n, w / sum(x[1] for x in writes) * wp, f) for n, w, f in writes]
        self.ops = [f for _, _, f in scaled]
        self.cum = list(itertools.accumulate(w for _, w, _ in scaled))

    async def one(self):
        try:
            await random.choices(self.ops, cum_weights=self.cum)[0]()
        finally:
            self.inflight -= 1
            INFLIGHT.set(self.inflight)

    async def reporter(self, t0):
        while True:
            await asyncio.sleep(5)
            w, c, self.win, self.win_counts = sorted(self.win), self.win_counts, [], collections.Counter()
            pct = lambda p: w[min(len(w) - 1, int(len(w) * p))] * 1000 if w else 0
            print(f"t={int(time.monotonic() - t0):>4}s  {c['req'] / 5:6.0f} req/s  {c['db'] / 5:6.0f} db q/s  "
                  f"p50={pct(.5):6.1f}ms p95={pct(.95):6.1f}ms p99={pct(.99):6.1f}ms  "
                  f"errors={c['err']:<4} conflicts={c['conflict']:<4} dropped={self.dropped:<5} stale={c['stale']}",
                  flush=True)

    async def run(self):
        await self.setup()
        self.build_mix()
        self.dropped = 0
        t0 = time.monotonic()
        self.spawn(self.reporter(t0))
        if self.a.verify_rate > 0:
            self.spawn(self.verifier_loop())
        stop = asyncio.Event()
        for sig in (signal.SIGINT, signal.SIGTERM):
            asyncio.get_running_loop().add_signal_handler(sig, stop.set)
        tick, carry, nxt = 0.01, 0.0, time.monotonic()
        while not stop.is_set():
            elapsed = time.monotonic() - t0
            if self.a.duration and elapsed > self.a.duration:
                break
            rate = self.a.rate * (min(1.0, elapsed / self.a.ramp) if self.a.ramp else 1.0)
            TARGET.set(rate)
            carry += rate * tick
            n, carry = int(carry), carry - int(carry)
            for _ in range(n):
                if self.inflight >= self.a.concurrency:
                    DROPPED.inc()
                    self.dropped += 1
                    continue
                self.inflight += 1
                self.spawn(self.one())
            nxt += tick
            await asyncio.sleep(max(0, nxt - time.monotonic()))
        print("stopping, draining in-flight requests...", flush=True)
        for _ in range(100):
            if not self.inflight:
                break
            await asyncio.sleep(0.1)
        for s in self.sessions:
            await s.close()
        totals = collections.defaultdict(dict)
        for metric in VERIFY.collect():
            for smp in metric.samples:
                if smp.name.endswith("_total"):
                    totals[smp.labels["check"]][smp.labels["result"]] = int(smp.value)
        print("consistency checks:" if totals else "consistency checks: none ran", flush=True)
        for check, res in sorted(totals.items()):
            print(f"  {check:<32}" + "  ".join(f"{k}={v}" for k, v in sorted(res.items())), flush=True)


def a_host_port(addr):
    host, _, port = addr.partition(":")
    return host, int(port or 8000)


def main():
    env = os.environ.get
    ap = argparse.ArgumentParser()
    ap.add_argument("--api", default=env("API_HOST", "shop-api:8000"), help="host:port (every container IP behind the name is used)")
    ap.add_argument("--rate", type=float, default=float(env("RATE", 500)), help="requests per second to schedule")
    ap.add_argument("--concurrency", type=int, default=int(env("CONCURRENCY", 400)), help="max requests in flight")
    ap.add_argument("--duration", type=float, default=float(env("DURATION", 0)), help="seconds, 0 = until stopped")
    ap.add_argument("--ramp", type=float, default=float(env("RAMP", 20)), help="seconds to reach the full rate")
    ap.add_argument("--write-pct", type=float, default=float(env("WRITE_PCT", 10)), help="percent of requests that write")
    ap.add_argument("--skew", type=float, default=float(env("SKEW", 1.05)), help="zipf exponent: higher = hotter hot set")
    ap.add_argument("--verify-rate", type=float, default=float(env("VERIFY_RATE", 4)), help="consistency checks per second (0 = off)")
    a = ap.parse_args()
    start_http_server(int(env("METRICS_PORT", 9100)))
    print(f"rate={a.rate}/s ramp={a.ramp}s writes={a.write_pct}% skew={a.skew} verify={a.verify_rate}/s", flush=True)
    asyncio.run(Gen(a).run())


if __name__ == "__main__":
    main()
