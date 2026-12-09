-- =====================================================================================================
-- DELITE STORE BACKEND - MASTER SQL.  Paste ALL of this into Dashboard > SQL Editor > New query, press Run once.
--   * For the project that already has the Delite demo tables (products, newsletter_signups, models bucket).
--   * NOT re-runnable: if it stops with an error, send the error text; do not run it a second time.
--   * If the dashboard asks to confirm "destructive operations", confirm (DROP POLICY / FUNCTION IF EXISTS only).
--   * The LAST block makes one account the admin owner: create that Auth user first (Authentication > Users >
--     Add user, tick Auto Confirm) and replace you@example.com there (one place). Skipping it is fine; run first-admin.sql later.
--   * 60 migrations: 20260917100817 .. 20261207150100
-- =====================================================================================================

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

-- ===== 20260921100300_analytics_reporting_commerce.sql =====
-- Analytics reporting, part 2: products / carts / search / recommendations / journeys / insights /
-- maintenance. Same conventions as part 1 (SECURITY DEFINER + role check first; cohort-by-session-
-- start periods; cart metrics by last activity; test + internal traffic excluded by default).
--
-- Role matrix (documented in delite-analytics.md):
--   aggregates ............ owner, admin, analytics
--   cart lists / journeys .. owner, admin, analytics, support   (need-to-know for follow-up)
--   customer identity ...... full name/email/phone only for owner, admin, support (masked otherwise)
--   customer journey ....... owner, admin, support
--   maintenance ............ owner, admin (test-data purge / internal visitors); owner (retention purge)

-- ---------------------------------------------------------------------------------------------
-- Products
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_products(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb, p_limit integer default 500)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select id, visitor_id from private.analytics_sessions_in(p_start, p_end, p_filters)),
  ev as (
    select e.* from public.analytics_events e
     where e.session_id in (select id from sess) and e.odoo_template_id is not null),
  ev_agg as (
    select odoo_template_id as t,
      count(*) filter (where event_name = 'product_view') as views,
      count(distinct visitor_id) filter (where event_name = 'product_view') as unique_viewers,
      count(distinct session_id) filter (where event_name = 'product_view') as view_sessions,
      count(*) filter (where event_name = 'add_to_cart') as adds,
      coalesce(sum(quantity) filter (where event_name = 'add_to_cart'), 0) as units_added,
      count(distinct session_id) filter (where event_name = 'add_to_cart') as add_sessions,
      count(*) filter (where event_name = 'remove_from_cart') as removes,
      count(*) filter (where event_name = 'wishlist_add') as wishlist_adds,
      count(*) filter (where event_name = 'recommendation_impression') as rec_impressions,
      count(*) filter (where event_name = 'recommendation_click') as rec_clicks,
      count(*) filter (where event_name = 'recommendation_add_to_cart') as rec_adds
    from ev group by odoo_template_id),
  cart_agg as (
    select ci.odoo_template_id as t,
      count(distinct c.id) filter (where c.checkout_started_at is not null) as checkout_carts,
      count(distinct c.id) filter (where c.status = 'abandoned') as abandoned_carts,
      coalesce(sum(ci.observed_line_value) filter (where c.status = 'abandoned'), 0) as abandoned_value
    from private.analytics_carts_in(p_start, p_end, p_filters) c
    join public.analytics_cart_items ci on ci.cart_id = c.id and ci.removed_at is null
    group by ci.odoo_template_id),
  ord_agg as (
    select oi.odoo_template_id as t, count(distinct oi.order_id) as orders, sum(oi.quantity) as units_sold,
           coalesce(sum(oi.observed_line_value), 0) as revenue
      from public.analytics_order_items oi where oi.session_id in (select id from sess) group by oi.odoo_template_id),
  keys as (select t from ev_agg union select t from cart_agg union select t from ord_agg)
  select coalesce(jsonb_agg(to_jsonb(r) order by r.views desc, r.adds desc), '[]'::jsonb) into res
  from (
    select k.t as odoo_template_id,
      coalesce(e.views, 0) as views, coalesce(e.unique_viewers, 0) as unique_viewers, coalesce(e.view_sessions, 0) as view_sessions,
      coalesce(e.adds, 0) as adds, coalesce(e.units_added, 0) as units_added, coalesce(e.add_sessions, 0) as add_sessions,
      coalesce(e.removes, 0) as removes, coalesce(e.wishlist_adds, 0) as wishlist_adds,
      coalesce(c.checkout_carts, 0) as checkout_carts, coalesce(c.abandoned_carts, 0) as abandoned_carts,
      coalesce(c.abandoned_value, 0) as abandoned_value,
      coalesce(o.orders, 0) as orders, coalesce(o.units_sold, 0) as units_sold, coalesce(o.revenue, 0) as revenue,
      coalesce(e.rec_impressions, 0) as rec_impressions, coalesce(e.rec_clicks, 0) as rec_clicks, coalesce(e.rec_adds, 0) as rec_adds
    from keys k
    left join ev_agg e on e.t = k.t left join cart_agg c on c.t = k.t left join ord_agg o on o.t = k.t
    order by coalesce(e.views, 0) desc, coalesce(e.adds, 0) desc
    limit p_limit) r;
  return res;
end;
$$;

create or replace function public.admin_analytics_product_detail(
  p_template_id integer, p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb,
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
  ev as (select e.* from public.analytics_events e where e.session_id in (select id from sess) and e.odoo_template_id = p_template_id),
  funnel as (
    select count(distinct session_id) filter (where event_name = 'product_view') as view_sessions,
           count(*) filter (where event_name = 'product_view') as views,
           count(distinct visitor_id) filter (where event_name = 'product_view') as unique_viewers,
           count(distinct session_id) filter (where event_name = 'add_to_cart') as add_sessions,
           count(*) filter (where event_name = 'add_to_cart') as adds,
           count(*) filter (where event_name = 'remove_from_cart') as removes
      from ev),
  cart_stats as (
    select count(distinct c.id) filter (where c.checkout_started_at is not null) as checkout_carts,
           count(distinct c.id) filter (where c.status = 'abandoned') as abandoned_carts,
           count(distinct c.id) as carts
      from private.analytics_carts_in(p_start, p_end, p_filters) c
      join public.analytics_cart_items ci on ci.cart_id = c.id and ci.removed_at is null and ci.odoo_template_id = p_template_id),
  orders as (
    select count(distinct oi.order_id) as orders, coalesce(sum(oi.observed_line_value), 0) as revenue, coalesce(sum(oi.quantity), 0) as units
      from public.analytics_order_items oi where oi.session_id in (select id from sess) and oi.odoo_template_id = p_template_id),
  viewers as (select distinct session_id from ev where event_name = 'product_view'),
  srcs as (select s.source_channel as label, count(*) as n from sess s where s.id in (select session_id from viewers) group by 1 order by 2 desc limit 8),
  devs as (select coalesce(s.device_type, 'unknown') as label, count(*) as n from sess s where s.id in (select session_id from viewers) group by 1 order by 2 desc),
  geos as (select coalesce(s.country_name, 'Unknown') as country, coalesce(s.region, 'Unknown') as region, coalesce(s.city, 'Unknown') as city, count(*) as n
             from sess s where s.id in (select session_id from viewers) group by 1, 2, 3 order by 4 desc limit 10),
  recs as (
    select coalesce(surface, 'unknown') as surface, coalesce(strategy, 'unknown') as strategy,
           count(*) filter (where event_name = 'recommendation_impression') as impressions,
           count(*) filter (where event_name = 'recommendation_click') as clicks,
           count(*) filter (where event_name = 'recommendation_add_to_cart') as adds
      from ev where event_name like 'recommendation_%' group by 1, 2),
  cocart as (
    select ci2.odoo_template_id as t, count(distinct ci2.cart_id) as carts
      from public.analytics_cart_items ci
      join private.analytics_carts_in(p_start, p_end, p_filters) c on c.id = ci.cart_id
      join public.analytics_cart_items ci2 on ci2.cart_id = ci.cart_id and ci2.odoo_template_id <> ci.odoo_template_id and ci2.removed_at is null
     where ci.odoo_template_id = p_template_id and ci.removed_at is null
     group by ci2.odoo_template_id order by 2 desc limit 8),
  pdp as (
    select round(avg(v.engaged_seconds), 2) as avg_engaged,
           round((percentile_cont(0.5) within group (order by v.engaged_seconds))::numeric, 2) as median_engaged,
           round(avg(v.max_scroll_percent), 1) as avg_scroll, count(*) as page_views
      from public.analytics_page_views v where v.session_id in (select id from sess) and v.odoo_template_id = p_template_id),
  daily as (
    select to_char(date_trunc('day', occurred_at at time zone p_tz), 'YYYY-MM-DD') as day,
           count(*) filter (where event_name = 'product_view') as views, count(*) filter (where event_name = 'add_to_cart') as adds
      from ev group by 1)
  select jsonb_build_object(
    'odoo_template_id', p_template_id,
    'funnel', (select to_jsonb(funnel) || to_jsonb(cart_stats) || to_jsonb(orders) from funnel, cart_stats, orders),
    'pdp', (select to_jsonb(pdp) from pdp),
    'sources', (select coalesce(jsonb_agg(to_jsonb(srcs)), '[]'::jsonb) from srcs),
    'devices', (select coalesce(jsonb_agg(to_jsonb(devs)), '[]'::jsonb) from devs),
    'geography', (select coalesce(jsonb_agg(to_jsonb(geos)), '[]'::jsonb) from geos),
    'recommendations', (select coalesce(jsonb_agg(to_jsonb(recs)), '[]'::jsonb) from recs),
    'co_carted', (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', t, 'carts', carts)), '[]'::jsonb) from cocart),
    'daily', (select coalesce(jsonb_agg(to_jsonb(daily) order by day), '[]'::jsonb) from daily))
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Carts
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_carts_summary(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb, p_tz text default 'Asia/Kolkata')
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  with c as materialized (select * from private.analytics_carts_in(p_start, p_end, p_filters)),
  created as (select count(*) as n from private.analytics_carts_in(p_start, p_end, p_filters, 'created') x where x.current_item_count > 0 or x.converted_at is not null),
  k as (
    select
      count(*) filter (where status = 'active') as active,
      count(*) filter (where status = 'abandoned') as abandoned,
      count(*) filter (where status = 'converted') as converted,
      count(*) filter (where recovered) as recovered,
      coalesce(sum(observed_cart_value) filter (where status = 'abandoned'), 0) as abandoned_value,
      round(avg(observed_cart_value) filter (where status in ('abandoned', 'converted', 'active')), 2) as avg_cart_value,
      round(avg(observed_cart_value) filter (where status = 'abandoned'), 2) as avg_abandoned_value,
      round(avg(current_item_count) filter (where current_item_count > 0), 2) as avg_items,
      count(*) filter (where status = 'abandoned' and checkout_started_at is not null) as abandoned_after_checkout,
      count(*) filter (where status = 'abandoned' and now() - last_activity_at < interval '6 hours') as age_30m_6h,
      count(*) filter (where status = 'abandoned' and now() - last_activity_at >= interval '6 hours' and now() - last_activity_at < interval '24 hours') as age_6h_24h,
      count(*) filter (where status = 'abandoned' and now() - last_activity_at >= interval '24 hours' and now() - last_activity_at < interval '3 days') as age_1d_3d,
      count(*) filter (where status = 'abandoned' and now() - last_activity_at >= interval '3 days') as age_3d_plus
    from c),
  daily as (
    select to_char(date_trunc('day', last_activity_at at time zone p_tz), 'YYYY-MM-DD') as day,
           count(*) filter (where status = 'abandoned') as abandoned,
           coalesce(sum(observed_cart_value) filter (where status = 'abandoned'), 0) as abandoned_value,
           count(*) filter (where status = 'converted') as converted
      from c group by 1)
  select jsonb_build_object(
    'created', (select n from created),
    'kpis', (select to_jsonb(k) from k),
    'daily', (select coalesce(jsonb_agg(to_jsonb(daily) order by day), '[]'::jsonb) from daily))
  into res;
  return res;
end;
$$;

create or replace function public.admin_analytics_abandoned_carts(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb,
  p_status text default 'abandoned', p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb; v_total integer;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  select count(*) into v_total
    from private.analytics_carts_in(p_start, p_end, p_filters) c
   where (p_status = 'abandoned' and c.status = 'abandoned') or (p_status = 'recovered' and c.recovered)
      or (p_status = 'all' and c.status in ('abandoned', 'converted', 'active'));

  select jsonb_build_object('total', v_total, 'rows', coalesce(jsonb_agg(to_jsonb(r) order by r.last_activity_at desc), '[]'::jsonb))
    into res
  from (
    select c.id as cart_id, c.status, c.recovered, c.last_activity_at, c.abandoned_at, c.converted_at,
           round(extract(epoch from (now() - c.last_activity_at)) / 60.0) as minutes_since,
           c.current_item_count as item_count, c.observed_cart_value as cart_value,
           (c.checkout_started_at is not null) as checkout_started, c.visitor_id,
           private.analytics_identity(c.user_id) as identity,
           s.country_name, s.region, s.city, s.device_type, s.source_channel,
           s.engaged_seconds as session_engaged_seconds, s.page_view_count as session_page_views,
           (select v.path from public.analytics_page_views v where v.session_id = s.id order by v.started_at desc limit 1) as last_path,
           (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', ci.odoo_template_id, 'quantity', ci.quantity, 'unit_price', ci.observed_unit_price)), '[]'::jsonb)
              from (select * from public.analytics_cart_items x where x.cart_id = c.id and x.removed_at is null order by x.observed_line_value desc limit 4) ci) as items
      from private.analytics_carts_in(p_start, p_end, p_filters) c
      left join public.analytics_sessions s on s.id = coalesce(c.last_session_id, c.session_id)
     where (p_status = 'abandoned' and c.status = 'abandoned') or (p_status = 'recovered' and c.recovered)
        or (p_status = 'all' and c.status in ('abandoned', 'converted', 'active'))
     order by c.last_activity_at desc
     limit least(p_limit, 200) offset greatest(p_offset, 0)) r;
  return res;
end;
$$;

create or replace function public.admin_analytics_cart_detail(p_cart_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  with c as (select * from private.analytics_cart_status where id = p_cart_id),
  sids as (
    select distinct sid from (
      select e.session_id as sid from public.analytics_events e where e.cart_id = p_cart_id
      union select session_id from c union select last_session_id from c where last_session_id is not null) x where sid is not null),
  sess as (select s.* from public.analytics_sessions s where s.id in (select sid from sids)),
  tl as (
    select v.started_at as at, 'page_view' as kind, v.path as label, v.engaged_seconds as engaged, null::integer as template_id,
           null::integer as qty, null::numeric as value, v.max_scroll_percent as scroll, v.session_id
      from public.analytics_page_views v where v.session_id in (select sid from sids)
    union all
    select e.occurred_at, e.event_name, coalesce(e.search_query, e.surface, e.page_path), null, e.odoo_template_id,
           e.quantity, e.value, null, e.session_id
      from public.analytics_events e where e.session_id in (select sid from sids)
    order by 1 limit 400)
  select jsonb_build_object(
    'cart', (select to_jsonb(c) - 'visitor_id' from c),
    'visitor_id', (select visitor_id from c),
    'identity', (select private.analytics_identity(user_id) from c),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', ci.odoo_template_id, 'odoo_variant_id', ci.odoo_variant_id,
                'quantity', ci.quantity, 'observed_unit_price', ci.observed_unit_price, 'observed_line_value', ci.observed_line_value,
                'removed', ci.removed_at is not null) order by ci.added_at), '[]'::jsonb)
                from public.analytics_cart_items ci where ci.cart_id = p_cart_id),
    'sessions', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'started_at', started_at, 'landing_path', landing_path,
                'source_channel', source_channel, 'referrer_domain', referrer_domain, 'utm_campaign', utm_campaign, 'device_type', device_type,
                'browser_family', browser_family, 'country_name', country_name, 'region', region, 'city', city,
                'engaged_seconds', engaged_seconds, 'page_view_count', page_view_count) order by started_at), '[]'::jsonb) from sess),
    'timeline', (select coalesce(jsonb_agg(to_jsonb(tl) order by at), '[]'::jsonb) from tl))
  into res;
  if res -> 'cart' is null or res -> 'cart' = 'null'::jsonb then return null; end if;
  return res;
