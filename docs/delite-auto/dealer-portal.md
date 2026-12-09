# Exclusive Dealer Portal (B2B)

## Metadata

| Field          | Value                                   |
|----------------|------------------------------------------|
| Feature name   | Invitation-only B2B dealer portal (`dealers.deliteauto.com`) + "Dealers" section in the existing Delite Admin |
| File           | `Documentations MD/dealer-portal.md` |
| Branch         | `jay/feature/dealer-portal-b2b` (local; push to `Mithil1105/Delite-Auto` pending repository write access) |
| Owner          | Claude (for Jay) |
| Status         | **Code complete for all spec phases (1–4) plus Accept/Reject.** Live Supabase now has migrations through `20261207100000` (order decisions) applied, and `admin-dealers` / `dealer-portal` are redeployed with that logic. Order tracking/notifications/Order-alerts/Activity-filters are built and verified locally but **not deployed** — see [dealer-order-tracking.md](dealer-order-tracking.md). The `20261123090000` slug migration, the second Vercel project and the live-Odoo price proof are **not yet done** — see "Must do before pilot". |
| Created        | 2026-10-27 |
| Last updated   | 2026-12-07 |

## Summary

A private B2B portal where Delite-invited dealers sign in, see **only** the products assigned to them at
their own fixed prices (with optional volume tiers), build a cart, and place a purchase request that
becomes a **draft quotation in Odoo** for Delite staff to confirm. Delite manages everything (dealers,
commercial terms, branding, assignments, prices, tiers, CSV import, invites, team users, announcements,
orders, reconciliation, audit, rollout) from a **Dealers** section in the existing admin. The public
storefront and its Odoo checkout are untouched.

Source spec: `Delite_Exclusive_Dealer_Portal_Specification.md` (v1.0, 21 Oct 2026).

## Why

Dealer price lists were communicated and entered by hand. The spec's goals: private catalogue per dealer,
contract pricing enforced **on the server** (never trusting the browser), quick admin workflows, and data
that stays consistent with Odoo (product master, tax, orders).

## Scope

**Built (all spec phases):**
- **Phase 1** — dealer/user/branding/entitlement/price/audit schema; admin Dealers section (list, add,
  setup stepper, Catalogue & Pricing grid, Branding with preview, Access/invite, Orders, Activity); dealer
  app (landing with FAQ/contact, login with throttle, invite-accept, forgot/reset, dashboard, scoped
  catalogue, product page).
- **Phase 2** — server-side cart, quote with price-change acknowledgement, idempotent order placement, Odoo
  draft quotation with automatic retry, own-order history/detail, status sync from Odoo, order email.
  **Admin Accept/Reject (2026-12-07):** an admin can confirm or cancel a dealer's draft quotation directly
  from the order detail screen — see the implementation note below.
- **Phase 3** — CSV import (preview + commit), bulk assign/remove, bulk % adjust, copy from another dealer,
  time-bound prices, preview-as-dealer, price history + restore, bulk suspend, optimistic locking.
- **Phase 4** — reorder; **volume tiers** (`min_quantity` per price rule); **commercial terms** per dealer
  (request-order vs PO-required, shipping policy as-agreed/free/flat, payment-terms text, credit limit
  enforced against open orders, pilot flag); **team users** (owner + buyers, owner-managed); **account
  offers** shown on the dashboard; **spend insights** (90 days); **printable order / PDF** (browser
  "Save as PDF"); category filter and in-stock signal in the catalogue; product URL slugs.
- **Per-dealer address** (`<slug>.dealers.deliteauto.com`) — each dealer can have its own branded landing page
  and sign-in on its own subdomain. Admin sets the address on the dealer form (Overview → "Dealer portal
  address"; unique, 3–30 chars, reserved words blocked). The landing page shows only branding (name, logo, cover,
  accent colour, tagline, welcome text) via the one unauthenticated action `public.brand`; an unknown, draft,
  suspended or archived dealer address returns the same safe 404. The browser tags every dealer-portal call with
  the address it came from and the server refuses a sign-in that belongs to another dealer (audited as
  `security.denied / wrong_portal`). Invite and reset emails link to the dealer's own address.
