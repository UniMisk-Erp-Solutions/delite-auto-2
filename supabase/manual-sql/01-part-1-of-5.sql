-- Store backend - SQL part 1 of 5. Run the parts in order, each one once.
-- Contains 18 migrations: 20260917100817 .. 20260921100200

-- ===== 20260917100817_create_profiles.sql =====
-- profiles: one row per auth.users row, auto-created via a trigger. is_admin gates access to the
-- Delite admin panel — never settable by the user themselves (see the prevent-self-promotion
-- trigger below). See Documentations MD/delite-accounts-orders-reviews-admin.md.

create schema if not exists private;
comment on schema private is 'Internal helper functions (SECURITY DEFINER) not exposed via the API — see supabase-postgres-best-practices RLS guidance.';

create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  full_name text,
  phone text,
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);

alter table public.profiles enable row level security;

-- SECURITY DEFINER so it can read profiles without recursing through the RLS policies defined
-- below (a policy on `profiles` that queried `profiles` directly under RLS would deadlock/recurse).
-- Kept in the `private` schema and not granted to `anon` — only `authenticated` callers (via a
-- policy) can invoke it, and it always re-checks the CALLING user's own id internally.
create or replace function private.is_admin()
returns boolean
language sql
security definer
set search_path = ''
stable
as $$
  select coalesce(
    (select p.is_admin from public.profiles p where p.id = (select auth.uid())),
    false
  );
$$;

revoke execute on function private.is_admin() from public, anon;
grant execute on function private.is_admin() to authenticated;

create policy "profiles_select_own"
  on public.profiles for select
  to authenticated
  using ((select auth.uid()) = id);

create policy "profiles_select_admin"
  on public.profiles for select
  to authenticated
  using ((select private.is_admin()));

create policy "profiles_update_own"
  on public.profiles for update
  to authenticated
  using ((select auth.uid()) = id)
  with check ((select auth.uid()) = id);

-- A non-admin can update their own row (full_name/phone), but never their own is_admin flag —
-- this trigger silently resets it back to the pre-update value unless the ACTING session is
-- already an admin (checked server-side via private.is_admin(), never trusted from the payload).
create or replace function private.prevent_self_admin_promotion()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_admin() then
    new.is_admin := old.is_admin;
  end if;
  return new;
end;
$$;

create trigger profiles_prevent_self_admin_promotion
  before update on public.profiles
  for each row
  execute function private.prevent_self_admin_promotion();

-- Auto-creates the matching profiles row whenever a new auth.users row is created (Supabase's
-- standard pattern) — the app never has to remember to do this itself after signup.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, full_name)
  values (new.id, new.raw_user_meta_data ->> 'full_name')
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row
  execute function public.handle_new_user();

-- ===== 20260917100819_create_orders.sql =====
-- orders: a thin mirror of real Odoo sale.order records, written ONLY by the create-order Edge
-- Function (service-role key, bypasses RLS entirely) — never directly by a client. Odoo itself
-- remains the system of record for order line items/pricing; this table exists so a signed-in
-- user can see their own order history and an admin can list all orders without an extra live
-- Odoo round trip per page load. See Documentations MD/delite-accounts-orders-reviews-admin.md.

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  odoo_sale_order_id integer,
  odoo_order_name text,
  -- Deliberately stays 'placed' after creation in this phase — syncing real Odoo order status
  -- (paid/shipped/delivered) back into this column needs polling or an Odoo-side webhook, neither
  -- confirmed available on this instance. Documented as a known gap, not silently promised.
  status text not null default 'placed',
  subtotal numeric(12, 2) not null,
  shipping_name text not null,
  shipping_phone text not null,
  shipping_address text not null,
  created_at timestamptz not null default now()
);

create index if not exists orders_user_id_idx on public.orders (user_id);

alter table public.orders enable row level security;

create policy "orders_select_own"
  on public.orders for select
  to authenticated
  using ((select auth.uid()) = user_id);

create policy "orders_select_admin"
  on public.orders for select
  to authenticated
  using ((select private.is_admin()));

-- No INSERT/UPDATE/DELETE policy for any client-facing role at all. The only way a row gets into
-- this table is the create-order Edge Function's service-role client, which bypasses RLS by
-- design — a forged client-side order is impossible by construction, not just discouraged by
-- policy. If a future admin "cancel order" action is added, it belongs in a gated Edge Function
-- too (service-role write), not a direct client UPDATE policy.

-- ===== 20260917100820_create_product_reviews.sql =====
-- product_reviews: real customer reviews against a real Odoo product.template id (never the
-- static placeholder rating/reviewCount previously shown for a handful of mock products only).
-- Moderated: every insert lands as 'pending' (enforced server-side by a trigger, never trusted
-- from the client payload) and only becomes publicly visible once an admin approves it.
-- See Documentations MD/delite-accounts-orders-reviews-admin.md.

create table if not exists public.product_reviews (
  id uuid primary key default gen_random_uuid(),
  odoo_template_id integer not null,
  user_id uuid not null references auth.users (id) on delete cascade,
  rating smallint not null check (rating between 1 and 5),
  title text,
  body text,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_at timestamptz not null default now(),
  constraint product_reviews_one_per_user_per_product unique (odoo_template_id, user_id)
);

-- Backs both the PDP's "approved reviews for this product" query and the admin moderation queue's
-- "pending reviews" query.
create index if not exists product_reviews_template_status_idx
  on public.product_reviews (odoo_template_id, status);

create index if not exists product_reviews_user_id_idx on public.product_reviews (user_id);

alter table public.product_reviews enable row level security;

-- Publicly visible (even signed-out) once approved — a review is storefront content, not private
-- data.
create policy "reviews_select_approved"
  on public.product_reviews for select
  to anon, authenticated
  using (status = 'approved');

-- A user can see their own review regardless of its moderation status (e.g. to see it's still
-- pending).
create policy "reviews_select_own"
  on public.product_reviews for select
  to authenticated
  using ((select auth.uid()) = user_id);

create policy "reviews_select_admin"
  on public.product_reviews for select
  to authenticated
  using ((select private.is_admin()));

create policy "reviews_insert_own"
  on public.product_reviews for insert
  to authenticated
  with check ((select auth.uid()) = user_id);

create policy "reviews_update_admin"
  on public.product_reviews for update
  to authenticated
  using ((select private.is_admin()))
  with check ((select private.is_admin()));

-- Forces every insert to 'pending' regardless of what the client sends in the payload — a client
-- can never self-approve by just including status: 'approved' in the insert.
create or replace function private.force_review_pending_on_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  new.status := 'pending';
  return new;
end;
$$;

create trigger product_reviews_force_pending
  before insert on public.product_reviews
  for each row
  execute function private.force_review_pending_on_insert();

-- ===== 20260917101014_lock_down_trigger_functions.sql =====
-- Security advisor finding (get_advisors, run right after the profiles/orders/product_reviews
-- migrations): public.handle_new_user() is a trigger function, only ever meant to be invoked by
-- the on_auth_user_created trigger — but living in the `public` schema means PostgREST
-- auto-exposes it as a callable RPC endpoint (`/rest/v1/rpc/handle_new_user`) to anon/authenticated
-- by default. A trigger function has no useful standalone behavior when called directly (NEW/OLD
-- aren't set outside a real trigger firing), so this isn't exploitable today, but the advisor is
-- right that it shouldn't be reachable at all. Revoking direct EXECUTE does not affect the
-- trigger itself (trigger firing doesn't go through role-based EXECUTE grants the way an RPC call
-- does).
--
-- public.rls_auto_enable() (the other advisor finding) is a pre-existing, Supabase-platform-
-- managed event trigger function on this project, not something this codebase created — left
-- untouched.

revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- ===== 20260917105551_fix_admin_promotion_trigger.sql =====
-- Real bug, found via live testing (2026-09-17): `private.prevent_self_admin_promotion()`
-- (20260917100817_create_profiles.sql) was meant to stop a REGULAR USER from setting their own
-- `is_admin` via a normal profile update, by resetting it to the old value unless
-- `private.is_admin()` is true for the calling session. But `private.is_admin()` reads
-- `(select auth.uid())`, which is NULL for a service-role connection (no end-user JWT at all) —
-- so the trigger also silently reverted `admin-bootstrap`'s own legitimate service-role upsert,
-- and the very first admin account (created via that function) ended up with `is_admin: false`
-- despite the function reporting success. Fixed by exempting `service_role` explicitly via
-- `auth.role()` (Supabase's standard JWT-role helper) — a service-role write is already fully
-- trusted (it bypasses RLS entirely by design), so this isn't a new privilege, just correcting the
-- trigger to stop blocking a caller it was never meant to restrict in the first place.

create or replace function private.prevent_self_admin_promotion()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.role() = 'service_role' then
    return new;
  end if;
  if not private.is_admin() then
    new.is_admin := old.is_admin;
  end if;
  return new;
end;
$$;

-- ===== 20260917112554_add_admin_roles.sql =====
-- Granular admin roles for the Delite Admin panel (owner/admin/content/merchandising/support/
-- analytics — see Documentations MD/delite-admin.md). Purely additive: the existing
-- `profiles.is_admin` boolean and `private.is_admin()` helper are untouched, so every RLS policy
-- already built on them (orders, product_reviews) and every Edge Function checking them
-- (create-order, admin-odoo-link) keeps working unmodified. `admin_role` is the new, finer-grained
-- signal the admin sidebar/route guards and the new CMS tables use.

create type public.admin_role as enum ('owner', 'admin', 'content', 'merchandising', 'support', 'analytics');

alter table public.profiles add column admin_role public.admin_role;

-- SECURITY DEFINER so it can read profiles without recursing through RLS, same pattern as
-- private.is_admin() (20260917100817_create_profiles.sql).
create or replace function private.has_admin_role(allowed public.admin_role[])
returns boolean
language sql
security definer
set search_path = ''
stable
as $$
  select coalesce(
    (select p.admin_role = any(allowed) from public.profiles p where p.id = (select auth.uid())),
    false
  );
$$;

revoke execute on function private.has_admin_role(public.admin_role[]) from public, anon;
grant execute on function private.has_admin_role(public.admin_role[]) to authenticated;

-- Convenience helper for the frontend to read its own role in one call alongside the rest of
-- `profiles` — no separate function needed, `admin_role` is just a normal selectable column
-- covered by the existing `profiles_select_own`/`profiles_select_admin` policies.

-- Promote the bootstrapped admin account (created via supabase/functions/admin-bootstrap,
-- Documentations MD/delite-accounts-orders-reviews-admin.md) to the top role. Keyed by the
-- already-known user id, not a guessed email — never touches auth.users, only the role column.
update public.profiles set admin_role = 'owner' where id = '99056cf3-b6e8-458d-b03e-83bfd67eaa91';

-- ===== 20260917112634_create_cms_schema.sql =====
-- CMS data architecture (Documentations MD/delite-admin.md). Delite CMS owns HOW the website
-- presents/promotes content — never sellable-item data, which stays Odoo-owned (see
-- Documentations MD/odoo-real-catalog.md). Draft/publish model: cms_section_drafts is what an
-- admin edits live; cms_section_published is only ever written by a publish action (never
-- directly editable) and is what a future storefront-wiring pass would read; cms_publications is
-- the version-identity trail (one row per publish) the spec asks for without a full revision
-- system yet.
--
-- Real section keys/order below were read directly off src/pages/Home.tsx, not invented.

create table public.cms_pages (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique,
  title text not null,
  created_at timestamptz not null default now()
);

create table public.cms_sections (
  id uuid primary key default gen_random_uuid(),
  page_id uuid not null references public.cms_pages (id) on delete cascade,
  section_key text not null,
  section_type text not null,
  is_required boolean not null default false,
  created_at timestamptz not null default now(),
  constraint cms_sections_page_key_unique unique (page_id, section_key)
);

create table public.cms_section_drafts (
  id uuid primary key default gen_random_uuid(),
  section_id uuid not null unique references public.cms_sections (id) on delete cascade,
  content jsonb not null default '{}'::jsonb,
  visible boolean not null default true,
  display_order integer not null,
  updated_at timestamptz not null default now(),
  updated_by uuid references public.profiles (id)
);

create table public.cms_section_published (
  id uuid primary key default gen_random_uuid(),
  section_id uuid not null unique references public.cms_sections (id) on delete cascade,
  content jsonb not null default '{}'::jsonb,
  visible boolean not null default true,
  display_order integer not null,
  published_at timestamptz not null default now(),
  published_by uuid references public.profiles (id)
);

create table public.cms_publications (
  id uuid primary key default gen_random_uuid(),
  page_id uuid not null references public.cms_pages (id) on delete cascade,
  published_at timestamptz not null default now(),
  published_by uuid references public.profiles (id),
  note text
);

create index cms_sections_page_id_idx on public.cms_sections (page_id);
create index cms_publications_page_id_idx on public.cms_publications (page_id, published_at desc);

alter table public.cms_pages enable row level security;
alter table public.cms_sections enable row level security;
alter table public.cms_section_drafts enable row level security;
alter table public.cms_section_published enable row level security;
alter table public.cms_publications enable row level security;

-- Any signed-in admin (whatever their specific role) can read the CMS — harmless, and several
-- roles legitimately need context even where they can't write (e.g. support seeing the current
-- homepage while answering a customer question). No public/anon policy anywhere in this
-- migration: drafts must never be publicly readable (spec: CMS publication security), and nothing
-- public consumes cms_section_published yet either (the live storefront isn't wired to it this
-- pass — see Documentations MD/delite-admin.md, "Known gaps").
create policy "cms_pages_select_admin" on public.cms_pages for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[])));
create policy "cms_sections_select_admin" on public.cms_sections for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[])));
create policy "cms_section_drafts_select_admin" on public.cms_section_drafts for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[])));
create policy "cms_section_published_select_admin" on public.cms_section_published for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[])));
create policy "cms_publications_select_admin" on public.cms_publications for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[])));