end;
$$;

create or replace function public.admin_analytics_cart_pairs(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb,
  p_min integer default 2, p_limit integer default 30)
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
  citems as (
    select distinct ci.cart_id, ci.odoo_template_id
      from private.analytics_carts_in(p_start, p_end, p_filters, 'created') c
      join public.analytics_cart_items ci on ci.cart_id = c.id and ci.removed_at is null),
  cpairs as (
    select a.odoo_template_id as a, b.odoo_template_id as b, count(*) as carts
      from citems a join citems b on a.cart_id = b.cart_id and a.odoo_template_id < b.odoo_template_id
     group by 1, 2 having count(*) >= p_min order by 3 desc limit p_limit),
  oitems as (
    select distinct oi.order_id, oi.odoo_template_id from public.analytics_order_items oi where oi.session_id in (select id from sess)),
  opairs as (
    select a.odoo_template_id as a, b.odoo_template_id as b, count(*) as orders
      from oitems a join oitems b on a.order_id = b.order_id and a.odoo_template_id < b.odoo_template_id
     group by 1, 2 having count(*) >= p_min order by 3 desc limit p_limit)
  select jsonb_build_object(
    'carted_together', (select coalesce(jsonb_agg(to_jsonb(cpairs)), '[]'::jsonb) from cpairs),
    'purchased_together', (select coalesce(jsonb_agg(to_jsonb(opairs)), '[]'::jsonb) from opairs),
    'carts_with_items', (select count(distinct cart_id) from citems),
    'orders', (select count(distinct order_id) from oitems),
    'min_support', p_min)
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Search
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_searches(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb, p_limit integer default 200)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);
  with sess as materialized (select id, visitor_id from private.analytics_sessions_in(p_start, p_end, p_filters)),
  s as (
    select e.id, e.session_id, e.visitor_id, e.occurred_at, e.search_query, e.search_query_norm, coalesce(e.result_count, -1) as result_count,
      exists (select 1 from public.analytics_events k where k.session_id = e.session_id and k.event_name = 'search_result_click'
                and k.search_query_norm = e.search_query_norm and k.occurred_at >= e.occurred_at) as clicked,
      exists (select 1 from public.analytics_events a where a.session_id = e.session_id and a.event_name = 'add_to_cart'
                and a.occurred_at >= e.occurred_at) as added,
      exists (select 1 from public.analytics_events p where p.session_id = e.session_id and p.event_name = 'purchase'
                and p.occurred_at >= e.occurred_at) as purchased
    from public.analytics_events e
   where e.event_name = 'search_submitted' and e.session_id in (select id from sess) and e.search_query_norm is not null),
  q as (
    select search_query_norm as query, mode() within group (order by search_query) as display,
           count(*) as searches, count(distinct visitor_id) as unique_searchers,
           count(*) filter (where result_count = 0) as zero_results,
           count(*) filter (where clicked) as clicks, count(*) filter (where added) as adds, count(*) filter (where purchased) as purchases,
           max(occurred_at) as last_searched_at
      from s group by search_query_norm),
  k as (
    select count(*) as searches, count(distinct visitor_id) as unique_searchers,
           count(*) filter (where result_count = 0) as zero_results, count(*) filter (where clicked) as clicks,
           count(*) filter (where added) as adds, count(*) filter (where purchased) as purchases
      from s)
  select jsonb_build_object(
    'kpis', (select to_jsonb(k) from k),
    'queries', (select coalesce(jsonb_agg(to_jsonb(x) order by x.searches desc), '[]'::jsonb) from (select * from q order by searches desc limit p_limit) x))
  into res;
  return res;
end;
$$;

create or replace function public.admin_analytics_search_detail(
  p_query_norm text, p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb)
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
  s as (
    select e.* from public.analytics_events e
     where e.event_name = 'search_submitted' and e.search_query_norm = lower(trim(p_query_norm)) and e.session_id in (select id from sess)),
  clicked as (
    select k.odoo_template_id as t, count(*) as n from public.analytics_events k
     where k.event_name = 'search_result_click' and k.search_query_norm = lower(trim(p_query_norm))
       and k.session_id in (select id from sess) and k.odoo_template_id is not null group by 1 order by 2 desc limit 10),
  added as (
    select a.odoo_template_id as t, count(*) as n
      from s join public.analytics_events a on a.session_id = s.session_id and a.event_name = 'add_to_cart' and a.occurred_at >= s.occurred_at
     where a.odoo_template_id is not null group by 1 order by 2 desc limit 10),
  med as (
    select round((percentile_cont(0.5) within group (order by k.duration_ms))::numeric / 1000.0, 1) as median_secs_to_click
      from public.analytics_events k where k.event_name = 'search_result_click' and k.search_query_norm = lower(trim(p_query_norm))
       and k.session_id in (select id from sess) and k.duration_ms is not null)
  select jsonb_build_object(
    'query', lower(trim(p_query_norm)), 'searches', (select count(*) from s),
    'zero_results', (select count(*) from s where result_count = 0),
    'clicked_products', (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', t, 'n', n)), '[]'::jsonb) from clicked),
    'added_products', (select coalesce(jsonb_agg(jsonb_build_object('odoo_template_id', t, 'n', n)), '[]'::jsonb) from added),
    'median_secs_to_click', (select median_secs_to_click from med))
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Recommendations
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_recommendations(
  p_start timestamptz, p_end timestamptz, p_group text default 'surface',
  p_filters jsonb default '{}'::jsonb, p_limit integer default 200)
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
  ev as (
    select e.* from public.analytics_events e
     where e.event_name like 'recommendation_%' and e.session_id in (select id from sess)),
  agg as (
    select case p_group when 'strategy' then coalesce(strategy, 'unknown')
                        when 'product' then odoo_template_id::text
                        else coalesce(surface, 'unknown') end as label,
           min(case when p_group = 'product' then null else coalesce(surface, 'unknown') end) as surface,
           count(*) filter (where event_name = 'recommendation_impression') as impressions,
           count(*) filter (where event_name = 'recommendation_click') as clicks,
           count(*) filter (where event_name = 'recommendation_add_to_cart') as adds
      from ev where p_group <> 'product' or odoo_template_id is not null group by 1)
  select coalesce(jsonb_agg(to_jsonb(a) order by a.impressions desc, a.clicks desc), '[]'::jsonb)
    into res from (select * from agg order by impressions desc limit p_limit) a;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Journeys
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_session_journey(p_session_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  with s as (select * from public.analytics_sessions where id = p_session_id),
  tl as (
    select v.started_at as at, 'page_view' as kind, v.path as label, v.engaged_seconds as engaged, null::integer as template_id,
           null::integer as qty, null::numeric as value, v.max_scroll_percent as scroll
      from public.analytics_page_views v where v.session_id = p_session_id
    union all
    select e.occurred_at, e.event_name, coalesce(e.search_query, e.surface, e.page_path), null, e.odoo_template_id, e.quantity, e.value, null
      from public.analytics_events e where e.session_id = p_session_id
    order by 1 limit 500),
  cart as (
    select c.id, c.status, c.current_item_count, c.observed_cart_value, c.checkout_started_at, c.converted_at
      from private.analytics_cart_status c where c.last_session_id = p_session_id or c.session_id = p_session_id)
  select jsonb_build_object(
    'session', (select to_jsonb(s) - 'geo_attempted_at' from s),
    'identity', (select private.analytics_identity(user_id) from s),
    'timeline', (select coalesce(jsonb_agg(to_jsonb(tl) order by at), '[]'::jsonb) from tl),
    'carts', (select coalesce(jsonb_agg(to_jsonb(cart)), '[]'::jsonb) from cart))
  into res;
  if res -> 'session' is null or res -> 'session' = 'null'::jsonb then return null; end if;
  return res;
end;
$$;

create or replace function public.admin_analytics_customer_journey(p_user_id uuid, p_limit integer default 300)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  -- Person-level view: need-to-know roles only (not the analytics-only role).
  perform private.analytics_require(array['owner', 'admin', 'support']);
  with sess as (select * from public.analytics_sessions where user_id = p_user_id order by started_at desc limit 25),
  tl as (
    select * from (
      select v.started_at as at, 'page_view' as kind, v.path as label, v.engaged_seconds as engaged, null::integer as template_id,
             null::integer as qty, null::numeric as value, v.session_id
        from public.analytics_page_views v where v.session_id in (select id from sess)
      union all
      select e.occurred_at, e.event_name, coalesce(e.search_query, e.surface, e.page_path), null, e.odoo_template_id, e.quantity, e.value, e.session_id
        from public.analytics_events e where e.session_id in (select id from sess)) u
    order by at desc limit least(p_limit, 500)),
  orders as (
    select count(*) as n, coalesce(sum(value), 0) as revenue, min(occurred_at) as first_at, max(occurred_at) as last_at
      from public.analytics_events where user_id = p_user_id and event_name = 'purchase')
  select jsonb_build_object(
    'identity', private.analytics_identity(p_user_id),
    'sessions', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'started_at', started_at, 'device_type', device_type,
                  'city', city, 'source_channel', source_channel, 'page_view_count', page_view_count,
                  'engaged_seconds', engaged_seconds) order by started_at desc), '[]'::jsonb) from sess),
    'timeline', (select coalesce(jsonb_agg(to_jsonb(tl) order by at), '[]'::jsonb) from tl),
    'orders', (select to_jsonb(orders) from orders))
  into res;
  return res;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Deterministic insights. Every rule has a fixed threshold (below) — no model-written claims. An
