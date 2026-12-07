"""Create the shop schema and fill it (about 500k rows at --scale 1).

    python -m shop.seed --reset [--scale 1.0]

All rows are generated inside PostgreSQL with generate_series, so nothing but short SQL
statements travels through Heimdall. Work is chunked to keep each statement quick.
"""
import argparse
import pathlib
import re
import time

import psycopg

from . import config

ADJ = "(array['Alpha','Bravo','Cobalt','Delta','Echo','Fusion','Gamma','Helix','Ion','Jade','Kilo','Lumen'])"
NOUN = "(array['Widget','Gadget','Gizmo','Sprocket','Bracket','Coupler','Adapter','Module','Sensor','Cable'])"


def step(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def chunks(lo, hi, size):
    for a in range(lo, hi + 1, size):
        yield a, min(a + size - 1, hi)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--reset", action="store_true", help="drop and recreate the shop schema first")
    ap.add_argument("--scale", type=float, default=1.0, help="row-count multiplier (1.0 = ~500k rows)")
    a = ap.parse_args()
    n_cust, n_prod, n_ord = int(25_000 * a.scale), int(10_000 * a.scale), int(120_000 * a.scale)
    n_mov = int(40_000 * a.scale)

    with psycopg.connect(config.CONNINFO, autocommit=True) as c:
        def run(sql, args=None):
            return c.execute(sql, args).rowcount

        exists = c.execute("select to_regclass('shop.orders') is not null").fetchone()[0]
        if exists and not a.reset:
            count = c.execute("select count(*) from shop.orders").fetchone()[0]
            raise SystemExit(f"shop schema already exists ({count} orders). Re-run with --reset to rebuild it.")
        if a.reset:
            step("dropping schema shop")
            run("drop schema if exists shop cascade")

        step("creating schema")
        ddl = (pathlib.Path(__file__).parent / "schema.sql").read_text()
        ddl = re.sub(r"--[^\n]*", "", ddl)
        for stmt in (x.strip() for x in ddl.split(";")):
            if stmt:
                run(stmt)

        step("categories")
        run("insert into shop.categories select g, 'Category ' || g, 'category-' || g from generate_series(1, 40) g")

        step(f"customers ({n_cust})")
        for lo, hi in chunks(1, n_cust, 25_000):
            run("""insert into shop.customers (id, email, name, tier, created_at)
                   select g, 'user' || g || '@example.test', 'Customer ' || g,
                          (array['standard','standard','standard','silver','gold'])[1 + g %% 5],
                          now() - random() * interval '900 days'
                   from generate_series(%s::int, %s::int) g""", (lo, hi))

        step(f"products + inventory ({n_prod})")
        for lo, hi in chunks(1, n_prod, 10_000):
            run(f"""insert into shop.products (id, category_id, sku, name, description, price_cents)
                    select g, 1 + g %% 40, 'SKU-' || lpad(g::text, 7, '0'),
                           {ADJ}[1 + g %% 12] || ' ' || {NOUN}[1 + (g / 12) %% 10] || ' ' || g,
                           'Description for product ' || g || ' ' || md5(g::text),
                           500 + (random() * 49500)::int
                    from generate_series(%s::int, %s::int) g""", (lo, hi))
            run("""insert into shop.inventory (product_id, stock)
                   select id, 5000 + (random() * 5000)::int from shop.products where id between %s and %s""", (lo, hi))

        step(f"orders + items ({n_ord} orders)")
        for lo, hi in chunks(1, n_ord, 10_000):
            run("""insert into shop.orders (id, customer_id, status, total_cents, created_at, updated_at)
                   select g, 1 + (random() * (%s - 1))::int,
                          (array['PAID','PAID','SHIPPED','DELIVERED','DELIVERED','CANCELLED','PENDING'])[1 + (random() * 6)::int],
                          0, now() - random() * interval '90 days', now()
                   from generate_series(%s::int, %s::int) g""", (n_cust, lo, hi))
            run("""insert into shop.order_items (order_id, line_no, product_id, qty, unit_price_cents)
                   select o.id, l, p.id, 1 + (o.id + l) %% 3, p.price_cents
                   from shop.orders o
                   cross join generate_series(1, 4) l
                   join shop.products p on p.id = 1 + ((o.id * 7919 + l * 104729) %% %s)
                   where o.id between %s and %s and l <= 1 + o.id %% 4""", (n_prod, lo, hi))
            run("""update shop.orders o set total_cents = s.t
                   from (select order_id, sum(qty * unit_price_cents) t from shop.order_items
                         where order_id between %s and %s group by order_id) s
                   where o.id = s.order_id and o.id between %s and %s""", (lo, hi, lo, hi))
            step(f"  orders {hi}/{n_ord}")

        step(f"inventory movements ({n_mov})")
        for lo, hi in chunks(1, n_mov, 20_000):
            run("""insert into shop.inventory_movements (product_id, delta, reason, created_at)
                   select 1 + g %% %s, (random() * 40)::int - 10, 'seed', now() - random() * interval '90 days'
                   from generate_series(%s::int, %s::int) g""", (n_prod, lo, hi))

        step("resetting sequences")
        for table in ("customers", "products", "orders", "inventory_movements"):
            run(f"select setval(pg_get_serial_sequence('shop.{table}', 'id'), (select max(id) from shop.{table}))")

        step("analyze")
        for table in ("categories", "customers", "products", "inventory", "orders", "order_items", "inventory_movements"):
            run(f"analyze shop.{table}")

        total = 0
        for table in ("categories", "customers", "products", "inventory", "orders", "order_items", "inventory_movements"):
            n = c.execute(f"select count(*) from shop.{table}").fetchone()[0]
            total += n
            print(f"  shop.{table:<22}{n:>9}")
        print(f"  {'total':<28}{total:>9}")


if __name__ == "__main__":
    main()
