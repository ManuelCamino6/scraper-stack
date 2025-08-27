/* ============================================================
   ROLES Y PERMISOS BÁSICOS PARA POSTGREST
   ============================================================ */

-- Rol anónimo de PostgREST (no login)
do $$ begin
  create role web_anon nologin;
exception when duplicate_object then null; end $$;

-- Permitir uso del esquema público
grant usage on schema public to web_anon;

/* (Opcional, recomendado) Dar permisos por defecto a futuro:
   Debe ejecutarlo el dueño de los objetos (p.ej. postgres)
*/
alter default privileges in schema public
  grant select, insert, update on tables to web_anon;

alter default privileges in schema public
  grant usage, select on sequences to web_anon;


/* ============================================================
   ENTIDADES BÁSICAS: SELLERS Y SEEDS
   ============================================================ */

-- Catálogo de vendedores / sitios a scrapear
create table if not exists sellers (
  id         serial primary key,
  code       text unique not null,            -- identificador corto (ej: 'fravega')
  name       text not null,                   -- nombre legible
  platform   text,                            -- vtex|shopify|magento|custom
  config     jsonb default '{}'::jsonb,       -- rate limits, headers, etc
  is_active  boolean default true
);

-- URLs semilla por seller (categoría/búsqueda/sitemap)
create table if not exists seller_seeds (
  id         serial primary key,
  seller_id  int not null references sellers(id) on delete cascade,
  seed_url   text not null,
  kind       text default 'category',         -- category|search|sitemap
  is_active  boolean default true
);

-- Índices útiles
create index if not exists idx_seeds_seller on seller_seeds(seller_id);


/* ============================================================
   RUNS Y EVENTOS (AUDITORÍA / OBSERVABILIDAD)
   ============================================================ */

-- Ejecuciones de scraping por seller
create table if not exists scrap_runs (
  id          bigserial primary key,
  seller_id   int not null references sellers(id),
  started_at  timestamptz default now(),
  finished_at timestamptz,
  status      text default 'running',         -- running|ok|error|partial
  stats       jsonb default '{}'::jsonb,      -- contadores/tiempos a gusto
  error       text
);

create index if not exists idx_runs_seller_started
  on scrap_runs(seller_id, started_at desc);

-- Eventos/Logs asociados a un run
create table if not exists scrap_events (
  id      bigserial primary key,
  run_id  bigint not null references scrap_runs(id) on delete cascade,
  ts      timestamptz default now(),
  level   text,                                -- info|warn|error
  message text,
  ctx     jsonb
);

create index if not exists idx_events_run_ts on scrap_events(run_id, ts);


/* ============================================================
   PRODUCTO CANÓNICO (si lo usás) Y OFFERS POR SELLER
   ============================================================ */

-- (Opcional) Catálogo canónico si unificás SKUs
create table if not exists products (
  id           bigserial primary key,
  canonical_sku text,                         -- tu SKU unificado (si aplica)
  title        text,
  brand        text,
  model        text,
  attributes   jsonb,
  images       jsonb,
  created_at   timestamptz default now(),
  updated_at   timestamptz default now()
);

-- Ofertas por seller (una fila por seller_sku)
create table if not exists offers (
  id           bigserial primary key,
  product_key  text,                           -- hash/gtin/modelo si lo tenés
  seller_id    int not null references sellers(id),
  seller_sku   text not null,                  -- SKU del seller (obligatorio)
  url          text,
  price_list   numeric check (price_list >= 0),
  price_base   numeric check (price_base >= 0),
  stock        int check (stock is null or stock >= 0),
  -- Puedes mantener RAWs si te sirven para reprocesar:
  shipping     jsonb,                          -- crudo (si querés)
  payments     jsonb,                          -- crudo (si querés)
  raw          jsonb,
  last_seen    timestamptz default now(),      -- última vez observado
  hash         text,                           -- hash del “bloque relevante”
  unique (seller_id, seller_sku)
);

-- Índices de apoyo para consultas/limpiezas
create index if not exists idx_offers_seller      on offers(seller_id);
create index if not exists idx_offers_last_seen   on offers(last_seen);
create index if not exists idx_offers_hash        on offers(hash);
create index if not exists idx_offers_url         on offers(url);

/* (Opcional) Campos canónicos de envío si querés consultas simples:
alter table offers
  add column if not exists has_free_shipping boolean,
  add column if not exists shipping_cost numeric check (shipping_cost >= 0),
  add column if not exists eta_days int check (eta_days is null or eta_days >= 0);
create index if not exists idx_offers_has_free on offers(has_free_shipping);
*/


/* ============================================================
   HISTORIAL DE OFFERS (NORMALIZADO Y SEGURO)
   ------------------------------------------------------------
   Evitamos usar LIKE INCLUDING ALL porque replicaría el PK y
   constraints tal cual, causando conflictos con múltiples snapshots.
   Guardamos un snapshot “plano” y referenciamos a offers.id
   ============================================================ */

create table if not exists offers_history (
  history_id   bigserial primary key,
  offer_id     bigint not null references offers(id) on delete cascade,
  changed_at   timestamptz default now(),
  -- snapshot de campos relevantes (ajustá a gusto):
  product_key  text,
  seller_id    int,
  seller_sku   text,
  url          text,
  price_list   numeric,
  price_base   numeric,
  stock        int,
  shipping     jsonb,
  payments     jsonb,
  raw          jsonb,
  last_seen    timestamptz,
  hash         text
);

create index if not exists idx_offers_hist_offer on offers_history(offer_id, changed_at desc);