-- Structural writes (adding/renaming/removing a section) are owner/admin only — deliberately not
-- opened to 'content', whose job is editing section CONTENT, not the page's structural registry.
create policy "cms_pages_write_owner_admin" on public.cms_pages for all to authenticated
  using ((select private.has_admin_role(array['owner','admin']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner','admin']::public.admin_role[])));
create policy "cms_sections_write_owner_admin" on public.cms_sections for all to authenticated
  using ((select private.has_admin_role(array['owner','admin']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner','admin']::public.admin_role[])));

-- Content writes (draft edits, publish) are owner/admin/content.
create policy "cms_section_drafts_write_content" on public.cms_section_drafts for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])));
create policy "cms_section_published_write_content" on public.cms_section_published for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])));
create policy "cms_publications_write_content" on public.cms_publications for insert to authenticated
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])));

-- Seed: one page (homepage), its 11 real sections (key/order read directly off Home.tsx), and a
-- matching draft + published row per section so the shell has real, non-empty data to render from
-- the moment it ships — never an empty-state-only "foundation."
do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_row record;
begin
  insert into public.cms_pages (slug, title) values ('homepage', 'Homepage') returning id into v_page_id;

  for v_row in
    select * from (values
      ('hero', 'hero', true, 10),
      ('vehicle-shop-split', 'vehicle-shop-split', false, 20),
      ('category-strip', 'category-strip', false, 30),
      ('trending', 'product-rail', false, 40),
      ('perfect-vehicle', 'product-rail', false, 50),
      ('brands', 'brand-grid', false, 60),
      ('top-categories-car', 'product-rail', false, 70),
      ('promo-banners', 'promo-banners', false, 80),
      ('top-categories-bike', 'product-rail', false, 90),
      ('testimonials', 'testimonials', false, 100),
      ('get-in-touch', 'get-in-touch', false, 110)
    ) as t(section_key, section_type, is_required, display_order)
  loop
    insert into public.cms_sections (page_id, section_key, section_type, is_required)
      values (v_page_id, v_row.section_key, v_row.section_type, v_row.is_required)
      returning id into v_section_id;

    insert into public.cms_section_drafts (section_id, display_order, content)
      values (v_section_id, v_row.display_order, '{}'::jsonb);

    insert into public.cms_section_published (section_id, display_order, content)
      values (v_section_id, v_row.display_order, '{}'::jsonb);
  end loop;
end $$;

-- ===== 20260917112736_seed_site_chrome_page.sql =====
-- The announcement bar (Header.tsx) is global site chrome, not a reorderable homepage section —
-- doesn't belong in the 'homepage' page's section list (which is specifically the 11 sections
-- Home.tsx actually renders, in order). Modeled as its own single-section page instead of
-- shoehorning it into homepage's ordering, keeping "page.sections in display order" a true
-- invariant for the homepage editor.

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
begin
  insert into public.cms_pages (slug, title) values ('site-chrome', 'Site-wide') returning id into v_page_id;

  insert into public.cms_sections (page_id, section_key, section_type, is_required)
    values (v_page_id, 'announcement-bar', 'announcement-bar', false)
    returning id into v_section_id;

  insert into public.cms_section_drafts (section_id, display_order, content)
    values (v_section_id, 10, '{}'::jsonb);

  insert into public.cms_section_published (section_id, display_order, content)
    values (v_section_id, 10, '{}'::jsonb);
end $$;

-- ===== 20260917112749_create_media_and_activity_log.sql =====
-- Marketing Media library (Documentations MD/delite-admin.md) — NOT the Odoo product gallery.
-- Storage bucket is public-read (these become plain <img src> URLs, same reasoning already
-- applied to catalog-media's proxy) but admin-write-only. cms_media is the searchable index
-- Storage alone doesn't give you.

insert into storage.buckets (id, name, public)
values ('marketing-media', 'marketing-media', true)
on conflict (id) do nothing;

create policy "marketing_media_read_public" on storage.objects for select
  using (bucket_id = 'marketing-media');

create policy "marketing_media_insert_admin" on storage.objects for insert to authenticated
  with check (
    bucket_id = 'marketing-media'
    and (select private.has_admin_role(array['owner','admin','content']::public.admin_role[]))
  );

create policy "marketing_media_update_admin" on storage.objects for update to authenticated
  using (
    bucket_id = 'marketing-media'
    and (select private.has_admin_role(array['owner','admin','content']::public.admin_role[]))
  );

create policy "marketing_media_delete_admin" on storage.objects for delete to authenticated
  using (
    bucket_id = 'marketing-media'
    and (select private.has_admin_role(array['owner','admin','content']::public.admin_role[]))
  );

create table public.cms_media (
  id uuid primary key default gen_random_uuid(),
  storage_path text not null unique,
  filename text not null,
  mime_type text not null,
  size_bytes bigint not null,
  width integer,
  height integer,
  alt_text text,
  uploaded_by uuid references public.profiles (id),
  created_at timestamptz not null default now()
);

create index cms_media_created_at_idx on public.cms_media (created_at desc);

alter table public.cms_media enable row level security;

create policy "cms_media_select_admin" on public.cms_media for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[])));

create policy "cms_media_write_content" on public.cms_media for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])));

-- Admin activity log (Documentations MD/delite-admin.md) — append-only audit trail. No
-- update/delete policy at all: an audit log that admins can edit or erase isn't an audit log.
create table public.admin_activity_log (
  id uuid primary key default gen_random_uuid(),
  actor_id uuid not null references public.profiles (id),
  action text not null,
  target_type text,
  target_id text,
  metadata jsonb,
  created_at timestamptz not null default now()
);

create index admin_activity_log_created_at_idx on public.admin_activity_log (created_at desc);

alter table public.admin_activity_log enable row level security;

create policy "activity_log_select_admin" on public.admin_activity_log for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[])));

-- An admin may only log an action as themselves (actor_id must match the caller) — prevents one
-- admin recording an entry that impersonates another.
create policy "activity_log_insert_self" on public.admin_activity_log for insert to authenticated
  with check (
    actor_id = (select auth.uid())
    and (select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[]))
  );

-- ===== 20260917113039_cms_publish_page_function.sql =====
-- Publishing copies EVERY section's current draft to cms_section_published in one transaction
-- (a page with 3 sections published mid-way through, 2 old + 1 new, would be a real bug) and logs
-- one cms_publications row. SECURITY INVOKER (the default) deliberately, not DEFINER — this
-- function runs with the CALLING user's own privileges, so it's still fully governed by the same
-- RLS policies a direct write would hit (owner/admin/content only); a support/merchandising/
-- analytics caller gets a real RLS permission error, not a bypass.

create or replace function public.cms_publish_page(p_slug text, p_note text default null)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_page_id uuid;
begin
  select id into v_page_id from public.cms_pages where slug = p_slug;
  if v_page_id is null then
    raise exception 'Unknown page slug: %', p_slug;
  end if;

  insert into public.cms_section_published (section_id, content, visible, display_order, published_at, published_by)
  select d.section_id, d.content, d.visible, d.display_order, now(), (select auth.uid())
  from public.cms_section_drafts d
  join public.cms_sections s on s.id = d.section_id
  where s.page_id = v_page_id
  on conflict (section_id) do update set
    content = excluded.content,
    visible = excluded.visible,
    display_order = excluded.display_order,
    published_at = excluded.published_at,
    published_by = excluded.published_by;

  insert into public.cms_publications (page_id, published_by, note)
  values (v_page_id, (select auth.uid()), p_note);
end;
$$;

revoke execute on function public.cms_publish_page(text, text) from public, anon;
grant execute on function public.cms_publish_page(text, text) to authenticated;

-- ===== 20260918084540_add_public_cms_read_policies.sql =====
-- Phase 2: the public storefront now reads published CMS content directly (Documentations MD/
-- delite-admin.md, "Known gaps" from Phase 1 — this closes it). Adds anon+authenticated SELECT on
-- the structural/published tables only. `cms_section_drafts` is deliberately untouched — it keeps
-- its Phase-1 admin-only policies, so a draft can never leak through a public query regardless of
-- what the frontend does or doesn't filter.

create policy "cms_pages_select_public"
  on public.cms_pages for select
  to anon, authenticated
  using (true);

create policy "cms_sections_select_public"
  on public.cms_sections for select
  to anon, authenticated
  using (true);

create policy "cms_section_published_select_public"
  on public.cms_section_published for select
  to anon, authenticated
  using (true);

