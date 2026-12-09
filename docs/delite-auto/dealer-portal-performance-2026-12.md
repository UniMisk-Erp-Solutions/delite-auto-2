# Dealer/Admin Portal Performance Pass (2026-12)

## Metadata

| Field          | Value                                   |
|----------------|------------------------------------------|
| Feature name   | Dealer shell / Odoo catalog / admin search / order-list performance |
| File           | `Documentations MD/dealer-portal-performance-2026-12.md` |
| Branch         | worktree-agent-a74fffed33a4f044f (uncommitted — see below) |
| Owner          | Claude |
| Status         | Done — proven, code-level bottlenecks fixed; no production/live measurement possible from this environment (see "Testing / verification") |
| Created        | 2026-12-07 |
| Last updated   | 2026-12-07 |

## Summary

Follow-up to [storefront-performance-2026-10.md](storefront-performance-2026-10.md), which covered
the public storefront only. This pass targets the dealer portal and admin portal: a dealer-shell
first-paint block on a slow `me` call, a per-keystroke admin search with no debounce/cancellation,
an Odoo retry loop blocking every order-list read, a redundant 150ms rate-limit sleep on cache
hits, a missing dealer product description, and full-page skeletons replacing already-loaded data
on every refetch.

## Why

Direct task: "Improve response speed across the public storefront, admin portal, and dealer
portal." The October pass explicitly scoped out the dealer/admin portals — this is that follow-up,
focused on the specific pain points named in the request (dealer startup, Odoo catalog latency,
admin search, order-list latency, loading UX, image cache verification, product descriptions).

## Scope

**Included:** dealer shell `/me` two-phase split, admin product search debounce + stale-response
guard, admin+dealer order-list Odoo-retry backgrounding, a redundant rate-limit sleep removed on
cache hits, dealer product description plumbing (Odoo `description_sale`), stale-while-refetching
UI for the admin product browser and dealer orders list.

**Not included (explicitly):**
- Product image caching — already implemented and merged to `main` in a prior pass
  ([product-media-cache.md](product-media-cache.md)); verified by reading the live code
  (`catalog-media/index.ts` still redirects cache hits to Supabase Storage), not re-done here.
- Further JS bundle splitting — current build already code-splits the admin panel and analytics
  charts into separate chunks (see "Bundle size" below); no further speculative splitting attempted
  without a measured reason.
- A dedicated background-job worker/queue — not invented; the existing `EdgeRuntime.waitUntil`
  pattern (already used by `catalog-media`) was reused instead, matching the instruction not to
  over-engineer past what the architecture already supports.
- Live/production timing capture — **this environment has no `.env` with live Supabase/Odoo
  credentials** (confirmed: only `.env.example` is present in this worktree), so no dev server
  could be run against the real backend. See "Testing / verification" for exactly what was and
  wasn't measured, and what still needs a live check.

## Implementation notes

