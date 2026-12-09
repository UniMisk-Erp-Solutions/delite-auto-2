-- Makes one account the OWNER of the admin panel (/admin). Run it once, after the SQL parts.
--
-- 1. Dashboard > Authentication > Users > "Add user" > "Create new user": your email + a password
--    (10+ characters with a letter and a number), tick "Auto Confirm User".
-- 2. Put that same email below and run this in the SQL editor.

update public.profiles
set is_admin = true,
    admin_role = 'owner',
    full_name = coalesce(full_name, 'Owner')
where id = (select id from auth.users where email = 'you@example.com');

-- should return one row with is_admin = true and admin_role = owner
select id, full_name, is_admin, admin_role
from public.profiles
where id = (select id from auth.users where email = 'you@example.com');
