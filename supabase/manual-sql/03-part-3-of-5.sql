-- Store backend - SQL part 3 of 5. Run the parts in order, each one once.
-- Contains 4 migrations: 20261023100000 .. 20261028090100

-- ===== 20261023100000_homepage_feature_blocks.sql =====
-- Four "feature block" sections for the home page: a label, big heading, paragraph, button and picture side by side
-- (picture left or right), optionally followed by a product row. Each block can pull its content from a blog post
-- (picked in the admin) or be written directly. They are listed in Admin -> Website -> Homepage like every other
-- section, so they can be reordered, hidden and edited; with no content they render nothing. Safe to re-run.

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_row record;
begin
  select id into v_page_id from public.cms_pages where slug = 'homepage';
  if v_page_id is null then
    raise exception 'homepage page missing';
  end if;

  for v_row in
    select * from (values
      ('feature-block-1', 'feature-block', 47),
      ('feature-block-2', 'feature-block', 65),
      ('feature-block-3', 'feature-block', 85),
      ('feature-block-4', 'feature-block', 98)
    ) as t(section_key, section_type, display_order)
  loop
    continue when exists (select 1 from public.cms_sections where page_id = v_page_id and section_key = v_row.section_key);
    insert into public.cms_sections (page_id, section_key, section_type, is_required)
      values (v_page_id, v_row.section_key, v_row.section_type, false)
      returning id into v_section_id;
    insert into public.cms_section_drafts (section_id, display_order, content) values (v_section_id, v_row.display_order, '{}'::jsonb);
    insert into public.cms_section_published (section_id, display_order, content) values (v_section_id, v_row.display_order, '{}'::jsonb);
  end loop;
end $$;

-- ===== 20261025100000_product_review_stats.sql =====
-- Average rating + number of approved reviews for many products in ONE call, so product cards (shop grid, home rails,
-- deals, car pages, related products...) can show real review stars instead of "No Reviews". Before this, only the product
-- page read the reviews, so every card said "No Reviews".
--
-- SECURITY INVOKER on purpose: it runs as the caller, so row-level security still applies (the public can only ever see
-- approved reviews). Backed by product_reviews_template_status_idx (odoo_template_id, status). The id list is capped so one
-- call can never aggregate an unbounded set. Safe to re-run.

create or replace function public.product_review_stats(p_ids integer[])
returns table (odoo_template_id integer, review_count integer, average numeric)
language sql
stable
security invoker
set search_path to ''
as $$
  select r.odoo_template_id, count(*)::integer, round(avg(r.rating)::numeric, 2)
  from public.product_reviews r
  where r.status = 'approved'
    and cardinality(p_ids) <= 200
    and r.odoo_template_id = any (p_ids)
  group by r.odoo_template_id
$$;

revoke execute on function public.product_review_stats(integer[]) from public;
grant execute on function public.product_review_stats(integer[]) to anon, authenticated;

-- ===== 20261028090000_dealer_portal_foundation.sql =====
-- Dealer portal (B2B) — Phase 1 foundation. See Documentations MD/dealer-portal.md.
--
-- Every table here is reachable ONLY through the `admin-dealers` / `dealer-portal` Edge Functions
-- (service-role client). RLS is enabled with NO policies for anon/authenticated, and table
-- privileges are revoked as well, so a consumer or dealer JWT can never read or write these tables
-- directly — the dealer identity always comes from `dealer_users`, never from a request parameter.
-- Purely additive: no existing table, function or policy is touched.

create extension if not exists btree_gist with schema extensions;