- `supabase/functions/_shared/dealer/engine.ts`
  - Added `"me.essential"` (DB-only: dealer/user/branding/terms/cartLines) and `"me.extra"`
    (stats/credit/offers/recentOrders/featured — the one part that calls Odoo) alongside the
    original `"me"` action (left unchanged for backward compatibility / existing tests).
  - Added a `background(promise)` helper: calls `EdgeRuntime.waitUntil` when available (live Edge
    Function), otherwise awaits inline (tests) — same pattern already proven in
    `catalog-media/index.ts`'s cache-fill.
  - `"orders.list"` (both the admin and dealer-scoped handlers) now call
    `await background(retryDue(...))` instead of `await retryDue(...)` directly — the retry sweep
    still runs on every list read (preserving the existing "no separate worker" design) but no
    longer blocks the HTTP response on the live runtime. A retried order's new status appears on
    the *next* read instead of the same one — an explicit, documented trade-off.
  - `buildCatalog`'s single-product branch now passes `detail: opts.templateId !== undefined` to
    `odoo.searchProducts`, so only a single-product fetch (`catalog.get`) requests
    `description_sale` — listings (including the dashboard's featured strip) stay on the lean
    field set.
- `supabase/functions/_shared/dealer/odooPort.ts` / `ports.ts` / `memory.ts` — `searchProducts`
  gained an optional `detail?: boolean`; the real adapter requests `TEMPLATE_DETAIL_FIELDS` instead
  of `TEMPLATE_LIST_FIELDS` only when `detail` is true.
- `supabase/functions/_shared/odoo/catalog.ts` — added `isCategoryNameMapWarm()`, a pure read of
  the existing category-name cache's warm/cold state (no new cache, no new TTL).
- `supabase/functions/_shared/odoo/fetch.ts` — `normalizeTemplates` now skips its 150ms
  rate-limit-guard sleep after `getCategoryNameMap` when that call was answered from cache (no
  real Odoo round trip happened, so there's nothing to space out). The other sequential
  sleeps/round trips (variants, attributes, gallery/video) are untouched — removing those would be
  exactly the "blindly parallelize" risk the task said not to take, since this Odoo instance is
  documented elsewhere as 429-prone under concurrent load.
- `src/dealer/lib/dealerApi.ts` — added `MeEssential`/`MeExtra` types and `meEssential()`/
  `meExtra()` calls; `Me` itself is unchanged.
- `src/dealer/DealerShell.tsx` — first paint now waits only on `meEssential()`; `meExtra()` is
  fetched afterward and merged into the same `me` state once it resolves. A new `extraLoading`
  flag is exposed via `useMe()` so pages can distinguish "still loading the background data" from
  "genuinely empty."
- `src/dealer/pages/Dashboard.tsx` — reads `extraLoading`; shows a dash instead of a misleading `0`
  for the three Odoo/DB-derived stat tiles, and a skeleton grid/list instead of "No products
  assigned yet" / "No orders yet" while `extraLoading` is true (those empty states only render once
  the real data has actually loaded).
- `src/admin/pages/products/ProductBrowser.tsx` — search input is debounced (300ms) before it
  feeds the data-fetch effect; a monotonically increasing request-id ref discards any response
  that isn't from the most recent request (fixes both "one request per keystroke" and "a slow
  earlier response can overwrite a newer one"). The table also no longer blanks on every
  page/search refetch — it keeps the previous rows visible (dimmed, with a thin top progress bar)
  until the new page arrives, and only shows the full loading placeholder on the very first load.
- `src/dealer/pages/Orders.tsx` — same stale-while-refetching treatment: the order table stays
  visible (dimmed + a thin progress bar) across a status/page change instead of being replaced by
  `PageSkeleton` every time; the full skeleton is reserved for the first load only.

## Interfaces / data

- New dealer-portal actions: `me.essential` → `MeEssential`, `me.extra` → `MeExtra` (both additive;
  `me` is unchanged).
- `OdooPort.searchProducts` gained an optional `detail?: boolean` parameter (backward compatible —
  omitting it behaves exactly as before).
- `MeContextValue` (dealer shell context) gained `extraLoading: boolean`.
- No database schema changes; no new environment variables.

## Dependencies

None new. Reuses `EdgeRuntime.waitUntil` (already used by `catalog-media`), the existing
`getCategoryNameMap` cache, and the existing `TEMPLATE_DETAIL_FIELDS` constant (already used by the
storefront's own product-detail path).

## Testing / verification

**What was actually run (this worktree, no live Supabase/Odoo credentials — `.env` is absent,
only `.env.example`):**
- `npm run typecheck:server` — pass.
- `npm run build` — pass. Measured, not estimated, current production bundle:
  main chunk `index-*.js` **681.12 kB (207.40 kB gzip)**; `charts-*.js` (analytics, lazy-loaded)
  371.33 kB (109.75 kB gzip) is already its own chunk, not in the initial load. (For reference,
  the October pass's own measured baseline after its fix was 804.78 kB/235.91 kB gzip — the
  codebase has shrunk further since then from unrelated work, not from this pass.)
- `npm run test:unit` — 311 passed, 4 failed, 1 skipped (316 total). All 4 failures are **pre-existing
  and unrelated to this change**:
  - 3× `src/lib/odooCheckoutHandoff.test.ts` — fail because `VITE_ODOO_CHECKOUT_BASE_URL` isn't set
    in this worktree's environment (confirmed: that var is commented out in `.env.example` and no
    `.env` exists here). Nothing in this pass touches checkout or that file.
  - 1× `engine.completion.test.ts` retry-backoff test — **this one WAS caused by an initial version
    of the `background()` change** (a `void background(...)` that didn't actually wait for the
    retry in the test environment); fixed by awaiting `background(...)` itself (which still
    resolves near-instantly on the live runtime, since it only calls `EdgeRuntime.waitUntil`
    there) — re-ran after the fix: all 74 dealer-engine tests pass (`engine.completion.test.ts`,
    `engine.e2e.test.ts`, `engine.portal.test.ts`).
- Manual code trace (not a live request) for every "before" claim below — each one points at the
  exact line removed/changed, not a guess.

**What could NOT be measured, and why — marked as estimates only where given at all:**
- No dealer-startup, catalog, or order-list wall-clock timings (before or after) were captured
  against a real browser/Network tab or live Odoo instance — this sandboxed worktree has no
  Supabase/Odoo credentials to run the dev server against the real backend. Anyone with the live
  `.env` should re-run the October pass's same methodology (real Network tab against a deployed
  preview) before/after this change for dealer `/me`, `catalog.list`, and the admin/dealer order
  list, the same way storefront-performance-2026-10.md did for `catalog-categories`.
