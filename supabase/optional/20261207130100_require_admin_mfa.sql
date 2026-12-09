-- Makes two-factor authentication mandatory for every Delite admin.
-- Before applying: apply 20261207130000, deploy the Edge Functions, and have each admin enrol an
-- authenticator under Admin -> Settings -> Security. An admin who has not enrolled can still sign in
-- and reach that one page, but nothing else until they do.
update private.app_config set value = 'true', updated_at = now() where key = 'require_admin_mfa';
