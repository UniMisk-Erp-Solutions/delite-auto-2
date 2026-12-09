alter table public.dealer_orders drop constraint if exists dealer_orders_tracking_milestone_check;
alter table public.dealer_orders
  drop column if exists tracking_carrier,
  drop column if exists tracking_ref,
  drop column if exists tracking_url,
  drop column if exists tracking_milestone,
  drop column if exists tracking_eta,
  drop column if exists tracking_note,
  drop column if exists tracking_updated_at,
  drop column if exists tracking_updated_by;