-- insight is only emitted when the data clears its minimum sample size. The client formats the
-- sentence from `code` + `params` (and resolves product names live from Odoo).
--   product_high_views_low_adds : >= 50 view sessions and <= 2% of them added the product
--   mobile_checkout_gap         : >= 100 sessions on both mobile and desktop and mobile's purchase
--                                 rate < 60% of desktop's (desktop rate > 0)
--   zero_result_search          : a query with >= 5 searches, ALL returning 0 results
--   abandoned_value             : >= 3 abandoned carts in the period
--   source_growth               : channel with >= 30 sessions now and >= +25% vs the previous period
--                                 of equal length (previous >= 10 sessions)
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_insights(
  p_start timestamptz, p_end timestamptz, p_filters jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  out jsonb := '[]'::jsonb;
  r record;
  v_prev_start timestamptz := p_start - (p_end - p_start);
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics']);

  for r in
    select (x ->> 'odoo_template_id')::int as t, (x ->> 'view_sessions')::int as vs, (x ->> 'add_sessions')::int as adds
      from jsonb_array_elements(public.admin_analytics_products(p_start, p_end, p_filters, 300)) x
     where (x ->> 'view_sessions')::int >= 50 and (x ->> 'add_sessions')::numeric <= 0.02 * (x ->> 'view_sessions')::numeric
     order by (x ->> 'view_sessions')::int desc limit 3
  loop
    out := out || jsonb_build_object('code', 'product_high_views_low_adds', 'severity', 'warning',
      'params', jsonb_build_object('odoo_template_id', r.t, 'view_sessions', r.vs, 'add_sessions', r.adds));
  end loop;

  for r in
    with d as (select device_type, count(*) as sessions, count(*) filter (where has_purchase) as purchases
                 from private.analytics_facts(p_start, p_end, p_filters) where device_type in ('mobile', 'desktop') group by 1)
    select m.sessions as ms, m.purchases as mp, dk.sessions as ds, dk.purchases as dp
      from d m, d dk where m.device_type = 'mobile' and dk.device_type = 'desktop'
       and m.sessions >= 100 and dk.sessions >= 100 and dk.purchases > 0
       and (m.purchases::numeric / m.sessions) < 0.6 * (dk.purchases::numeric / dk.sessions)
  loop
    out := out || jsonb_build_object('code', 'mobile_checkout_gap', 'severity', 'warning',
      'params', jsonb_build_object('mobile_sessions', r.ms, 'mobile_purchases', r.mp, 'desktop_sessions', r.ds, 'desktop_purchases', r.dp));
  end loop;

  for r in
    select x ->> 'display' as q, (x ->> 'searches')::int as n
      from jsonb_array_elements(public.admin_analytics_searches(p_start, p_end, p_filters, 200) -> 'queries') x
     where (x ->> 'searches')::int >= 5 and (x ->> 'zero_results')::int = (x ->> 'searches')::int
     order by (x ->> 'searches')::int desc limit 3
  loop
    out := out || jsonb_build_object('code', 'zero_result_search', 'severity', 'warning',
      'params', jsonb_build_object('query', r.q, 'searches', r.n));
  end loop;

  for r in
    select (k ->> 'abandoned')::int as n, (k ->> 'abandoned_value')::numeric as v
      from (select public.admin_analytics_carts_summary(p_start, p_end, p_filters) -> 'kpis' as k) z
     where (k ->> 'abandoned')::int >= 3
  loop
    out := out || jsonb_build_object('code', 'abandoned_value', 'severity', 'info',
      'params', jsonb_build_object('carts', r.n, 'value', r.v));
  end loop;

  for r in
    with cur as (select source_channel, count(*) as n from private.analytics_sessions_in(p_start, p_end, p_filters) group by 1),
         prev as (select source_channel, count(*) as n from private.analytics_sessions_in(v_prev_start, p_start, p_filters) group by 1)
    select cur.source_channel as ch, cur.n as current_n, prev.n as previous_n,
           round(((cur.n - prev.n)::numeric / prev.n) * 100) as change_pct
      from cur join prev using (source_channel)
     where cur.n >= 30 and prev.n >= 10 and cur.n >= prev.n * 1.25 order by cur.n desc limit 2
  loop
    out := out || jsonb_build_object('code', 'source_growth', 'severity', 'positive',
      'params', jsonb_build_object('channel', r.ch, 'current', r.current_n, 'previous', r.previous_n, 'change_pct', r.change_pct));
  end loop;

  return out;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- Collection health + maintenance
-- ---------------------------------------------------------------------------------------------
create or replace function public.admin_analytics_health()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare res jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'analytics', 'support']);
  select jsonb_build_object(
    'first_tracked_at', min(started_at) filter (where not is_test),
    'last_session_at', max(last_activity_at) filter (where not is_test),
    'sessions_total', count(*) filter (where not is_test),
    'sessions_24h', count(*) filter (where not is_test and started_at >= now() - interval '24 hours'),
    'geo_resolved_pct', round(100.0 * count(*) filter (where not is_test and country_code is not null) / nullif(count(*) filter (where not is_test), 0), 1),
    'test_sessions', count(*) filter (where is_test),
    'internal_sessions', count(*) filter (where is_internal and not is_test))
  into res from public.analytics_sessions;
  return res;
end;
$$;

