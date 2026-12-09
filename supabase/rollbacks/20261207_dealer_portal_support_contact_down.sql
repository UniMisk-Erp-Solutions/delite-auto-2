alter table public.dealers
  drop column if exists support_name,
  drop column if exists support_email,
  drop column if exists support_phone;
