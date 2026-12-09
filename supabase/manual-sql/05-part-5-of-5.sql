-- Store backend - SQL part 5 of 5. Run the parts in order, each one once.
-- Contains 10 migrations: 20261123090000 .. 20261207150100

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

