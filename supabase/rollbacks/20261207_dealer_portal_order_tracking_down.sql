drop policy if exists "admin dealer-orders realtime: staff with order visibility only" on realtime.messages;
drop policy if exists "dealer order realtime: own dealer channel only" on realtime.messages;
alter table public.dealer_users drop column if exists notifications_seen_before;