create or replace function public.admin_analytics_set_internal_visitor(
  p_visitor uuid, p_internal boolean, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.analytics_require(array['owner', 'admin']);
  if p_internal then
    insert into public.analytics_internal_visitors (visitor_id, note, created_by)
    values (p_visitor, left(p_note, 200), auth.uid()) on conflict (visitor_id) do nothing;
  else
    delete from public.analytics_internal_visitors where visitor_id = p_visitor;
  end if;
  update public.analytics_sessions set is_internal = p_internal where visitor_id = p_visitor;
end;
$$;

create or replace function public.admin_analytics_purge_test_data()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare n_s integer; n_c integer; n_o integer;
begin
  perform private.analytics_require(array['owner', 'admin']);
  delete from public.analytics_order_items where is_test; get diagnostics n_o = row_count;
  delete from public.analytics_carts where is_test; get diagnostics n_c = row_count;
  delete from public.analytics_sessions where is_test; get diagnostics n_s = row_count;   -- cascades page views + events
  return jsonb_build_object('sessions', n_s, 'carts', n_c, 'order_items', n_o);
end;
$$;

-- Retention: NOT scheduled and never run automatically — the business retention rule (suggested
-- 12-18 months for raw events) is a decision for the owner. Owner-only, explicit call.
create or replace function public.admin_analytics_purge_before(p_before timestamptz)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare n_s integer; n_c integer;
begin
  perform private.analytics_require(array['owner']);
  if p_before > now() - interval '30 days' then
    raise exception 'analytics: refusing to purge data newer than 30 days';
  end if;
  delete from public.analytics_carts where last_activity_at < p_before; get diagnostics n_c = row_count;
  delete from public.analytics_sessions where started_at < p_before; get diagnostics n_s = row_count;
  delete from public.analytics_order_items where occurred_at < p_before;
  return jsonb_build_object('sessions', n_s, 'carts', n_c);
end;
$$;

do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname in (
       'admin_analytics_products', 'admin_analytics_product_detail', 'admin_analytics_carts_summary',
       'admin_analytics_abandoned_carts', 'admin_analytics_cart_detail', 'admin_analytics_cart_pairs',
       'admin_analytics_searches', 'admin_analytics_search_detail', 'admin_analytics_recommendations',
       'admin_analytics_session_journey', 'admin_analytics_customer_journey', 'admin_analytics_insights',
       'admin_analytics_health', 'admin_analytics_set_internal_visitor', 'admin_analytics_purge_test_data',
       'admin_analytics_purge_before')
  loop
    execute format('revoke all on function %s from public, anon', f.sig);
    execute format('grant execute on function %s to authenticated', f.sig);
  end loop;
end $$;

-- ===== 20260929090000_last_owner_protection.sql =====
-- Prevents demoting, disabling, or deleting the final remaining owner account — a real invariant
-- enforced at the database layer (not just hidden in the Admin Users UI), so it holds even against
-- a bug in a future Edge Function or a direct table write. Applies to every caller, including
-- service-role — this is a business invariant, not an RLS/permission concern (service-role writes
-- must still respect it; only "promoting a new owner" is ever safe to allow unconditionally).
--
-- Additive: no existing column/trigger is touched. See Documentations MD/delite-auth-security.md.

create or replace function private.prevent_last_owner_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  remaining_owners integer;
begin
  if TG_OP = 'DELETE' then
    if old.admin_role = 'owner' then
      select count(*) into remaining_owners from public.profiles where admin_role = 'owner' and id <> old.id;
      if remaining_owners = 0 then
        raise exception 'Cannot remove the last remaining owner account';
      end if;
    end if;
    return old;
  end if;

  -- UPDATE: only guard a row that IS currently an owner and is being demoted away from it, or
  -- disabled (is_admin flipped false while admin_role stays owner would be a contradictory state,
  -- so also guard that combination).
  if old.admin_role = 'owner' and (new.admin_role is distinct from 'owner' or new.is_admin = false) then
    select count(*) into remaining_owners from public.profiles where admin_role = 'owner' and id <> old.id;
    if remaining_owners = 0 then
      raise exception 'Cannot demote or disable the last remaining owner account';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists profiles_prevent_last_owner_removal on public.profiles;
create trigger profiles_prevent_last_owner_removal
before update or delete on public.profiles
for each row execute function private.prevent_last_owner_change();

-- ===== 20260929090100_create_payment_attempts.sql =====
-- Payment lifecycle — see Documentations MD/delite-payments.md. A dedicated payment_attempts
-- table (not overloading `orders`) because a checkout attempt and a placed order are different
-- things: a payment can be created/failed/expired without ever becoming an order, and — critically
-- — for ONLINE payments the Odoo sale.order is not created until payment is verified (see the
-- payment-verify/razorpay-webhook Edge Functions), so `orders` cannot be the row a Razorpay order
-- id is attached to at creation time.
--
-- No card/payment credentials are ever stored here — only provider order/payment ids, amount, and
-- a safe failure reason.

create type public.payment_status as enum ('created', 'pending', 'authorized', 'paid', 'failed', 'expired', 'refunded');
create type public.payment_method as enum ('online', 'cod');

create table public.payment_attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users (id) on delete set null,
  -- Set once the resulting order actually exists (online: after payment verified; cod: immediately
  -- by create-order, for a consistent join even though cod orders don't really need this row —
  -- cod still gets a payment_attempts row so Admin has ONE place to read payment state, see #47).
  order_id uuid references public.orders (id) on delete set null,
  razorpay_order_id text unique,
  razorpay_payment_id text unique,
  odoo_sale_order_id integer,
  amount numeric(12, 2) not null,
  currency text not null default 'INR',
  status public.payment_status not null default 'created',
  payment_method public.payment_method not null default 'online',
  failure_code text,
  failure_reason_safe text,
  -- Server-validated cart lines + shipping details captured at attempt-creation time (already
  -- re-priced against live Odoo — see payment-create's reuse of create-order's validation step).
  -- The webhook/verify finalize step reads FROM HERE, never from a fresh client request — a
  -- webhook retry or a delayed client callback can't be tricked into ordering something different
  -- than what was actually paid for.
  checkout_snapshot jsonb not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  paid_at timestamptz
);

create index payment_attempts_user_id_idx on public.payment_attempts (user_id);
create index payment_attempts_order_id_idx on public.payment_attempts (order_id);
create index payment_attempts_status_idx on public.payment_attempts (status);

alter table public.payment_attempts enable row level security;

create policy "payment_attempts_select_own"
  on public.payment_attempts for select
  to authenticated
  using ((select auth.uid()) = user_id);

create policy "payment_attempts_select_admin"
  on public.payment_attempts for select
  to authenticated
  using ((select private.is_admin()));

-- No INSERT/UPDATE/DELETE policy for any client role, same pattern as `orders` — every write is
-- the payment-create/payment-verify/razorpay-webhook Edge Functions' service-role client. A
-- forged/self-reported "paid" state is impossible by construction, not just discouraged.

-- `orders` gains explicit, separate payment fields — "paid" and "fulfilled" are different concepts
-- (see #47) and must never be conflated into the existing single `status` text column.
alter table public.orders add column payment_method public.payment_method not null default 'cod';
alter table public.orders add column payment_status public.payment_status not null default 'pending';
alter table public.orders add column payment_attempt_id uuid references public.payment_attempts (id) on delete set null;

create index orders_payment_attempt_id_idx on public.orders (payment_attempt_id);

-- ===== 20260929090200_create_wishlist_items.sql =====
-- Account-backed wishlist for signed-in customers (guest wishlist stays localStorage-only in the
-- frontend — see Documentations MD/delite-auth-security.md). Keyed by real Odoo template id, never
-- a copied price/image/name — the storefront always resolves current product data live via
-- catalogService, same "Odoo-ID-only persistence" rule already used by CMS merchandising.

create table public.wishlist_items (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  odoo_template_id integer not null,
  created_at timestamptz not null default now(),
  unique (user_id, odoo_template_id)
);

create index wishlist_items_user_id_idx on public.wishlist_items (user_id);

alter table public.wishlist_items enable row level security;

create policy "wishlist_items_select_own"
  on public.wishlist_items for select
  to authenticated
  using ((select auth.uid()) = user_id);

create policy "wishlist_items_insert_own"
  on public.wishlist_items for insert
  to authenticated
  with check ((select auth.uid()) = user_id);

create policy "wishlist_items_delete_own"
  on public.wishlist_items for delete
  to authenticated
  using ((select auth.uid()) = user_id);

-- No UPDATE policy — a wishlist item is added or removed, never edited in place.

-- ===== 20260929090300_create_contact_enquiries.sql =====
-- Real backing store for the public Contact form (previously fully decorative — see
-- Documentations MD/delite-contact-and-admin-media.md). No anon INSERT policy exists here on
-- purpose: RLS cannot rate-limit, so public submission goes through the `contact-submit` Edge
-- Function (service-role, rate-limited) instead of a direct client insert — the table itself is
-- unreachable from the browser, same defence-in-depth shape as `orders`/`payment_attempts`.

create type public.contact_enquiry_status as enum ('new', 'in_progress', 'resolved', 'archived');

create table public.contact_enquiries (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users (id) on delete set null,
  name text not null,
  email text not null,
  phone text,
  subject text,
  message text not null,
  status public.contact_enquiry_status not null default 'new',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index contact_enquiries_status_idx on public.contact_enquiries (status, created_at desc);

alter table public.contact_enquiries enable row level security;

create policy "contact_enquiries_select_admin"
  on public.contact_enquiries for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

create policy "contact_enquiries_update_admin"
  on public.contact_enquiries for update
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

-- No INSERT policy for any client role (see header) and no DELETE policy at all — an enquiry is
-- archived via status, never deleted, same "no CRM, don't over-build" restraint as the rest of
-- this admin surface.

-- ===== 20260929090400_create_email_log.sql =====
-- Server-owned transactional email log — see Documentations MD/delite-transactional-email.md.
-- `idempotency_key` is UNIQUE so a retried webhook/order handler can never send (or even attempt
-- to send) the same logical email twice: the caller does an upsert-or-check-first against this
-- table before calling the provider. Never stores email body copies or secrets.

create type public.email_status as enum ('queued', 'sent', 'failed');

create table public.email_log (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users (id) on delete set null,
  order_id uuid references public.orders (id) on delete set null,
  email_type text not null,
  idempotency_key text not null unique,
  provider_message_id text,
  status public.email_status not null default 'queued',
  safe_failure_reason text,
  created_at timestamptz not null default now(),
  sent_at timestamptz
);

create index email_log_order_id_idx on public.email_log (order_id);

alter table public.email_log enable row level security;

create policy "email_log_select_admin"
  on public.email_log for select
  to authenticated
  using ((select private.is_admin()));

-- No INSERT/UPDATE/DELETE policy for any client role — every write is the shared email service's
-- service-role client, same pattern as `orders`/`payment_attempts`.

-- ===== 20260929090500_media_reference_lookup.sql =====
-- Media-delete safety (Documentations MD/delite-admin.md, "Known gaps" — reference checking was
-- flagged as an unfinished follow-up). SECURITY INVOKER (not DEFINER): runs under the calling
-- admin's own RLS, exactly like cms_publish_page() — it can only see what that admin could already
-- see via cms_sections/cms_section_drafts/cms_section_published/cms_promotions directly, so it
-- grants no new read access. A plain jsonb-cast LIKE match is intentionally broad (may
-- over-match a coincidental substring) rather than narrow — a false "still referenced" warning is
-- safe; a false "safe to delete" is not.

create or replace function public.find_media_references(p_storage_path text)
returns table (source text, status text, label text)
language sql
security invoker
set search_path = ''
stable
as $$
  select 'homepage_section'::text as source, 'draft'::text as status, s.section_key as label
  from public.cms_section_drafts d
  join public.cms_sections s on s.id = d.section_id
  where d.content::text like '%' || p_storage_path || '%'

  union all

  select 'homepage_section'::text, 'published'::text, s.section_key
  from public.cms_section_published pub
  join public.cms_sections s on s.id = pub.section_id
  where pub.content::text like '%' || p_storage_path || '%'

  union all

  select 'promotion'::text, pr.status, pr.internal_name
  from public.cms_promotions pr
  where pr.image_storage_path = p_storage_path or pr.mobile_image_storage_path = p_storage_path;
$$;

grant execute on function public.find_media_references(text) to authenticated;

-- ===== 20260929090600_payment_odoo_sync_pending.sql =====
-- If Odoo order creation fails AFTER a payment has already been verified/captured (Razorpay money
-- already collected), the payment must never be reported as failed or lost — see #10. This flag
-- lets the payment-finalize path record "paid, but the Odoo order still needs to be created" as an
-- explicit, Admin-visible operational state instead of silently retrying-and-hoping or (worse)
-- telling the customer their payment failed when it didn't.

alter table public.payment_attempts add column odoo_sync_pending boolean not null default false;

create index payment_attempts_odoo_sync_pending_idx
  on public.payment_attempts (odoo_sync_pending)
  where odoo_sync_pending = true;

-- ===== 20260929091000_analytics_payment_events.sql =====
-- Adds the 4 payment-funnel event names requested for this phase (#13):
-- payment_method_selected / payment_started / payment_success / payment_failed. Purchase remains
-- the authoritative conversion event (server-owned, unchanged) — these are funnel-visibility only.

alter table public.analytics_events drop constraint analytics_events_event_name_check;

alter table public.analytics_events add constraint analytics_events_event_name_check check (event_name in (
  'product_view', 'search_submitted', 'search_result_click', 'search_zero_results',
  'category_view', 'brand_view',
  'add_to_cart', 'remove_from_cart', 'cart_quantity_changed', 'cart_viewed',
  'wishlist_add', 'wishlist_remove',
  'checkout_started', 'checkout_step_viewed', 'checkout_completed', 'checkout_failed', 'purchase',
  'payment_method_selected', 'payment_started', 'payment_success', 'payment_failed',
  'recommendation_impression', 'recommendation_click', 'recommendation_add_to_cart',
  'navigation_click', 'promotion_impression', 'promotion_click',
  'contact_started', 'contact_submitted'));

-- ===== 20260929095000_promotion_image_position.sql =====
-- Per-device focal point/zoom for a promotion's image/mobile image — Hasto-parity image
-- positioning (Documentations MD/delite-admin-editor-parity.md). Stored as jsonb rather than
-- separate x/y/zoom columns since the shape is per-device
-- ({desktop?/tablet?/mobile?: {x,y,zoom}}) and only ever read/written as a whole object by the
-- admin editor and (optionally) the storefront — matches how every other flexible CMS field in
-- this project already lives in a jsonb column rather than being normalized into columns.

alter table public.cms_promotions add column image_position jsonb;
alter table public.cms_promotions add column mobile_image_position jsonb;

-- ===== 20260929100000_payment_cod_idempotency_and_retry_state.sql =====
-- COD duplicate-submit protection + admin Odoo-retry operational state — see
-- Documentations MD/delite-production-operations.md. Mirrors the Razorpay path's existing
-- "atomic claim on a unique column, before the Odoo write" idempotency shape (see
-- _shared/payments/finalize.ts's razorpay_payment_id claim) for COD, keyed instead by a
-- client-generated checkout_attempt_id — a double-submit/network-retry with the same id must
-- resolve to the SAME order, never a second Odoo sale.order.

alter table public.payment_attempts add column checkout_attempt_id uuid unique;

-- Admin-retry bookkeeping (also written by _shared/payments/finalize.ts for the Razorpay path,
-- so both payment methods surface in the same Admin recovery view).
alter table public.payment_attempts add column retry_count integer not null default 0;
alter table public.payment_attempts add column last_retry_at timestamptz;
alter table public.payment_attempts add column last_sync_error_safe text;
-- Claim-lock so two concurrent "Retry" clicks (or a click during an in-flight automatic attempt)
-- can never both call Odoo for the same attempt — see admin-retry-odoo-order-sync.
alter table public.payment_attempts add column syncing_since timestamptz;

alter table public.payment_attempts
  add column odoo_sync_status text not null default 'not_applicable'
  check (odoo_sync_status in ('not_applicable', 'pending', 'syncing', 'synced', 'failed'));

-- Backfill the new richer state from the existing boolean so already-stuck rows show up correctly.
update public.payment_attempts set odoo_sync_status = 'failed' where odoo_sync_pending = true;
update public.payment_attempts set odoo_sync_status = 'synced' where odoo_sync_pending = false and odoo_sale_order_id is not null;

create index payment_attempts_checkout_attempt_id_idx on public.payment_attempts (checkout_attempt_id);

-- Defence in depth: even if two callers both somehow reach the orders-insert step for the same
-- attempt (shouldn't happen given the claim above), the DB itself refuses a second order row.
create unique index orders_payment_attempt_id_unique_idx
  on public.orders (payment_attempt_id)
  where payment_attempt_id is not null;

-- ===== 20260929100100_create_payment_webhook_events.sql =====
-- Honest "last webhook received / recent failure count" for the Admin Integrations page — without
-- this, webhook health can only be guessed at from payment_attempts.updated_at, which doesn't
-- distinguish a webhook-driven update from a payment-verify-driven one. One row per invocation
-- (success or failure), written by razorpay-webhook — see Documentations MD/delite-payments.md.

create table public.payment_webhook_events (
  id uuid primary key default gen_random_uuid(),
  provider text not null default 'razorpay',
  event_type text not null,
  payment_attempt_id uuid references public.payment_attempts (id) on delete set null,
  success boolean not null,
  safe_error text,
  received_at timestamptz not null default now()
);

create index payment_webhook_events_received_at_idx on public.payment_webhook_events (received_at desc);

alter table public.payment_webhook_events enable row level security;

create policy "payment_webhook_events_select_admin"
  on public.payment_webhook_events for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin']::public.admin_role[])));

-- No INSERT/UPDATE/DELETE policy for any client role — every write is razorpay-webhook's
-- service-role client, same defence-in-depth pattern as every other operational table here.

-- ===== 20260929100200_email_log_retry_columns.sql =====
-- Admin-initiated email retry needs its own row (idempotency_key stays unique — see
-- _shared/email/index.ts) with an explicit link back to what it's retrying, so the Admin Email
-- Delivery page can show retry history instead of a retry silently overwriting the original
-- failure record. See Documentations MD/delite-transactional-email.md.

alter table public.email_log add column retry_of uuid references public.email_log (id) on delete set null;
alter table public.email_log add column attempt_number integer not null default 1;

create index email_log_retry_of_idx on public.email_log (retry_of);

-- ===== 20260929100300_reconcile_admin_role_rls.sql =====
-- Reconciles the payment_attempts/email_log/orders/product_reviews SELECT (and product_reviews
-- UPDATE) policies from the legacy private.is_admin() boolean check onto the granular
-- private.has_admin_role(...) system, matching the role matrix used everywhere else new (e.g.
-- contact_enquiries) — owner/admin/support all handle payments, orders, and reviews per
-- Documentations MD/delite-admin.md's role matrix. private.is_admin() itself and profiles' own
-- policies are left untouched (profiles access is an owner/admin-user-management concern, out of
-- scope here — see Documentations MD/delite-production-operations.md, "Known limitations").
--
-- Safety backfill first: admin-bootstrap (see supabase/functions/admin-bootstrap) sets only the
-- legacy `is_admin` boolean, never `admin_role` — without this backfill, switching these policies
-- to has_admin_role() would silently lock out any account bootstrapped that way.
update public.profiles set admin_role = 'admin' where is_admin = true and admin_role is null;

drop policy if exists "payment_attempts_select_admin" on public.payment_attempts;
create policy "payment_attempts_select_admin"
  on public.payment_attempts for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

drop policy if exists "email_log_select_admin" on public.email_log;
create policy "email_log_select_admin"
  on public.email_log for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

drop policy if exists "orders_select_admin" on public.orders;
create policy "orders_select_admin"
  on public.orders for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

drop policy if exists "reviews_select_admin" on public.product_reviews;
create policy "reviews_select_admin"
  on public.product_reviews for select
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

drop policy if exists "reviews_update_admin" on public.product_reviews;
create policy "reviews_update_admin"
  on public.product_reviews for update
  to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner', 'admin', 'support']::public.admin_role[])));

-- ===== 20260930090000_admin_payments_and_reviews_reporting.sql =====
-- Server-side reporting for the new Admin Payments and Reviews-history pages — see
-- Documentations MD/delite-production-operations.md. Follows the exact convention already
-- established by the admin_analytics_* functions (20260921100200_analytics_reporting_core.sql):
-- SECURITY DEFINER, search_path pinned empty, an explicit role check as the first statement, one
-- jsonb return value. Reuses private.analytics_require() verbatim for that role check — it's a
-- generic "raise if not one of these admin_role values" helper despite its name, not analytics-
-- specific, so this avoids duplicating the exact same three lines under a second name.
--
-- Both list functions return `{ rows: jsonb[], total: int }` — server-side filtering/sorting/
-- pagination throughout (a single query, total count via `count(*) over()` alongside the already-
-- limited page), never "fetch everything and filter in the browser".

create or replace function public.admin_payments_kpis(p_start timestamptz, p_end timestamptz)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  select jsonb_build_object(
    'total_attempts', count(*) filter (where created_at >= p_start and created_at < p_end),
    'paid', count(*) filter (where created_at >= p_start and created_at < p_end and status = 'paid'),
    -- "Pending" groups every non-terminal state (created/pending/authorized) — the operationally
    -- useful "still in flight" bucket, not just the literal 'pending' enum value.
    'pending', count(*) filter (where created_at >= p_start and created_at < p_end and status in ('created', 'pending', 'authorized')),
    'failed', count(*) filter (where created_at >= p_start and created_at < p_end and status in ('failed', 'expired')),
    'refunded', count(*) filter (where created_at >= p_start and created_at < p_end and status = 'refunded'),
    'cod', count(*) filter (where created_at >= p_start and created_at < p_end and payment_method = 'cod')
  )
  into v_result
  from public.payment_attempts;

  -- Deliberately NOT period-scoped — this is a live operational backlog (paid, Odoo order still
  -- missing), not a historical count for the selected range.
  v_result := v_result || jsonb_build_object(
    'paid_awaiting_sync', (select count(*) from public.payment_attempts where odoo_sync_pending = true)
  );

  return v_result;
end;
$$;

revoke execute on function public.admin_payments_kpis(timestamptz, timestamptz) from public, anon;
grant execute on function public.admin_payments_kpis(timestamptz, timestamptz) to authenticated;

create or replace function public.admin_payments_list(
  p_status public.payment_status[] default null,
  p_method public.payment_method default null,
  p_sync_state text default null,
  p_start timestamptz default null,
  p_end timestamptz default null,
  p_search text default null,
  p_sort text default 'newest',
  p_limit int default 50,
  p_offset int default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_rows jsonb;
  v_total int;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  with base as (
    select
      pa.id, pa.created_at, pa.user_id, pa.amount, pa.currency, pa.status, pa.payment_method,
      pa.razorpay_order_id, pa.razorpay_payment_id, pa.odoo_sale_order_id, pa.order_id,
      pa.odoo_sync_pending, pa.odoo_sync_status, pa.retry_count, pa.last_retry_at,
      pa.last_sync_error_safe, pa.failure_reason_safe, pa.paid_at,
      o.odoo_order_name,
      au.email as customer_email, pr.full_name as customer_name,
      el.status as email_status
    from public.payment_attempts pa
    left join public.orders o on o.id = pa.order_id
    left join auth.users au on au.id = pa.user_id
    left join public.profiles pr on pr.id = pa.user_id
    left join lateral (
      select status from public.email_log where order_id = o.id order by created_at desc limit 1
    ) el on true
    where (p_status is null or pa.status = any(p_status))
      and (p_method is null or pa.payment_method = p_method)
      and (p_sync_state is null or p_sync_state = '' or pa.odoo_sync_status = p_sync_state)
      and (p_start is null or pa.created_at >= p_start)
      and (p_end is null or pa.created_at < p_end)
      and (
        p_search is null or p_search = '' or
        pr.full_name ilike '%' || p_search || '%' or
        au.email ilike '%' || p_search || '%' or
        o.odoo_order_name ilike '%' || p_search || '%' or
        pa.razorpay_order_id ilike '%' || p_search || '%' or
        pa.razorpay_payment_id ilike '%' || p_search || '%'
      )
  ),
  numbered as (
    select
      base.*,
      count(*) over () as total_count,
      row_number() over (
        order by
          case when p_sort = 'oldest' then created_at end asc,
          case when p_sort = 'amount_asc' then amount end asc,
          case when p_sort = 'amount_desc' then amount end desc,
          created_at desc
      ) as rn
    from base
  ),
  page as (
    select * from numbered order by rn limit p_limit offset p_offset
  )
  select
    coalesce(jsonb_agg(to_jsonb(page) - 'total_count' - 'rn' order by page.rn), '[]'::jsonb),
    coalesce(max(page.total_count), 0)
  into v_rows, v_total
  from page;

  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$$;

revoke execute on function public.admin_payments_list(public.payment_status[], public.payment_method, text, timestamptz, timestamptz, text, text, int, int) from public, anon;
grant execute on function public.admin_payments_list(public.payment_status[], public.payment_method, text, timestamptz, timestamptz, text, text, int, int) to authenticated;

create or replace function public.admin_reviews_query(
  p_status text default null,
  p_rating_min int default null,
  p_rating_max int default null,
  p_start timestamptz default null,
  p_end timestamptz default null,
  p_search text default null,
  p_sort text default 'newest',
  p_limit int default 50,
  p_offset int default 0
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_rows jsonb;
  v_total int;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  with base as (
    select
      r.id, r.odoo_template_id, r.rating, r.title, r.body, r.status, r.created_at, r.user_id,
      au.email as customer_email, pr.full_name as customer_name,
      mod_actor.full_name as moderated_by, mod_log.created_at as moderated_at
    from public.product_reviews r
    left join auth.users au on au.id = r.user_id
    left join public.profiles pr on pr.id = r.user_id
    left join lateral (
      select actor_id, created_at
      from public.admin_activity_log
      where target_type = 'product_review' and target_id = r.id::text and action = 'review.moderated'
      order by created_at desc
      limit 1
    ) mod_log on true
    left join public.profiles mod_actor on mod_actor.id = mod_log.actor_id
    where (p_status is null or p_status = 'all' or r.status = p_status)
      and (p_rating_min is null or r.rating >= p_rating_min)
      and (p_rating_max is null or r.rating <= p_rating_max)
      and (p_start is null or r.created_at >= p_start)
      and (p_end is null or r.created_at < p_end)
      and (
        p_search is null or p_search = '' or
        r.title ilike '%' || p_search || '%' or
        r.body ilike '%' || p_search || '%' or
        pr.full_name ilike '%' || p_search || '%' or
        au.email ilike '%' || p_search || '%'
      )
  ),
  numbered as (
    select
      base.*,
      count(*) over () as total_count,
      row_number() over (
        order by
          case when p_sort = 'oldest' then created_at end asc,
          created_at desc
      ) as rn
    from base
  ),
  page as (
    select * from numbered order by rn limit p_limit offset p_offset
  )
  select
    coalesce(jsonb_agg(to_jsonb(page) - 'total_count' - 'rn' order by page.rn), '[]'::jsonb),
    coalesce(max(page.total_count), 0)
  into v_rows, v_total
  from page;

  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$$;

revoke execute on function public.admin_reviews_query(text, int, int, timestamptz, timestamptz, text, text, int, int) from public, anon;
grant execute on function public.admin_reviews_query(text, int, int, timestamptz, timestamptz, text, text, int, int) to authenticated;

-- ===== 20260930100000_admin_mfa_backend_enforcement.sql =====
-- MFA backend hardening — see Documentations MD/delite-auth-security.md. The REQUIRE_ADMIN_MFA
-- policy added previously was enforced only in the frontend route guard (RoleRoute), which is a
-- UX gate, not a real security boundary: a stolen AAL1 token could still call privileged Edge
-- Functions or write directly to RLS-protected tables. This migration makes the policy flag a
-- single Postgres-backed source of truth (replacing the env-var-only mechanism, which RLS could
-- never read) and adds real RLS-level enforcement for the handful of tables still written
-- directly by the client rather than through a service-role Edge Function.
--
-- Off by default (`false`) — zero behavior change until a deliberate manual flip. Never enabled
-- automatically by this migration.

create table private.app_config (
  key text primary key,
  value text not null,
  updated_at timestamptz not null default now()
);

comment on table private.app_config is 'Small server-side config store, e.g. require_admin_mfa. Not exposed via the API (private schema) — read only by SECURITY DEFINER helpers and the service-role Edge Function client. Toggling is a deliberate manual SQL step, not a UI, on purpose.';

insert into private.app_config (key, value) values ('require_admin_mfa', 'false');

-- SECURITY DEFINER so it can read private.app_config regardless of caller; STABLE so it can be
-- used cheaply inside an RLS policy (evaluated once per statement, not once per row, per
-- Postgres's own stable-function RLS optimization).
create or replace function private.admin_mfa_satisfied()
returns boolean
language sql
security definer
set search_path = ''
stable
as $$
  select case
    when (select value from private.app_config where key = 'require_admin_mfa') is distinct from 'true' then true
    else coalesce((select auth.jwt() ->> 'aal'), '') = 'aal2'
  end;
$$;

revoke execute on function private.admin_mfa_satisfied() from public, anon;
grant execute on function private.admin_mfa_satisfied() to authenticated;

-- Additive: AND the existing role check with the MFA check on every policy that lets an admin
-- write DIRECTLY (not through a service-role Edge Function) — cms_section_drafts, cms_media,
-- cms_promotions, product_reviews moderation, contact_enquiries status. Never replaces the role
-- check, never touches any SELECT-only policy, never touches tables already service-role-only
-- (payment_attempts, email_log, orders — those are hardened at the Edge Function layer instead,
-- see the new _shared/auth/requireAdmin.ts helper).

drop policy if exists "cms_section_drafts_write_content" on public.cms_section_drafts;
create policy "cms_section_drafts_write_content" on public.cms_section_drafts for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

drop policy if exists "cms_media_write_content" on public.cms_media;
create policy "cms_media_write_content" on public.cms_media for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

drop policy if exists "cms_promotions_write_content" on public.cms_promotions;
create policy "cms_promotions_write_content" on public.cms_promotions for all to authenticated
  using ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','content']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

drop policy if exists "reviews_update_admin" on public.product_reviews;
create policy "reviews_update_admin" on public.product_reviews for update to authenticated
  using ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

drop policy if exists "contact_enquiries_update_admin" on public.contact_enquiries;
create policy "contact_enquiries_update_admin" on public.contact_enquiries for update to authenticated
  using ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])) and (select private.admin_mfa_satisfied()))
  with check ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])) and (select private.admin_mfa_satisfied()));

-- ===== 20260930130000_narrow_profiles_admin_select.sql =====
-- Narrow the broad profiles_select_admin RLS policy — see Documentations MD/delite-auth-security.md,
-- "2026-09-30 security cleanup pass". Previously scoped to private.is_admin() (true for EVERY admin
-- role — content/merchandising/support/analytics included), letting any admin-role account read
-- every customer's and every other admin's full profiles row directly via PostgREST. Flagged (not
-- fixed) in the prior security-hardening pass; audited and fixed here.
--
-- Audit before changing anything (see the doc for the full trail): grepped every real consumer of
-- public.profiles across src/ and supabase/functions/.
--   - Frontend: only AuthContext.tsx's loadProfile() and Account.tsx, both always .eq('id', userId)
--     for the CALLER's own id — already fully covered by the untouched profiles_select_own policy.
--   - Every admin-* Edge Function (admin-users-manage, admin-system-health, requireAdmin.ts,
--     admin-bootstrap) reads profiles via the SERVICE-ROLE client, which bypasses RLS entirely —
--     never gated by this policy regardless of its scope.
--   - admin_payments_list/admin_reviews_query (and every other admin_analytics_*/has_admin_role/
--     admin_mfa_satisfied SECURITY DEFINER function) are owned by `postgres`, confirmed via
--     pg_roles.rolbypassrls = true — their internal `join public.profiles` also bypasses RLS,
--     regardless of this policy's scope.
-- Conclusion: NOTHING currently deployed depends on the broad grant — it was pure unnecessary
-- excess privilege. Narrowed to owner/admin (the two roles with genuine full-instance purview);
-- Admin Users/Orders/Payments/Reviews/Contact Enquiries are all unaffected by construction (none of
-- their real data paths are RLS-gated on profiles in the first place).
--
-- UPDATE/INSERT/DELETE policies on profiles are untouched (profiles_update_own only, no INSERT/
-- DELETE client policy exists) — this migration is SELECT-only, per explicit instruction not to
-- loosen or touch write policies in this pass.

drop policy if exists "profiles_select_admin" on public.profiles;

create policy "profiles_select_admin" on public.profiles for select to authenticated
  using ((select private.has_admin_role(array['owner','admin']::public.admin_role[])));

-- ===== 20260930150000_customer_mapping_guest_orders_returns.sql =====
-- Odoo-backed customer checkout/account/returns phase — see
-- Documentations MD/odoo-checkout-portal-returns.md for the architecture decision (React/Supabase
-- checkout kept, Odoo extended as backend-of-record for customer/address/order/return data — no
-- Odoo-hosted checkout handoff). Additive only; no existing migration edited.

-- ============================================================================
-- 1. Durable Supabase user <-> Odoo res.partner mapping (spec #2)
-- ============================================================================
-- Nullable, unique when set — one Supabase user maps to at most one Odoo partner, and one Odoo
-- partner is claimed by at most one Supabase user (prevents two different signed-in accounts from
-- silently converging on the same partner later). Never written by the browser — only by the
-- server-side resolution logic in _shared/orders/customerIdentity.ts.
alter table public.profiles add column if not exists odoo_partner_id integer;
create unique index if not exists profiles_odoo_partner_id_key on public.profiles (odoo_partner_id) where odoo_partner_id is not null;

comment on column public.profiles.odoo_partner_id is 'Resolved Odoo res.partner id for this customer — server-resolved only (email-match or created-on-first-order), never client-supplied. See customerIdentity.ts.';

-- ============================================================================
-- 2. Guest checkout support (spec #10-11) — orders.user_id becomes nullable
-- ============================================================================
-- A guest order has no Supabase account at all (anonymous sign-in is disabled on this project's
-- Auth settings and not something this session's tooling can enable — see
-- Documentations MD/odoo-checkout-portal-returns.md). guest_email/guest_name capture enough to
-- send the confirmation email and support a future "claim this order" flow; real commerce identity
-- still lives in Odoo (res.partner), never duplicated here as a second source of truth.
alter table public.orders alter column user_id drop not null;
alter table public.orders add column if not exists guest_email text;
alter table public.orders add column if not exists guest_name text;
alter table public.orders add column if not exists odoo_partner_id integer;

comment on column public.orders.guest_email is 'Set only for orders placed without a signed-in Supabase account (user_id is null). Never used for auth.';
comment on column public.orders.odoo_partner_id is 'The Odoo res.partner this order was placed against — mirrors payment_attempts.checkout_snapshot for convenient querying, Odoo remains authoritative.';

-- Guests can never read the orders RLS-select-own policy governs (no session at all) — the
-- existing `profiles_select_own`-style row check on orders (`auth.uid() = user_id`) already
-- correctly never matches a NULL user_id row for any signed-in customer, so no policy change is
-- needed here. Guest order confirmation is shown from data the server returns directly in the
-- create-order/payment-verify response, never re-fetched via RLS — see Checkout.tsx/
-- OrderConfirmation.tsx.

-- ============================================================================
-- 3. Checkout policy acceptance (spec #35-36)
-- ============================================================================
alter table public.orders add column if not exists policy_version text;
alter table public.orders add column if not exists policy_accepted_at timestamptz;

comment on column public.orders.policy_version is 'The Terms/Returns/Refund policy version string the customer accepted at checkout — see src/lib/policy.ts. Lets policy wording change later without confusing older orders.';

-- ============================================================================
-- 4. Return / exchange requests (spec #40, #45) — a REQUEST record only, never inventory-return
-- truth. Real reverse-transfer/return completion lives in Odoo; this table exists so a customer can
-- submit a request and staff can see/process it, matching the explicit instruction not to fake
-- "Returned"/"Refunded"/"Exchange complete" from Supabase alone.
-- ============================================================================
create type public.return_request_type as enum ('return', 'exchange');
create type public.return_request_status as enum ('requested', 'approved', 'rejected', 'completed');
create type public.return_request_reason as enum ('wrong_item', 'damaged', 'defective', 'does_not_fit', 'no_longer_needed', 'other');

create table public.return_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references auth.users(id) on delete set null, -- nullable: a guest's order can still be returned if they're later identified by order id + contact match (future work) — never required for the request table itself to exist
  order_id uuid not null references public.orders(id) on delete cascade,
  odoo_sale_order_id integer not null,
  odoo_partner_id integer not null,
  odoo_variant_id integer not null,
  odoo_picking_id integer, -- the delivering stock.picking this line was fulfilled by, when known — null until resolved server-side
  quantity integer not null check (quantity > 0),
  type public.return_request_type not null,
  reason public.return_request_reason not null,
  note text,
  desired_replacement_variant_id integer, -- exchange only
  status public.return_request_status not null default 'requested',
  odoo_return_picking_id integer, -- set once staff/an operator creates the real Odoo reverse-transfer for this request — see Known issues in the doc for why this pass doesn't create it automatically
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.return_requests is 'A customer-submitted return/exchange REQUEST — status stays "requested" until an operator creates/confirms the real Odoo return; this table is never the source of truth for inventory-return completion. See Documentations MD/odoo-checkout-portal-returns.md.';

create index return_requests_order_id_idx on public.return_requests (order_id);
create index return_requests_user_id_idx on public.return_requests (user_id) where user_id is not null;

alter table public.return_requests enable row level security;

create policy "return_requests_select_own" on public.return_requests for select to authenticated
  using ((select auth.uid()) = user_id);

create policy "return_requests_select_admin" on public.return_requests for select to authenticated
  using ((select private.has_admin_role(array['owner','admin','support']::public.admin_role[])));

-- No client INSERT/UPDATE policy — every write goes through the return-request Edge Function
-- (service-role), which re-validates ownership/eligibility server-side (spec #31/#42) rather than
-- trusting a browser-submitted quantity/eligibility check. `updated_at` is set explicitly by the
-- writing code on each update (no generic trigger convention exists elsewhere in this schema —
-- payment_attempts/orders already follow this same explicit-set pattern).

-- ===== 20261007160000_product_reviews_enrichment.sql =====
-- Review enrichment: reviewer name snapshot, verified-purchase badge, review photos.
-- See Documentations MD/delite-accounts-orders-reviews-admin.md, "Review enrichment".
--
-- reviewer_name is a snapshot taken at submission time (not a live join to profiles), same
-- reasoning as shipping_name/guest_name on orders already in this schema: a later profile name
-- change should never silently rewrite what a past reviewer's name reads as, and profiles isn't
-- publicly readable row-by-row anyway.
--
-- verified_purchase is set ONLY by the submit-review Edge Function after a live Odoo
-- sale.order.line check (never client-supplied) — see supabase/functions/submit-review/index.ts.

alter table public.product_reviews
  add column if not exists reviewer_name text,
  add column if not exists verified_purchase boolean not null default false,
  add column if not exists photo_paths text[] not null default '{}'::text[];

-- Storage bucket for review photos. Public read (approved-review photos are shown to every
-- visitor); insert restricted to the uploader's own folder (first path segment = their own
-- auth.uid()) so one user can never attribute an upload to another; no update policy (photos are
-- immutable once attached to a submitted review); admin delete for moderation cleanup, mirroring
-- marketing-media's existing admin-delete pattern.
insert into storage.buckets (id, name, public)
values ('review-media', 'review-media', true)
on conflict (id) do nothing;

create policy "review_media_read_public" on storage.objects
  for select
  using (bucket_id = 'review-media');

create policy "review_media_insert_own" on storage.objects
  for insert
  with check (
    bucket_id = 'review-media'
    and (select auth.uid())::text = (storage.foldername(name))[1]
  );

create policy "review_media_delete_admin" on storage.objects
  for delete
  using (
    bucket_id = 'review-media'
    and (select private.has_admin_role(array['owner'::admin_role, 'admin'::admin_role, 'support'::admin_role]))
  );

-- ===== 20261007161500_admin_reviews_query_verified_photos.sql =====
-- Surfaces the new verified_purchase/photo_paths columns (see
-- 20261007160000_product_reviews_enrichment.sql) in the admin reviews list/detail drawer, so a
-- moderator can see a verified-purchase badge and attached photos before approving/rejecting.
create or replace function public.admin_reviews_query(
  p_status text default null,
  p_rating_min integer default null,
  p_rating_max integer default null,
  p_start timestamptz default null,
  p_end timestamptz default null,
  p_search text default null,
  p_sort text default 'newest',
  p_limit integer default 50,
  p_offset integer default 0
)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare
  v_rows jsonb;
  v_total int;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  with base as (
    select
      r.id, r.odoo_template_id, r.rating, r.title, r.body, r.status, r.created_at, r.user_id,
      r.verified_purchase, r.photo_paths,
      au.email as customer_email, pr.full_name as customer_name,
      mod_actor.full_name as moderated_by, mod_log.created_at as moderated_at
    from public.product_reviews r
    left join auth.users au on au.id = r.user_id
    left join public.profiles pr on pr.id = r.user_id
    left join lateral (
      select actor_id, created_at
      from public.admin_activity_log
      where target_type = 'product_review' and target_id = r.id::text and action = 'review.moderated'
      order by created_at desc
      limit 1
    ) mod_log on true
    left join public.profiles mod_actor on mod_actor.id = mod_log.actor_id
    where (p_status is null or p_status = 'all' or r.status = p_status)
      and (p_rating_min is null or r.rating >= p_rating_min)
      and (p_rating_max is null or r.rating <= p_rating_max)
      and (p_start is null or r.created_at >= p_start)
      and (p_end is null or r.created_at < p_end)
      and (
        p_search is null or p_search = '' or
        r.title ilike '%' || p_search || '%' or
        r.body ilike '%' || p_search || '%' or
        pr.full_name ilike '%' || p_search || '%' or
        au.email ilike '%' || p_search || '%'
      )
  ),
  numbered as (
    select
      base.*,
      count(*) over () as total_count,
      row_number() over (
        order by
          case when p_sort = 'oldest' then created_at end asc,
          created_at desc
      ) as rn
    from base
  ),
  page as (
    select * from numbered order by rn limit p_limit offset p_offset
  )
  select
    coalesce(jsonb_agg(to_jsonb(page) - 'total_count' - 'rn' order by page.rn), '[]'::jsonb),
    coalesce(max(page.total_count), 0)
  into v_rows, v_total
  from page;

  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$function$;

-- ===== 20261013170000_create_product_media_bucket.sql =====
-- Product media cache bucket (Documentations MD/storefront-performance-2026-10.md,
-- "Product image caching"). Public-read, same pattern as marketing-media/review-media, but with
-- NO authenticated-write policy at all: every object here is written exclusively by
-- catalog-media's service-role cache-fill logic (Edge Functions bypass RLS via the service role
-- key), never by a human admin upload or any client-authenticated request. That's a smaller
-- write-attack-surface than marketing-media's admin-role-gated policy, not a weaker one.
--
-- Objects are content-addressed by Odoo's own write_date (see buildStorageMediaPath in
-- _shared/odoo/catalog.ts) so a stale object is never served under a URL a current page
-- references — an Odoo image update naturally produces a new path, not an update-in-place.

insert into storage.buckets (id, name, public)
values ('product-media', 'product-media', true)
on conflict (id) do nothing;

create policy "product_media_read_public" on storage.objects for select
  using (bucket_id = 'product-media');

-- ===== 20261016120000_product_reviews_seed_support.sql =====
-- Seed/demo review support. See Documentations MD/seed-demo-reviews.md.
--
-- 1. rating becomes numeric(2,1) restricted to half-star steps (1, 1.5 ... 5) so a 3.5-star review
--    can be stored. Real customer submissions still send whole numbers (the form is unchanged).
-- 2. user_id becomes nullable: seeded demo reviews have no backing auth.users account. The
--    existing unique (odoo_template_id, user_id) constraint keeps working because NULLs are
--    distinct, and every join to auth.users/profiles in the admin RPCs is already a left join.
-- 3. is_seed flags demo rows so they can be removed in one statement:
--      delete from public.product_reviews where is_seed;

alter table public.product_reviews
  drop constraint if exists product_reviews_rating_check;

alter table public.product_reviews
  alter column rating type numeric(2,1) using rating::numeric(2,1);

alter table public.product_reviews
  add constraint product_reviews_rating_check
  check (rating between 1 and 5 and (rating * 2) = trunc(rating * 2));

alter table public.product_reviews
  alter column user_id drop not null;

alter table public.product_reviews
  add column if not exists is_seed boolean not null default false;

create index if not exists product_reviews_is_seed_idx
  on public.product_reviews (is_seed) where is_seed;

-- ===== 20261022120000_deals_page_cms.sql =====
-- Deals & Offers page: a CMS page ("deals") whose sections the client switches on/off, reorders and
-- edits from Admin → Website → Deals & Offers, using the same draft/publish model as the homepage
-- (cms_pages / cms_sections / cms_section_drafts / cms_section_published). Safe to re-run.
-- See Documentations MD/deals-and-offers-page.md.
--
-- `visible` on each section row IS the feature flag. The storefront also carries the same defaults
-- in code (src/data/dealsSections.ts), so /deals works even before this migration is applied; keep
-- the two in step when adding a section.

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_row record;
begin
  select id into v_page_id from public.cms_pages where slug = 'deals';
  if v_page_id is null then
    insert into public.cms_pages (slug, title) values ('deals', 'Deals & Offers') returning id into v_page_id;
  end if;

  for v_row in
    select * from (values
      -- key,              type,             required, order, visible, content
      ('settings',         'settings',       true,     5,     true,  '{"pageEnabled": true}'::jsonb),
      ('message-strip',    'message-strip',  false,    8,     false, '{}'::jsonb),
      ('hero',             'hero',           false,    10,    true,  '{}'::jsonb),
      ('campaign',         'campaign',       false,    20,    false, '{}'::jsonb),
      ('hot-picks',        'product-rail',   false,    40,    true,  '{}'::jsonb),
      ('offer-category',   'product-rail',   false,    50,    false, '{}'::jsonb),
      ('budget',           'budget',         false,    60,    true,  '{}'::jsonb),
      ('car-offers',       'car-offers',     false,    70,    true,  '{}'::jsonb),
      ('new-arrivals',     'product-rail',   false,    80,    true,  '{}'::jsonb),
      ('top-rated',        'product-rail',   false,    90,    false, '{}'::jsonb),
      ('biggest-savings',  'product-rail',   false,    100,   false, '{}'::jsonb),
      ('combos',           'combos',         false,    110,   false, '{}'::jsonb),
      ('brand-strip',      'brand-strip',    false,    120,   true,  '{}'::jsonb),
      ('whatsapp',         'whatsapp',       false,    130,   false, '{}'::jsonb)
    ) as t(section_key, section_type, is_required, display_order, visible, content)
  loop
    select id into v_section_id from public.cms_sections where page_id = v_page_id and section_key = v_row.section_key;
    if v_section_id is null then
      insert into public.cms_sections (page_id, section_key, section_type, is_required)
        values (v_page_id, v_row.section_key, v_row.section_type, v_row.is_required)
        returning id into v_section_id;

      insert into public.cms_section_drafts (section_id, display_order, visible, content)
        values (v_section_id, v_row.display_order, v_row.visible, v_row.content);
      insert into public.cms_section_published (section_id, display_order, visible, content)
        values (v_section_id, v_row.display_order, v_row.visible, v_row.content);
    end if;
  end loop;
end $$;

-- "Top rated" section: products ranked by their approved reviews' average. Demo reviews
-- (product_reviews.is_seed) are excluded unless the client explicitly opts in, so the default is
-- an honest list of what real customers said. SECURITY INVOKER: the existing RLS policy
-- (approved reviews are publicly readable) is the only access rule — this adds none.
create or replace function public.top_rated_products(
  p_limit integer default 12,
  p_min_reviews integer default 5,
  p_include_seed boolean default false
)
returns table (odoo_template_id integer, avg_rating numeric, review_count integer)
language sql
stable
security invoker
set search_path = ''
as $$
  select r.odoo_template_id,
         round(avg(r.rating)::numeric, 2) as avg_rating,
         count(*)::integer as review_count
  from public.product_reviews r
  where r.status = 'approved'
    and (p_include_seed or not r.is_seed)
  group by r.odoo_template_id
  having count(*) >= greatest(p_min_reviews, 1)
  order by avg(r.rating) desc, count(*) desc
  limit least(greatest(p_limit, 1), 48);
$$;

grant execute on function public.top_rated_products(integer, integer, boolean) to anon, authenticated;

-- ===== 20261022150000_admin_reviews_query_half_stars_and_demo.sql =====
-- Admin reviews list, brought up to date with the review schema changes:
--   * ratings can now be half stars (product_reviews.rating is numeric(2,1), migration 20261016120000),
--     so the rating filters are numeric — the old integer parameters could not express "3.5";
--   * demo/seeded reviews (is_seed) are flagged and filterable (p_source: 'real' | 'demo' | 'all',
--     default 'real' so the moderation queue/history is not drowned by tens of thousands of demo rows);
--   * the row now carries is_seed and reviewer_name (demo reviews have no linked customer account);
--   * the result includes per-status counts for the chosen source plus real/demo totals, for the tab badges;
--   * sort can be newest | oldest | highest | lowest;
--   * search also matches the reviewer name.
-- The old integer-parameter signature is dropped (two overloads would make the RPC call ambiguous).
-- Used by the admin-reviews-list Edge Function. Safe to re-run.

drop function if exists public.admin_reviews_query(text, integer, integer, timestamptz, timestamptz, text, text, integer, integer);

create or replace function public.admin_reviews_query(
  p_status text default null,
  p_rating_min numeric default null,
  p_rating_max numeric default null,
  p_start timestamptz default null,
  p_end timestamptz default null,
  p_search text default null,
  p_sort text default 'newest',
  p_limit integer default 50,
  p_offset integer default 0,
  p_source text default 'real'
)
returns jsonb
language plpgsql
stable security definer
set search_path to ''
as $function$
declare
  v_rows jsonb;
  v_total int;
  v_counts jsonb;
begin
  perform private.analytics_require(array['owner', 'admin', 'support']);

  with base as (
    select
      r.id, r.odoo_template_id, r.rating, r.title, r.body, r.status, r.created_at, r.user_id,
      r.verified_purchase, r.photo_paths, r.is_seed, r.reviewer_name,
      au.email as customer_email, pr.full_name as customer_name,
      mod_actor.full_name as moderated_by, mod_log.created_at as moderated_at
    from public.product_reviews r
    left join auth.users au on au.id = r.user_id
    left join public.profiles pr on pr.id = r.user_id
    left join lateral (
      select actor_id, created_at
      from public.admin_activity_log
      where target_type = 'product_review' and target_id = r.id::text and action = 'review.moderated'
      order by created_at desc
      limit 1
    ) mod_log on true
    left join public.profiles mod_actor on mod_actor.id = mod_log.actor_id
    where (p_status is null or p_status = 'all' or r.status = p_status)
      and (
        p_source = 'all'
        or (p_source = 'demo' and r.is_seed)
        or (p_source is distinct from 'demo' and p_source is distinct from 'all' and not r.is_seed)
      )
      and (p_rating_min is null or r.rating >= p_rating_min)
      and (p_rating_max is null or r.rating <= p_rating_max)
      and (p_start is null or r.created_at >= p_start)
      and (p_end is null or r.created_at < p_end)
      and (
        p_search is null or p_search = '' or
        r.title ilike '%' || p_search || '%' or
        r.body ilike '%' || p_search || '%' or
        r.reviewer_name ilike '%' || p_search || '%' or
        pr.full_name ilike '%' || p_search || '%' or
        au.email ilike '%' || p_search || '%'
      )
  ),
  numbered as (
    select
      base.*,
      count(*) over () as total_count,
      row_number() over (
        order by
          case when p_sort = 'oldest' then created_at end asc,
          case when p_sort = 'highest' then rating end desc,
          case when p_sort = 'lowest' then rating end asc,
          created_at desc
      ) as rn
    from base
  ),
  page as (
    select * from numbered order by rn limit p_limit offset p_offset
  )
  select
    coalesce(jsonb_agg(to_jsonb(page) - 'total_count' - 'rn' order by page.rn), '[]'::jsonb),
    coalesce(max(page.total_count), 0)
  into v_rows, v_total
  from page;

  -- Tab/source badges: status counts for the chosen source (ignoring the other filters), and the
  -- real/demo split over everything.
  select jsonb_build_object(
    'pending',  count(*) filter (where status = 'pending'  and src_ok),
    'approved', count(*) filter (where status = 'approved' and src_ok),
    'rejected', count(*) filter (where status = 'rejected' and src_ok),
    'all',      count(*) filter (where src_ok),
    'real',     count(*) filter (where not is_seed),
    'demo',     count(*) filter (where is_seed)
  )
  into v_counts
  from (
    select
      r.status,
      r.is_seed,
      (
        p_source = 'all'
        or (p_source = 'demo' and r.is_seed)
        or (p_source is distinct from 'demo' and p_source is distinct from 'all' and not r.is_seed)
      ) as src_ok
    from public.product_reviews r
  ) c;

  return jsonb_build_object('rows', v_rows, 'total', v_total, 'counts', v_counts);
end;
$function$;

revoke execute on function public.admin_reviews_query(text, numeric, numeric, timestamptz, timestamptz, text, text, integer, integer, text) from public, anon;
grant execute on function public.admin_reviews_query(text, numeric, numeric, timestamptz, timestamptz, text, text, integer, integer, text) to authenticated;

-- ===== 20261022170000_pdp_trust_strip_section.sql =====
-- The product-page promise strip (under Buy Now) becomes admin-editable: a 'pdp-trust-strip' section on the
-- existing 'site-chrome' CMS page (alongside announcement-bar / navigation / footer). Seeded with the two
-- messages that were hardcoded before, so the page looks the same until an admin changes it. Safe to re-run.

do $$
declare
  v_page_id uuid;
  v_section_id uuid;
  v_content jsonb := jsonb_build_object(
    'items', jsonb_build_array(
      jsonb_build_object('id', 'returns', 'text', '30-day money-back guarantee', 'icon', 'returns'),
      jsonb_build_object('id', 'shipping', 'text', 'Shipping in 2–3 business days', 'icon', 'truck')
    ),
    'intervalMs', 3200,
    'showIcons', true
  );
begin
  select id into v_page_id from public.cms_pages where slug = 'site-chrome';
  if v_page_id is null then
    raise exception 'site-chrome page missing';
  end if;
  if exists (select 1 from public.cms_sections where page_id = v_page_id and section_key = 'pdp-trust-strip') then
    return;
  end if;

  insert into public.cms_sections (page_id, section_key, section_type, is_required)
    values (v_page_id, 'pdp-trust-strip', 'pdp-trust-strip', false)
    returning id into v_section_id;
  insert into public.cms_section_drafts (section_id, display_order, content) values (v_section_id, 40, v_content);
  insert into public.cms_section_published (section_id, display_order, content) values (v_section_id, 40, v_content);
end $$;

-- ===== 20261022180000_homepage_trending_accessories_and_image_banners.sql =====
-- Homepage gets four new admin-controlled sections (they appear in Admin -> Website -> Homepage, where they can be
-- reordered, hidden and edited like the others):
--   trending-accessories  a product rail (products picked in the admin; falls back to the Odoo "trending" category)
--   image-banner-1/2/3    empty landscape image spaces - render nothing until the admin uploads an image
-- Positions: banner 1 under the category strip, trending accessories after Trending, banner 2 between Top Categories
-- (car) and the promo banners, banner 3 between Top Categories (bike) and testimonials. Safe to re-run.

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
      ('image-banner-1',       'image-banner',  35),
      ('trending-accessories', 'product-rail',  45),
      ('image-banner-2',       'image-banner',  75),
      ('image-banner-3',       'image-banner',  95)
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

-- ===== 20261022190000_blog_posts.sql =====
-- Blog / info posts, written and published from the admin (Admin -> Website -> Blog).
--
-- Text fields are stored per language as jsonb: { "en": ..., "hi": ..., "gu": ... }. English is required; an empty
-- Hindi/Gujarati entry makes the storefront fall back to English. `body` is a list of simple blocks per language
-- (heading / paragraph / image / gallery / quote) - never raw HTML - so staff cannot break the page layout and the
-- storefront never has to trust markup.
--
-- Visibility: the public sees a post only when status = 'published' AND published_at <= now() (so a future
-- published_at schedules it). Admins (owner / admin / content) see and edit everything, including drafts.
--
-- Also seeds the homepage "Latest from the blog" section (blog-latest) and two DRAFT sample posts so the editor has
-- something to open; the samples are not public until someone publishes them. Safe to re-run.

create table if not exists public.blog_posts (
  id            uuid primary key default gen_random_uuid(),
  slug          text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$' and length(slug) <= 120),
  status        text not null default 'draft' check (status in ('draft', 'published')),
  published_at  timestamptz,
  category      text not null default 'Guides' check (length(category) between 1 and 40),
  layout        text not null default 'standard' check (layout in ('standard', 'hero', 'split', 'gallery')),
  cover_image   text check (cover_image is null or length(cover_image) <= 600),
  cover_alt     text check (cover_alt is null or length(cover_alt) <= 200),
  show_products boolean not null default false,
  product_ids   integer[] not null default '{}' check (cardinality(product_ids) <= 8),
  title         jsonb not null default '{}'::jsonb check (coalesce(title ->> 'en', '') <> ''),
  excerpt       jsonb not null default '{}'::jsonb,
  body          jsonb not null default '{}'::jsonb,
  author_name   text check (author_name is null or length(author_name) <= 80),
  created_by    uuid references auth.users (id) on delete set null,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create index if not exists blog_posts_published_idx on public.blog_posts (published_at desc) where status = 'published';

alter table public.blog_posts enable row level security;

drop policy if exists "blog_posts_select_public" on public.blog_posts;
create policy "blog_posts_select_public" on public.blog_posts for select to anon, authenticated
  using (status = 'published' and published_at is not null and published_at <= now());

drop policy if exists "blog_posts_select_admin" on public.blog_posts;
create policy "blog_posts_select_admin" on public.blog_posts for select to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])));

