-- Dealer portal: the Delite contact shown to each dealer on their Support page (spec 4, "/support").
-- Additive only: three nullable columns. Apply BEFORE redeploying admin-dealers and dealer-portal.
-- Rollback: supabase/rollbacks/20261207_dealer_portal_support_contact_down.sql
alter table public.dealers
  add column support_name text check (support_name is null or char_length(support_name) <= 120),
  add column support_email text check (support_email is null or char_length(support_email) <= 200),
  add column support_phone text check (support_phone is null or char_length(support_phone) <= 20);