- **Autosave** — the setup form of a *draft* dealer saves itself 1.5 s after the last edit (optimistic-lock stamp
  kept locally, so typing is never interrupted).
- **Security/ops** — real **session revocation** (`dealer_revoke_sessions` + `sessions_revoked_before`
  checked against the JWT `iat`); admin "sign everyone out"; **rollout flag** `off | pilot | on`
  (owner-only); `dealer_manager` role scoped by `dealer_admin_grants` (dealers + separate pricing
  permission); security alert banner (refused sign-ins / cross-tenant attempts in 24 h); **Odoo
  reconciliation** report; host-scoped CSP and security headers for `dealers.deliteauto.com` in `vercel.json`;
  login throttling + honeypot; password policy (≥10 chars, letter + number).

**Deliberately not built:** live online payment for dealers (v1 is request-order); automatic Odoo
confirmation of quotations; Odoo pricelists as the price master (see decisions).

## Implementation notes

**Architecture — one engine, three adapters.** All business rules live in
`supabase/functions/_shared/dealer/engine.ts` behind ports (`ports.ts`): `DealerRepo`, `OdooPort`,
`AuthPort`, `NotifierPort`. The engine is pure TypeScript, so the same code runs in (1) the Edge Functions
against Postgres + Odoo and (2) Vitest against in-memory fakes (`memory.ts`, test-only).

- `engine.ts` — capability-checked admin actions and dealer actions. The dealer API **never reads a
  `dealerId` from the payload**; identity comes from `resolveSession(authUserId, requestId, tokenIssuedAt)`,
  which also enforces disabled users, rollout mode and revoked sessions.
- `pricing.ts` — integer-paise helpers, `resolveActiveRule` (tier-aware: highest tier ≤ quantity, **no
  public-price fallback**), `planPublish` (a draft whose start is already past is "effective now"), readiness.
- `quote.ts` — price + tax from the dealer rule and real Odoo `account.tax` rows; exclusive and inclusive
  contract prices; unsupported tax shapes fail closed; SHA-256 fingerprint of the quote (includes the tier).
- `csv.ts` — RFC-4180 parser; columns `sku,price,tax,moq,multiple,tier,start,end,note` (`tier` = from-quantity,
  default 1).
- `supabaseRepo.ts`, `odooPort.ts`, `deps.ts` — Deno-only production adapters.
- Edge Functions: `admin-dealers` (via `requireAdmin()` incl. MFA policy; roles owner/admin/support/
  dealer_manager, further narrowed by engine capabilities and grants) and `dealer-portal` (verified Supabase
  session → `dealer_users`; the single unauthenticated action is `public.brand`, rate-limited per IP). Explicit CORS allow-list, `Cache-Control: private, no-store`, request ids,
  structured errors, per-isolate rate limiting.
- Migrations: `20261028090000_dealer_portal_foundation.sql`, `20261028090100_dealer_portal_purchase.sql`,
  `20261029090000_dealer_portal_completion.sql` (**all applied live**), `20261123090000_dealer_portal_slug.sql`
  (per-dealer address; **not yet applied**), `20261207090000_dealer_portal_support_contact.sql` (**applied live**)
  and `20261207100000_dealer_portal_order_decisions.sql` (adds `dealer_orders.rejection_reason`; **applied
  live 2026-12-07**, functions redeployed — see Known issues). Rollbacks in `supabase/rollbacks/`. RLS on with no
  client policies; GiST exclusion constraint prevents overlapping active prices *per tier*;
  `dealer_apply_price_plan` / `dealer_insert_order` are atomic; `dealer_audit_log` is append-only.

