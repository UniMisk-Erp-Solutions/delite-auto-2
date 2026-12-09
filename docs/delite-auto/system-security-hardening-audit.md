# System Security Hardening Audit

## Metadata

| Field          | Value                                   |
|----------------|------------------------------------------|
| Feature name   | Whole-system security hardening audit   |
| File           | `Documentations MD/system-security-hardening-audit.md` |
| Branch         | `main` (current local checkout)          |
| Owner          | Codex                                   |
| Status         | In Progress — server fixes live (2026-12-07); websites and dashboard settings pending |
| Created        | 2026-12-07                              |
| Last updated   | 2026-12-07                              |

## Summary

This document records a source-level security review of the storefront, admin portal, dealer portal, Supabase Edge Functions, database migrations, and deployment headers. Several sound server-side controls already exist, but authentication throttling, admin MFA policy, host-wide security headers, upload enforcement, and a PostgREST search filter need follow-up before describing the system as hardened.

## Why

The project owner requested a deeper security review after seeing browser DevTools errors and asked about SQL/URL injection, rate limiting, attacker lockouts, console output, and preventing access through DevTools. This audit clarifies what the browser can and cannot protect, records concrete source findings, and gives future agents a prioritized remediation plan.

## Scope

Included: checked-in React/Vite code, dealer/admin authentication flows, dealer/admin Edge Functions, shared dealer engine and payload validation, SQL migrations and RLS patterns, file-upload code, CORS configuration, and `vercel.json` headers.

Not included: live Supabase Auth settings, deployed Edge Function versions, production response headers, Cloudflare/Vercel firewall rules, secret values, a live penetration test, dependency vulnerability database results, or access to the Supabase logs/dashboard. No runtime attack was attempted. The screenshot was assessed only from the visible browser errors.

## Implementation notes

This is an audit and remediation plan only. No application code, database schema, authentication configuration, rate limits, firewall, or production resource was changed.

### Current strengths

- Dealer/admin APIs authenticate with Supabase sessions and derive dealer identity server-side. Dealer identity is looked up from `dealer_users`; dealer payload `dealerId` is not trusted. Dealer tables enable RLS and revoke direct `anon`/`authenticated` access in `supabase/migrations/20261028090000_dealer_portal_foundation.sql`.
- Admin functions use `requireAdmin()` plus per-action capability checks. Dealer order and pricing capabilities are checked in `supabase/functions/_shared/dealer/engine.ts`.
- Dealer API payloads have typed/range/length validation, a request-body size cap, generic unexpected-error responses, and path checks for branding media (`supabase/functions/_shared/dealer/payload.ts`, `dealer-portal/index.ts`, and `_shared/dealer/deps.ts`).
- Dealer catalog assignment and negotiated pricing are enforced on the server. Checkout re-quotes and checks the accepted quote fingerprint; client-supplied prices are not authoritative.
- Dealer invite/reset flows use Supabase Auth links; dealer signup is not exposed. The portal has a minimum password check. Suspension and user disable paths revoke sessions and server requests check disabled/suspended state.
- `safeReturnTo()` rejects protocol-relative and non-local return destinations. Tracking URLs are HTTPS-only. Odoo admin links use an allowlisted model/id route.
- Dealer/admin-dealer functions have an origin allow-list in `_shared/dealer/origins.ts`; dealer responses use `private, no-store`.
- Existing tests cover representative dealer isolation, hidden-product, preview-only, and order cases. This does not prove that every endpoint has been tested.
- Odoo and Supabase service-role credentials are read from server-side `Deno.env`; frontend Supabase configuration uses the publishable key.

### Findings and risk