-- ===== 20260918084542_seed_seo_and_merchandising_pages.sql =====
-- Two new cms_pages, reusing the exact same sections/drafts/published/publish-RPC machinery from
-- 20260917112634_create_cms_schema.sql — no new tables, no new publish logic. Both pages seed
-- EMPTY content ({}), so nothing publicly changes until an admin actually curates something —
-- see Documentations MD/delite-admin.md, "CMS fallback behaviour".

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_row record;
begin
  -- seo: one section per real top-level route this store currently has.
  insert into public.cms_pages (slug, title) values ('seo', 'SEO') returning id into v_page_id;

  for v_row in
    select * from (values
      ('home', 10), ('shop', 20), ('brands', 30), ('about', 40), ('contact', 50)
    ) as t(section_key, display_order)
  loop
    insert into public.cms_sections (page_id, section_key, section_type, is_required)
      values (v_page_id, v_row.section_key, 'seo', false)
      returning id into v_section_id;
    insert into public.cms_section_drafts (section_id, display_order, content) values (v_section_id, v_row.display_order, '{}'::jsonb);
    insert into public.cms_section_published (section_id, display_order, content) values (v_section_id, v_row.display_order, '{}'::jsonb);
  end loop;

  -- merchandising: one section per curated rail. Content shape is { productIds: number[] } for
  -- featured/trending/new-arrivals, { categorySelections: [...] } for categories — enforced at
  -- the application layer (jsonb has no schema), verified by cms.boundary.test.ts.
  insert into public.cms_pages (slug, title) values ('merchandising', 'Merchandising') returning id into v_page_id;

  for v_row in
    select * from (values
      ('featured', 10), ('trending', 20), ('new-arrivals', 30), ('categories', 40)
    ) as t(section_key, display_order)
  loop
    insert into public.cms_sections (page_id, section_key, section_type, is_required)
      values (v_page_id, v_row.section_key, 'merchandising', false)
      returning id into v_section_id;
    insert into public.cms_section_drafts (section_id, display_order, content)
      values (v_section_id, v_row.display_order, case when v_row.section_key = 'categories' then '{"categorySelections": []}'::jsonb else '{"productIds": []}'::jsonb end);
    insert into public.cms_section_published (section_id, display_order, content)
      values (v_section_id, v_row.display_order, case when v_row.section_key = 'categories' then '{"categorySelections": []}'::jsonb else '{"productIds": []}'::jsonb end);
  end loop;
end $$;

-- ===== 20260918084543_add_navigation_and_footer_sections.sql =====
-- Navigation and Footer join the existing 'site-chrome' page (alongside 'announcement-bar' from
-- 20260917112736_seed_site_chrome_page.sql) — same reasoning: both are global site chrome, not
-- homepage layout sections. Empty content seed — existing hardcoded Header navItems / Footer
-- content keep rendering until an admin actually publishes something (fallback-safe).

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_row record;
begin
  select id into v_page_id from public.cms_pages where slug = 'site-chrome';

  for v_row in
    select * from (values ('navigation', 'navigation', 20), ('footer', 'footer', 30)) as t(section_key, section_type, display_order)
  loop
    insert into public.cms_sections (page_id, section_key, section_type, is_required)
      values (v_page_id, v_row.section_key, v_row.section_type, false)
      returning id into v_section_id;
    insert into public.cms_section_drafts (section_id, display_order, content) values (v_section_id, v_row.display_order, '{}'::jsonb);
    insert into public.cms_section_published (section_id, display_order, content) values (v_section_id, v_row.display_order, '{}'::jsonb);
  end loop;
end $$;

-- ===== 20260918084545_create_cms_promotions.sql =====
-- Promotions are a variable-length COLLECTION (create/edit/delete N promotions), unlike every
-- other CMS module this phase which fits the fixed-named-slot cms_sections shape — the one
-- justified exception to "reuse the existing five tables," per Documentations MD/delite-admin.md.
-- Still shares the same role helper, the same activity-log/media patterns, and a simple
-- draft/published `status` column (not a separate draft/published table pair) since a promotion
-- is a discrete row, not a page section with independent draft-vs-live divergence.
--
-- Marketing-only: nothing here can ever change an Odoo price/stock/discount — `heading`/`body`
-- are free text an admin writes (e.g. "20% OFF"), never computed from or written back to Odoo.
--
-- No start/end scheduling this pass — enabled/disabled only (see the "IMPORTANT" callout in the
-- Phase 2 task spec: "If scheduling cannot be done safely in this pass: support enabled/disabled
-- now, document scheduling as future work").

create table public.cms_promotions (
  id uuid primary key default gen_random_uuid(),
  internal_name text not null,
  heading text not null,
  subheading text,
  body text,
  image_storage_path text,
  mobile_image_storage_path text,
  cta_label text,
  cta_url text,
  enabled boolean not null default false,
  display_order integer not null default 0,
  status text not null default 'draft' check (status in ('draft', 'published')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.profiles (id),
  published_at timestamptz,
  published_by uuid references public.profiles (id)
);

create index cms_promotions_status_enabled_idx on public.cms_promotions (status, enabled, display_order);

alter table public.cms_promotions enable row level security;

-- Public sees only live, enabled promotions.
create policy "cms_promotions_select_public"
  on public.cms_promotions for select
  to anon, authenticated
  using (status = 'published' and enabled = true);

-- Admins (any role) can see the full list including drafts, for the editor's list view.
create policy "cms_promotions_select_admin"
  on public.cms_promotions for select
  to authenticated
  using ((select private.has_admin_role(array['owner','admin','content','merchandising','support','analytics']::public.admin_role[])));

create policy "cms_promotions_write_content"
  on public.cms_promotions for all
  to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])));

-- ===== 20260918120000_create_analytics.sql =====
-- First-party analytics. Ingestion is exclusively through analytics-track with a server key.
create table public.analytics_sessions (
  id uuid primary key, visitor_id uuid not null, user_id uuid references auth.users(id),
  started_at timestamptz not null default now(), last_activity_at timestamptz not null default now(),
  landing_path text not null, referrer_domain text, utm_source text, utm_medium text,
  utm_campaign text, utm_content text, utm_term text,
  device_type text, browser_family text, os_family text,
  country_code text, region text, city text,
  page_view_count integer not null default 0, event_count integer not null default 0
);
create table public.analytics_events (
  id uuid primary key, event_name text not null check (event_name in (
    'page_view','page_engagement','product_view','search_submitted','search_zero_results','search_result_click',
    'add_to_cart','remove_from_cart','cart_quantity_changed','cart_viewed',
    'wishlist_add','wishlist_remove','checkout_started','checkout_completed','checkout_failed',
    'purchase','recommendation_impression','recommendation_click','recommendation_add_to_cart','cart_snapshot')),
  occurred_at timestamptz not null default now(), session_id uuid not null references public.analytics_sessions(id),
  visitor_id uuid not null, user_id uuid references auth.users(id), page_view_id uuid,
  page_path text, page_type text, odoo_template_id integer, odoo_variant_id integer,
  quantity integer, value numeric(14,2), currency text not null default 'INR',
  surface text, strategy text, search_query text, engaged_seconds numeric(10,2),
  max_scroll_percent smallint, metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  check (octet_length(metadata::text) <= 8192),
  check (engaged_seconds is null or engaged_seconds between 0 and 1800),
  check (max_scroll_percent is null or max_scroll_percent between 0 and 100)
);
create table public.analytics_carts (
  id uuid primary key, visitor_id uuid not null, session_id uuid not null,
  user_id uuid references auth.users(id), created_at timestamptz not null default now(),
  last_activity_at timestamptz not null default now(), checkout_started_at timestamptz,
  converted_at timestamptz, order_id uuid, current_item_count integer not null default 0,
  observed_cart_value numeric(14,2) not null default 0, currency text not null default 'INR'
);
create table public.analytics_cart_items (
  cart_id uuid not null references public.analytics_carts(id) on delete cascade,
  odoo_template_id integer not null, odoo_variant_id integer not null default 0,
  quantity integer not null check (quantity >= 0), observed_unit_price numeric(14,2) not null,
  updated_at timestamptz not null default now(),
  primary key (cart_id, odoo_template_id, odoo_variant_id)
);
create index analytics_events_time_idx on public.analytics_events (occurred_at desc);
create index analytics_events_name_time_idx on public.analytics_events (event_name, occurred_at desc);
create index analytics_events_product_idx on public.analytics_events (odoo_template_id, occurred_at desc) where odoo_template_id is not null;
create index analytics_events_session_idx on public.analytics_events (session_id, occurred_at);
create index analytics_sessions_visitor_idx on public.analytics_sessions (visitor_id, started_at desc);
create index analytics_carts_inactive_idx on public.analytics_carts (last_activity_at) where converted_at is null and current_item_count > 0;
create function private.analytics_count_event() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  update public.analytics_sessions set event_count = event_count + 1,
    page_view_count = page_view_count + case when new.event_name = 'page_view' then 1 else 0 end,
    last_activity_at = greatest(last_activity_at, new.occurred_at)
  where id = new.session_id;
  return new;
end;
$$;
revoke execute on function private.analytics_count_event() from public, anon, authenticated;
create trigger analytics_event_count after insert on public.analytics_events
for each row execute function private.analytics_count_event();
alter table public.analytics_sessions enable row level security;
alter table public.analytics_events enable row level security;
alter table public.analytics_carts enable row level security;
alter table public.analytics_cart_items enable row level security;
revoke all on public.analytics_sessions, public.analytics_events, public.analytics_carts, public.analytics_cart_items from anon, authenticated;
grant select on public.analytics_sessions, public.analytics_events, public.analytics_carts, public.analytics_cart_items to authenticated;
create policy analytics_admin_read on public.analytics_sessions for select to authenticated using
  ((select private.has_admin_role(array['owner','admin','analytics']::public.admin_role[])));
create policy analytics_events_admin_read on public.analytics_events for select to authenticated using
  ((select private.has_admin_role(array['owner','admin','analytics']::public.admin_role[])));
create policy analytics_carts_admin_read on public.analytics_carts for select to authenticated using
  ((select private.has_admin_role(array['owner','admin','analytics']::public.admin_role[])));
create policy analytics_cart_items_admin_read on public.analytics_cart_items for select to authenticated using
  ((select private.has_admin_role(array['owner','admin','analytics']::public.admin_role[])));

-- ===== 20260921100000_analytics_v2_schema.sql =====
-- Analytics v2 schema. Supersedes the thin foundation from 20260918120000_create_analytics.sql
-- (which is left untouched, as already-applied migrations must be). That foundation was verified
-- EMPTY (0 rows in all four tables, its Edge Function never deployed) before this ran; the guard
-- below aborts rather than drop anything if that ever stops being true.
--
-- Design notes (full write-up: Documentations MD/delite-analytics.md):
--  * Ingestion only via the analytics-track Edge Function -> analytics_ingest_batch() (service role).
--    No client INSERT/UPDATE/DELETE grants anywhere.
--  * Page views live in analytics_page_views (one row per SPA route view, updated in place with
--    cumulative engaged time + max scroll) — NOT duplicated as analytics_events rows.
--  * Geography is coarse only (country/region/city). The raw IP is never stored.
--  * Odoo remains the commerce source of truth; observed_* columns are HISTORICAL measurements.

do $$
begin
  if exists (select 1 from public.analytics_events)
     or exists (select 1 from public.analytics_sessions)
     or exists (select 1 from public.analytics_carts) then
    raise exception 'analytics v2 migration refuses to drop non-empty analytics tables';
  end if;
end $$;

drop trigger if exists analytics_event_count on public.analytics_events;
drop function if exists private.analytics_count_event();
drop table if exists public.analytics_cart_items;
drop table if exists public.analytics_carts;
drop table if exists public.analytics_events;
drop table if exists public.analytics_sessions;

