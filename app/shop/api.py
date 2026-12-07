"""Shop API: an OLTP-style workload for exercising Heimdall.

What each endpoint is meant to show (all SQL is plain and parameterised, no hints):

  cache-friendly reads   GET /categories, /products/{id}, /products?category_id=, /products/search,
                         /reports/top-products, /reports/categories
  fresh-state reads      GET /products/{id}/availability, /orders/{id}, /customers/{id}/orders
  writes                 POST /orders (multi-statement transaction), /orders/{id}/pay, /cancel,
                         PUT /products/{id}/price, POST /products/{id}/restock, customer writes
  routing probe          GET /whoami reports which database node answered
"""
import asyncio
import time
from contextlib import asynccontextmanager

import psycopg
from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import JSONResponse, ORJSONResponse, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest
from pydantic import BaseModel, Field

from .db import DB, request_counter

db = DB()

HTTP_REQS = Counter("shop_http_requests_total", "HTTP requests", ["route", "method", "status"])
HTTP_SECS = Histogram("shop_http_request_seconds", "HTTP request latency", ["route", "method"],
                      buckets=(.002, .005, .01, .02, .04, .08, .16, .32, .64, 1.3, 2.5, 5, 10))
INFLIGHT = Gauge("shop_http_inflight", "Requests being served")
BUSINESS = Counter("shop_business_events_total", "Business outcomes", ["event"])


@asynccontextmanager
async def lifespan(_):
    await db.open()
    yield
    await db.close()


app = FastAPI(title="Heimdall lab shop", default_response_class=ORJSONResponse, lifespan=lifespan)