**Frontend.** Dealer SPA is a separate entry (`dealer.html` → `src/dealer/main.tsx`); dev serves it at
`/dealer/*`; production builds with `npm run build:dealer` for a second Vercel project. Admin pages live in
`src/admin/pages/dealers/*` and appear as a tabbed **Dealers** nav entry (Dealers, Dealer orders). There is no
mock/demo mode; everything runs through the real admin and Edge Functions.

**Decisions taken (change if the business disagrees):**
1. Dealer prices are mastered in the **Delite database**, not Odoo pricelists (Odoo SaaS cannot run custom
   modules and rate-limits). Odoo only receives the final price per order line.
2. Purchase flow = **request order** → draft `sale.order` in Odoo (never auto-confirmed).
3. **Tax basis is per price rule** (exclusive/inclusive); tax from the variant's real Odoo taxes. This
   instance currently computes ₹0 tax because products have no GST configured in Odoo — that is a data task
   for the client, not a portal rule.
4. **Entitlement is per exact variant**, separate from price (default deny).
5. A dealer cannot be invited until every visible + orderable assigned product has a published price
   (the minimum-quantity-1 tier).
6. **Volume tiers** are additional price rules with `min_quantity > 1`; the dealer's cart uses the tier
   reached by the line quantity, and the quote shows the tier table.
7. **"Catalogue manager" is the existing `merchandising` role** for the storefront; it gets *no* dealer
   access. Dealer administration is `owner`/`admin` (full), `support` (read-only) and the new
   `dealer_manager` (only the dealers granted to them; pricing only if explicitly granted).
8. **Rollout** is a database flag `dealer_portal_mode` (default `pilot`): `off` blocks everyone, `pilot` lets
   only dealers marked *Pilot* in, `on` lets every active dealer in. Only an owner can change it.
9. **Credit limit** is checked against the dealer's open (non-cancelled, non-completed) orders at order
   time; exceeding it returns `CREDIT_LIMIT` and the order is not placed.
10. **Failed Odoo syncs retry automatically** (1, 2, 4 … 60 min, up to 12 tries) whenever orders are read,
    and admins can retry by hand; **Reconcile** compares recent orders to Odoo.
11. Currency is fixed at INR; the form shows it read-only.
12. Sessions use Supabase's browser tokens (not httpOnly cookies) — mitigated by the CSP, short JWT
    lifetime and server-side revocation.
13. **A rejected order reuses the existing `cancelled` portal status** rather than adding a new one — no
    schema/badge/filter changes needed elsewhere. A new nullable `dealer_orders.rejection_reason` column
    records *why*, shown to the dealer and future admins; a Delite-side cancellation done directly in Odoo
    (outside Accept/Reject) still maps to `cancelled` with no reason, same as before this feature.

**Admin Accept/Reject (2026-12-07).** Order detail → "Awaiting your decision" shows **Accept order** /
**Reject order** only while the order's portal status is `quotation` (i.e. still a draft/sent Odoo
quotation) and it has already synced to Odoo. Accept asks for a yes/no confirmation; Reject opens a small
dialog requiring a reason (shown to the dealer). Both actions, server-side (`engine.ts`
`orders.accept`/`orders.reject`):
1. Re-read the order and re-check Odoo's live state (`refreshOrderStatus`) — never trust a stale screen.
2. Call the one Odoo write needed (`OdooPort.confirmOrder` → `sale.order.action_confirm`, or
   `cancelOrder` → `action_cancel`). If Odoo throws, nothing is written — the order stays exactly as it
   was and the admin sees a plain "try again" error.
3. Only then write the portal status, **derived from what Odoo actually reports back** (`getOrderStates`-
   style re-read after the action), via an atomic conditional update (`DealerRepo.updateOrderIfStatus`,
   `WHERE id = ? AND status = 'quotation'`). A second accept/reject racing the first gets a clean
   `CONFLICT` instead of silently double-applying — covers the double-click / duplicate-tab case.
