# Sample OLTP shop

An e-commerce workload for the lab. It talks to the database **only through Heimdall** (`hd-nlb:5432`), so every
statement passes the proxies. It exists to make four Heimdall features visible under load: read/write splitting,
result caching, cache invalidation on writes, and read-after-write consistency.

```
loadgen (700 req/s, Zipf-skewed keys)  ->  shop-api x4 (FastAPI + psycopg3 pool)  ->  hd-nlb -> Heimdall proxies -> Aurora
   |  + consistency verifiers                    |  /metrics                                          writer + 2 readers
   +---- /metrics ---------------------> Prometheus -> Grafana  ("Shop OLTP workload" + "Heimdall Proxy")
```

## Run it

On the server, from the repo (the lab, Heimdall and the Manager VDB must already be up):

```bash
cd /opt/heimdall-ministack-lab
docker compose -f docker-compose.app.yml run --rm --build seed --reset    # ~500k rows, about a minute
docker compose -f docker-compose.app.yml up -d --build shop-api          # 4 API containers
docker compose -f docker-compose.app.yml --profile load up loadgen       # Ctrl+C stops it
```

Prometheus needs to re-read its config once to find the new targets, so after the first `git pull`:
`docker compose -f docker-compose.monitoring.yml restart prometheus grafana`.
Then open the **Shop OLTP workload** dashboard (Grafana, http://127.0.0.1:3000).

The generator prints a line every 5 seconds:

```
t=  60s    717 req/s    1076 db q/s  p50=6.1ms p95=31.3ms p99=48.2ms  errors=0  conflicts=0  dropped=0  stale=0
```

and a summary of the consistency checks when it stops.

### Knobs (environment variables or flags)

| Variable | Default | Meaning |
|---|---|---|
| `RATE` | 700 | requests/s per loadgen container. Each request issues about 1.5 SQL statements, so 700 is about 1,050 statements/s |
| `RAMP` | 20 | seconds to reach the full rate |
| `WRITE_PCT` | 10 | percent of requests that write |
| `SKEW` | 1.05 | how hot the hot set is (Zipf exponent). Higher means more cache hits |
| `VERIFY_RATE` | 4 | consistency checks per second (0 turns them off) |
| `DURATION` | 0 | seconds to run (0 = until stopped) |
| `API_REPLICAS` | 4 | API containers; each holds `APP_POOL_MAX` (12) database connections |

More load: `RATE=1500 docker compose -f docker-compose.app.yml --profile load up loadgen`, or run several generators
with `up --scale loadgen=2`. Smaller or bigger data: `seed --reset --scale 0.2` / `--scale 4`.
Watch `dropped` and the "API connection pool: waiting" panel to see where the system saturates.

## The data (schema `shop`)

| Table | Rows at scale 1 | Notes |
|---|---|---|
| `categories` | 40 | tiny, read on every page |
| `customers` | 25,000 | |
| `products` | 10,000 | changes only on a price edit (`version` is bumped each time) |
| `inventory` | 10,000 | **stock lives here**, not in `products`, so order traffic does not touch catalog rows |
| `orders` / `order_items` | 120,000 / 300,000 | |
| `inventory_movements` | 40,000 + every order | append-only audit log |

Splitting stock out of `products` is deliberate. Orders write `inventory` constantly, but product pages read
`products`, so catalog caching has something stable to hold on to, and a price edit is a clear invalidation target.

## What the application sends to Heimdall

Nothing in the app is Heimdall-specific: no hints, no special comments. All statements are parameterised and use
schema-qualified names (`shop.products`). Autocommit reads are single statements; writes that need atomicity use explicit
transactions (`BEGIN ... COMMIT`).

| Request (share of traffic) | Statements | Good fit for |
|---|---|---|
| `GET /products/{id}` (28%, Zipf-hot) | `product_get`: products join categories | **cache** (invalidated by price edits) |
| `GET /categories` (7%) | `categories_list` | **cache**, almost never changes |
| `GET /products?category_id=` (10%), `/products/search?q=` (7%) | `product_list`, `product_search` | **cache** (repeated parameters) |
| `GET /reports/top-products`, `/reports/categories` (6%) | aggregates over `order_items` | **cache**: the slowest statements in the mix |
| `GET /products/{id}/availability` (8%) | `availability_get` on `inventory` | reader, short or no cache: changes with every order |
| `GET /products/{id}/page` (9%) | `product_get` + `availability_get` | two tables with different change rates |
| `GET /customers/{id}` (4%), `/customers/{id}/orders` (6%), `/orders/{id}` (5%) | customer, order and item reads | reader, but sensitive to **read-after-write** |
| `POST /orders` (4%) | 1 lookup + 1 order + per line (item, stock decrement, movement) + customer touch, in **one transaction** | writer |
| `POST /orders/{id}/pay` (2.5%), `/cancel` (0.5%) | status update (+ restock in a transaction) | writer |
| `PUT /products/{id}/price` (0.7%) | `product_price_update` | writer; **must invalidate** `product_get` and the lists |
| `POST /products/{id}/restock` (1.2%), customer writes (1.1%) | | writer |

`GET /whoami` returns which database node answered (`server`, `replica`): a quick way to see the routing:
`curl -s http://127.0.0.1:8000/whoami`.

I have **not** configured any Heimdall rules. Baseline measured on this lab with no rules at all: about 1,100 statements/s,
all of them on the writer, readers at 0, cache at 0, no errors, no stale reads. The expected steps are:
read/write split rules first (readers should start taking the SELECTs), then caching rules on the "good fit for cache" rows
above, then watch the consistency panel.

## The consistency verifiers

Four checks per second run alongside the load, on hot products and real customers:

| Check | What it does | A violation means |
|---|---|---|
| `product_after_price_change` | read a hot product (so it is cached), edit its price, read it again immediately | a cached copy was **not invalidated** (the old `version` came back) |
| `order_visible_after_create` | create an order, fetch it right away | the read went to a **replica that had not received the row yet** |
| `order_status_after_pay` | pay the order, fetch it | a stale replica or a stale cached order |
| `customer_orders_after_pay` | list the customer's orders | same, through a list query |

A stale product read is retried after 1 second. `healed` means a TTL expired or the replica caught up;
`still_stale` means the entry was never invalidated. Healed-but-stale is how a TTL-only cache looks, and it is worth
knowing the difference between that and true invalidation.

## Experiments worth running

1. **No rules (baseline).** Everything on the writer, `stale=0`.
2. **Read/write split only.** The "Statements / s per backend" panel should show readers busy. If the
   `order_*` checks start failing, readers lag behind the writer and the split needs a lag limit or a stickiness rule.
3. **Add caching.** `Cache hits / s` rises, p95 for `product_get` falls. If `product_after_price_change` fails,
   invalidation is not wired to `shop.products` writes.
4. **Skew.** `SKEW=1.4` makes a smaller hot set (higher hit ratio); `SKEW=0.5` is nearly uniform (low hit ratio).
5. **Write ratio.** `WRITE_PCT=30` shows how invalidation traffic eats into the cache benefit.
6. **Failover under load.** Keep the generator running and `aws rds failover-db-cluster`. Errors should be brief and the
   pool should recover (the API returns 503 while the database is unavailable).

## Notes

- **Driver.** The API uses psycopg 3. I tested `asyncpg` against this lab's Heimdall and it does not work (Heimdall closes the connection
  during asyncpg's startup), so do not swap it in. psycopg 3, including server-side prepared statements (`DB_PREPARE`), does.
- **Credentials.** The compose file uses the lab defaults (`hdadmin` / `appdb`) through `APP_DB_*` variables, which are not
  stored in Secrets Manager. Fine for the lab, not for anything else.
- **Reset.** `seed --reset` drops and rebuilds the `shop` schema only; the rest of `appdb` is untouched.