create table public.dealers (
  id uuid primary key default gen_random_uuid(),
  dealer_code text not null unique,
  legal_name text not null,
  display_name text not null,
  contact_name text,
  contact_email text not null,
  contact_phone text,
  gstin text,
  billing_address jsonb not null default '{}'::jsonb,
  shipping_address jsonb not null default '{}'::jsonb,
  currency text not null default 'INR' check (currency = 'INR'),
  status text not null default 'draft' check (status in ('draft', 'invited', 'active', 'suspended', 'archived')),
  linked_odoo_partner_id integer,
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index dealers_status_idx on public.dealers (status);

create table public.dealer_users (
  id uuid primary key default gen_random_uuid(),
  dealer_id uuid not null references public.dealers (id) on delete cascade,
  -- one dealer per auth user in v1 (unique); the table shape allows several users per dealer later.
  auth_user_id uuid not null unique references auth.users (id) on delete cascade,
  email text not null,
  role text not null default 'owner' check (role in ('owner')),
  status text not null default 'invited' check (status in ('invited', 'active', 'disabled')),
  invited_at timestamptz not null default now(),
  last_login_at timestamptz
);
create index dealer_users_dealer_idx on public.dealer_users (dealer_id);

create table public.dealer_branding (
  dealer_id uuid primary key references public.dealers (id) on delete cascade,
  logo_path text,
  cover_path text,
  accent_color text not null default '#10148F' check (accent_color ~ '^#[0-9A-Fa-f]{6}$'),
  tagline text,
  welcome_text text,
  -- Dealers never see public comparison prices unless an admin opts in (spec §7).
  show_public_price boolean not null default false,
  updated_at timestamptz not null default now()
);

-- Entitlement ("may this dealer see/buy this exact variant?") — default deny: no row = invisible.
create table public.dealer_product_access (
  id uuid primary key default gen_random_uuid(),
  dealer_id uuid not null references public.dealers (id) on delete cascade,
  odoo_template_id integer not null,
  odoo_variant_id integer not null,
  sku text,
  product_name text not null,
  is_visible boolean not null default true,
  is_orderable boolean not null default true,
  minimum_quantity integer not null default 1 check (minimum_quantity >= 1),
  quantity_multiple integer not null default 1 check (quantity_multiple >= 1),
  featured_rank integer,
  updated_by uuid references auth.users (id) on delete set null,
  updated_at timestamptz not null default now(),
  unique (dealer_id, odoo_variant_id)
);
create index dealer_product_access_dealer_idx on public.dealer_product_access (dealer_id);

-- Negotiated price ("what does this dealer pay?") — deliberately separate from entitlement.
-- Money is integer paise. Overlapping ACTIVE windows for one dealer+variant are rejected by the
-- exclusion constraint below (spec §7: reject conflicts in v1).
create table public.dealer_price_rules (
  id uuid primary key default gen_random_uuid(),
  dealer_id uuid not null references public.dealers (id) on delete cascade,
  odoo_variant_id integer not null,
  unit_price_paise bigint not null check (unit_price_paise > 0),
  currency text not null default 'INR' check (currency = 'INR'),
  tax_basis text not null default 'exclusive' check (tax_basis in ('exclusive', 'inclusive')),
  starts_at timestamptz,
  ends_at timestamptz,
  status text not null default 'draft' check (status in ('draft', 'active', 'expired')),
  deal_note text,
  version integer not null default 1,
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (ends_at is null or starts_at is null or ends_at > starts_at),
  constraint dealer_price_rules_no_overlap exclude using gist (
    dealer_id with =,
    odoo_variant_id with =,
    tstzrange(coalesce(starts_at, '-infinity'::timestamptz), coalesce(ends_at, 'infinity'::timestamptz)) with &&
  ) where (status = 'active')
);
create index dealer_price_rules_lookup_idx on public.dealer_price_rules (dealer_id, odoo_variant_id, status);

-- Append-only audit trail (spec FR-12). Never stores passwords, tokens or payment details.
create table public.dealer_audit_log (
  id bigint generated always as identity primary key,
  dealer_id uuid references public.dealers (id) on delete set null,
  actor_type text not null check (actor_type in ('admin', 'dealer', 'system')),
  actor_id uuid,
  event_type text not null,
  entity text,
  entity_id text,
  old_value jsonb,
  new_value jsonb,
  request_id text,
  created_at timestamptz not null default now()
);
create index dealer_audit_log_dealer_idx on public.dealer_audit_log (dealer_id, created_at desc);

create or replace function public.dealer_audit_log_immutable()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'dealer_audit_log is append-only';
end;
$$;

create trigger dealer_audit_log_no_update
  before update or delete on public.dealer_audit_log
  for each row execute function public.dealer_audit_log_immutable();

-- Atomically applies a publish plan computed (and unit-tested) in TypeScript
-- (_shared/dealer/pricing.ts planPublish): expire the superseded active rules, activate the drafts.
-- The exclusion constraint above is the final backstop against any overlap the planner missed.
create or replace function public.dealer_apply_price_plan(p_dealer_id uuid, p_plan jsonb)
returns void
language plpgsql
set search_path = ''
as $$
declare
  r jsonb;
  plan_at timestamptz := (p_plan ->> 'at')::timestamptz;
begin
  update public.dealer_price_rules
     set status = 'expired', ends_at = plan_at, updated_at = now(), version = version + 1
   where dealer_id = p_dealer_id
     and status = 'active'
     and id in (select (jsonb_array_elements_text(p_plan -> 'expireIds'))::uuid);

  for r in select * from jsonb_array_elements(coalesce(p_plan -> 'activate', '[]'::jsonb)) loop
    update public.dealer_price_rules
       set status = 'active',
           starts_at = nullif(r ->> 'startsAt', '')::timestamptz,
           ends_at = nullif(r ->> 'endsAt', '')::timestamptz,
           updated_at = now(),
           version = version + 1
     where id = (r ->> 'id')::uuid and dealer_id = p_dealer_id and status = 'draft';
  end loop;
end;
$$;

revoke execute on function public.dealer_apply_price_plan(uuid, jsonb) from public, anon, authenticated;
revoke execute on function public.dealer_audit_log_immutable() from public, anon, authenticated;

alter table public.dealers enable row level security;
alter table public.dealer_users enable row level security;
alter table public.dealer_branding enable row level security;
alter table public.dealer_product_access enable row level security;
alter table public.dealer_price_rules enable row level security;
alter table public.dealer_audit_log enable row level security;

revoke all on public.dealers, public.dealer_users, public.dealer_branding, public.dealer_product_access,
  public.dealer_price_rules, public.dealer_audit_log from anon, authenticated;

-- ===== 20261028090100_dealer_portal_purchase.sql =====
-- Dealer portal (B2B) — Phase 2 purchase workflow: carts, orders, order-line price snapshots.
-- Same access model as 20261028090000_dealer_portal_foundation.sql: service-role Edge Functions
-- only (RLS on, no policies, privileges revoked). Additive.

create table public.dealer_cart_items (
  id uuid primary key default gen_random_uuid(),
  dealer_id uuid not null references public.dealers (id) on delete cascade,
  odoo_variant_id integer not null,
  quantity integer not null check (quantity >= 1),
  -- The unit price (paise) the dealer last SAW for this line. If the server's current price
  -- differs, the UI shows old -> new and requires acknowledgment before an order can be placed.
  quoted_price_paise bigint,
  updated_at timestamptz not null default now(),
  unique (dealer_id, odoo_variant_id)
);

create sequence public.dealer_order_number_seq start 1000;

create table public.dealer_orders (
  id uuid primary key default gen_random_uuid(),
  dealer_id uuid not null references public.dealers (id) on delete restrict,
  order_number text not null unique default ('DLR-' || lpad(nextval('public.dealer_order_number_seq')::text, 6, '0')),
  idempotency_key text not null,
  -- pending_sync: stored in Delite, Odoo quotation not created yet (retryable).
  -- quotation/confirmed/completed/cancelled: mirrored from the authoritative Odoo sale.order state.
  status text not null default 'pending_sync' check (status in ('pending_sync', 'quotation', 'confirmed', 'completed', 'cancelled')),
  odoo_sale_order_id integer,
  odoo_order_name text,
  currency text not null default 'INR',
  subtotal_paise bigint not null,
  tax_paise bigint not null,
  shipping_paise bigint not null default 0,
  total_paise bigint not null,
  shipping_address jsonb not null default '{}'::jsonb,
  po_reference text,
  notes text,
  quote_fingerprint text,
  placed_by uuid references auth.users (id) on delete set null,
  retry_count integer not null default 0,
  last_sync_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- A double-click / back-button retry can never create a second order.
  unique (dealer_id, idempotency_key)
);
create index dealer_orders_dealer_idx on public.dealer_orders (dealer_id, created_at desc);
create index dealer_orders_status_idx on public.dealer_orders (status);

-- Immutable price snapshot per line — later admin price edits never touch these rows.
create table public.dealer_order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.dealer_orders (id) on delete cascade,
  odoo_template_id integer not null,
  odoo_variant_id integer not null,
  sku text,
  product_name text not null,
  quantity integer not null check (quantity >= 1),
  unit_price_paise bigint not null,
  tax_basis text not null check (tax_basis in ('exclusive', 'inclusive')),
  subtotal_paise bigint not null,
  tax_paise bigint not null,
  line_total_paise bigint not null,
  price_rule_id uuid,
  price_rule_version integer
);
create index dealer_order_items_order_idx on public.dealer_order_items (order_id);

