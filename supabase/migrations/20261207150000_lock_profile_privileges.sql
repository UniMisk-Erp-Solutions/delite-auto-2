-- CRITICAL fix. `profiles_update_own` allowed a signed-in customer to update EVERY column of their
-- own row, including `admin_role` (full admin) and `odoo_partner_id` (another customer's orders,
-- addresses and pricelist). The only client-side profile edit writes full_name and phone.
-- See Documentations MD/system-security-hardening-audit.md.

-- 1. Column-level grant: browsers can only change these two columns.
revoke insert, update, delete on public.profiles from anon, authenticated;
grant update (full_name, phone) on public.profiles to authenticated;

-- 2. Defence in depth, in case a table-wide grant is ever restored: browser sessions can never
--    change the privilege columns. Service role and database-owner sessions are unaffected.
create or replace function private.prevent_self_admin_promotion()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(auth.role(), '') in ('anon', 'authenticated') then
    new.is_admin := old.is_admin;
    new.admin_role := old.admin_role;
    new.odoo_partner_id := old.odoo_partner_id;
  end if;
  return new;
end;
$$;

-- 3. Reviews are written only by the submit-review function (service role), which computes
--    verified_purchase and reviewer_name itself. A direct insert could forge both.
drop policy if exists "reviews_insert_own" on public.product_reviews;