class Instrument:
    """Pure ASGI middleware: metrics per route and an X-DB-Queries header (statements issued)."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or scope["path"] in ("/metrics", "/healthz"):
            return await self.app(scope, receive, send)
        counter = [0]
        token = request_counter.set(counter)
        started = time.perf_counter()
        status = [500]

        async def send_wrapper(message):
            if message["type"] == "http.response.start":
                status[0] = message["status"]
                message["headers"] = list(message.get("headers", [])) + [
                    (b"x-db-queries", str(counter[0]).encode())]
            await send(message)

        INFLIGHT.inc()
        try:
            await self.app(scope, receive, send_wrapper)
        finally:
            INFLIGHT.dec()
            request_counter.reset(token)
            route = getattr(scope.get("route"), "path", "unmatched")
            method = scope["method"]
            HTTP_REQS.labels(route, method, str(status[0])).inc()
            HTTP_SECS.labels(route, method).observe(time.perf_counter() - started)


app.add_middleware(Instrument)


@app.exception_handler(psycopg.errors.IntegrityError)
async def integrity_error(_: Request, exc: psycopg.errors.IntegrityError):
    return JSONResponse({"detail": f"constraint violated: {exc.diag.constraint_name}"}, status_code=422)


@app.exception_handler(psycopg.OperationalError)
async def db_unavailable(_: Request, exc: psycopg.OperationalError):
    BUSINESS.labels("db_unavailable").inc()
    return JSONResponse({"detail": "database unavailable"}, status_code=503)


@app.exception_handler(Exception)
async def unexpected(_: Request, exc: Exception):
    if type(exc).__name__ == "PoolTimeout":
        BUSINESS.labels("pool_timeout").inc()
        return JSONResponse({"detail": "connection pool exhausted"}, status_code=503)
    BUSINESS.labels("internal_error").inc()
    return JSONResponse({"detail": f"{type(exc).__name__}: {exc}"}, status_code=500)


# ── operations ───────────────────────────────────────────────────────────────

@app.get("/healthz")
async def healthz():
    return {"ok": True}


@app.get("/readyz")
async def readyz():
    await db.one("ready", "select 1 as ok")
    return {"ok": True}


@app.get("/metrics")
async def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/whoami")
async def whoami():
    """Which node answered? Heimdall routes this like any other SELECT."""
    return await db.one("whoami", "select inet_server_addr()::text as server, pg_is_in_recovery() as replica")


@app.get("/meta")
async def meta():
    """Highest ids, so the load generator knows which keys exist."""
    return await db.one("meta", """select (select max(id) from shop.products) as products,
                                          (select max(id) from shop.customers) as customers,
                                          (select max(id) from shop.orders) as orders,
                                          (select count(*) from shop.categories) as categories""")


# ── catalog (rarely changes: good cache candidates) ──────────────────────────

@app.get("/categories")
async def categories():
    return {"categories": await db.all("categories_list", "select id, name, slug from shop.categories order by name")}


@app.get("/products/search")
async def search_products(q: str = Query(min_length=1, max_length=40), limit: int = Query(20, ge=1, le=50)):
    rows = await db.all("product_search", """select id, sku, name, price_cents from shop.products
                                             where name like %s and active order by name limit %s""",
                        (q + "%", limit))
    return {"q": q, "products": rows}


@app.get("/products")
async def list_products(category_id: int, page: int = Query(0, ge=0, le=200), size: int = Query(20, ge=1, le=50)):
    rows = await db.all("product_list", """select id, sku, name, price_cents from shop.products
                                           where category_id = %s and active
                                           order by price_cents, id limit %s offset %s""",
                        (category_id, size, page * size))
    return {"category_id": category_id, "page": page, "products": rows}


_PRODUCT_SQL = """select p.id, p.sku, p.name, p.description, p.price_cents, p.active, p.version, p.updated_at,
                         c.name as category
                  from shop.products p join shop.categories c on c.id = p.category_id
                  where p.id = %s"""


@app.get("/products/{product_id}")
async def get_product(product_id: int):
    row = await db.one("product_get", _PRODUCT_SQL, (product_id,))
    if not row:
        raise HTTPException(404, "no such product")
    return row


@app.get("/products/{product_id}/availability")
async def availability(product_id: int):
    row = await db.one("availability_get", "select product_id, stock, updated_at from shop.inventory where product_id = %s",
                       (product_id,))
    if not row:
        raise HTTPException(404, "no such product")
    return row


@app.get("/products/{product_id}/page")
async def product_page(product_id: int):
    """A product page: stable catalog data plus fast-changing stock (two statements, two invalidation rates)."""
    product, stock = await asyncio.gather(
        db.one("product_get", _PRODUCT_SQL, (product_id,)),
        db.one("availability_get", "select product_id, stock, updated_at from shop.inventory where product_id = %s",
               (product_id,)))
    if not product:
        raise HTTPException(404, "no such product")
    return {"product": product, "availability": stock}


@app.get("/reports/top-products")
async def top_products():
    """Deliberately expensive aggregate over the most recent 20,000 orders: the best cache candidate."""
    rows = await db.all("report_top_products", """
        select p.id, p.name, sum(i.qty) as units
        from shop.order_items i
        join shop.products p on p.id = i.product_id
        where i.order_id > (select max(id) - 20000 from shop.orders)
        group by p.id, p.name order by units desc, p.id limit 10""")
    return {"top_products": rows}


@app.get("/reports/categories")
async def category_report():
    rows = await db.all("report_categories", """
        select c.id, c.name, count(p.id) as products, round(avg(p.price_cents))::int as avg_price_cents
        from shop.categories c left join shop.products p on p.category_id = c.id and p.active
        group by c.id, c.name order by c.id""")
    return {"categories": rows}


# ── catalog writes (invalidate cached products) ──────────────────────────────

class PriceIn(BaseModel):
    price_cents: int = Field(gt=0, lt=10_000_000)


@app.put("/products/{product_id}/price")
async def set_price(product_id: int, body: PriceIn):
    row = await db.one("product_price_update", """update shop.products
                                                  set price_cents = %s, version = version + 1, updated_at = now()
                                                  where id = %s returning id, price_cents, version, updated_at""",
                       (body.price_cents, product_id))
    if not row:
        raise HTTPException(404, "no such product")
    return row


class RestockIn(BaseModel):
    qty: int = Field(gt=0, le=100_000)


@app.post("/products/{product_id}/restock")
async def restock(product_id: int, body: RestockIn):
    async with db.tx() as tx:
        row = await tx.one("stock_increment", """update shop.inventory set stock = stock + %s, updated_at = now()
                                                 where product_id = %s returning product_id, stock""",
                           (body.qty, product_id))
        if not row:
            raise HTTPException(404, "no such product")
        await tx.exec("movement_insert", """insert into shop.inventory_movements (product_id, delta, reason)
                                            values (%s, %s, 'restock')""", (product_id, body.qty))
    return row


# ── customers ────────────────────────────────────────────────────────────────

class CustomerIn(BaseModel):
    email: str = Field(max_length=200)
    name: str = Field(max_length=200)


class CustomerPatch(BaseModel):
    name: str = Field(max_length=200)


@app.post("/customers", status_code=201)
async def register(body: CustomerIn):
    row = await db.one("customer_insert", """insert into shop.customers (email, name) values (%s, %s)
                                             returning id, email, name, tier, created_at""", (body.email, body.name))
    BUSINESS.labels("customer_registered").inc()
    return row


@app.get("/customers/{customer_id}")
async def get_customer(customer_id: int):
    row = await db.one("customer_get", """select id, email, name, tier, created_at, last_order_at
                                          from shop.customers where id = %s""", (customer_id,))
    if not row:
        raise HTTPException(404, "no such customer")
    return row


@app.put("/customers/{customer_id}")
async def update_customer(customer_id: int, body: CustomerPatch):
    row = await db.one("customer_update", "update shop.customers set name = %s where id = %s returning id, name",
                       (body.name, customer_id))
    if not row:
        raise HTTPException(404, "no such customer")
    return row


@app.get("/customers/{customer_id}/orders")
async def customer_orders(customer_id: int, limit: int = Query(10, ge=1, le=50)):
    rows = await db.all("customer_orders", """select id, status, total_cents, created_at, updated_at
                                              from shop.orders where customer_id = %s
                                              order by created_at desc limit %s""", (customer_id, limit))
    return {"customer_id": customer_id, "orders": rows}


# ── orders ───────────────────────────────────────────────────────────────────

class Item(BaseModel):
    product_id: int
    qty: int = Field(gt=0, le=20)


class OrderIn(BaseModel):
    customer_id: int
    items: list[Item] = Field(min_length=1, max_length=10)


@app.post("/orders", status_code=201)
async def create_order(body: OrderIn):
    """One explicit transaction: price lookup, order, lines, stock decrement, audit rows, customer touch."""
    wanted: dict[int, int] = {}
    for it in body.items:
        wanted[it.product_id] = wanted.get(it.product_id, 0) + it.qty
    ids = sorted(wanted)                      # fixed lock order avoids deadlocks between concurrent orders
    async with db.tx() as tx:
        prices = {r["id"]: r["price_cents"] for r in await tx.all(
            "order_price_lookup", "select id, price_cents from shop.products where id = any(%s) and active", (ids,))}
        missing = [i for i in ids if i not in prices]
        if missing:
            raise HTTPException(422, f"unknown or inactive products: {missing}")
        total = sum(prices[i] * wanted[i] for i in ids)
        order = await tx.one("order_insert", """insert into shop.orders (customer_id, status, total_cents)
                                                values (%s, 'PENDING', %s)
                                                returning id, customer_id, status, total_cents, created_at""",
                             (body.customer_id, total))
        for line, pid in enumerate(ids, 1):
            await tx.exec("order_item_insert", """insert into shop.order_items
                                                  (order_id, line_no, product_id, qty, unit_price_cents)
                                                  values (%s, %s, %s, %s, %s)""",
                          (order["id"], line, pid, wanted[pid], prices[pid]))
            if not await tx.exec("stock_decrement", """update shop.inventory set stock = stock - %s, updated_at = now()
                                                       where product_id = %s and stock >= %s""",
                                 (wanted[pid], pid, wanted[pid])):
                BUSINESS.labels("out_of_stock").inc()
                raise HTTPException(409, f"product {pid} is out of stock")
            await tx.exec("movement_insert", """insert into shop.inventory_movements (product_id, delta, reason, order_id)
                                                values (%s, %s, 'order', %s)""", (pid, -wanted[pid], order["id"]))
        await tx.exec("customer_touch", "update shop.customers set last_order_at = now() where id = %s",
                      (body.customer_id,))
    BUSINESS.labels("order_created").inc()
    return order


@app.get("/orders/{order_id}")
async def get_order(order_id: int):
    order = await db.one("order_get", """select id, customer_id, status, total_cents, created_at, updated_at
                                         from shop.orders where id = %s""", (order_id,))
    if not order:
        raise HTTPException(404, "no such order")
    items = await db.all("order_items_get", """select i.line_no, i.product_id, p.name, i.qty, i.unit_price_cents
                                               from shop.order_items i join shop.products p on p.id = i.product_id
                                               where i.order_id = %s order by i.line_no""", (order_id,))
    return {"order": order, "items": items}


@app.post("/orders/{order_id}/pay")
async def pay_order(order_id: int):
    row = await db.one("order_pay", """update shop.orders set status = 'PAID', updated_at = now()
                                       where id = %s and status = 'PENDING'
                                       returning id, status, updated_at""", (order_id,))
    if not row:
        raise HTTPException(409, "order is not pending")
    BUSINESS.labels("order_paid").inc()
    return row


@app.post("/orders/{order_id}/cancel")
async def cancel_order(order_id: int):
    async with db.tx() as tx:
        row = await tx.one("order_cancel", """update shop.orders set status = 'CANCELLED', updated_at = now()
                                              where id = %s and status = 'PENDING'
                                              returning id, status, updated_at""", (order_id,))
        if not row:
            raise HTTPException(409, "order is not pending")
        await tx.exec("restock_from_order", """update shop.inventory i set stock = i.stock + x.qty, updated_at = now()
                                               from (select product_id, qty from shop.order_items
                                                     where order_id = %s) x
                                               where i.product_id = x.product_id""", (order_id,))
        await tx.exec("movement_from_order", """insert into shop.inventory_movements (product_id, delta, reason, order_id)
                                                select product_id, qty, 'cancel', order_id from shop.order_items
                                                where order_id = %s""", (order_id,))
    BUSINESS.labels("order_cancelled").inc()
    return row