| Priority | Finding | Evidence / impact | Recommended action |
|---|---|---|---|
| High | Rate limits are not a durable account/IP security boundary. | `rateLimit()` in `_shared/dealer/deps.ts` is an in-memory map per warm Edge Function isolate. Dealer APIs limit authenticated user IDs; admin-dealers limits authenticated admin IDs. Dealer login uses a `sessionStorage` counter that users can clear or bypass; reset has no matching app-level throttle. | Configure Supabase Auth rate limits and add edge/WAF protection for login, reset, and public endpoints. Use a shared/distributed limiter for application API abuse. Return 429 plus `Retry-After`; show an accessible cooldown message in the UI. Prefer temporary escalating blocks and alerts; do not permanently ban solely from a single IP signal. |
| High | Admin MFA is supported but not required by default. | `supabase/migrations/20260930100000_admin_mfa_backend_enforcement.sql` seeds `private.app_config.require_admin_mfa` as `false`; the Security UI says policy is optional. Backend enforcement only applies when the flag is enabled. | Decide the rollout, enroll every privileged admin, set the server-side policy to required, and verify Edge Function and RLS calls reject AAL1 sessions while enrollment/recovery remains possible. |
| High | CSP and security headers cover dealer subdomains, not all application hosts. | `vercel.json` scopes the CSP and related headers to `*.dealers.deliteauto.com`; the main storefront/admin host does not match this rule. | Add a tested header policy to every production host (storefront, admin, dealer). Start with `Content-Security-Policy-Report-Only`, review reports, then enforce. Include HSTS, frame protection, MIME sniffing protection, and an appropriate referrer policy. |
| Medium | Admin Orders search inserts raw user text into a PostgREST `.or()` expression. | `src/admin/pages/orders/Orders.tsx:59` interpolates `search.trim()` into `shipping_name.ilike...` / `odoo_order_name.ilike...`. This is not evidence of raw SQL execution, but reserved PostgREST filter characters can alter/break the filter expression. | Apply a tested PostgREST-safe search sanitizer/escaping helper and cap input length before building the expression. Keep filters and authorization server/RLS enforced. |
| Medium | File restrictions are mostly client-side. | Media and review UI checks MIME and size before upload (`src/admin/pages/media/MediaLibrary.tsx`, `AdminMediaPicker.tsx`, `src/components/product/ReviewsSection.tsx`). SQL sets storage role/path policies, but the checked-in bucket creation does not show matching MIME/size bucket limits or content sniffing. | Set bucket `allowed_mime_types` and `file_size_limit`; enforce ownership and quotas in policies/functions; validate/decode file signatures server-side and re-encode images where appropriate. Preserve intended public-read behavior only for assets meant to be public. |
| Medium | Temporary login creation confirms email in Auth without a mailbox verification step. | `_shared/dealer/deps.ts` calls `auth.admin.createUser(... email_confirm: true ...)` for the temporary-login path. It is admin-gated and requires a forced password change, but it bypasses proof of email ownership. | Prefer invitation/reset links. If temporary credentials remain, document the trust decision, restrict who may create them, show the secret once, enforce immediate change, and require mailbox verification before sensitive account changes. |
| Medium | Login/reset policies depend on project-level Supabase settings not versioned here. | The repository has client password checks and Supabase Auth calls, but `supabase/config.toml` does not declare the production password strength, email OTP expiry, or Auth rate-limit values. | Record and verify production Auth settings: link expiry/one-use behavior, email confirmation, breached-password protections, minimum length, reset throttles, and recovery controls. Keep operational values documented without putting secrets in source. |
| Medium | Some browser console code logs raw function error bodies/messages. | `src/admin/pages/reviews/Reviews.tsx:126` logs the response body; `Payments.tsx:140` logs an RPC error message. These are in authenticated admin UI, but can expose internal diagnostics in browser tools. | Remove raw response-body logging from production UI. Show a generic message/request ID to users; keep structured, redacted diagnostics on the server. Do not remove useful server-side observability. |
| Medium | A raw HTML sink exists for the MFA QR code. | `src/admin/pages/settings/Security.tsx` uses `dangerouslySetInnerHTML` for Supabase’s generated TOTP QR SVG. The current value comes from the trusted Auth provider, not a user-entered field, but the sink is sensitive to future data-source changes. | Prefer rendering QR data as an image/data URL; if HTML must remain, explicitly sanitize with a strict SVG policy and document the trusted source. |
| Low / review | Several Edge Functions use wildcard CORS. | A source scan found `Access-Control-Allow-Origin: *` across many public/catalog/customer and some admin-named functions. CORS is not authentication, and bearer-token APIs are not automatically exploitable because of wildcard CORS; nevertheless, sensitive endpoints should have deliberate origin policy. | Inventory functions by public/private data. Keep public read-only endpoints intentionally public; use a strict allow-list for authenticated/admin operations and verify role checks independently of CORS. |
| Low / review | Supabase SPA sessions are persisted in browser storage. | `src/lib/supabaseClient.ts` sets `persistSession: true` and `autoRefreshToken: true`; the standard browser client stores session material in browser storage, not an HttpOnly cookie. | Treat this as an explicit SPA architecture choice. Protect against XSS with CSP and safe rendering. If the threat model requires HttpOnly cookies, migrate to a BFF/server-session design rather than pretending DevTools can hide tokens from the user who owns the browser. |
| Gap | Security-event alerting does not capture every failed password attempt. | Dealer audit/summary events cover denied portal access and cross-tenant attempts (`engine.ts`), while invalid credentials are handled directly by Supabase Auth. The app summary is not a complete auth-provider failed-login alert feed. | Use Supabase Auth logs/provider alerts or a supported auth hook to monitor failed credentials. Alert on patterns, avoid logging passwords/tokens, and correlate with request IDs. |
| Gap | Dealer recommendation endpoint is not present in the reviewed source. | There is no dealer-only related-products endpoint in the checked code; therefore server-side tenant filtering for such recommendations cannot yet be verified. | When implemented, derive dealer from the session and filter assignment/visibility on the server before returning recommendation IDs, counts, or prices. |

