update private.app_config set value = 'false', updated_at = now() where key = 'require_admin_mfa';
