# Dealer portal: product detail page (gallery, description, dealer-only recommendations)

## Metadata

| Field          | Value                                   |
|----------------|------------------------------------------|
| Feature name   | Dealer product detail page redesign     |
| File           | `Documentations MD/dealer-product-detail.md` |
| Branch         | `jay/feature/dealer-portal-b2b`         |
| Owner          | Claude                                  |
| Status         | Done — code-level, verified locally. **Not deployed.** |
| Created        | 2026-12-07                              |
| Last updated   | 2026-12-07 (recovered from a concurrent-merge overwrite; re-verified) |

## Summary

The dealer (B2B) portal's single-product page (`/dealer/catalog/:slug`) was far plainer than the
public storefront's: one static image, name, a single price card, a quantity stepper and Add to
cart — no image gallery, no description, no "you might also like". This brings it up to the same
structure as the public PDP (image gallery with thumbnails, detail panel, description, related
products) while keeping the dealer portal's own chrome, styling, dealer pricing and dealer-only
business rules.

## Why

The user compared the two product pages side by side (screenshots of both) and asked for the
dealer page to match the public page's quality without losing anything dealer-specific (contract
price + tax basis, no "Buy Now", no public ratings — none of that exists in the dealer engine).

## Scope

**Included:**
- Real Odoo image gallery (primary + every `product.image` row) on the dealer product-detail read
  only — the dealer catalogue LIST still skips it, for the same performance reason the public
  storefront's `catalog-products` (list) vs `catalog-product-detail` (single) split exists.
- Real Odoo description (`description_sale`) on the same single-product read; omitted cleanly
  (no placeholder text) when Odoo has none.
- A dealer-only "More products in your catalogue" rail: only the viewing dealer's own
  assigned+visible+orderable catalogue, excluding the product being viewed, using that dealer's
  own resolved contract price — never another dealer's assignments, never the public list price.
  Hidden entirely unless the dealer has ≥2 eligible assigned products AND ≥1 other one is actually
  recommendable.
- Frontend: breadcrumbs + back-to-catalogue link, a real image gallery with thumbnails and
  prev/next, a consolidated variant selector (replacing the old "one card per variant" layout) +
  quantity stepper + Add to cart, a description section, and the recommendations rail — all in the
  dealer portal's own header/sidebar/colors/typography, not the public storefront's.

**Not included (explicitly, matching the dealer engine's existing scope):**
- No "Buy Now" button (doesn't exist in the dealer flow — dealers place quote-backed orders, not
  an instant checkout).
- No public ratings/reviews (the dealer engine has no review system at all).
- No change to cart/order/pricing/tenant-isolation logic beyond the new read-only recommendation
  query — this is additive to the existing engine, not a rewrite.
- No deploy, no live Supabase migration (none was needed — no schema change), no live Odoo call.

## Implementation notes

### Server (pure engine + ports; same engine runs in Edge Functions, Vitest, and would run against
any future browser demo backend)

- `supabase/functions/_shared/dealer/types.ts` — new `OdooProductMediaItem {id, url, alt}` (mirrors
  the public storefront's `CatalogMediaItem`, minus video — the dealer engine has no use for
  product videos). `OdooProductSummary` gained an optional `media?: OdooProductMediaItem[]`,
  populated only on a detail read.
- `supabase/functions/_shared/dealer/ports.ts` — `OdooPort.searchProducts` gained an optional
  `detail?: boolean` flag: true only for a single-product detail read.
- `supabase/functions/_shared/dealer/odooPort.ts` (real Odoo adapter) — when `detail` is true, reads
  `TEMPLATE_DETAIL_FIELDS` (adds `description_sale`) instead of `TEMPLATE_LIST_FIELDS`, and calls
  the shared `normalizeTemplates(..., { includeGallery: true, ... })` from `_shared/odoo/fetch.ts`
  — the exact same composite fetcher `catalog-product-detail` (the public storefront's own detail
  endpoint) already uses, so the dealer portal's gallery/description come from the identical,
  already-proven Odoo read path, not a new one. A plain list/search read still passes
  `includeGallery: false` and the lean field list, unchanged.