4. Audits `order.accepted` / `order.rejected` (actor, before/after status, reason) and emails the dealer
   (`NotifierPort.orderDecision`) — a failed email never fails the decision.

Capability: `orders.manage` (same as Retry Odoo sync) — `owner`/`admin`/`dealer_manager` (if granted that
dealer); `support` keeps `orders.view` only and cannot decide orders. Scoped exactly like every other order
action (`inScope(actor, order.dealer_id)`); a `dealer_manager` without that dealer in their grant gets the
same `NOT_FOUND` as a missing order.

**Known residual race** (documented, not fixed): two concurrent admin actions on the *same* order — one
confirming, one cancelling, each passing their own pre-check before either writes — can leave the real Odoo
state and the written portal status briefly disagreeing (the DB write guard stops a *duplicate* write, not
a conflicting *different* one). This is the exact class of drift the existing **Odoo reconciliation**
report (`orders.reconcile`) already exists to catch; no new mechanism was added for it, consistent with how
the rest of this engine relies on Odoo's own idempotency rather than a distributed lock for admin-paced
actions.

## Interfaces / data

- `POST /functions/v1/{admin-dealers|dealer-portal}` body `{ "action": "<name>", "payload": { ... } }`.
  Errors: `{ error: { code, message, details? } }` with 401/403/404/409/422/429/503.
- Admin actions: `dealers.{list,get,create,update,branding,setStatus,bulkSuspend,invite,addUser,setUserStatus,
  sendReset,revokeSessions}`, `offers.{save,delete}`, `catalog.{searchMaster,get,assign,unassign,updateAccess}`,
  `prices.{saveDraft,discardDraft,removeTier,applyToVariants,publish,history,revert,bulkAdjust,copyFrom,
  importPreview,importCommit}`, `preview.catalog`, `orders.{list,get,retrySync,accept,reject,reconcile}`, `audit.list`,
  `security.summary`, `portal.{getMode,setMode}`, `roles.{listManagers,setGrant}`.
- Dealer actions: `me`, `catalog.{list,get,categories}`, `insights`, `cart.*`, `orders.{place,list,get,reorder}`,
  `account.{get,update}` (owner), `team.{list,invite,setStatus}` (owner).
- Tables: `dealers`, `dealer_users`, `dealer_branding`, `dealer_product_access`, `dealer_price_rules`,
  `dealer_audit_log`, `dealer_cart_items`, `dealer_orders`, `dealer_order_items`, **`dealer_offers`**,
  **`dealer_admin_grants`** (+ `private.app_config` key `dealer_portal_mode`). Money is integer **paise**.
- Lifecycle: `draft → invited → active ⇄ suspended → archived`; orders: `pending_sync → quotation →
  confirmed → completed / cancelled`, mirrored from Odoo.

## Dependencies