/* ============================================================
   TRIGGERS: UPDATED_AT Y TRACKING DE CAMBIOS
   ============================================================ */

-- Trigger genérico para updated_at (products/offers)
create or replace function set_updated_at()
returns trigger as $$
begin
  new.updated_at := now();
  return new;
end; $$ language plpgsql;

drop trigger if exists trg_products_updated_at on products;
create trigger trg_products_updated_at
before update on products
for each row execute function set_updated_at();

-- (Si querés también en offers; descomentá si agregás updated_at allí)
-- alter table offers add column if not exists updated_at timestamptz;
-- drop trigger if exists trg_offers_updated_at on offers;
-- create trigger trg_offers_updated_at
-- before update on offers
-- for each row execute function set_updated_at();


-- Tracking de cambios en offers -> snapshot a offers_history
create or replace function track_offer_changes()
returns trigger as $$
begin
  if tg_op = 'UPDATE' then
    -- Solo loguea si cambian campos claves (ajustá según tu interés)
    if (old.price_base, old.price_list, old.stock, old.hash)
       is distinct from
       (new.price_base, new.price_list, new.stock, new.hash) then

      insert into offers_history(
        offer_id, product_key, seller_id, seller_sku, url,
        price_list, price_base, stock, shipping, payments, raw,
        last_seen, hash
      ) values (
        old.id, old.product_key, old.seller_id, old.seller_sku, old.url,
        old.price_list, old.price_base, old.stock, old.shipping, old.payments, old.raw,
        old.last_seen, old.hash
      );
    end if;
  end if;
  return new;
end; $$ language plpgsql;

drop trigger if exists trg_offers_hist on offers;
create trigger trg_offers_hist
after update on offers
for each row execute function track_offer_changes();


/* ============================================================
   PAYMENTS NORMALIZADO + HISTORIAL
   ============================================================ */

create table if not exists offer_payments (
  id            bigserial primary key,
  offer_id      bigint not null references offers(id) on delete cascade,
  bank          text,                       -- issuer (e.g., 'Banco X')
  acquirer      text,                       -- e.g., 'MercadoPago'
  installments  smallint not null check (installments > 0),
  factor        numeric  not null check (factor > 0),  -- multiplicador total
  eff_rate      numeric,                    -- opcional: TEA/TNA
  last_seen     timestamptz default now(),
  unique (offer_id, bank, acquirer, installments)
);

create index if not exists idx_offer_payments_offer on offer_payments(offer_id);
create index if not exists idx_offer_payments_bank  on offer_payments(bank);
create index if not exists idx_offer_payments_inst  on offer_payments(installments);

-- Historial de payments (snapshot del registro anterior)
create table if not exists offer_payments_history (
  history_id    bigserial primary key,
  payment_id    bigint not null references offer_payments(id) on delete cascade,
  changed_at    timestamptz default now(),
  offer_id      bigint,
  bank          text,
  acquirer      text,
  installments  smallint,
  factor        numeric,
  eff_rate      numeric,
  last_seen     timestamptz
);

create or replace function track_offer_payments_changes()
returns trigger as $$
begin
  if tg_op = 'UPDATE' then
    if (old.factor, old.eff_rate) is distinct from (new.factor, new.eff_rate) then
      insert into offer_payments_history(
        payment_id, offer_id, bank, acquirer, installments, factor, eff_rate, last_seen
      ) values (
        old.id, old.offer_id, old.bank, old.acquirer, old.installments, old.factor, old.eff_rate, old.last_seen
      );
    end if;
  end if;
  return new;
end; $$ language plpgsql;

drop trigger if exists trg_offer_payments_hist on offer_payments;
create trigger trg_offer_payments_hist
after update on offer_payments
for each row execute function track_offer_payments_changes();


/* ============================================================
   SHIPPING QUOTES (si cotizás por CP / método)
   ============================================================ */

create table if not exists offer_shipping_quotes (
  id            bigserial primary key,
  offer_id      bigint not null references offers(id) on delete cascade,
  postal_code   text,
  region        text,                         -- ej: 'AR-C' (CABA)
  method        text,                         -- standard|express|...
  carrier       text,                         -- Correo Argentino|...
  cost          numeric check (cost is null or cost >= 0),
  eta_min_days  int check (eta_min_days is null or eta_min_days >= 0),
  eta_max_days  int check (
                  eta_max_days is null or
                  (eta_min_days is null and eta_max_days >= 0) or
                  (eta_min_days is not null and eta_max_days >= eta_min_days)
                ),
  last_seen     timestamptz default now()
);

create index if not exists idx_ship_offer on offer_shipping_quotes(offer_id);
create index if not exists idx_ship_cp    on offer_shipping_quotes(postal_code);


/* ============================================================
   IMÁGENES (si necesitás metadatos/dedup/orden)
   ============================================================ */

create table if not exists offer_images (
  id         bigserial primary key,
  offer_id   bigint not null references offers(id) on delete cascade,
  url        text not null,
  position   int default 0,
  hash       text,                               -- md5/sha1 del binario (opcional)
  width      int,
  height     int,
  last_seen  timestamptz default now(),
  unique (offer_id, url)
);

create index if not exists idx_offer_images_offer on offer_images(offer_id);


/* ============================================================
   PERMISOS DE LECTURA/ESCRITURA PARA POSTGREST
   (incluye tablas nuevas)
   ============================================================ */

grant select, insert, update on
  sellers, seller_seeds, scrap_runs, scrap_events,
  products, offers, offers_history,
  offer_payments, offer_payments_history,
  offer_shipping_quotes, offer_images
to web_anon;

grant usage, select on all sequences in schema public to web_anon;