-- ---------------------------------------------------------------------------------------------
-- Sessions
-- ---------------------------------------------------------------------------------------------
create table public.analytics_sessions (
  id uuid primary key,
  visitor_id uuid not null,
  user_id uuid references auth.users (id) on delete set null,
  started_at timestamptz not null default now(),
  last_activity_at timestamptz not null default now(),
  -- No explicit "session end" signal exists in a browser: ended_at is the end of the last
  -- observed engagement, i.e. "last time we heard the visitor was actively here".
  ended_at timestamptz,
  landing_path text not null default '/',
  referrer text,                       -- host + path only; never a query string
  referrer_domain text,
  utm_source text, utm_medium text, utm_campaign text, utm_content text, utm_term text,
  source_channel text not null default 'Direct',
  device_type text, browser_family text, os_family text,
  country_code text, country_name text, region text, city text,
  geo_attempted_at timestamptz,
  is_returning_visitor boolean not null default false,
  is_internal boolean not null default false,
  is_test boolean not null default false,
  page_view_count integer not null default 0,
  event_count integer not null default 0,
  engaged_seconds numeric(12, 2) not null default 0,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------------------------
-- Page views (one row per SPA route view)
-- ---------------------------------------------------------------------------------------------
create table public.analytics_page_views (
  id uuid primary key,
  session_id uuid not null references public.analytics_sessions (id) on delete cascade,
  visitor_id uuid not null,
  user_id uuid references auth.users (id) on delete set null,
  path text not null,
  page_type text not null,
  odoo_template_id integer,
  odoo_variant_id integer,
  category_id integer,
  referrer_path text,                  -- previous in-app path, when there was one
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  engaged_seconds numeric(10, 2) not null default 0
    check (engaged_seconds between 0 and 14400),
  max_scroll_percent smallint not null default 0 check (max_scroll_percent between 0 and 100),
  is_entrance boolean not null default false,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------------------------
-- Events (strict taxonomy)
-- ---------------------------------------------------------------------------------------------
create table public.analytics_events (
  id uuid primary key,                 -- client-generated event_id: the dedupe key
  event_name text not null check (event_name in (
    'product_view', 'search_submitted', 'search_result_click', 'search_zero_results',
    'category_view', 'brand_view',
    'add_to_cart', 'remove_from_cart', 'cart_quantity_changed', 'cart_viewed',
    'wishlist_add', 'wishlist_remove',
    'checkout_started', 'checkout_step_viewed', 'checkout_completed', 'checkout_failed', 'purchase',
    'recommendation_impression', 'recommendation_click', 'recommendation_add_to_cart',
    'navigation_click', 'promotion_impression', 'promotion_click',
    'contact_started', 'contact_submitted')),
  occurred_at timestamptz not null default now(),
  session_id uuid not null references public.analytics_sessions (id) on delete cascade,
  visitor_id uuid not null,
  user_id uuid references auth.users (id) on delete set null,
  page_view_id uuid,
  page_path text,
  page_type text,
  odoo_template_id integer,
  odoo_variant_id integer,
  category_id integer,
  brand_id integer,
  cart_id uuid,
  order_id uuid,
  odoo_sale_order_id integer,
  quantity integer,
  value numeric(14, 2),
  currency text not null default 'INR',
  surface text,
  strategy text,
  search_query text,                   -- display value (trimmed, whitespace-collapsed)
  search_query_norm text,              -- lower-cased grouping key
  result_count integer,
  duration_ms integer,                 -- e.g. search -> result click
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  check (octet_length(metadata::text) <= 4096)
);

-- ---------------------------------------------------------------------------------------------
-- Carts (analytics observation record — NOT the commerce cart) + line snapshot
-- ---------------------------------------------------------------------------------------------
create table public.analytics_carts (
  id uuid primary key,
  visitor_id uuid not null,
  session_id uuid not null,            -- session the cart was created in
  last_session_id uuid,                -- most recent session that touched it
  user_id uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  last_activity_at timestamptz not null default now(),
  checkout_started_at timestamptz,
  converted_at timestamptz,
  -- Abandonment is DERIVED (see private.analytics_cart_status). abandoned_at / returned_at are
  -- only stamped when a cart that had gone quiet for >= 30 min is touched again or converts —
  -- that is what makes "recovered" attributable without a cron.
  abandoned_at timestamptz,
  returned_at timestamptz,
  order_id uuid,
  odoo_sale_order_id integer,
  current_item_count integer not null default 0,
  observed_cart_value numeric(14, 2) not null default 0,   -- HISTORICAL observed value, not a price source
  currency text not null default 'INR',
  is_test boolean not null default false
);

create table public.analytics_cart_items (
  cart_id uuid not null references public.analytics_carts (id) on delete cascade,
  odoo_template_id integer not null,
  odoo_variant_id integer not null default 0,
  quantity integer not null check (quantity >= 0),
  observed_unit_price numeric(14, 2) not null,
  observed_line_value numeric(14, 2) generated always as (quantity * observed_unit_price) stored,
  added_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  removed_at timestamptz,
  primary key (cart_id, odoo_template_id, odoo_variant_id)
);

-- Purchased lines (written only by the server-owned purchase path after Odoo confirms the order).
create table public.analytics_order_items (
  order_id uuid not null,
  odoo_sale_order_id integer,
  odoo_template_id integer not null,
  odoo_variant_id integer not null default 0,
  quantity integer not null check (quantity > 0),
  observed_unit_price numeric(14, 2) not null,
  observed_line_value numeric(14, 2) generated always as (quantity * observed_unit_price) stored,
  session_id uuid,
  visitor_id uuid,
  user_id uuid references auth.users (id) on delete set null,
  cart_id uuid,
  occurred_at timestamptz not null default now(),
  is_test boolean not null default false,
  primary key (order_id, odoo_template_id, odoo_variant_id)
);

-- Visitors the owner has marked as internal/staff (excluded from reports by default).
create table public.analytics_internal_visitors (
  visitor_id uuid primary key,
  note text,
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------------------------
-- Indexes (each maps to a query in the reporting RPCs; see docs for the rationale)
-- ---------------------------------------------------------------------------------------------
create index analytics_sessions_started_idx on public.analytics_sessions (started_at desc);
create index analytics_sessions_activity_idx on public.analytics_sessions (last_activity_at desc);
create index analytics_sessions_visitor_idx on public.analytics_sessions (visitor_id, started_at desc);
create index analytics_sessions_user_idx on public.analytics_sessions (user_id, started_at desc) where user_id is not null;
create index analytics_sessions_country_idx on public.analytics_sessions (country_code, started_at desc) where country_code is not null;

create index analytics_page_views_started_idx on public.analytics_page_views (started_at desc);
create index analytics_page_views_session_idx on public.analytics_page_views (session_id, started_at);
create index analytics_page_views_path_idx on public.analytics_page_views (path, started_at desc);
create index analytics_page_views_product_idx on public.analytics_page_views (odoo_template_id, started_at desc) where odoo_template_id is not null;

create index analytics_events_time_idx on public.analytics_events (occurred_at desc);
create index analytics_events_name_time_idx on public.analytics_events (event_name, occurred_at desc);
create index analytics_events_session_idx on public.analytics_events (session_id, occurred_at);
create index analytics_events_product_idx on public.analytics_events (odoo_template_id, occurred_at desc) where odoo_template_id is not null;
create index analytics_events_user_idx on public.analytics_events (user_id, occurred_at desc) where user_id is not null;
create index analytics_events_cart_idx on public.analytics_events (cart_id, occurred_at) where cart_id is not null;
create index analytics_events_search_idx on public.analytics_events (search_query_norm, occurred_at desc) where search_query_norm is not null;
-- One purchase per real order: makes the server-owned purchase path idempotent.
create unique index analytics_events_purchase_order_uniq on public.analytics_events (order_id) where event_name = 'purchase';

create index analytics_carts_status_idx on public.analytics_carts (last_activity_at desc);
create index analytics_carts_user_idx on public.analytics_carts (user_id) where user_id is not null;
create index analytics_carts_converted_idx on public.analytics_carts (converted_at) where converted_at is not null;
create index analytics_cart_items_product_idx on public.analytics_cart_items (odoo_template_id);
create index analytics_order_items_product_idx on public.analytics_order_items (odoo_template_id, occurred_at desc);

-- ---------------------------------------------------------------------------------------------
-- Cart lifecycle status. THE official abandonment rule lives here, in exactly one place:
--   abandoned = has >= 1 item AND not converted AND no activity for >= 30 minutes
-- Derived at read time from timestamps — no cron required.
-- ---------------------------------------------------------------------------------------------
create view private.analytics_cart_status as
select c.*,
  case
    when c.converted_at is not null then 'converted'
    when c.current_item_count > 0 and c.last_activity_at <= now() - interval '30 minutes' then 'abandoned'
    when c.current_item_count > 0 then 'active'
    else 'empty'
  end as status,
  (c.converted_at is not null and c.abandoned_at is not null) as recovered
from public.analytics_carts c;

-- ---------------------------------------------------------------------------------------------
-- RLS: nothing is client-writable; only owner/admin/analytics may read raw rows directly.
-- (Dashboards use SECURITY DEFINER RPCs with their own role check — see the reporting migration.)
-- ---------------------------------------------------------------------------------------------
alter table public.analytics_sessions enable row level security;
alter table public.analytics_page_views enable row level security;
alter table public.analytics_events enable row level security;
alter table public.analytics_carts enable row level security;
alter table public.analytics_cart_items enable row level security;
alter table public.analytics_order_items enable row level security;
alter table public.analytics_internal_visitors enable row level security;

revoke all on public.analytics_sessions, public.analytics_page_views, public.analytics_events,
  public.analytics_carts, public.analytics_cart_items, public.analytics_order_items,
  public.analytics_internal_visitors from anon, authenticated;
revoke all on private.analytics_cart_status from anon, authenticated, public;

grant select on public.analytics_sessions, public.analytics_page_views, public.analytics_events,
  public.analytics_carts, public.analytics_cart_items, public.analytics_order_items,
  public.analytics_internal_visitors to authenticated;

create policy analytics_sessions_admin_read on public.analytics_sessions for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'analytics']::public.admin_role[])));
create policy analytics_page_views_admin_read on public.analytics_page_views for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'analytics']::public.admin_role[])));
create policy analytics_events_admin_read on public.analytics_events for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'analytics']::public.admin_role[])));
create policy analytics_carts_admin_read on public.analytics_carts for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'analytics']::public.admin_role[])));
create policy analytics_cart_items_admin_read on public.analytics_cart_items for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'analytics']::public.admin_role[])));
create policy analytics_order_items_admin_read on public.analytics_order_items for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'analytics']::public.admin_role[])));
create policy analytics_internal_visitors_admin_read on public.analytics_internal_visitors for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin']::public.admin_role[])));

-- ===== 20260921100100_analytics_ingest_functions.sql =====
-- Analytics ingestion. These SECURITY DEFINER functions are callable ONLY by the service role
-- (the analytics-track / create-order Edge Functions). The Edge Function does the request-level
-- validation (event allowlist, schemas, sizes, auth token -> user_id); these functions provide the
-- atomicity, dedupe, ownership checks and derived bookkeeping in one round trip.