### Injection and browser boundary assessment

- No conventional raw SQL built from request text was found in the reviewed dealer flows. Supabase query-builder calls and RPC parameters are used extensively, and the dealer search sanitizes PostgREST syntax in `supabaseRepo.ts`. The admin orders `.or()` expression is the specific search-filter concern above. Dynamic `format()` found in analytics migrations iterates catalog function signatures to set grants; it is not fed request text.
- URL injection/open redirect defenses are present for the dealer return path, portal origin/slug, tracking URLs, and Odoo link models. Recheck these when new URL-producing actions are added.
- Browser DevTools, the Network tab, and a caller’s own JavaScript cannot be disabled reliably by a website. Users can alter their own requests and view public JavaScript. They must not be able to gain authority from that: server-side validation, auth, authorization, RLS, tenant filtering, and secrets management are the security boundaries.
- JSON is a normal API serialization format, not a vulnerability. Removing JSON would break the frontend and would not prevent inspection. Return only authorized, minimal data and generic errors; never return credentials, service keys, raw SQL, stack traces, or another tenant’s data.
- Do not remove all console/server logs. Remove sensitive values and raw backend response bodies from browser logs; retain redacted server-side diagnostics with request IDs and access-controlled log retention.

### Screenshot assessment

The screenshot shows React DevTools’ informational suggestion, Supabase Edge Function requests timing out, and Realtime WebSocket connections failing around `ERR_CONNECTION_TIMED_OUT` / `ERR_NETWORK_CHANGED`. These messages indicate the browser lost or could not establish network connectivity to Supabase; they do not by themselves prove an attack or code injection. Check the local network/VPN/proxy/firewall, Supabase project URL, function deployment/health, and Realtime availability. Add bounded reconnect/backoff and a user-facing connection state; do not hide the messages as a security “fix.”

## Interfaces / data

No application API or database interface was changed by this audit. The remediation plan proposes a standard rate-limit response contract: HTTP 429, stable public error code, generic message, and `Retry-After` seconds; the client should show a cooldown and retry only after the wait.

## Dependencies

No packages or environment variables were added. Production hardening will depend on Supabase Auth configuration and a shared edge/WAF rate-limit capability (for example, the already-used hosting/security provider if configured). Verify availability and configuration before implementation; do not assume a dashboard setting is present because code references it.

## Testing / verification

- Read project `AGENTS.md`, the documentation template/index, application auth/session code, dealer/admin Edge Functions and shared engine, relevant SQL migrations/RLS policies, upload UI and storage policies, `vercel.json`, and package scripts.
- Performed source searches for raw SQL/dynamic query construction, PostgREST `.or()` expressions, XSS HTML sinks, console output, auth/rate-limit/MFA settings, wildcard CORS, CSP, uploads, and service-role/Odoo secret usage.
- No tests, builds, external network calls, live configuration checks, penetration tests, or production changes were performed. Findings are source-level and must be verified against deployed Supabase/Vercel settings.

## Known issues / follow-ups

1. Fix and test the admin Orders PostgREST search expression.
2. Configure durable Auth/API rate limiting, `Retry-After`, user-facing cooldown UI, escalation/alerting, and temporary blocks. Avoid permanent IP bans from a single signal because NAT/shared IPs create false positives.
3. Require MFA for all privileged admin roles after enrollment/recovery readiness is confirmed.
4. Extend CSP/security headers to every application host and audit CORS by endpoint purpose.
5. Enforce upload type/size/content validation server-side and in Supabase bucket settings.
6. Remove raw response-body console logging and replace the MFA SVG HTML sink.
7. Verify production Auth settings, secret inventory/rotation, Supabase RLS, Edge Function deployment versions, and hosting/WAF rules.
8. Add endpoint-by-endpoint authorization/IDOR tests, malicious filter/URL inputs, rate-limit behavior, and upload abuse tests; perform an authorized security review before calling the system production hardened.
9. Provide a bounded Realtime reconnect UX for the failures shown in the user screenshot.

