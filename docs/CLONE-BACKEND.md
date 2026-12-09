# Store backend on your Supabase project

The store pages (shop, cart, account, blog, admin, dealer portal …) come from the Delite Auto reference app and
need its backend: 60 SQL migrations and 35 Edge Functions. They are in `supabase/` next to the demo's own
`20260101000000_init.sql` (products, newsletter, `models` bucket) – none of their tables clash with it
(checked by applying all 61 migrations in order on a scratch Postgres).

## 1. Tables, policies, buckets – SQL you run yourself

Open **Dashboard → SQL Editor → New query**, paste a file, **Run**, then the next one. In this order, each once:

| file | what it creates |
|---|---|
| `supabase/manual-sql/01-part-1-of-5.sql` | profiles, orders, reviews, CMS, blog, media buckets, analytics v2 |
| `supabase/manual-sql/02-part-2-of-5.sql` | analytics reports, payments, wishlist, contact, e-mail log, admin reporting, deals page |
| `supabase/manual-sql/03-part-3-of-5.sql` | review stats, dealer portal foundation + purchase tables |
| `supabase/manual-sql/04-part-4-of-5.sql` | dealer portal completion – adds the `dealer_manager` role, so it has to be committed on its own |
| `supabase/manual-sql/05-part-5-of-5.sql` | dealer slug / order tracking, security hardening, rate limits, uploads-via-function, profile lock |

Part 5 closes direct browser uploads (uploads then go through the `media-upload` function), so deploy the functions (step 3) soon after it. Re-generate the parts any time with `npm run backend:sql`.

**Not included on purpose:** `supabase/optional/20261207130100_require_admin_mfa.sql` makes two-factor sign-in
mandatory for admins. Apply it only after every admin has enrolled an authenticator app under
Admin → Settings → Security, otherwise they can't reach anything else.

## 2. First admin

1. Dashboard → Authentication → Users → **Add user** (email + password, tick *Auto Confirm User*).
2. Put that email into `supabase/first-admin.sql` and run it. Then sign in at `/admin/login`.

Later admins are created from Admin → Settings → Users (owner only).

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