create or replace function public.analytics_ingest_batch(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  s jsonb := p -> 'session';
  v_session uuid := (s ->> 'id')::uuid;
  v_visitor uuid := (s ->> 'visitor_id')::uuid;
  v_user uuid := nullif(s ->> 'user_id', '')::uuid;
  v_test boolean := coalesce((s ->> 'is_test')::boolean, false);
  v_internal boolean := false;
  v_owner uuid;
  v_needs_geo boolean := false;
  v_cart jsonb := p -> 'cart';
  v_cart_id uuid;
  v_checkout boolean := false;
  r jsonb;
  n integer;
  n_pv integer := 0;
  n_ev integer := 0;
  v_had_engagement boolean := false;
  v_prev_activity timestamptz;
  v_prev_count integer;
  v_prev_converted timestamptz;
  v_prev_abandoned timestamptz;
  v_prev_visitor uuid;
  -- The session began at the earliest thing the browser reports, not when the batch happened to arrive.
  v_first timestamptz := least(
    now(),
    coalesce((select min((x ->> 'started_at')::timestamptz) from jsonb_array_elements(coalesce(p -> 'page_views', '[]'::jsonb)) x), now()),
    coalesce((select min((x ->> 'occurred_at')::timestamptz) from jsonb_array_elements(coalesce(p -> 'events', '[]'::jsonb)) x), now()));
begin
  v_internal :=
    exists (select 1 from public.analytics_internal_visitors iv where iv.visitor_id = v_visitor)
    or (v_user is not null and exists (
      select 1 from public.profiles pr where pr.id = v_user and (pr.is_admin or pr.admin_role is not null)));

  insert into public.analytics_sessions as a (
    id, visitor_id, user_id, started_at, last_activity_at, landing_path, referrer, referrer_domain,
    utm_source, utm_medium, utm_campaign, utm_content, utm_term, source_channel,
    device_type, browser_family, os_family, is_returning_visitor, is_internal, is_test)
  values (
    v_session, v_visitor, v_user, v_first, now(), coalesce(s ->> 'landing_path', '/'),
    s ->> 'referrer', s ->> 'referrer_domain',
    s ->> 'utm_source', s ->> 'utm_medium', s ->> 'utm_campaign', s ->> 'utm_content', s ->> 'utm_term',
    coalesce(s ->> 'source_channel', 'Direct'),
    s ->> 'device_type', s ->> 'browser_family', s ->> 'os_family',
    exists (select 1 from public.analytics_sessions o where o.visitor_id = v_visitor and o.id <> v_session),
    v_internal, v_test)
  on conflict (id) do update set
    last_activity_at = greatest(a.last_activity_at, now()),
    -- Login mid-session: attach the authenticated user to the existing anonymous session (first
    -- authenticated identity wins; later events still carry their own user_id).
    user_id = coalesce(a.user_id, excluded.user_id),
    is_internal = a.is_internal or excluded.is_internal
  where a.visitor_id = excluded.visitor_id;

  -- A session id can never be used to write into another visitor's session.
  select visitor_id into v_owner from public.analytics_sessions where id = v_session;
  if v_owner is distinct from v_visitor then
    return jsonb_build_object('ok', false, 'error', 'session_mismatch');
  end if;

  -- Claim (once per session) the right to look up coarse geography; the Edge Function does the
  -- lookup in the background and stores only country/region/city.
  if not v_test then
    update public.analytics_sessions
       set geo_attempted_at = now()
     where id = v_session and country_code is null and geo_attempted_at is null;
    get diagnostics n = row_count;
    v_needs_geo := n > 0;
  end if;

  -- Page views (ordered so the first one of a session is flagged as its entrance).
  for r in
    select value from jsonb_array_elements(coalesce(p -> 'page_views', '[]'::jsonb)) order by value ->> 'started_at'
  loop
    insert into public.analytics_page_views (
      id, session_id, visitor_id, user_id, path, page_type, odoo_template_id, odoo_variant_id,
      category_id, referrer_path, started_at, is_entrance)
    values (
      (r ->> 'id')::uuid, v_session, v_visitor, v_user, r ->> 'path', r ->> 'page_type',
      (r ->> 'odoo_template_id')::integer, (r ->> 'odoo_variant_id')::integer,
      (r ->> 'category_id')::integer, r ->> 'referrer_path', (r ->> 'started_at')::timestamptz,
      not exists (select 1 from public.analytics_page_views x where x.session_id = v_session))
    on conflict (id) do nothing;
    get diagnostics n = row_count;
    n_pv := n_pv + n;
  end loop;

  -- Engagement is CUMULATIVE per page view (idempotent under retries), clamped to plausible
  -- wall-clock time so a forged value can't inflate dwell time.
  for r in select value from jsonb_array_elements(coalesce(p -> 'engagements', '[]'::jsonb)) loop
    update public.analytics_page_views w set
      engaged_seconds = greatest(w.engaged_seconds, least(
        (r ->> 'engaged_seconds')::numeric,
        extract(epoch from (now() - w.started_at)) + 60, 14400)),
      max_scroll_percent = greatest(w.max_scroll_percent, least(100, greatest(0, (r ->> 'max_scroll_percent')::integer))),
      ended_at = greatest(coalesce(w.ended_at, w.started_at), coalesce((r ->> 'ended_at')::timestamptz, now()))
    where w.id = (r ->> 'page_view_id')::uuid and w.session_id = v_session;
    v_had_engagement := true;
  end loop;

  if v_had_engagement then
    update public.analytics_sessions set
      engaged_seconds = (select coalesce(sum(engaged_seconds), 0) from public.analytics_page_views where session_id = v_session),
      ended_at = (select max(ended_at) from public.analytics_page_views where session_id = v_session)
    where id = v_session;
  end if;

  -- Events (client event_id is the dedupe key).
  for r in select value from jsonb_array_elements(coalesce(p -> 'events', '[]'::jsonb)) loop
    insert into public.analytics_events (
      id, event_name, occurred_at, session_id, visitor_id, user_id, page_view_id, page_path, page_type,
      odoo_template_id, odoo_variant_id, category_id, brand_id, cart_id, quantity, value,
      surface, strategy, search_query, search_query_norm, result_count, duration_ms, metadata)
    values (
      (r ->> 'id')::uuid, r ->> 'event_name', (r ->> 'occurred_at')::timestamptz, v_session, v_visitor, v_user,
      (r ->> 'page_view_id')::uuid, r ->> 'page_path', r ->> 'page_type',
      (r ->> 'odoo_template_id')::integer, (r ->> 'odoo_variant_id')::integer,
      (r ->> 'category_id')::integer, (r ->> 'brand_id')::integer, (r ->> 'cart_id')::uuid,
      (r ->> 'quantity')::integer, (r ->> 'value')::numeric,
      r ->> 'surface', r ->> 'strategy', r ->> 'search_query', r ->> 'search_query_norm',
      (r ->> 'result_count')::integer, (r ->> 'duration_ms')::integer,
      coalesce(r -> 'metadata', '{}'::jsonb))
    on conflict (id) do nothing;
    get diagnostics n = row_count;
    n_ev := n_ev + n;
    if n > 0 and r ->> 'event_name' = 'checkout_started' then v_checkout := true; end if;
  end loop;

  update public.analytics_sessions set
    page_view_count = page_view_count + n_pv,
    event_count = event_count + n_ev,
    last_activity_at = greatest(last_activity_at, now())
  where id = v_session;

  -- Cart observation sync (atomic snapshot).
  if v_cart is not null and jsonb_typeof(v_cart) = 'object' and (v_cart ->> 'id') is not null then
    v_cart_id := (v_cart ->> 'id')::uuid;

    select visitor_id, last_activity_at, current_item_count, converted_at, abandoned_at
      into v_prev_visitor, v_prev_activity, v_prev_count, v_prev_converted, v_prev_abandoned
      from public.analytics_carts where id = v_cart_id;

    if v_prev_visitor is not null and v_prev_visitor <> v_visitor then
      -- Someone else's cart id: ignore silently (never write into another visitor's cart).
      null;
    else
      insert into public.analytics_carts as c (
        id, visitor_id, session_id, last_session_id, user_id, last_activity_at, updated_at,
        checkout_started_at, current_item_count, observed_cart_value, is_test)
      values (
        v_cart_id, v_visitor, v_session, v_session, v_user, now(), now(),
        case when v_checkout then now() end,
        coalesce((select sum((i ->> 'quantity')::integer) from jsonb_array_elements(v_cart -> 'items') i), 0),
        coalesce((select sum((i ->> 'quantity')::integer * (i ->> 'observed_unit_price')::numeric) from jsonb_array_elements(v_cart -> 'items') i), 0),
        v_test)
      on conflict (id) do update set
        last_session_id = excluded.last_session_id,
        user_id = coalesce(c.user_id, excluded.user_id),
        last_activity_at = now(),
        updated_at = now(),
        checkout_started_at = coalesce(c.checkout_started_at, excluded.checkout_started_at),
        current_item_count = excluded.current_item_count,
        observed_cart_value = excluded.observed_cart_value,
        -- Came back after >= 30 quiet minutes with items and no conversion: it WAS abandoned,
        -- and this is the return. (Idempotent: stamped once.)
        abandoned_at = case
          when c.abandoned_at is null and c.converted_at is null and c.current_item_count > 0
               and c.last_activity_at <= now() - interval '30 minutes'
          then c.last_activity_at + interval '30 minutes' else c.abandoned_at end,
        returned_at = case
          when c.converted_at is null and c.current_item_count > 0
               and c.last_activity_at <= now() - interval '30 minutes'
          then now() else c.returned_at end
      where c.visitor_id = excluded.visitor_id;

      -- Line snapshot: upsert what is present, soft-remove what is not (history preserved).
      insert into public.analytics_cart_items as ci (cart_id, odoo_template_id, odoo_variant_id, quantity, observed_unit_price)
      select v_cart_id, (i ->> 'odoo_template_id')::integer, coalesce((i ->> 'odoo_variant_id')::integer, 0),
             (i ->> 'quantity')::integer, (i ->> 'observed_unit_price')::numeric
        from jsonb_array_elements(v_cart -> 'items') i
      on conflict (cart_id, odoo_template_id, odoo_variant_id) do update set
        quantity = excluded.quantity,
        observed_unit_price = excluded.observed_unit_price,
        updated_at = now(),
        removed_at = null;

      update public.analytics_cart_items ci set removed_at = now(), updated_at = now()
       where ci.cart_id = v_cart_id and ci.removed_at is null
         and not exists (
           select 1 from jsonb_array_elements(v_cart -> 'items') i
            where (i ->> 'odoo_template_id')::integer = ci.odoo_template_id
              and coalesce((i ->> 'odoo_variant_id')::integer, 0) = ci.odoo_variant_id);
    end if;
  end if;

  return jsonb_build_object('ok', true, 'page_views', n_pv, 'events', n_ev, 'needs_geo', v_needs_geo);
end;
$$;

create or replace function public.analytics_set_session_geo(
  p_session uuid, p_country_code text, p_country_name text, p_region text, p_city text)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.analytics_sessions
     set country_code = nullif(left(p_country_code, 2), ''), country_name = nullif(left(p_country_name, 80), ''),
         region = nullif(left(p_region, 80), ''), city = nullif(left(p_city, 80), '')
   where id = p_session and country_code is null;
$$;