## Remediation status (2026-12-07)

The "Implementation notes", "Findings" and "Testing" sections above describe the audit as first written.
This section records what happened afterwards.

### Found by a second review, after the audit (fixed and live)

| Severity | Problem | Fix |
|---|---|---|
| Critical | A signed-in customer could set `profiles.admin_role` on their own row and become owner | `20261207150000_lock_profile_privileges.sql`: browsers may update only `full_name`, `phone`; trigger resets privilege columns |
| Critical | Same hole on `odoo_partner_id` exposed another customer's orders, addresses and pricelist | same migration |
| High | Guest checkout rewrote an existing Odoo contact matched by email; `%`/`_` acted as wildcards | guests reuse a contact only when the phone also matches and never write to it; lookup escaped |
| Medium | Any active Odoo product could be ordered by id | must match the catalog eligibility rule and have a price above 0 |
| Medium | Reviews could be inserted directly with a forged verified badge | direct insert policy dropped |
| Medium | Guest contact fields unbounded and able to carry links into store email | length limits, links rejected, 50-line cart cap |
| Low | A failed online attempt could be reused as COD; a failed Odoo read-back could duplicate an order | retry restricted to the same caller's COD attempt; read-back failure no longer loses the order id |
| Low | `catalog-media` could be made to store unlimited copies; return quantity could be raced | cache only the real `write_date`; `20261207150100_return_request_guard.sql` locks check + insert |

Check on the live database after the fix: no profile linked to an Odoo contact and no non-seed verified
review, so there is no sign the two critical holes were used. Three admin accounts exist, none with MFA.

### Follow-up list above

| # | Status |
|---|---|
| 1 Orders search | Code fixed; goes live with the next website deploy |
| 2 Rate limits | Shared database limiter live on public and dealer/admin functions (429 + `Retry-After`). Login/reset throttles are Supabase dashboard settings — pending. No alerting or WAF |
| 3 Admin MFA | Enforcement live but switched off. Apply `20261207130100` only after every admin enrols |
| 4 Headers / CORS | Admin and diagnostic functions restricted (live). Main-site headers wait for the website deploy |
| 5 Uploads | Bucket type/size limits and `media-upload` function live. Apply `20261207140100` after the websites use it. Images are not re-encoded |
| 6 Console log / QR sink | Code fixed; website deploy pending |
| 7 Production settings | Functions, migrations and secrets checked. Auth dashboard settings and firewall not verified |
| 8 Tests | IDOR action matrix, rate-limit, upload-signature and checkout-input tests added. No penetration test |
| 9 Realtime reconnect | Code fixed; website deploy pending |

### Deployment on 2026-12-07

Applied: `20261207120000`, `130000`, `140000`, `150000`, `150100`. All 35 Edge Functions deployed.
Set `ADMIN_ALLOWED_ORIGINS=https://deliteauto.vercel.app`. `supabase/config.toml` now records which
functions have `verify_jwt = false`. Live code was downloaded and compared first; nothing live-only
would be lost. Smoke test: catalog, images and guest quotes work; admin, upload, dealer and database
privilege calls from a visitor are refused.

Not applied: `20261207130100` (would lock out every admin), `20261207140100` (would break uploads on the
current website). New temporary-dealer-password expiry stays off until the dealer website is deployed
(then set `DEALER_TEMP_PASSWORD_ENFORCE=true`). Websites were not deployed: they build from GitHub and
nothing was committed or pushed.

Still open: guest COD orders need no email/phone proof (CAPTCHA or confirmation step); `npm audit`
reports react-router advisories; sessions are in browser storage; a temporary `category-image-diag`
function is still deployed and answers anyone with the public key; the live database has
`store_price_rules` and `homepage_brand_showcase` migrations that are not in this folder.

Tests: 360 passed, 3 failed (long-standing `odooCheckoutHandoff` env tests), 1 skipped; `tsc -b` and
`typecheck:server` clean.

## Revision log

| Date       | Author | Change                                  |
|------------|--------|------------------------------------------|
| 2026-12-07 | Codex  | Initial source-level whole-system security audit and prioritized remediation plan. |
| 2026-12-07 | Claude | Remediation implemented, second review's findings fixed (incl. critical self-promotion to owner), migrations and functions deployed live and smoke-tested. |
