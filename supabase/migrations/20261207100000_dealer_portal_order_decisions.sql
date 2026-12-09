-- Dealer portal: admin Accept/Reject actions on a dealer order's Odoo quotation (spec Phase 2/§11).
-- Rejection maps to the EXISTING 'cancelled' status (no new status added) and confirms the quotation
-- in Odoo via action_confirm/action_cancel; this column records the admin's reason so the dealer and
-- future admins can see why. Additive only — one nullable column, same length cap as other free-text
-- admin fields (dealer_offers.body uses 600; this follows dealer_users-style reasoning at 500).
-- Rollback: supabase/rollbacks/20261207_dealer_portal_order_decisions_down.sql
alter table public.dealer_orders
  add column rejection_reason text check (rejection_reason is null or char_length(rejection_reason) <= 500);
