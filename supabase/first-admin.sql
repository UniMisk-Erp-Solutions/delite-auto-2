-- Makes one account the OWNER of the admin panel (/admin). Already the last block of master.sql; this file is
-- for running it again on its own (for example after creating the user later).
--
-- 1. Dashboard > Authentication > Users > "Add user" > "Create new user": your email + a password
--    (10+ characters with a letter and a number), tick "Auto Confirm User".
-- 2. Put that same email below and run. One row back with is_admin = true means it worked; no rows = no such user.

update public.profiles
set is_admin = true,
    admin_role = 'owner',
    full_name = coalesce(full_name, 'Owner')
where id = (select id from auth.users where email = 'you@example.com')
returning id, full_name, is_admin, admin_role;