drop policy if exists "blog_posts_insert_admin" on public.blog_posts;
create policy "blog_posts_insert_admin" on public.blog_posts for insert to authenticated
  with check ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])));

drop policy if exists "blog_posts_update_admin" on public.blog_posts;
create policy "blog_posts_update_admin" on public.blog_posts for update to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])))
  with check ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])));

drop policy if exists "blog_posts_delete_admin" on public.blog_posts;
create policy "blog_posts_delete_admin" on public.blog_posts for delete to authenticated
  using ((select private.has_admin_role(array['owner', 'admin', 'content']::public.admin_role[])));

-- Homepage "Latest from the blog" section (listed in Admin -> Website -> Homepage like the others).
do $$
declare
  v_page_id uuid;
  v_section_id uuid;
begin
  select id into v_page_id from public.cms_pages where slug = 'homepage';
  if v_page_id is null then
    raise exception 'homepage page missing';
  end if;
  if not exists (select 1 from public.cms_sections where page_id = v_page_id and section_key = 'blog-latest') then
    insert into public.cms_sections (page_id, section_key, section_type, is_required)
      values (v_page_id, 'blog-latest', 'blog-latest', false)
      returning id into v_section_id;
    insert into public.cms_section_drafts (section_id, display_order, content) values (v_section_id, 99, '{}'::jsonb);
    insert into public.cms_section_published (section_id, display_order, content) values (v_section_id, 99, '{}'::jsonb);
  end if;
