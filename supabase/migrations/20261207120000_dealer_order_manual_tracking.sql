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