-- Server-owned purchase: only ever called by create-order AFTER Odoo confirmed the order and the
-- orders mirror row exists. Idempotent per order (unique index on purchase events).
create or replace function public.analytics_record_purchase(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_session uuid := (p ->> 'session_id')::uuid;
  v_visitor uuid := (p ->> 'visitor_id')::uuid;
  v_user uuid := nullif(p ->> 'user_id', '')::uuid;
  v_cart uuid := nullif(p ->> 'cart_id', '')::uuid;
  v_order uuid := (p ->> 'order_id')::uuid;
  v_sale integer := (p ->> 'odoo_sale_order_id')::integer;
  v_total numeric := (p ->> 'total')::numeric;
  v_test boolean := coalesce((p ->> 'is_test')::boolean, false);
  v_owner uuid;
  n integer;
begin
  insert into public.analytics_sessions as a (id, visitor_id, user_id, landing_path, is_test, is_returning_visitor)
  values (v_session, v_visitor, v_user, '/checkout', v_test,
          exists (select 1 from public.analytics_sessions o where o.visitor_id = v_visitor and o.id <> v_session))
  on conflict (id) do update set user_id = coalesce(a.user_id, excluded.user_id), last_activity_at = now()
  where a.visitor_id = excluded.visitor_id;

  select visitor_id into v_owner from public.analytics_sessions where id = v_session;
  if v_owner is distinct from v_visitor then
    return jsonb_build_object('ok', false, 'error', 'session_mismatch');
  end if;

  insert into public.analytics_events (id, event_name, session_id, visitor_id, user_id, cart_id, order_id,
                                       odoo_sale_order_id, value, metadata)
  values (gen_random_uuid(), 'purchase', v_session, v_visitor, v_user, v_cart, v_order, v_sale, v_total, '{}'::jsonb)
  on conflict do nothing;
  get diagnostics n = row_count;

  if n > 0 then
    insert into public.analytics_order_items (order_id, odoo_sale_order_id, odoo_template_id, odoo_variant_id,
                                              quantity, observed_unit_price, session_id, visitor_id, user_id,
                                              cart_id, is_test)
    select v_order, v_sale, (i ->> 'odoo_template_id')::integer, coalesce((i ->> 'odoo_variant_id')::integer, 0),
           (i ->> 'quantity')::integer, (i ->> 'observed_unit_price')::numeric,
           v_session, v_visitor, v_user, v_cart, v_test
      from jsonb_array_elements(coalesce(p -> 'items', '[]'::jsonb)) i
     where (i ->> 'odoo_template_id') is not null
    on conflict do nothing;

    update public.analytics_sessions set event_count = event_count + 1, last_activity_at = now() where id = v_session;

    if v_cart is not null then
      update public.analytics_carts c set
        converted_at = now(), order_id = v_order, odoo_sale_order_id = v_sale, updated_at = now(),
        user_id = coalesce(c.user_id, v_user),
        -- Converted after having gone quiet: a recovered conversion.
        abandoned_at = case when c.abandoned_at is null and c.current_item_count > 0
                                 and c.last_activity_at <= now() - interval '30 minutes'
                            then c.last_activity_at + interval '30 minutes' else c.abandoned_at end,
        returned_at = case when c.current_item_count > 0 and c.last_activity_at <= now() - interval '30 minutes'
                           then now() else c.returned_at end
      where c.id = v_cart and c.visitor_id = v_visitor and c.converted_at is null;
    end if;
  end if;

  return jsonb_build_object('ok', true, 'duplicate', n = 0);
end;
$$;

revoke all on function public.analytics_ingest_batch(jsonb) from public, anon, authenticated;
revoke all on function public.analytics_set_session_geo(uuid, text, text, text, text) from public, anon, authenticated;
revoke all on function public.analytics_record_purchase(jsonb) from public, anon, authenticated;
grant execute on function public.analytics_ingest_batch(jsonb) to service_role;
grant execute on function public.analytics_set_session_geo(uuid, text, text, text, text) to service_role;
grant execute on function public.analytics_record_purchase(jsonb) to service_role;

-- ===== 20260921100200_analytics_reporting_core.sql =====
-- Analytics reporting, part 1: traffic / engagement / acquisition / geography / audience.
--
-- Conventions shared by every admin_analytics_* function:
--  * SECURITY DEFINER + explicit role check (private.analytics_require) as the FIRST statement.
--    Authorization is enforced here in the database, never in the browser. Anonymous callers have
--    no EXECUTE grant at all.
--  * Period semantics ("cohort by session start"): a period contains the sessions that STARTED in
--    [p_start, p_end); every page view / event / order metric is that cohort's activity. Cart
--    metrics use the cart's last activity instead (documented in delite-analytics.md).
--  * p_filters (jsonb): audience all|logged_in|anonymous, device, country, source, include_internal,
--    include_test. Test traffic and internal/staff traffic are EXCLUDED unless asked for.
--  * Timezone: buckets/labels use p_tz (default Asia/Kolkata); storage stays timestamptz/UTC.

-- ---------------------------------------------------------------------------------------------
-- Authorization + identity helpers (private schema: not exposed through the API)
-- ---------------------------------------------------------------------------------------------
create or replace function private.analytics_require(p_roles text[])
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not private.has_admin_role(p_roles::public.admin_role[]) then
    raise exception 'analytics: forbidden' using errcode = '42501';
  end if;
end;
$$;

-- Customer identity for admin views. Name/email/phone are shown in full only to owner/admin/
-- support; the analytics role sees a masked email and no name/phone (need-to-know).
create or replace function private.analytics_identity(p_user uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_reveal boolean := private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[]);
  v_email text; v_name text; v_phone text;
begin
  if p_user is null then return jsonb_build_object('kind', 'anonymous'); end if;
  select u.email into v_email from auth.users u where u.id = p_user;
  select pr.full_name, pr.phone into v_name, v_phone from public.profiles pr where pr.id = p_user;
  if v_reveal then
    return jsonb_build_object('kind', 'customer', 'user_id', p_user, 'name', v_name, 'email', v_email,
                              'phone', v_phone, 'revealed', true);
  end if;
  return jsonb_build_object('kind', 'customer', 'user_id', p_user, 'name', null,
    'email', case when v_email is null then null else left(v_email, 1) || '***@' || split_part(v_email, '@', 2) end,
    'phone', null, 'revealed', false);
end;
$$;

create or replace function private.analytics_sessions_in(p_start timestamptz, p_end timestamptz, p_filters jsonb)
returns setof public.analytics_sessions
language sql
stable
security definer
set search_path = ''
as $$
  select s.*
    from public.analytics_sessions s
   where s.started_at >= p_start and s.started_at < p_end
     and (coalesce((p_filters ->> 'include_test')::boolean, false) or not s.is_test)
     and (coalesce((p_filters ->> 'include_internal')::boolean, false) or not s.is_internal)
     and (coalesce(p_filters ->> 'audience', 'all') = 'all'
          or (p_filters ->> 'audience' = 'logged_in' and s.user_id is not null)
          or (p_filters ->> 'audience' = 'anonymous' and s.user_id is null))
     and (nullif(p_filters ->> 'device', '') is null or s.device_type = p_filters ->> 'device')
     and (nullif(p_filters ->> 'country', '') is null or s.country_code = p_filters ->> 'country')
     and (nullif(p_filters ->> 'region', '') is null or s.region = p_filters ->> 'region')
     and (nullif(p_filters ->> 'source', '') is null or s.source_channel = p_filters ->> 'source')
$$;

-- One row per session in the period plus its funnel flags and purchase totals. Reused by most
-- reports so "sessions that added to cart" means exactly the same thing everywhere.
create or replace function private.analytics_facts(p_start timestamptz, p_end timestamptz, p_filters jsonb)
returns table (
  id uuid, visitor_id uuid, user_id uuid, started_at timestamptz, landing_path text, source_channel text,
  referrer_domain text, utm_source text, utm_medium text, utm_campaign text,
  device_type text, browser_family text, os_family text,
  country_code text, country_name text, region text, city text,
  is_returning_visitor boolean, page_view_count integer, event_count integer, engaged_seconds numeric,
  has_product_view boolean, has_add boolean, has_cart_view boolean, has_checkout boolean,
  has_purchase boolean, has_search boolean, orders integer, revenue numeric)
language sql
stable
security definer
set search_path = ''
as $$
  with sess as materialized (select * from private.analytics_sessions_in(p_start, p_end, p_filters)),
  f as (
    select e.session_id,
      bool_or(e.event_name = 'product_view') as has_product_view,
      bool_or(e.event_name = 'add_to_cart') as has_add,
      bool_or(e.event_name = 'cart_viewed') as has_cart_view,
      bool_or(e.event_name = 'checkout_started') as has_checkout,
      bool_or(e.event_name = 'purchase') as has_purchase,
      bool_or(e.event_name = 'search_submitted') as has_search,
      count(*) filter (where e.event_name = 'purchase')::integer as orders,
      coalesce(sum(e.value) filter (where e.event_name = 'purchase'), 0) as revenue
    from public.analytics_events e
    where e.session_id in (select sess.id from sess)
    group by e.session_id)
  select s.id, s.visitor_id, s.user_id, s.started_at, s.landing_path, s.source_channel, s.referrer_domain,
         s.utm_source, s.utm_medium, s.utm_campaign, s.device_type, s.browser_family, s.os_family,
         s.country_code, s.country_name, s.region, s.city, s.is_returning_visitor,
         s.page_view_count, s.event_count, s.engaged_seconds,
         coalesce(f.has_product_view, false), coalesce(f.has_add, false), coalesce(f.has_cart_view, false),
         coalesce(f.has_checkout, false), coalesce(f.has_purchase, false), coalesce(f.has_search, false),
         coalesce(f.orders, 0), coalesce(f.revenue, 0)
    from sess s left join f on f.session_id = s.id
$$;

-- Carts whose last activity (or creation, p_by='created') falls in the period, with lifecycle status
-- (private.analytics_cart_status).
drop function if exists private.analytics_carts_in(timestamptz, timestamptz, jsonb);
create or replace function private.analytics_carts_in(p_start timestamptz, p_end timestamptz, p_filters jsonb, p_by text default 'activity')
returns setof private.analytics_cart_status
language sql
stable
security definer
set search_path = ''
as $$
  select c.*
    from private.analytics_cart_status c
    left join public.analytics_sessions s on s.id = coalesce(c.last_session_id, c.session_id)
   where (case when p_by = 'created' then c.created_at else c.last_activity_at end) >= p_start
     and (case when p_by = 'created' then c.created_at else c.last_activity_at end) < p_end
     and (coalesce((p_filters ->> 'include_test')::boolean, false) or not c.is_test)
     and (coalesce((p_filters ->> 'include_internal')::boolean, false) or not coalesce(s.is_internal, false))
     and (coalesce(p_filters ->> 'audience', 'all') = 'all'
          or (p_filters ->> 'audience' = 'logged_in' and c.user_id is not null)
          or (p_filters ->> 'audience' = 'anonymous' and c.user_id is null))
     and (nullif(p_filters ->> 'device', '') is null or s.device_type = p_filters ->> 'device')
     and (nullif(p_filters ->> 'country', '') is null or s.country_code = p_filters ->> 'country')
     and (nullif(p_filters ->> 'source', '') is null or s.source_channel = p_filters ->> 'source')
$$;

revoke all on function private.analytics_require(text[]) from public, anon, authenticated;
revoke all on function private.analytics_identity(uuid) from public, anon, authenticated;
revoke all on function private.analytics_sessions_in(timestamptz, timestamptz, jsonb) from public, anon, authenticated;
revoke all on function private.analytics_facts(timestamptz, timestamptz, jsonb) from public, anon, authenticated;
revoke all on function private.analytics_carts_in(timestamptz, timestamptz, jsonb, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------
-- Overview KPIs (one period; the client calls it twice for period-over-period comparison)
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_overview(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);

  with facts as materialized (select * from private.analytics_facts(p_start, p_end, p_filters)),
  sess as (
    select
      count(*) as sessions,
      count(distinct visitor_id) as unique_visitors,
      count(distinct user_id) as logged_in_users,
      count(distinct visitor_id) filter (where not is_returning_visitor) as new_visitors,
      count(*) filter (where user_id is not null) as logged_in_sessions,
      count(*) filter (where has_product_view) as product_view_sessions,
      count(*) filter (where has_add) as add_sessions,
      count(*) filter (where has_cart_view) as cart_view_sessions,
      count(*) filter (where has_checkout) as checkout_sessions,
      count(*) filter (where has_purchase) as purchase_sessions,
      coalesce(sum(orders), 0) as orders,
      coalesce(sum(revenue), 0) as revenue,
      coalesce(sum(engaged_seconds), 0) as engaged_total,
      count(*) filter (where engaged_seconds > 0) as engaged_sessions,
      percentile_cont(0.5) within group (order by engaged_seconds) filter (where engaged_seconds > 0) as median_engaged,
      -- Low-engagement ("bounce") session: exactly one page view, < 10 s active time, and no
      -- tracked interaction (no cart/search/wishlist/checkout/click event).
      count(*) filter (where page_view_count <= 1 and engaged_seconds < 10 and event_count = 0) as low_engagement_sessions,
      coalesce(sum(page_view_count), 0) as session_page_views
    from facts),
  ev as (
    select
      count(*) filter (where e.event_name = 'product_view') as product_views,
      count(*) filter (where e.event_name = 'add_to_cart') as add_to_carts,
      count(*) filter (where e.event_name = 'remove_from_cart') as removes,
      count(*) filter (where e.event_name = 'checkout_started') as checkout_starts,
      count(*) filter (where e.event_name = 'wishlist_add') as wishlist_adds,
      count(*) filter (where e.event_name = 'search_submitted') as searches,
      count(*) filter (where e.event_name = 'search_zero_results') as zero_result_searches,
      count(distinct e.session_id) filter (where e.event_name = 'wishlist_add') as wishlist_sessions
    from public.analytics_events e where e.session_id in (select id from facts)),
  pv as (
    select count(*) as page_views
      from public.analytics_page_views v where v.session_id in (select id from facts)),
  ttf as (
    -- Time to first product view / first add-to-cart, from session start (sessions that had one).
    select
      percentile_cont(0.5) within group (order by extract(epoch from (fp.first_pv - f.started_at))) as median_secs_to_product,
      percentile_cont(0.5) within group (order by extract(epoch from (fa.first_add - f.started_at))) as median_secs_to_add
    from facts f
    left join lateral (select min(e.occurred_at) as first_pv from public.analytics_events e where e.session_id = f.id and e.event_name = 'product_view') fp on true
    left join lateral (select min(e.occurred_at) as first_add from public.analytics_events e where e.session_id = f.id and e.event_name = 'add_to_cart') fa on true),
  carts as (
    select
      count(*) filter (where c.status = 'abandoned') as abandoned_carts,
      coalesce(sum(c.observed_cart_value) filter (where c.status = 'abandoned'), 0) as abandoned_value,
      count(*) filter (where c.status = 'converted') as converted_carts,
      count(*) filter (where c.recovered) as recovered_carts,
      count(*) filter (where c.status = 'active') as active_carts
    from private.analytics_carts_in(p_start, p_end, p_filters) c),
  since as (
    select min(s.started_at) as first_tracked_at
      from public.analytics_sessions s
     where coalesce((p_filters ->> 'include_test')::boolean, false) or not s.is_test)
  select jsonb_build_object(
    'sessions', sess.sessions, 'unique_visitors', sess.unique_visitors, 'logged_in_users', sess.logged_in_users,
    'new_visitors', sess.new_visitors, 'returning_visitors', sess.unique_visitors - sess.new_visitors,
    'logged_in_sessions', sess.logged_in_sessions,
    'page_views', pv.page_views,
    'product_views', ev.product_views, 'add_to_carts', ev.add_to_carts, 'removes', ev.removes,
    'checkout_starts', ev.checkout_starts, 'wishlist_adds', ev.wishlist_adds,
    'searches', ev.searches, 'zero_result_searches', ev.zero_result_searches,
    'product_view_sessions', sess.product_view_sessions, 'add_sessions', sess.add_sessions,
    'cart_view_sessions', sess.cart_view_sessions, 'checkout_sessions', sess.checkout_sessions,
    'purchase_sessions', sess.purchase_sessions,
    'orders', sess.orders, 'revenue', sess.revenue,
    'avg_engaged_per_session', case when sess.sessions > 0 then round(sess.engaged_total / sess.sessions, 2) end,
    'avg_engaged_per_visitor', case when sess.unique_visitors > 0 then round(sess.engaged_total / sess.unique_visitors, 2) end,
    'median_engaged_per_session', round(sess.median_engaged::numeric, 2),
    'engaged_sessions', sess.engaged_sessions,
    'low_engagement_sessions', sess.low_engagement_sessions,
    'pages_per_session', case when sess.sessions > 0 then round(pv.page_views::numeric / sess.sessions, 2) end,
    'products_viewed_per_session', case when sess.sessions > 0 then round(ev.product_views::numeric / sess.sessions, 2) end,
    'median_secs_to_first_product', round(ttf.median_secs_to_product::numeric, 1),
    'median_secs_to_first_add', round(ttf.median_secs_to_add::numeric, 1),
    'wishlist_sessions', ev.wishlist_sessions,
    'abandoned_carts', carts.abandoned_carts, 'abandoned_value', carts.abandoned_value,
    'converted_carts', carts.converted_carts, 'recovered_carts', carts.recovered_carts, 'active_carts', carts.active_carts,
    'first_tracked_at', since.first_tracked_at)
  into res
  from sess, ev, pv, ttf, carts, since;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Time series (hour | day | week buckets, zero-filled, in the business timezone)
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_timeseries(
  p_start timestamptz, p_end timestamptz, p_bucket text default 'day',
  p_filters jsonb default '{}'::jsonb, p_tz text default 'Asia/Kolkata')
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb; v_unit text := case when p_bucket in ('hour', 'day', 'week') then p_bucket else 'day' end;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select * from private.analytics_facts(p_start, p_end, p_filters)),
  buckets as (
    select generate_series(
      date_trunc(v_unit, p_start at time zone p_tz),
      date_trunc(v_unit, (p_end - interval '1 second') at time zone p_tz),
      ('1 ' || v_unit)::interval) as b),
  s as (
    select date_trunc(v_unit, started_at at time zone p_tz) as b, count(*) sessions,
           count(distinct visitor_id) visitors, coalesce(sum(orders), 0) orders, coalesce(sum(revenue), 0) revenue
      from sess group by 1),
  v as (
    select date_trunc(v_unit, pv.started_at at time zone p_tz) as b, count(*) page_views
      from public.analytics_page_views pv where pv.session_id in (select id from sess) group by 1)
  select coalesce(jsonb_agg(jsonb_build_object(
    'bucket', to_char(buckets.b, 'YYYY-MM-DD"T"HH24:MI:SS'),
    'visitors', coalesce(s.visitors, 0), 'sessions', coalesce(s.sessions, 0),
    'page_views', coalesce(v.page_views, 0), 'orders', coalesce(s.orders, 0),
    'revenue', coalesce(s.revenue, 0)) order by buckets.b), '[]'::jsonb)
  into res
  from buckets left join s on s.b = buckets.b left join v on v.b = buckets.b;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Conversion funnel: distinct SESSIONS and distinct VISITORS at each step (never event counts)
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_funnel(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with facts as materialized (select * from private.analytics_facts(p_start, p_end, p_filters)),
  steps as (
    select
      count(*) as sessions_total, count(distinct visitor_id) as visitors_total,
      count(*) filter (where has_product_view) as sessions_product,
      count(distinct visitor_id) filter (where has_product_view) as visitors_product,
      count(*) filter (where has_add) as sessions_add,
      count(distinct visitor_id) filter (where has_add) as visitors_add,
      count(*) filter (where has_cart_view) as sessions_cart,
      count(distinct visitor_id) filter (where has_cart_view) as visitors_cart,
      count(*) filter (where has_checkout) as sessions_checkout,
      count(distinct visitor_id) filter (where has_checkout) as visitors_checkout,
      count(*) filter (where has_purchase) as sessions_purchase,
      count(distinct visitor_id) filter (where has_purchase) as visitors_purchase
    from facts),
  co as (
    select
      count(*) filter (where e.event_name = 'checkout_started') as started,
      count(*) filter (where e.event_name = 'checkout_completed') as completed_client,
      count(*) filter (where e.event_name = 'checkout_failed') as failed,
      count(*) filter (where e.event_name = 'purchase') as purchased
    from public.analytics_events e where e.session_id in (select id from facts)),
  cs as (
    select coalesce(jsonb_object_agg(step, n), '{}'::jsonb) as steps
      from (select coalesce(e.metadata ->> 'step', 'unknown') as step, count(*) as n
              from public.analytics_events e
             where e.event_name = 'checkout_step_viewed' and e.session_id in (select id from facts)
             group by 1) x)
  select jsonb_build_object(
    'steps', jsonb_build_array(
      jsonb_build_object('key', 'sessions', 'label', 'Sessions', 'sessions', steps.sessions_total, 'visitors', steps.visitors_total),
      jsonb_build_object('key', 'product', 'label', 'Product viewers', 'sessions', steps.sessions_product, 'visitors', steps.visitors_product),
      jsonb_build_object('key', 'add', 'label', 'Added to cart', 'sessions', steps.sessions_add, 'visitors', steps.visitors_add),
      jsonb_build_object('key', 'cart', 'label', 'Viewed cart', 'sessions', steps.sessions_cart, 'visitors', steps.visitors_cart),
      jsonb_build_object('key', 'checkout', 'label', 'Started checkout', 'sessions', steps.sessions_checkout, 'visitors', steps.visitors_checkout),
      jsonb_build_object('key', 'purchase', 'label', 'Purchased', 'sessions', steps.sessions_purchase, 'visitors', steps.visitors_purchase)),
    'checkout', jsonb_build_object('started', co.started, 'completed_client', co.completed_client,
                                   'failed', co.failed, 'purchased', co.purchased, 'step_views', cs.steps))
  into res from steps, co, cs;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Pages
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_pages(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb, p_limit integer default 300)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select id from private.analytics_sessions_in(p_start, p_end, p_filters)),
  pv as (
    select v.id, v.session_id, v.visitor_id, v.path, v.page_type, v.engaged_seconds, v.max_scroll_percent,
           v.is_entrance,
           (row_number() over (partition by v.session_id order by v.started_at desc) = 1) as is_exit
      from public.analytics_page_views v where v.session_id in (select id from sess)),
  atc as (
    select e.page_view_id, count(*) as n from public.analytics_events e
     where e.event_name = 'add_to_cart' and e.page_view_id is not null and e.session_id in (select id from sess)
     group by e.page_view_id),
  agg as (
    select pv.path, min(pv.page_type) as page_type, count(*) as views,
           count(distinct pv.visitor_id) as unique_visitors,
           round(avg(pv.engaged_seconds), 2) as avg_engaged,
           round((percentile_cont(0.5) within group (order by pv.engaged_seconds))::numeric, 2) as median_engaged,
           round(avg(pv.max_scroll_percent), 1) as avg_scroll,
           count(*) filter (where pv.is_entrance) as entrances,
           count(*) filter (where pv.is_exit) as exits,
           coalesce(sum(atc.n), 0) as add_to_carts
      from pv left join atc on atc.page_view_id = pv.id
     group by pv.path)
  select coalesce(jsonb_agg(to_jsonb(a) order by a.views desc), '[]'::jsonb)
    into res from (select * from agg order by views desc limit p_limit) a;
  return res;
end;
$$;

create or replace function public.admin_analytics_page_detail(
  p_path text, p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb,
  p_tz text default 'Asia/Kolkata')
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select * from private.analytics_sessions_in(p_start, p_end, p_filters)),
  allpv as (
    select v.*, lead(v.path) over (partition by v.session_id order by v.started_at) as next_path,
           (row_number() over (partition by v.session_id order by v.started_at desc) = 1) as is_exit
      from public.analytics_page_views v where v.session_id in (select id from sess)),
  pv as (select * from allpv where path = p_path),
  totals as (
    select count(*) as views, count(distinct visitor_id) as unique_visitors,
           round(avg(engaged_seconds), 2) as avg_engaged,
           round((percentile_cont(0.5) within group (order by engaged_seconds))::numeric, 2) as median_engaged,
           round(avg(max_scroll_percent), 1) as avg_scroll,
           count(*) filter (where is_entrance) as entrances, count(*) filter (where is_exit) as exits
      from pv),
  daily as (
    select to_char(date_trunc('day', started_at at time zone p_tz), 'YYYY-MM-DD') as day, count(*) as views
      from pv group by 1),
  scroll as (
    select count(*) filter (where max_scroll_percent < 25) as b0, count(*) filter (where max_scroll_percent >= 25 and max_scroll_percent < 50) as b25,
           count(*) filter (where max_scroll_percent >= 50 and max_scroll_percent < 75) as b50,
           count(*) filter (where max_scroll_percent >= 75 and max_scroll_percent < 90) as b75,
           count(*) filter (where max_scroll_percent >= 90) as b90
      from pv),
  srcs as (
    select s.source_channel as k, count(*) as n from pv join sess s on s.id = pv.session_id group by 1 order by 2 desc limit 8),
  devs as (
    select coalesce(s.device_type, 'unknown') as k, count(*) as n from pv join sess s on s.id = pv.session_id group by 1 order by 2 desc),
  geos as (
    select coalesce(s.country_code, '??') as country, coalesce(s.region, 'Unknown') as region, coalesce(s.city, 'Unknown') as city, count(*) as n
      from pv join sess s on s.id = pv.session_id group by 1, 2, 3 order by 4 desc limit 10),
  nexts as (
    select coalesce(next_path, '(exit)') as k, count(*) as n from pv group by 1 order by 2 desc limit 8),
  prevs as (
    select coalesce(referrer_path, '(entrance)') as k, count(*) as n from pv group by 1 order by 2 desc limit 8)
  select jsonb_build_object(
    'path', p_path,
    'totals', (select to_jsonb(totals) from totals),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object('day', day, 'views', views) order by day), '[]'::jsonb) from daily),
    'scroll', (select to_jsonb(scroll) from scroll),
    'sources', (select coalesce(jsonb_agg(jsonb_build_object('label', k, 'n', n)), '[]'::jsonb) from srcs),
    'devices', (select coalesce(jsonb_agg(jsonb_build_object('label', k, 'n', n)), '[]'::jsonb) from devs),
    'geography', (select coalesce(jsonb_agg(jsonb_build_object('country', country, 'region', region, 'city', city, 'n', n)), '[]'::jsonb) from geos),
    'next_pages', (select coalesce(jsonb_agg(jsonb_build_object('label', k, 'n', n)), '[]'::jsonb) from nexts),
    'previous_pages', (select coalesce(jsonb_agg(jsonb_build_object('label', k, 'n', n)), '[]'::jsonb) from prevs))
  into res;
  return res;