end $$;

-- Two draft sample posts (English only; Hindi/Gujarati fall back to English until someone adds them).
insert into public.blog_posts (slug, status, category, layout, show_products, title, excerpt, body, author_name)
values
  (
    'how-to-choose-the-right-seat-covers',
    'draft', 'Guides', 'standard', false,
    '{"en": "How to choose the right seat covers for your car"}'::jsonb,
    '{"en": "Leather, fabric or vegan leather? A quick guide to picking seat covers that fit well, last long and suit your budget."}'::jsonb,
    '{"en": [
      {"type": "paragraph", "text": "Seat covers protect your original upholstery, keep the cabin cooler or warmer and make an older car feel new. The right pair depends on your climate, your budget and how you use the car."},
      {"type": "heading", "text": "1. Pick the material"},
      {"type": "paragraph", "text": "Fabric covers breathe well and suit hot weather. Vegan leather looks premium and wipes clean. Genuine leather feels the best but costs more and needs care."},
      {"type": "heading", "text": "2. Insist on a model-specific fit"},
      {"type": "paragraph", "text": "Universal covers slip and wrinkle. Covers made for your exact model follow the seat shape, leave the airbag seams free and stay in place."},
      {"type": "quote", "text": "A good seat cover should look like it came from the factory.", "by": "Delite Auto Accessories"},
      {"type": "heading", "text": "3. Get it fitted properly"},
      {"type": "paragraph", "text": "Fitting takes about an hour at our Ahmedabad store. A neat installation matters as much as the cover itself."}
    ]}'::jsonb,
    'Delite Auto'
  ),
  (
    'five-care-tips-to-keep-your-car-new',
    'draft', 'Care tips', 'standard', false,
    '{"en": "5 simple care tips to keep your car looking new"}'::jsonb,
    '{"en": "Small habits that protect paint, interior and electronics, especially through the Indian summer and monsoon."}'::jsonb,
    '{"en": [
      {"type": "paragraph", "text": "You do not need a lot of time or money to keep a car looking good. These five habits make the biggest difference."},
      {"type": "heading", "text": "Wash in the shade"},
      {"type": "paragraph", "text": "Washing under direct sun leaves water spots. Park in the shade and use a microfibre cloth to dry."},
      {"type": "heading", "text": "Protect the dashboard"},
      {"type": "paragraph", "text": "A dashboard mat and a sunshade reduce cracking and fading from heat."},
      {"type": "heading", "text": "Use floor mats that fit"},
      {"type": "paragraph", "text": "Custom mats catch mud and water in the monsoon and are easy to rinse."}
    ]}'::jsonb,
    'Delite Auto'
  )