-- Atomic order + line-snapshot insert, idempotent on (dealer_id, idempotency_key): a duplicate
-- submit returns the ORIGINAL order with created=false instead of ever creating a second one.
create or replace function public.dealer_insert_order(p_order jsonb, p_items jsonb)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  existing public.dealer_orders;
  inserted public.dealer_orders;
begin
  select * into existing from public.dealer_orders
   where dealer_id = (p_order ->> 'dealer_id')::uuid and idempotency_key = p_order ->> 'idempotency_key';
  if found then
    return jsonb_build_object('created', false, 'order', to_jsonb(existing));
  end if;

  begin
    insert into public.dealer_orders (
      dealer_id, idempotency_key, status, currency, subtotal_paise, tax_paise, shipping_paise, total_paise,
      shipping_address, po_reference, notes, quote_fingerprint, placed_by, retry_count
    ) values (
      (p_order ->> 'dealer_id')::uuid, p_order ->> 'idempotency_key', 'pending_sync', 'INR',
      (p_order ->> 'subtotal_paise')::bigint, (p_order ->> 'tax_paise')::bigint,
      coalesce((p_order ->> 'shipping_paise')::bigint, 0), (p_order ->> 'total_paise')::bigint,
      coalesce(p_order -> 'shipping_address', '{}'::jsonb), nullif(p_order ->> 'po_reference', ''),
      nullif(p_order ->> 'notes', ''), p_order ->> 'quote_fingerprint', nullif(p_order ->> 'placed_by', '')::uuid, 0
    ) returning * into inserted;
  exception when unique_violation then
    select * into existing from public.dealer_orders
     where dealer_id = (p_order ->> 'dealer_id')::uuid and idempotency_key = p_order ->> 'idempotency_key';
    return jsonb_build_object('created', false, 'order', to_jsonb(existing));
  end;

  insert into public.dealer_order_items (
    order_id, odoo_template_id, odoo_variant_id, sku, product_name, quantity, unit_price_paise,
    tax_basis, subtotal_paise, tax_paise, line_total_paise, price_rule_id, price_rule_version
  )
  select inserted.id, x.odoo_template_id, x.odoo_variant_id, x.sku, x.product_name, x.quantity,
         x.unit_price_paise, x.tax_basis, x.subtotal_paise, x.tax_paise, x.line_total_paise,
         x.price_rule_id, x.price_rule_version
    from jsonb_to_recordset(p_items) as x(
      odoo_template_id integer, odoo_variant_id integer, sku text, product_name text, quantity integer,
      unit_price_paise bigint, tax_basis text, subtotal_paise bigint, tax_paise bigint,
      line_total_paise bigint, price_rule_id uuid, price_rule_version integer
    );

  return jsonb_build_object('created', true, 'order', to_jsonb(inserted));
end;
$$;

revoke execute on function public.dealer_insert_order(jsonb, jsonb) from public, anon, authenticated;

alter table public.dealer_cart_items enable row level security;
alter table public.dealer_orders enable row level security;
alter table public.dealer_order_items enable row level security;

revoke all on public.dealer_cart_items, public.dealer_orders, public.dealer_order_items from anon, authenticated;
revoke all on sequence public.dealer_order_number_seq from anon, authenticated;

