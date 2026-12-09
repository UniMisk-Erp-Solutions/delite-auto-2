-- Rollback for 20261207100000_dealer_portal_order_decisions.sql
alter table public.dealer_orders drop column if exists rejection_reason;