on conflict (slug) do nothing;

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

commit;

-- ===== 20261029090000_dealer_portal_completion.sql =====
-- Dealer portal (B2B) — completion pass: commercial terms, volume tiers, team users, real session
-- revocation, rollout flag, dealer offers, dealer-manager role. See Documentations MD/dealer-portal.md.
-- Additive only (new columns with defaults, new tables, one new enum value). Rollback:
-- supabase/rollbacks/20261029_dealer_portal_completion_down.sql

-- 1. New admin role for "routine dealer administration" (spec §2). Granting dealers/pricing scope
--    lives in dealer_admin_grants below; the role alone grants nothing.
alter type public.admin_role add value if not exists 'dealer_manager';

-- 2. Per-dealer commercial terms (spec §3.2 step 6, §20: payment/PO method, shipping, credit).
alter table public.dealers
  add column purchase_method text not null default 'request_order' check (purchase_method in ('request_order', 'po_required')),
  add column shipping_policy text not null default 'as_agreed' check (shipping_policy in ('as_agreed', 'free', 'flat')),
  add column flat_shipping_paise bigint not null default 0 check (flat_shipping_paise >= 0),
  add column payment_terms text,
  add column credit_limit_paise bigint check (credit_limit_paise is null or credit_limit_paise > 0),
  -- Rollout (spec §12): with the portal mode set to 'pilot', only pilot dealers can sign in.
  add column is_pilot boolean not null default false;

-- 3. Team users (spec §2 "Dealer staff"): an owner plus buyers. Real session revocation: tokens issued
--    before sessions_revoked_before are rejected by the dealer-portal function.
alter table public.dealer_users drop constraint dealer_users_role_check;
alter table public.dealer_users
  add constraint dealer_users_role_check check (role in ('owner', 'buyer')),
  add column sessions_revoked_before timestamptz;

-- 4. Volume tiers (spec Phase 4): several ACTIVE rules per dealer+variant, one per minimum-quantity
--    tier. Overlap is still rejected, but only within the same tier.
alter table public.dealer_price_rules add column min_quantity integer not null default 1 check (min_quantity >= 1);
alter table public.dealer_price_rules drop constraint dealer_price_rules_no_overlap;
alter table public.dealer_price_rules add constraint dealer_price_rules_no_overlap exclude using gist (
  dealer_id with =,
  odoo_variant_id with =,
  min_quantity with =,
  tstzrange(coalesce(starts_at, '-infinity'::timestamptz), coalesce(ends_at, 'infinity'::timestamptz)) with &&
) where (status = 'active');

-- 5. Account-specific offers shown on the dealer dashboard (spec Phase 4).
create table public.dealer_offers (
  id uuid primary key default gen_random_uuid(),
  dealer_id uuid not null references public.dealers (id) on delete cascade,
  title text not null check (char_length(title) between 1 and 120),
  body text check (body is null or char_length(body) <= 600),
  starts_at timestamptz,
  ends_at timestamptz,
  is_active boolean not null default true,
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  check (ends_at is null or starts_at is null or ends_at > starts_at)
);
create index dealer_offers_dealer_idx on public.dealer_offers (dealer_id);

