-- E-commerce schema. Every table is schema-qualified in the app's SQL (shop.*) so Heimdall
-- sees the same table names in every statement.
--
-- Design note: the frequently written value (stock) lives in its own table, away from the
-- catalog. Orders hammer shop.inventory all day, but product pages read shop.products, which
-- only changes when a price is edited. That keeps catalog reads cacheable while writes are
-- constant, and it gives price edits a clear invalidation target.
create schema if not exists shop;

create table shop.categories (
    id    int  primary key,
    name  text not null,
    slug  text not null unique
);

create table shop.customers (
    id            bigserial primary key,
    email         text        not null unique,
    name          text        not null,
    tier          text        not null default 'standard',
    created_at    timestamptz not null default now(),
    last_order_at timestamptz
);

create table shop.products (
    id           bigserial primary key,
    category_id  int         not null references shop.categories (id),
    sku          text        not null unique,
    name         text        not null,
    description  text,
    price_cents  int         not null,
    active       boolean     not null default true,
    version      int         not null default 1,      -- bumped on every edit; used to detect stale cache reads
    updated_at   timestamptz not null default now()
);
create index products_category_price on shop.products (category_id, price_cents, id);
create index products_name_prefix    on shop.products (name text_pattern_ops);

create table shop.inventory (
    product_id  bigint      primary key references shop.products (id),
    stock       int         not null,
    updated_at  timestamptz not null default now()
);

create table shop.orders (
    id           bigserial   primary key,
    customer_id  bigint      not null references shop.customers (id),
    status       text        not null,                 -- PENDING, PAID, SHIPPED, DELIVERED, CANCELLED
    total_cents  bigint      not null,
    created_at   timestamptz not null default now(),
    updated_at   timestamptz not null default now()
);
create index orders_customer_created on shop.orders (customer_id, created_at desc);

create table shop.order_items (
    order_id         bigint   not null references shop.orders (id),
    line_no          smallint not null,
    product_id       bigint   not null references shop.products (id),
    qty              int      not null,
    unit_price_cents int      not null,
    primary key (order_id, line_no)
);
create index order_items_product on shop.order_items (product_id);

create table shop.inventory_movements (
    id          bigserial   primary key,
    product_id  bigint      not null,
    delta       int         not null,
    reason      text        not null,
    order_id    bigint,
    created_at  timestamptz not null default now()
);
create index movements_product on shop.inventory_movements (product_id, created_at desc);