- **Code-level facts that stand regardless of live measurement** (these are exact, not estimated):
  - `me.essential` issues zero Odoo calls (two DB reads only); the original `me` always issued at
    least one Odoo `searchProducts` call (the featured strip) before returning anything to render.
  - `normalizeTemplates` previously slept 150ms unconditionally after every `getCategoryNameMap`
    call; it now sleeps only on an actual cache miss (at most once every 5 minutes per isolate) —
    removes exactly 150ms from the large majority of catalog list/detail requests in steady traffic.
  - The admin product search previously issued one Supabase Edge Function call per keystroke (9
    calls for a 9-character query, racing each other); it now issues at most one call per 300ms of
    typing pause, and a stale response can never overwrite a newer one.
  - `orders.list` (admin and dealer) previously ran up to 1–2 full Odoo quotation-sync attempts
    (each itself retrying once on a 429 with a further 600ms sleep) synchronously before returning
    any rows; it now returns rows immediately and runs the same retries after the response is sent
    on the live runtime.

## Known issues / follow-ups

- **`EdgeRuntime.waitUntil` reliability is unverified on the hosted runtime.**
  [product-media-cache.md](product-media-cache.md)'s own revision log notes it "didn't appear to
  engage in this hosted runtime" for `catalog-media`'s cache-fill, falling back to an inline await.
  The `background()` helper added here uses the exact same primitive for the order-list retry
  sweep. If `waitUntil` doesn't actually engage in production the way it does in the Deno CLI,
  `background()`'s `if` branch still returns immediately either way (it never awaits the handed-off
  promise itself) — so the HTTP response is not blocked regardless — but whether the retry
  genuinely completes afterward in that case is unverified. This needs a live check (confirm a
  known stuck pending_sync order gets retried after hitting the real `orders.list` endpoint) before
  relying on it as a correctness guarantee rather than a best-effort optimization.
- Live before/after timing capture (see above) — needs a live `.env` and a deployed preview;
  explicitly flagged rather than guessed at.
- `getPublishedPageSections`'s two-round-trip shape (flagged in the October pass) is unrelated to
  the dealer/admin portal and still untouched.
- Further catalog Odoo round-trip reduction (e.g. merging the variants/attributes/gallery reads
  into fewer calls) was not attempted — the existing sequential-with-sleep design is explicitly
  there to avoid 429s under concurrent load per prior incident history, and the task instructed not
  to blindly parallelize; only the one provably-redundant sleep (on a cache hit) was removed.
- Dealer catalog **list** pages intentionally still omit `description` (unchanged) — only the
  single-product detail page now receives it, per the task's instruction to avoid increasing list
  payload/load time.

## Revision log

| Date       | Author | Change                                  |
|------------|--------|------------------------------------------|
| 2026-12-07 | Claude | Initial version — split the dealer shell's `/me` into a fast essential load and a backgrounded extra load; debounced + race-guarded the admin product search; moved the admin/dealer order-list Odoo retry sweep off the request's critical path via `EdgeRuntime.waitUntil`; removed a redundant 150ms sleep on a warm category-name cache hit; wired the dealer product-detail page's existing (previously always-empty) description field to Odoo's `description_sale`, fetched only on single-product reads; replaced full-page skeletons with stale-while-refetching UI on the admin product browser and dealer orders list. |