-- 6. Which dealers a `dealer_manager` may administer, and whether they may change prices.
create table public.dealer_admin_grants (
  auth_user_id uuid primary key references auth.users (id) on delete cascade,
  -- NULL = every dealer; otherwise only these dealers.
  dealer_ids uuid[],
  can_manage_pricing boolean not null default false,
  granted_by uuid references auth.users (id) on delete set null,
  updated_at timestamptz not null default now()
);

-- 7. Portal rollout switch: off | pilot | on (spec §12). Starts in pilot.
insert into private.app_config (key, value) values ('dealer_portal_mode', 'pilot') on conflict (key) do nothing;

-- 8. Real revocation of a dealer user's Supabase sessions (spec FR-01 "session revoke"). Deleting the
--    session and refresh-token rows stops token refresh at once; the dealer-portal function also rejects
--    any access token issued before sessions_revoked_before. Service-role only.
create or replace function public.dealer_revoke_sessions(p_user_ids uuid[])
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  removed integer;
begin
  delete from auth.refresh_tokens where user_id = any (select u::text from unnest(p_user_ids) as u);
  delete from auth.sessions where user_id = any (p_user_ids);
  get diagnostics removed = row_count;
  update public.dealer_users set sessions_revoked_before = now() where auth_user_id = any (p_user_ids);
  return removed;
end;
$$;

revoke execute on function public.dealer_revoke_sessions(uuid[]) from public, anon, authenticated;

alter table public.dealer_offers enable row level security;
alter table public.dealer_admin_grants enable row level security;
revoke all on public.dealer_offers, public.dealer_admin_grants from anon, authenticated;

commit;

-- ===== 20261123090000_dealer_portal_slug.sql =====
-- Dealer portal: per-dealer address (<portal_slug>.<dealer base domain>) with a branded landing/login page.
-- Additive only: one nullable column + a partial unique index. Rollback:
-- supabase/rollbacks/20261123_dealer_portal_slug_down.sql
alter table public.dealers
  add column portal_slug text check (portal_slug is null or portal_slug ~ '^[a-z0-9][a-z0-9-]{1,28}[a-z0-9]$');
create unique index dealers_portal_slug_key on public.dealers (portal_slug) where portal_slug is not null;

-- ===== 20261207090000_dealer_portal_support_contact.sql =====
-- Dealer portal: the Delite contact shown to each dealer on their Support page (spec 4, "/support").
-- Additive only: three nullable columns. Apply BEFORE redeploying admin-dealers and dealer-portal.
-- Rollback: supabase/rollbacks/20261207_dealer_portal_support_contact_down.sql
alter table public.dealers
  add column support_name text check (support_name is null or char_length(support_name) <= 120),
  add column support_email text check (support_email is null or char_length(support_email) <= 200),
  add column support_phone text check (support_phone is null or char_length(support_phone) <= 20);

-- ===== 20261207100000_dealer_portal_order_decisions.sql =====
-- Dealer portal: admin Accept/Reject actions on a dealer order's Odoo quotation (spec Phase 2/§11).
-- Rejection maps to the EXISTING 'cancelled' status (no new status added) and confirms the quotation
-- in Odoo via action_confirm/action_cancel; this column records the admin's reason so the dealer and
-- future admins can see why. Additive only — one nullable column, same length cap as other free-text
-- admin fields (dealer_offers.body uses 600; this follows dealer_users-style reasoning at 500).
-- Rollback: supabase/rollbacks/20261207_dealer_portal_order_decisions_down.sql
alter table public.dealer_orders
  add column rejection_reason text check (rejection_reason is null or char_length(rejection_reason) <= 500);

-- ===== 20261207110000_dealer_portal_order_tracking.sql =====
-- Dealer portal: order tracking, notifications and Realtime push (spec: admin order management +
-- notification updates, see Documentations MD/dealer-order-tracking.md).
--
-- 1. `dealer_users.notifications_seen_before` — read-state for the dealer-side notification bell,
--    same pattern as the existing `sessions_revoked_before` column: a single timestamp, no new table.
-- 2. Realtime Authorization (private channel) policies on `realtime.messages` so a browser can only
--    subscribe to the broadcast topics it's allowed to see:
--      - `dealer-orders:{dealerId}` — only that dealer's own signed-in users.
--      - `admin-dealer-orders`      — only staff with dealer-order visibility (owner/admin/support/
--        dealer_manager). This topic never carries dealer data, only a "something changed, go
--        refetch" signal (see supabase/functions/_shared/dealer/ports.ts RealtimePort) — the actual
--        read is always re-authorized through the normal engine actions, so a coarse topic-level
--        check here is sufficient.
--
-- Rollback: supabase/rollbacks/20261207_dealer_portal_order_tracking_down.sql

alter table public.dealer_users
  add column notifications_seen_before timestamptz;

create policy "dealer order realtime: own dealer channel only"
on realtime.messages
for select
to authenticated
using (
  realtime.topic() = 'dealer-orders:' || (
    select du.dealer_id::text from public.dealer_users du where du.auth_user_id = (select auth.uid()) limit 1
  )
);

create policy "admin dealer-orders realtime: staff with order visibility only"
on realtime.messages
for select
to authenticated
using (
  realtime.topic() = 'admin-dealer-orders'
  and (select private.has_admin_role(array['owner','admin','support','dealer_manager']::public.admin_role[]))
);

-- ===== 20261207120000_dealer_order_manual_tracking.sql =====
-- Dealer portal: manual admin-entered order tracking (spec: "manual tracking stuff should be in
-- admin portal so that they do changes in tracking and then in dealer portal tracking feature
-- updated in real-time", see Documentations MD/dealer-order-tracking.md).
--
-- Adds a single current-state tracking overlay directly on `dealer_orders` — carrier, reference,
-- URL, milestone, ETA and a free-text note — that an admin sets via orders.trackingUpdate. This is
-- real human-entered data, not the system guessing: it supplements (and, when present, takes
-- precedence for display over) the live Odoo stock.picking facts the dealer already sees. No new
-- table: history of changes is already captured by the existing dealer_audit_log (event
-- "order.tracking_updated"), the same pattern rejection_reason already uses. No new Realtime policy
-- is needed either — updates push over the existing `dealer-orders:{dealerId}` broadcast topic
-- (event "order_updated"), already authorized by the policy in
-- 20261207110000_dealer_portal_order_tracking.sql.
--
-- Rollback: supabase/rollbacks/20261207_dealer_order_manual_tracking_down.sql

alter table public.dealer_orders
  add column tracking_carrier text,
  add column tracking_ref text,
  add column tracking_url text,
  add column tracking_milestone text,
  add column tracking_eta text,
  add column tracking_note text,
  add column tracking_updated_at timestamptz,
  add column tracking_updated_by uuid references auth.users(id);

alter table public.dealer_orders
  add constraint dealer_orders_tracking_milestone_check
  check (tracking_milestone is null or tracking_milestone in ('processing', 'packed', 'shipped', 'delivered'));

-- ===== 20261207130000_security_hardening.sql =====
-- Security hardening — see Documentations MD/delite-auth-security.md.
-- Safe to apply at any time: nothing here changes behaviour while require_admin_mfa is 'false',
-- except the new upload limits. Apply BEFORE deploying the Edge Functions that call
-- public.admin_mfa_required().

-- 1. The Edge Functions used to read private.app_config through the REST API, which does not expose
--    the `private` schema, so the lookup could fail and be read as "MFA not required". They now call
--    this function instead (service role only).
create or replace function public.admin_mfa_required()
returns boolean
language sql
security definer
set search_path = ''
stable
as $$
  select coalesce((select value = 'true' from private.app_config where key = 'require_admin_mfa'), false);
$$;
revoke execute on function public.admin_mfa_required() from public, anon, authenticated;
grant execute on function public.admin_mfa_required() to service_role;

-- 2. MFA enforcement at the one place every admin RLS policy, storage policy and admin RPC already
--    goes through, so reads and writes alike need AAL2 once the policy is on (previously only five
--    write policies did).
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
  ) and private.admin_mfa_satisfied();
$$;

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
  ) and private.admin_mfa_satisfied();
$$;

-- 3. Upload limits enforced by Storage itself, not only by the upload screens.
update storage.buckets
set file_size_limit = 8388608, allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp']
where id in ('marketing-media', 'review-media');

-- ===== 20261207140000_rate_limits.sql =====
-- Shared request counter for the Edge Functions (the in-memory limiters only count per warm instance).
-- See Documentations MD/system-security-hardening-audit.md. Safe to apply at any time.

create table if not exists private.rate_limits (
  key text not null,
  window_start timestamptz not null,
  count integer not null default 1,
  primary key (key, window_start)
);
create index if not exists rate_limits_window_idx on private.rate_limits (window_start);

-- Counts one hit. Returns 0 when allowed, otherwise the seconds until the window ends.
create or replace function public.rate_limit_hit(p_key text, p_limit integer, p_window_seconds integer)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_start timestamptz := to_timestamp(floor(extract(epoch from now()) / p_window_seconds) * p_window_seconds);
  v_count integer;
begin
  insert into private.rate_limits as r (key, window_start) values (p_key, v_start)
  on conflict (key, window_start) do update set count = r.count + 1
  returning r.count into v_count;

  if random() < 0.01 then
    delete from private.rate_limits where window_start < now() - interval '1 day';
  end if;

  if v_count <= p_limit then
    return 0;
  end if;
  return greatest(1, ceil(extract(epoch from (v_start + make_interval(secs => p_window_seconds) - now())))::integer);
end;
$$;
revoke execute on function public.rate_limit_hit(text, integer, integer) from public, anon, authenticated;
grant execute on function public.rate_limit_hit(text, integer, integer) to service_role;

-- ===== 20261207140100_uploads_via_function.sql =====
-- Closes direct browser uploads, so every image goes through the media-upload function's content check.
-- Apply ONLY AFTER media-upload is deployed and the new frontend is live: the old upload screens
-- stop working once these policies are gone.
drop policy if exists "marketing_media_insert_admin" on storage.objects;
drop policy if exists "marketing_media_update_admin" on storage.objects;
drop policy if exists "review_media_insert_own" on storage.objects;

-- ===== 20261207150000_lock_profile_privileges.sql =====
-- CRITICAL fix. `profiles_update_own` allowed a signed-in customer to update EVERY column of their
-- own row, including `admin_role` (full admin) and `odoo_partner_id` (another customer's orders,
-- addresses and pricelist). The only client-side profile edit writes full_name and phone.
-- See Documentations MD/system-security-hardening-audit.md.

-- 1. Column-level grant: browsers can only change these two columns.
revoke insert, update, delete on public.profiles from anon, authenticated;
grant update (full_name, phone) on public.profiles to authenticated;

-- 2. Defence in depth, in case a table-wide grant is ever restored: browser sessions can never
--    change the privilege columns. Service role and database-owner sessions are unaffected.
create or replace function private.prevent_self_admin_promotion()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(auth.role(), '') in ('anon', 'authenticated') then
    new.is_admin := old.is_admin;
    new.admin_role := old.admin_role;
    new.odoo_partner_id := old.odoo_partner_id;
  end if;
  return new;
end;
$$;

-- 3. Reviews are written only by the submit-review function (service role), which computes
--    verified_purchase and reviewer_name itself. A direct insert could forge both.
drop policy if exists "reviews_insert_own" on public.product_reviews;

-- ===== 20261207150100_return_request_guard.sql =====
-- Atomic "check remaining quantity, then insert" for return requests. Returns null when the order
-- line has no eligible units left. Called only by the return-request function (service role).
create or replace function public.return_request_create(
  p_user_id uuid,
  p_order_id uuid,
  p_odoo_sale_order_id integer,
  p_odoo_partner_id integer,
  p_odoo_variant_id integer,
  p_odoo_picking_id integer,
  p_quantity integer,
  p_max_quantity integer,
  p_type public.return_request_type,
  p_reason public.return_request_reason,
  p_note text,
  p_replacement_variant_id integer
) returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  already integer;
  new_id uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_order_id::text || ':' || p_odoo_variant_id::text, 0));

  select coalesce(sum(r.quantity), 0) into already
  from public.return_requests r
  where r.order_id = p_order_id and r.odoo_variant_id = p_odoo_variant_id and r.status <> 'rejected';

  if already + p_quantity > p_max_quantity then
    return null;
  end if;

  insert into public.return_requests (user_id, order_id, odoo_sale_order_id, odoo_partner_id, odoo_variant_id,
    odoo_picking_id, quantity, type, reason, note, desired_replacement_variant_id)
  values (p_user_id, p_order_id, p_odoo_sale_order_id, p_odoo_partner_id, p_odoo_variant_id,
    p_odoo_picking_id, p_quantity, p_type, p_reason, p_note, p_replacement_variant_id)
  returning id into new_id;

  return new_id;
end;
$$;

revoke execute on function public.return_request_create(uuid, uuid, integer, integer, integer, integer, integer, integer, public.return_request_type, public.return_request_reason, text, integer) from public, anon, authenticated;
grant execute on function public.return_request_create(uuid, uuid, integer, integer, integer, integer, integer, integer, public.return_request_type, public.return_request_reason, text, integer) to service_role;

-- ===== first admin (edit the email) =====
-- Makes one account the OWNER of the admin panel (/admin). Already the last block of master.sql; this file is
-- for running it again on its own (for example after creating the user later).
--
-- 1. Dashboard > Authentication > Users > "Add user" > "Create new user": your email + a password
--    (10+ characters with a letter and a number), tick "Auto Confirm User".
-- 2. Put that same email below and run. One row back with is_admin = true means it worked; no rows = no such user.

update public.profiles
set is_admin = true,
    admin_role = 'owner',
    full_name = coalesce(full_name, 'Owner')
where id = (select id from auth.users where email = 'you@example.com')
returning id, full_name, is_admin, admin_role;