end;
$$;

-- Landing pages (session entrance) and exit pages (last page of the session).
create or replace function public.admin_analytics_landing_exit(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb, p_limit integer default 100)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with facts as materialized (select * from private.analytics_facts(p_start, p_end, p_filters)),
  entr as (
    select coalesce((select v.path from public.analytics_page_views v where v.session_id = f.id and v.is_entrance limit 1), f.landing_path) as path, f.*
      from facts f),
  landing as (
    select path, count(*) as sessions, count(distinct visitor_id) as visitors,
           round(avg(engaged_seconds), 2) as avg_engaged,
           count(*) filter (where page_view_count <= 1 and engaged_seconds < 10 and event_count = 0) as low_engagement,
           count(*) filter (where has_add) as add_sessions,
           count(*) filter (where has_purchase) as purchase_sessions,
           coalesce(sum(revenue), 0) as revenue
      from entr group by path),
  lastpv as (
    select distinct on (v.session_id) v.session_id, v.path
      from public.analytics_page_views v where v.session_id in (select id from facts)
     order by v.session_id, v.started_at desc),
  exits as (
    select l.path, count(*) as exits, count(*) filter (where f.has_purchase) as after_purchase
      from lastpv l join facts f on f.id = l.session_id group by l.path),
  totals as (select count(*) as sessions from facts)
  select jsonb_build_object(
    'landing', (select coalesce(jsonb_agg(to_jsonb(x) order by x.sessions desc), '[]'::jsonb)
                  from (select * from landing order by sessions desc limit p_limit) x),
    'exits', (select coalesce(jsonb_agg(to_jsonb(x) order by x.exits desc), '[]'::jsonb)
                from (select * from exits order by exits desc limit p_limit) x),
    'total_sessions', (select sessions from totals))
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Acquisition, devices, geography, audience
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_sources(
  p_start timestamptz, p_end timestamptz, p_group text default 'channel',
  p_filters jsonb default '{}'::jsonb, p_limit integer default 100)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with facts as materialized (select * from private.analytics_facts(p_start, p_end, p_filters)),
  keyed as (
    select f.*,
      case p_group
        when 'source_medium' then coalesce(f.utm_source, f.referrer_domain, '(direct)') || ' / ' || coalesce(f.utm_medium, case when f.referrer_domain is null then '(none)' else 'referral' end)
        when 'campaign' then f.utm_campaign
        when 'referrer' then f.referrer_domain
        else f.source_channel end as k
      from facts f),
  agg as (
    select k as label, count(*) as sessions, count(distinct visitor_id) as visitors,
           round(avg(engaged_seconds), 2) as avg_engaged,
           count(*) filter (where has_add) as add_sessions,
           count(*) filter (where has_checkout) as checkout_sessions,
           count(*) filter (where has_purchase) as purchase_sessions,
           coalesce(sum(orders), 0) as orders, coalesce(sum(revenue), 0) as revenue,
           min(utm_source) as utm_source, min(utm_medium) as utm_medium
      from keyed where k is not null group by k)
  select coalesce(jsonb_agg(to_jsonb(a) order by a.sessions desc), '[]'::jsonb)
    into res from (select * from agg order by sessions desc limit p_limit) a;
  return res;
