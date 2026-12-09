-- Reverses 20261207130000_security_hardening.sql. Redeploy the previous Edge Functions first:
-- the current ones refuse admin requests if public.admin_mfa_required() is missing.
drop function if exists public.admin_mfa_required();

create or replace function private.has_admin_role(allowed public.admin_role[])
returns boolean language sql security definer set search_path = '' stable
as $$
  select coalesce((select p.admin_role = any(allowed) from public.profiles p where p.id = (select auth.uid())), false);
$$;

create or replace function private.is_admin()
returns boolean language sql security definer set search_path = '' stable
as $$
  select coalesce((select p.is_admin from public.profiles p where p.id = (select auth.uid())), false);
$$;

update storage.buckets set file_size_limit = null, allowed_mime_types = null
where id in ('marketing-media', 'review-media');