- `supabase/functions/_shared/dealer/engine.ts`:
  - `buildCatalog`'s internal single/page-slice `odoo.searchProducts` call now passes
    `detail: opts.templateId !== undefined` — true only for the `catalog.get` (single-product)
    path, never for `catalog.list`/search/the related-products fetch below.
  - Added `excludeTemplateId?: number` to `CatalogOptions` so the SAME `buildCatalog` (with its
    existing dealer-scoping, pricing, and orderability logic) can also serve "this dealer's other
    assigned products" without a second, parallel implementation.
  - New `buildRelatedProducts(dealer, currentTemplateId)`: reads the dealer's own
    `assignedTemplates` (already dealer-scoped via `repo.listAccess(dealer.id)`); returns `[]`
    immediately if the dealer has fewer than 2 eligible assigned products, or if there are no OTHER
    assigned products once the current one is excluded. Otherwise calls `buildCatalog` with
    `excludeTemplateId` for up to 8 candidates, then keeps only the ones with at least one
    `orderable` variant (an assigned-but-unpriced or disabled product is not "recommendable").
    Wrapped in try/catch — a failure here degrades to `related: []`, it never fails the
    product-detail read itself (same contract as the existing `decorateQuote` image lookup).
  - `catalog.get` now also returns `related: await buildRelatedProducts(s.dealer, templateId)`
    alongside the existing `product`.
  - `buildCatalog`'s per-item shape gained `media: product.media ?? []`.
- `supabase/functions/_shared/dealer/memory.ts` (Vitest in-memory fake) — `FakeOdoo.searchProducts`
  takes the same `detail` flag and returns synthetic gallery media (`primary` + `galleryCount`
  extra images, default 2) only when `detail` is true; `FakeProduct` gained an optional
  `galleryCount` (template 106, "Microfibre Cleaning Kit", is set to `0` to exercise the "no real
  gallery" fallback case).

A separate, already-completed background pass (git worktree `worktree-agent-a74fffed33a4f044f`,
not merged) had independently found and fixed the missing `description_sale` request on the
single-product read. That worktree's fix added the `detail` flag to `searchProducts` and switched
the field list, but **left `includeGallery` hardcoded to `false`** — so it fixed the description
but not the gallery. This round's `odooPort.ts`/`engine.ts` changes were written fresh (not
cherry-picked) to cover gallery + description together, since cherry-picking would have required
re-deriving the gallery half anyway; the two implementations agree on the description half.

### Frontend (`src/dealer/`)

- `src/dealer/pages/Catalog.tsx` — unchanged list/grid behavior; the old inline `ProductDetail`,
  `VariantRow` and `priceAtQty` were moved out to a new dedicated file (see below). `ProductCard`
  and the `REASONS` map are now exported so the new file (and the related-products rail) can reuse
  them instead of duplicating the card markup.
- `src/dealer/pages/ProductDetail.tsx` **(new)** — the redesigned page:
  - `Breadcrumbs` — "My catalogue" (back link) → category → product name.
  - `Gallery` — one large selected image + clickable thumbnails + prev/next buttons when there is
    more than one image; falls back to the shared `ProductThumb` initial-letter placeholder (never
    a broken `<img>`) when the gallery is empty or every image fails to load (`onError` tracked per
    image id).
  - `DetailPanel` — category tag, name, SKU, dealer price with its tax-basis label
    ("excl./incl. tax"), a single consolidated variant `<select>` when the product has more than
    one variant (replacing the old "one full card per variant" layout — a single variant
    auto-selects, matching the public PDP's own single/multi-variant behavior), volume-tier table
    when applicable, quantity stepper, and Add to cart. No "Buy Now", no ratings.
  - Description section (only rendered when `product.description` is present).
  - "More products in your catalogue" rail (only rendered when `related.length > 0`), reusing
    `ProductCard`.
  - `data.product.media ?? []` / `data.related ?? []` fallbacks: defensive against an older
    deployed `dealer-portal` function that hasn't shipped these fields yet (this round's engine
    changes are not deployed — see Constraints/Dependencies).
- `src/dealer/lib/dealerApi.ts` — new `ProductMediaItem {id, url, alt}`; `CatalogProduct` gained
  `media: ProductMediaItem[]`; `dealerApi.product()` now types its response as
  `{ product: CatalogProduct; related: CatalogProduct[] }`.
- `src/dealer/DealerApp.tsx` — the lazy `ProductDetail` import now points at the new
  `./pages/ProductDetail` file instead of re-exporting through `Catalog.tsx`.

## Interfaces / data

- `OdooPort.searchProducts(q)` — `q.detail?: boolean` (new, optional).
- `OdooProductSummary.media?: OdooProductMediaItem[]` (new, optional — present only on a detail
  read).