end;
$$;

create or replace function public.admin_analytics_devices(
  p_start timestamptz, p_end timestamptz, p_group text default 'device', p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with facts as materialized (select * from private.analytics_facts(p_start, p_end, p_filters)),
  keyed as (
    select f.*, coalesce(case p_group when 'browser' then f.browser_family when 'os' then f.os_family else f.device_type end, 'unknown') as k
      from facts f),
  agg as (
    select k as label, count(*) as sessions, count(distinct visitor_id) as visitors,
           round(avg(engaged_seconds), 2) as avg_engaged,
           count(*) filter (where has_add) as add_sessions,
           count(*) filter (where has_checkout) as checkout_sessions,
           count(*) filter (where has_purchase) as purchase_sessions,
           coalesce(sum(orders), 0) as orders, coalesce(sum(revenue), 0) as revenue
      from keyed group by k)
  select coalesce(jsonb_agg(to_jsonb(a) order by a.sessions desc), '[]'::jsonb) into res from agg a;
  return res;
end;
$$;

create or replace function public.admin_analytics_geography(
  p_start timestamptz, p_end timestamptz, p_level text default 'country',
  p_filters jsonb default '{}'::jsonb, p_limit integer default 100)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with facts as materialized (select * from private.analytics_facts(p_start, p_end, p_filters)),
  keyed as (
    select f.*,
      case p_level when 'city' then coalesce(f.city, 'Unknown') when 'region' then coalesce(f.region, 'Unknown')
        else coalesce(f.country_name, f.country_code, 'Unknown') end as label,
      case p_level when 'city' then coalesce(f.region, '') when 'region' then coalesce(f.country_name, f.country_code, '') else '' end as parent
      from facts f),
  pvs as (
    select v.session_id, count(*) as n from public.analytics_page_views v
     where v.session_id in (select id from facts) group by v.session_id),
  agg as (
    select k.label, min(k.parent) as parent, min(k.country_code) as country_code, count(*) as sessions, count(distinct k.visitor_id) as visitors,
           coalesce(sum(pvs.n), 0) as page_views,
           count(*) filter (where k.has_add) as add_sessions,
           count(*) filter (where k.has_purchase) as purchase_sessions,
           coalesce(sum(k.orders), 0) as orders, coalesce(sum(k.revenue), 0) as revenue
      from keyed k left join pvs on pvs.session_id = k.id group by k.label)
  select coalesce(jsonb_agg(to_jsonb(a) order by a.sessions desc), '[]'::jsonb)
    into res from (select * from agg order by sessions desc limit p_limit) a;
  return res;
end;
$$;

create or replace function public.admin_analytics_audience(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with facts as materialized (select * from private.analytics_facts(p_start, p_end, p_filters)),
  seg as (
    select
      count(*) filter (where user_id is null) as anon_sessions,
      count(*) filter (where user_id is null and has_purchase) as anon_purchase_sessions,
      count(*) filter (where user_id is not null) as user_sessions,
      count(*) filter (where user_id is not null and has_purchase) as user_purchase_sessions,
      count(*) filter (where not is_returning_visitor) as new_sessions,
      count(*) filter (where not is_returning_visitor and has_purchase) as new_purchase_sessions,
      count(*) filter (where is_returning_visitor) as returning_sessions,
      count(*) filter (where is_returning_visitor and has_purchase) as returning_purchase_sessions
    from facts),
  purchasers as (
    -- Visitors who bought in the period: how many sessions / days did it take (tracked history only).
    select f.visitor_id,
           (select count(*) from public.analytics_sessions s2 where s2.visitor_id = f.visitor_id and s2.started_at <= max(f.started_at)) as sessions_to_purchase,
           extract(epoch from (max(f.started_at) - (select min(s3.started_at) from public.analytics_sessions s3 where s3.visitor_id = f.visitor_id))) / 86400.0 as days_to_purchase
      from facts f where f.has_purchase group by f.visitor_id),
  repeat_buyers as (
    select count(*) filter (where n >= 2) as repeat_purchasers, count(*) as purchasers
      from (select coalesce(e.user_id::text, e.visitor_id::text) as who, count(*) as n
              from public.analytics_events e
             where e.event_name = 'purchase' and e.session_id in (select id from facts) group by 1) x)
  select jsonb_build_object(
    'segments', (select to_jsonb(seg) from seg),
    'purchasers', (select count(*) from purchasers),
    'avg_sessions_to_purchase', (select round(avg(sessions_to_purchase), 2) from purchasers),
    'avg_days_to_purchase', (select round(avg(days_to_purchase)::numeric, 2) from purchasers),
    'repeat_purchasers', (select repeat_purchasers from repeat_buyers))
  into res;
  return res;
end;
$$;

-- "Active recently" — sessions with activity in the last N minutes. Deliberately NOT "online now":
-- the collector only hears from a visitor when they act or a tab is hidden/left.
create or replace function public.admin_analytics_recent_activity(
  p_minutes integer default 15, p_filters jsonb default '{}'::jsonb, p_limit integer default 50)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  select coalesce(jsonb_agg(to_jsonb(r) order by r.last_activity_at desc), '[]'::jsonb) into res
  from (
    select s.id as session_id, s.started_at, s.last_activity_at, s.country_code, s.country_name, s.region, s.city,
           s.device_type, s.browser_family, s.source_channel, s.page_view_count, s.engaged_seconds, s.is_test,
           lp.path as last_path, c.observed_cart_value as cart_value, c.current_item_count as cart_items,
           private.analytics_identity(s.user_id) as identity
      from public.analytics_sessions s
      left join lateral (select v.path from public.analytics_page_views v where v.session_id = s.id order by v.started_at desc limit 1) lp on true
      left join lateral (select ac.observed_cart_value, ac.current_item_count from public.analytics_carts ac
                          where ac.last_session_id = s.id and ac.converted_at is null order by ac.last_activity_at desc limit 1) c on true
     where s.last_activity_at >= now() - make_interval(mins => least(greatest(p_minutes, 1), 120))
       and (coalesce((p_filters ->> 'include_test')::boolean, false) or not s.is_test)
       and (coalesce((p_filters ->> 'include_internal')::boolean, false) or not s.is_internal)
     order by s.last_activity_at desc
     limit least(p_limit, 100)) r;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Grants: authenticated only (each function enforces its own role check on entry)
-- ---------------------------------------------------------------------------------------------
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname in (
       'admin_analytics_overview', 'admin_analytics_timeseries', 'admin_analytics_funnel',
       'admin_analytics_pages', 'admin_analytics_page_detail', 'admin_analytics_landing_exit',
       'admin_analytics_sources', 'admin_analytics_devices', 'admin_analytics_geography',
       'admin_analytics_audience', 'admin_analytics_recent_activity')
  loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;

