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