- Dealer engine action `catalog.get` response shape: `{ product: CatalogProduct, related:
  CatalogProduct[] }` — `related` is new; `product.media` is a new field on the existing
  `CatalogProduct`-shaped object (array, possibly empty, never missing).
- `dealerApi.product(templateId)` return type: `{ product: CatalogProduct; related:
  CatalogProduct[] }`.

## Dependencies

None new (no new packages, no new env vars, no schema change — this is read-only against fields
Odoo already exposes and the existing `_shared/odoo/fetch.ts`/`catalog.ts` normalizers already
know how to fetch).

## Testing / verification

- New `supabase/functions/_shared/dealer/engine.product-detail.test.ts` (7 tests):
  - gallery data shape on a single-product read vs. a lightweight list read;
  - a product with no real Odoo gallery still returns a usable primary image;
  - the recommendations rail is hidden with only 1 eligible assigned product;
  - hidden when a second assigned product exists but was never priced (not recommendable);
  - shows the dealer's OTHER recommendable products, excludes the one being viewed, and never
    another dealer's assignments (two-dealer isolation test);
  - uses the dealer's own resolved contract price, not the public list price;
  - caps the rail to recommendable (priced, orderable) products only, across 5+ assigned products.
- Full dealer suite: `npx vitest run supabase/functions/_shared/dealer` → **136 passed**, 0
  failed, across 8 test files (includes `engine.product-detail.test.ts`'s 7 tests; the rest of the
  growth since this feature's first pass is unrelated test files other in-flight work added to the
  same suite — `engine.idor.test.ts`, `engine.portal.test.ts`, `origins.test.ts`).
- `npx tsc -b` (frontend): clean, 0 errors.
- `npm run typecheck:server`: clean.
- **Recovery note:** partway through this feature, a concurrent merge in the same shared checkout
  (reconciling an unrelated performance-optimization worktree) silently overwrote this feature's
  edits to `engine.ts`, `memory.ts`, `odooPort.ts` and `dealerApi.ts` back to versions that predated
  them — `ProductDetail.tsx` and the test file were untouched since they were new files, but the
  shared files they depend on lost the `media`/`related`/gallery logic. Re-diffed against this doc
  and re-applied the missing pieces on top of the current (post-merge) file contents without
  reverting the other change sets that had landed in them; re-ran the full suite above afterward to
  confirm. This is a known hazard of multiple agents editing the same checkout concurrently, not a
  defect in the feature itself.
- Browser: attempted via the built-in browser preview (`npm run dev`, dealer login at
  `/dealer/login`) — **could not complete**, no real dealer test credentials exist in this
  environment and the live Supabase `dealer-portal` Edge Function has not been (and per this
  round's constraints, must not be) redeployed with these engine changes, so exercising the
  actual page end-to-end against real data isn't possible from here. The frontend code was instead
  verified by: TypeScript compiling clean against the new response shape, the engine-level tests
  above exercising every new server-side behavior the page depends on, and defensive `?? []`
  fallbacks added so the page degrades (empty gallery/no rail) rather than crashing if it's ever
  loaded against the not-yet-updated live function.

## Known issues / follow-ups

- **Not deployed.** No Supabase Edge Function redeploy, no production Odoo call. The live
  `dealer-portal` function still serves the OLD `catalog.get` response shape (no `media`, no
  `related`) until redeployed.
- No live/headless browser click-through was possible (see Testing section) — a follow-up pass
  with real dealer credentials (or once deployed) should click through: multi-image gallery
  navigation, the "no gallery" fallback on a real product with none, and the recommendations rail
  with a real multi-product dealer.
- The background performance-pass worktree's own `description_sale` fix
  (`worktree-agent-a74fffed33a4f044f`) was superseded by this round's `odooPort.ts`/`engine.ts`
  changes (written fresh to also cover the gallery) rather than merged — if that worktree's branch
  is merged later, its `odooPort.ts`/`catalog.ts`/`engine.ts` hunks touching `searchProducts`'s
  `detail` flag will need reconciling against this round's version (this round is the superset).

## Revision log

| Date       | Author | Change                                  |
|------------|--------|------------------------------------------|
| 2026-12-07 | Claude | Initial version — dealer product-detail page redesign (gallery, description, dealer-only recommendations). |
| 2026-12-07 | Claude | Recovered `engine.ts`/`memory.ts`/`odooPort.ts`/`dealerApi.ts` edits after a concurrent merge in the shared checkout overwrote them; re-ran full verification (136 tests, `tsc -b`, `typecheck:server` — all clean) and updated this doc's numbers. |