Per-dealer addresses need: frontend env `VITE_DEALER_BASE_DOMAIN` (default `dealers.deliteauto.com`); secret
`DEALER_PORTAL_BASE_DOMAIN` (same value, so invite/reset links use the dealer's own address); a wildcard domain
`*.dealers.deliteauto.com` on the dealer Vercel project (wildcard domains require Vercel nameservers or a
DNS `CNAME *.dealers` record per Vercel's instructions); and the Supabase Auth redirect URL
`https://*.dealers.deliteauto.com/**`. Local testing: `http://<slug>.localhost:5173/dealer` (browsers resolve
`*.localhost` to your machine).

Supabase Edge Function secrets (server-only): `DEALER_PORTAL_URL` (invite/reset redirect; default
`https://dealers.deliteauto.com`), `DEALER_ALLOWED_ORIGINS`, plus existing `ODOO_*`, `SUPABASE_*`,
`RESEND_API_KEY`. Supabase Auth must allow `<portal>/invite/accept` and `<portal>/reset-password`
(local: `http://localhost:5173/dealer/...`). Extension `btree_gist`. Dev-only packages added: `jsdom`, `axe-core` (accessibility test).

Scripts: `npm run dealer:odoo-proof -- --variant <id> --price <₹> --confirm-write [--cleanup]` (Phase-0 proof,
writes a tagged partner + a **draft** quotation to Odoo; dry-run by default) and
`node scripts/dealer-load-test.mjs` (read-only latency smoke test; needs a real dealer user).

**Per-dealer support contact (2026-12-07):** admin sets name, email and phone on the dealer form; the dealer sees them on
`/support` and the dashboard, falling back to the general Delite contact. To go live: apply migration
`20261207090000_dealer_portal_support_contact.sql` applied and both functions redeployed live on 2026-12-07 (verified: the three
columns exist; both functions answer OPTIONS). Rollback script is in `supabase/rollbacks/`. The frontend code (admin form, dealer
pages) is still only in the local working tree — not committed or pushed — so the built sites don't have the UI for it yet.

## Testing / verification

- `npx vitest run supabase/functions/_shared/dealer` → **108 tests pass** (22 pricing/quote/CSV unit, 46
  end-to-end scenarios, 28 completion scenarios, 9 portal-address and 3 origin scenarios). The 46
  end-to-end scenarios include **Phase 5 — admin accept/reject dealer orders** (2026-12-07): accept
  confirms + audits; reject requires a reason, cancels in Odoo and is visible to the dealer; only a
  `quotation` can be accepted/rejected (not pending_sync/confirmed/completed/already-cancelled); an Odoo
  failure leaves the order unchanged; a duplicate/concurrent accept lands exactly one write; `support` is
  forbidden from deciding orders. The completion suite adds a `dealer_manager` scoping test for the same
  two actions.
- Whole suite (`npx vitest run`): 321 pass, 1 skipped; the only failures are the 3 pre-existing
  `odooCheckoutHandoff` tests that need `VITE_ODOO_CHECKOUT_BASE_URL` (unrelated to this work).
  `npx tsc --noEmit -p tsconfig.app.json` clean. `npm run build` and `npm run build:dealer` succeed.
  (`tsc --noEmit -p tsconfig.server.json` does not cover `supabase/functions/**` — that tree has no
  dedicated type-check config, pre-existing; correctness there rests on the Vitest suite above plus a
  manual review of every changed file.)
- Live (earlier, first deploy): created a test dealer (ZZT-2040) in the real admin, assigned products,
  published prices, previewed as dealer, audit trail confirmed. The completion changes have **not** been run
  live because they depend on the unapplied migration.
- Live (2026-12-07, Accept/Reject deploy): migration `20261207100000` applied directly against the live DB
  (`supabase db query --remote -f ...`, then `migration repair --status applied` — `db push --remote` is
  blocked by pre-existing unrelated drift on two older remote-only migrations); verified the `rejection_reason`
  column exists via `information_schema.columns`. Both `admin-dealers` and `dealer-portal` redeployed and
  confirmed answering `OPTIONS` with 200. No real Odoo confirm/cancel has been exercised yet against a live
  draft quotation — that end-to-end check (accept one order, reject one order, read the dealer-facing email
  and `/orders/:id` reason text) is still recommended before relying on this in a pilot.
- The Phase-0 Odoo price proof, load test and migration rollback test are written but **not run**.

## Known issues / follow-ups

**Must do before pilot:**
1. Apply `20261123090000_dealer_portal_slug.sql` and redeploy `dealer-portal` + `admin-dealers` (the first three
   migrations and functions are already live). Then add the wildcard domain/DNS and the env/secret above.
2. Set the secret `DEALER_PORTAL_URL`; add the Auth redirect URLs; configure Resend SMTP for invite/reset mail.
3. Run the Phase-0 proof (needs explicit approval — it writes to the live Odoo) and check totals/tax.
4. Create the second Vercel project (build `npm run build:dealer`, output `dist`), attach
   `dealers.deliteauto.com`, roll out: internal dealer → 2–3 pilots (`Pilot only` mode) → `On`.
5. Have the client configure GST on products in Odoo; confirm the shipping policy per dealer.
6. Product images use the public `catalog-media` proxy (public by id): if a dealer-exclusive product is not
   published on the public site, add access control there first.
7. Change the admin password that was shared in chat while testing; archive the test dealer ZZT-2040.

**Other gaps:** rate limiting is per warm isolate (add a WAF rule for distributed abuse); no Playwright spec for
the dealer flow; English only; accessibility: an automated axe-core run (WCAG 2.0/2.1 A + AA, `src/dealer/a11y.test.tsx`) passes on the six
public dealer pages; colour contrast and the signed-in/admin screens still need a real-browser pass.

**Accept/Reject (2026-12-07) — deployed:** migration `20261207100000_dealer_portal_order_decisions.sql` is
applied to the live database and `admin-dealers` / `dealer-portal` have been redeployed with the
`orders.accept`/`orders.reject` logic (verified: the `rejection_reason` column exists live, both functions
answer `OPTIONS` with 200). Still outstanding: a real end-to-end check against a live draft quotation
(confirm one order, reject one order, check the dealer-facing email and the `/orders/:id` reason text). The
frontend (admin Accept/Reject UI, dealer-facing reason display) is local-only — not committed or pushed, so
the built/deployed frontends don't show it yet; only the backend Edge Functions are live. The documented
residual concurrency race (two different, simultaneous decisions on the same order) is covered above under
"Decisions taken" / the implementation note — the existing `orders.reconcile` tool is the intended safety
net, nothing further planned unless it proves insufficient in practice.

## Dealer portal on the main website (2026-12-07)

Decision (seniors): no separate dealer domain. The portal address is **https://www.deliteauto.com/dealer**.

- `vite.config.ts`: the normal build now emits `dealer.html` beside `index.html`.
- `vercel.json`: `/dealer` and `/dealer/*` rewrite to `/dealer.html`, with `noindex` and `no-store`.
- `src/lib/supabaseClient.ts`: dealer pages use their own session key (`delite-dealer-auth`), so a dealer
  sign-in does not replace a storefront or admin sign-in. Existing dealer sessions must sign in once more.
- Verified with a local build and `vite preview`. **Not live until pushed.**

After the push:
1. `supabase secrets set DEALER_PORTAL_URL=https://www.deliteauto.com/dealer` (invite and reset links).
2. Supabase Auth, Redirect URLs: add `https://www.deliteauto.com/dealer/**`.
3. Send a new invite and test it.

The `dealers.deliteauto.com` DNS and wildcard-domain steps elsewhere in this document are no longer needed.

## Revision log

| Date       | Author | Change                                  |
|------------|--------|------------------------------------------|
| 2026-10-27 | Claude | Initial version: Phases 1–3 + reorder built and verified locally; deployment and live-Odoo proof pending. |
| 2026-10-28 | Claude | Removed the mock/demo backend and `/mock-admin`; the Dealers section runs only in the real admin. Migrations 1–2 and first function versions deployed to the live project. |
| 2026-11-24 | Claude | Fixed "could not reach server" on dealer addresses: CORS now allows `https://<slug>.dealers.deliteauto.com` and local `http://<slug>.localhost[:port]` (`origins.ts`, tested). Added admin **Create temporary login** (server-generated one-time password shown once, never stored/logged/emailed; refuses an email that already has an account; dealer must change it at first sign-in, spec §3.1 step 7 alternative). 99 engine tests. |
| 2026-11-24 | Claude | Added an automated accessibility test (axe-core + jsdom, dev dependencies) for the public dealer pages; Vercel project `deliteauto-dealers` created with the dealer domains (no deployment; staying on localhost for now). |
| 2026-11-23 | Claude | Per-dealer subdomain: own branded landing + sign-in at `<slug>.dealers.deliteauto.com`, slug field and uniqueness in admin, public `public.brand` action (branding only), server refusal of cross-portal sign-ins, invite/reset links on the dealer's address, wildcard CSP host rule, autosave for draft dealers; 94 engine tests. Migration `20261123090000` written, not yet applied. |
| 2026-10-29 | Claude | Completion pass for the whole spec: volume tiers, commercial terms, credit limit, team users, session revocation, rollout flag, `dealer_manager` role + grants, offers, insights, print/PDF, automatic Odoo retry + reconcile, security alert, CSP headers, richer landing/auth, full admin UI for all of it; 89 engine tests. Completion migration, function redeploy, Odoo proof and Vercel project still pending. |
| 2026-12-07 | Claude | Tried solar.byteosaurus.com as the portal website, then dropped it at the owner's request. The domain entry (unverified, no DNS) may still be listed in the `deliteauto-dealers` Vercel project and can be removed there. |
| 2026-12-07 | Claude | Checked all spec section 4 dealer routes exist; added the per-dealer support contact (the one gap). 107 dealer tests pass, type check and dealer build pass. |
| 2026-12-07 | Claude | Applied the support-contact migration and redeployed admin-dealers + dealer-portal to live Supabase. Local files only — not committed/pushed, so the deployed frontends don't show it yet. |
| 2026-12-07 | Claude | Added admin **Accept/Reject** for dealer order quotations: `orders.accept`/`orders.reject` confirm/cancel the linked Odoo quotation and derive the portal status from Odoo's real state; rejection reuses the existing `cancelled` status plus a new `rejection_reason` column; atomic conditional DB write guards against duplicate/concurrent decisions; audited and emailed to the dealer. 108 dealer tests pass (7 new), `tsc --noEmit -p tsconfig.app.json` clean, both `npm run build` / `build:dealer` succeed. Migration, functions and frontend are local-only — not applied/deployed/pushed, per instruction. |
| 2026-12-07 | Claude | Deployed Accept/Reject to live Supabase (explicit "Yes, deploy it"): applied migration `20261207100000` directly via `db query --remote -f` + `migration repair --status applied` (bypassing `db push --remote`, blocked by pre-existing unrelated drift), verified `dealer_orders.rejection_reason` exists live, redeployed `admin-dealers` + `dealer-portal`, verified both answer `OPTIONS` with 200. Frontend still local-only (not committed/pushed). No real Odoo confirm/cancel exercised yet. |
| 2026-12-07 | Claude | Added order lifecycle visibility (Odoo `stock.picking`-derived delivery tracking + an audit-log-derived timeline), a dealer-side notification bell, a single consistent "order alerts" definition reused by the Dealers-list column/filter and the admin sidebar badge, Activity-tab filters, and Supabase Realtime broadcast signals so all of it updates live — approved flow/design per the user's explicit "analyse → design → visualise → approve → implement" instruction. See [dealer-order-tracking.md](dealer-order-tracking.md) for the full write-up. 114 dealer engine tests pass (6 new), both builds and both typechecks clean. Migration and redeploy are local-only, not applied/deployed per instruction. |
| 2026-12-07 | Claude | Admin "Dealer orders" (all-dealers view): added a dealer filter dropdown (fetches `dealers.list` once, 100 max), a dealer-code sub-line + link to the dealer's own page under each row's dealer name, and an always-visible total-order count badge next to the page title (previously the "N orders" summary only rendered once a second page existed). `orders.list` now also returns `dealerCode`. 136 dealer engine tests, `tsc -b`, `typecheck:server` all clean. Frontend-only — not committed/pushed. |
| 2026-12-07 | Claude | Admin "Dealer orders" tab itself (not just the sidebar nav item or the page-title total badge) now also shows a red pending-count badge, reusing the same `adminDealers.pendingCount()` data source and styling as the existing sidebar badge — so the count is visible without opening the sidebar. Frontend-only, no backend change. |
| 2026-12-07 | Claude | Dealer portal served at www.deliteauto.com/dealer by the main website build; separate dealer session key. Local only. |
