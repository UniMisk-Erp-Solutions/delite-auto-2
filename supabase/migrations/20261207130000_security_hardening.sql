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
