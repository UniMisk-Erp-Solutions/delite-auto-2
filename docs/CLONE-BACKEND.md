# Store backend on your Supabase project

The store pages (shop, cart, account, blog, admin, dealer portal …) come from the Delite Auto reference app and
need its backend: 60 SQL migrations and 35 Edge Functions. They are in `supabase/` next to the demo's own
`20260101000000_init.sql` (products, newsletter, `models` bucket) – none of their tables clash with it
(checked by applying all 61 migrations in order on a scratch Postgres).

## 1. Tables, policies, buckets – ONE SQL file, run once

1. Dashboard → Authentication → Users → **Add user** (your email + a password, tick *Auto Confirm User*).
2. Open `supabase/master.sql`, replace `you@example.com` in its last block with that email (Ctrl+F finds it).
3. Dashboard → **SQL Editor → New query**, paste the whole file, **Run** once. If the dashboard asks about
   "destructive operations", confirm (it is only `drop … if exists`).

That creates every table, policy, function and bucket (60 migrations) and makes you the admin owner. The file is not
re-runnable: if it stops with an error, send me the error rather than running it twice.

Fallback if the browser struggles with the 250 KB paste: `supabase/manual-sql/01…05-part-N-of-5.sql` hold the same SQL
in order (each run once), then `supabase/first-admin.sql`. Regenerate both with `npm run backend:sql`.

**Not included on purpose:** `supabase/optional/20261207130100_require_admin_mfa.sql` makes two-factor sign-in
mandatory for admins. Apply it only after every admin has enrolled an authenticator app under
Admin → Settings → Security, otherwise they can't reach anything else.

## 2. First admin

Already done by the last block of `master.sql`. To do it later or for someone else, create the Auth user and run
`supabase/first-admin.sql` with their email. More admins can then be added in Admin → Settings → Users (owner only).

## 3. Edge Functions – needs a personal access token

The project's secret key can't deploy code, so a Supabase **personal access token** is needed:
Dashboard → Account → Access Tokens → Generate. Add it to the repo-root `.env` (git-ignored):

```
SUPABASE_ACCESS_TOKEN=sbp_xxxxxxxxxxxxxxxx
```

```
npm run backend:functions                    # all 35 functions
npm run backend:functions -- catalog-products  # just one
```

`supabase/config.toml` carries the per-function `verify_jwt` switches. The functions visitors call while signed
out (catalogue, contact form, dealer sign-in page …) have it off, because the new `sb_publishable_` keys are not
JWTs and the gateway would reject them; those functions do their own checks.

## 4. Secrets (optional – each group switches a feature on)

Copy `supabase/functions/.env.example` to `supabase/functions/.env`, fill in what you have, `npm run backend:secrets`.

| secret group | unlocks | without it |
|---|---|---|
| `ODOO_*` | live catalogue, orders, customer account pages, dealer orders | the site uses the built-in 59-product mock catalogue (`VITE_CATALOG_SOURCE=mock`, the default); checkout hand-off and dealer orders are unavailable |
| `RESEND_*` | order / review / dealer e-mails | e-mails are logged as "provider not configured"; nothing else breaks |
| `RAZORPAY_*` | online payment (legacy checkout path) | the live checkout is the Odoo hand-off, which doesn't use it |
| `INTERNAL_DIAGNOSTICS_TOKEN` | `admin-bootstrap` / diagnostics functions | not needed if you use `first-admin.sql` |
| `*_ALLOWED_ORIGINS`, `DEALER_PORTAL_URL` | admin / dealer calls from your domain | calls from other origins are refused |

## 5. Auth settings (Dashboard → Authentication)

* **URL Configuration**: Site URL = your site (`https://delite-auto-2.vercel.app`); add Redirect URLs
  `http://localhost:5173/**` and `https://delite-auto-2.vercel.app/**` (password-reset and invite links use them).
* Email confirmations on, minimum password length 10, TOTP multi-factor on.

## What lives where

| path | |
|---|---|
| `supabase/migrations/` | all 61 migrations (the `supabase db push` route, if you prefer the CLI to the SQL editor) |
| `supabase/functions/` | the 35 Edge Functions + `_shared` |
| `supabase/rollbacks`, `supabase/tests` | their down-migrations and manual SQL tests |
| `backend-legacy/` | the older Node/Vercel Odoo proxy (`api/`, `server/`); only used if `VITE_CATALOG_SOURCE=http`. Not deployed |
| `docs/delite-auto/` | the reference app's own documentation (payments, Odoo, admin, dealer, security …) |
