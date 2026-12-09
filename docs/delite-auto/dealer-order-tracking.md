# Dealer portal: order tracking, notifications & Dealers-list alerts

## Metadata

| Field          | Value                                   |
|----------------|------------------------------------------|
| Feature name   | Order lifecycle visibility (delivery tracking + timeline), manual admin-entered tracking overlay with live push to the dealer, dealer-side notification bell + toast, dealer-facing Rejected/Cancelled distinction, order confirmation document, admin sidebar/Dealers-list order alerts, Activity tab filters — for the B2B dealer portal |
| File           | `Documentations MD/dealer-order-tracking.md` |
| Branch         | `jay/feature/dealer-portal-b2b` (local; not pushed) |
| Owner          | Claude (for Jay) |
| Status         | Base order tracking (delivery/timeline/notifications/alerts/Activity filters) is **deployed live** — migration `20261207110000` applied and `admin-dealers`/`dealer-portal` redeployed. The manual-tracking + multi-shipment + milestone-ladder + toast + confirmation-doc round (this revision) is code complete and verified locally only (118 dealer engine tests, `tsc -b`, `typecheck:server`); migration `20261207120000_dealer_order_manual_tracking.sql` is written but **not yet applied**, per the explicit "no production migrations/deploys during this round's implementation/testing" instruction. |
| Created        | 2026-12-07 |
| Last updated   | 2026-12-07 |

## Summary

Extends the existing dealer portal (see [dealer-portal.md](dealer-portal.md) for the base feature and the
Accept/Reject decision flow) with: (1) a real order lifecycle view — delivery/tracking info read from
Odoo's `stock.picking` and a dealer-safe audit-log-derived timeline — shown to both the admin and the owning
dealer; (2) a live notification bell on the dealer side for accept/reject/status-change events; (3) an
"Order alerts" column on the admin Dealers list plus a sidebar badge, both counting orders synced to Odoo
and still awaiting an admin decision; (4) free-text/category/date-range filters on each dealer's Activity
tab. Supabase Realtime (broadcast channels, not `postgres_changes`) pushes "something changed, go refetch"
signals so the UI updates live instead of only on page load.

## Why

The user's own words (verbatim, from the request): *"we also have to design a proper flow and lifecycle
that what actually flow it should be for dealer portal after admin approves there order as well as reject
oky and also we needed a proper notification or pop up style in that dealer page also so first analysis the
whole project then properly design the flow then make me visualise that flow then i approve then you
implement it."* The underlying mockup/spec asked for four concrete things: admin accept/reject driving real
Odoo state (already covered by dealer-portal.md), order tracking visible to both sides, a dealer-list alert
column + sidebar badge with one consistent meaning, and richer Activity-tab filtering. A flow/lifecycle
diagram was presented and approved (Supabase Realtime, written-description-based "Order alerts" column — no
mockup image was available) before any implementation started.

## Scope

**Built:**
- Delivery/tracking read from Odoo (`OdooDealerPort.getDelivery`): resolves `sale.order.picking_ids` →
  `stock.picking` (`state`, `date_done`, `carrier_tracking_ref`, `carrier_tracking_url`), picking the
  furthest-along picking by priority (`done > assigned > confirmed > waiting > draft > cancel`) — the exact
  pattern `customer-order-detail`'s `resolveDelivery()` already used for the public storefront. Never
  fabricates a shipment state: no picking yet → `delivery: null`.
- Order timeline: both `admin.orders.get` and `dealer.orders.get` now return a `timeline` array built
  entirely from the existing `dealer_audit_log` table (no new table) — the dealer's own view is filtered to
  a safe allowlist (`order.placed`, `order.synced`, `order.accepted`, `order.rejected`,
  `order.status_changed`); admins see every event, including `order.sync_failed` (internal error text) and
  `security.*`. **2026-12-07 fix:** every `order.tracking_updated` entry looked identical (just "tracking
  updated" repeated, no way to tell what actually changed between them) — the admin's timeline
  (`OrderModal` in `DealerTabs.tsx`) now renders a one-line summary of the resulting carrier/ref/milestone/
  ETA/note from that entry's `newValue` (already returned by the API, just unrendered before). Dealer-only
  change: the dealer's own timeline (`Orders.tsx`) is untouched — it still shows the bare event name, same
  as every other entry type there, per the user's explicit "don't change anything in dealer's timeline"
  instruction.
- Dealer notification bell (`src/dealer/NotificationBell.tsx`): popover over the same audit-derived feed
  (`dealer.notifications.list`), unread computed against a single new timestamp column
  (`dealer_users.notifications_seen_before`, mirroring the existing `sessions_revoked_before` pattern — no
  new notifications table), cleared via `dealer.notifications.markSeen`.
- Supabase Realtime (broadcast, private channels): `dealer-orders:{dealerId}` (dealer-scoped: order status
  changes) and `admin-dealer-orders` (staff-scoped: "the pending count changed"). Payloads never carry order
  or dealer content — only `{ orderId, status }` or an empty recount signal — because `dealer_*` tables have
  RLS with no client-readable policies; the actual data is re-fetched through the existing engine actions,
  which still enforce every permission/scope check. Realtime Authorization (RLS on `realtime.messages`)
  controls *who may subscribe* to each topic. **2026-12-07 fix:** `orders.trackingUpdate` now also fires the
  generic `admin-dealer-orders`/`pending_count_changed` "go refetch" signal (previously only `orders.accept`/
  `orders.reject`/a straight-to-quotation `orders.place` did), and the admin's single-order detail modal
  (`OrderModal` in `DealerTabs.tsx`) now subscribes to it too — so a tracking edit, accept or reject from one
  admin tab/session is reflected live in every other open admin view (list, sidebar/tab badges, and an
  already-open order modal for that same order), not just pushed to the dealer.
- Admin Dealers list: "Last order" column replaced with "Order alerts" (shows the dealer's one pending
  order, e.g. "New order — DLR-001001 — Awaiting confirmation", or "No new orders"); new "Awaiting decision
  only" checkbox filter (`awaitingOrder`), composable with the existing search/status filters.
- Admin sidebar: a badge on the "Dealers" nav item showing `orders.pendingCount` — the exact same count as
  the Dealers-list filter and `dealerStats.pendingOrder`, so "order alerts" has one single meaning
  everywhere: **synced to Odoo and still awaiting an admin accept/reject decision** (`status = 'quotation'`).
  This was the one ambiguity the user's spec explicitly flagged as needing to stay consistent.
- Activity tab (`DealerActivity` in `DealerTabs.tsx`): added a type/category dropdown, From/To date inputs,
  a free-text search box and a Reset button, all applied server-side via extended `audit.list` params
  (`category`, `search`, `from`, `to`); pagination resets to page 1 on any filter change.

**This revision adds (spec: "manual tracking stuff should be in admin portal ... dealer portal tracking
feature updated in real-time", plus the order-tracking design-doc round that followed):**
- Manual admin-entered tracking overlay, new action `admin.orders.trackingUpdate` (capability
  `orders.manage`, dealer-scoped like every other order action): carrier, tracking reference/URL,
  milestone, ETA and a note, stored directly on `dealer_orders` (`tracking_*` columns). Real human-entered
  data, never the system guessing — it supplements/overrides the Odoo-derived delivery facts for display.
  Only settable once an order is `confirmed`/`completed` (`CONFLICT` otherwise). Pushes to the dealer
  instantly over the *existing* `dealer-orders:{dealerId}` broadcast channel (same `order_updated` event
  already used for status changes) — no new Realtime topic or RLS policy needed. Audited as
  `order.tracking_updated` (dealer-safe — appears on both the admin and dealer timelines).
- `OdooPort.getDelivery` now returns **every** `stock.picking` on the order (`DeliveryInfo[]`, was a single
  "best" record) so a partial/multi-shipment order is never collapsed into one line.
- A milestone-ladder mapping (`ORDER_MILESTONES`: placed → awaiting_confirmation → confirmed → processing →
  packed → shipped → delivered) combining order status + the manual tracking milestone (wins when set) +
  raw Odoo picking states. Odoo's `stock.picking` `"done"` state maps to **"shipped"**, never "delivered" —
  it means goods left the warehouse, not customer-confirmed receipt; "delivered" is reachable only via an
  admin's manual entry. **2026-12-07 fix:** Odoo's `"assigned"` picking state (stock reserved — Odoo's own
  "Ready" — not a human confirming the order was packed) no longer auto-advances the milestone to
  **"packed"**; it previously made every order look packed the instant Odoo auto-reserved stock on accept,
  before any real warehouse action happened (reported live: admin accepted an order, made no tracking
  changes, and the dealer's tracker already showed "Packed / ready"). `"packed"` is now reachable only via
  an admin's manual tracking entry, same as `"delivered"` already was; the ladder otherwise falls back to
  `"confirmed"` until Odoo actually ships (`"done"` → `"shipped"`).
- Dealer-facing `OrderStatusBadge` now takes a `rejected` flag: a cancelled order with a stored
  `rejection_reason` renders as **"Rejected"**, not the generic "Cancelled", everywhere the badge is shown
  (dealer dashboard/orders list/detail, admin orders list/detail).
- Dealer toast (`DealerToastProvider`, mounted once in `DealerShell`): pops a toast app-wide on any
  realtime `order_updated` signal while the dealer is active, independent of the existing durable bell+inbox
  (`NotificationBell`) which already satisfies "durable after sign-out" on its own. **2026-12-07 follow-up:**
  `orders.accept`/`orders.reject` now tag that same broadcast with `cause: "accepted" | "rejected"`, and the
  toast shows a specific "Your order was accepted — now confirmed." / "Your order was rejected by the
  admin." message for those two cases, falling back to the pre-existing generic "Order update — now X"
  message for everything else (tracking updates, Odoo-drift status refresh) — a minimal tag on the existing
  event rather than a new parallel one, to avoid any risk of a duplicate toast firing for the same change.
- Order Confirmation document (`OrderPrint.tsx`): once `confirmed`/`completed`, the header now reads "Order
  confirmation" (not just "Order {number}"), shows the acceptance timestamp (from the `order.accepted`
  timeline event, not just the placement date), and the footer explicitly states "This is an order
  confirmation, not a payment receipt or tax invoice." A non-confirmed order still prints as a generic
  purchase-request document, unchanged.

**Explicitly not included:**
- No new order status — fulfillment/delivery detail is a live overlay on the existing
  `pending_sync | quotation | confirmed | completed | cancelled` set, not a new state.
- No Odoo invoice lookup/link. Nothing in this codebase reads `account.move` today (the only existing
  `invoice_*` reference is `partner_invoice_id` on quotation creation — which partner to bill, not an
  invoice record) and whether this Odoo instance even generates invoices for dealer quotations, or whether
  the API key can read them, is unverified. Flagged as a follow-up, not built speculatively.
- No live deploy of this revision's migration (`20261207120000_dealer_order_manual_tracking.sql`) or the two
  Edge Functions, and no live Odoo action — all verification used the in-memory test double (`FakeOdoo`) and
  local builds, per the explicit "no production migrations/deploys during this round's implementation or
  testing" instruction.
- No change to admin-preview-creates-real-orders behavior (still strictly read/no-op for admin preview).
- No new frontend automated tests (component-level) — covered by the existing backend engine test suite
  only; see "Testing / verification".

## Implementation notes

- `supabase/functions/_shared/dealer/types.ts` — `DealerUserRow.notifications_seen_before`; new
  `DeliveryInfo` interface.
- `supabase/functions/_shared/dealer/ports.ts` — `DealerStats.pendingOrder`; `DealerRepo` gained
  `dealerIdsWithPendingOrders`/`countOrdersAwaitingDecision`; `listAudit` extended with
  `category`/`entity`/`entityId`/`fromIso`/`toIso`/`search`; `OdooPort.getDelivery`; new `RealtimePort`
  interface; `EngineDeps.realtime?`.
- `supabase/functions/_shared/dealer/odooPort.ts` — `OdooDealerPort.getDelivery` (stock.picking read,
  `withRetry` + non-fatal try/catch → `null`).
- `supabase/functions/_shared/dealer/deps.ts` — `SupabaseRealtime` (broadcast-only `RealtimePort` using a
  Supabase Realtime `private` channel; publish failures are logged and swallowed, never block the caller);
  `UnconfiguredOdoo.getDelivery` stub.
- `supabase/functions/_shared/dealer/supabaseRepo.ts` / `memory.ts` — real and in-memory implementations of
  every new repo method above (kept in lockstep — the same engine runs against both).
- `supabase/functions/_shared/dealer/engine.ts` — `notifyRealtime` (best-effort publish helper),
  `fetchDelivery`, `orderTimeline` (dealer-safe filtering via `DEALER_SAFE_ORDER_EVENTS`); wired into admin
  and dealer `orders.get`; `orders.accept`/`orders.reject`/`orders.place` (when it syncs straight to
  `quotation`) publish realtime signals; new admin action `orders.pendingCount`; `dealers.list` gained the
  `awaitingOrder` filter; `audit.list` gained `category`/`search`/`from`/`to` (a bare `to` date is treated as
  inclusive of that whole day, not just its midnight); two new dealer actions `notifications.list` /
  `notifications.markSeen`; the dealer-facing `me` action now also returns `dealer.id` (needed by the
  frontend to build its own Realtime channel name).
- `supabase/migrations/20261207110000_dealer_portal_order_tracking.sql` (+ rollback) — adds
  `dealer_users.notifications_seen_before`; two RLS policies on `realtime.messages` (Realtime Authorization)
  scoping `dealer-orders:{dealerId}` to that dealer's own `auth.uid()` and `admin-dealer-orders` to staff
  with `private.has_admin_role(['owner','admin','support','dealer_manager'])`. **Not applied to the live
  database.**
- Frontend:
  - `src/dealer/lib/dealerApi.ts` / `src/admin/pages/dealers/adminDealerApi.ts` — new types
    (`DeliveryInfo`, `OrderTimelineEvent`, `NotificationItem`, `PendingOrderSummary`) and wrappers
    (`notifications`, `markNotificationsSeen`, `pendingCount`, extended `order`/`list`/`audit`).
  - `src/dealer/lib/realtime.ts` — `useDealerOrderRealtime(dealerId, onUpdate)` and
    `useAdminPendingOrdersRealtime(enabled, onUpdate)`: thin hooks around `supabase.channel(...).on("broadcast", ...)`,
    used by both the dealer and admin sides.
  - `src/dealer/NotificationBell.tsx` — the dealer bell UI, mounted in `DealerShell.tsx`'s header.
  - `src/admin/components/AdminSidebar.tsx` — pending-count badge next to the "Dealers" nav item.
  - `src/admin/pages/dealers/DealersList.tsx` — "Order alerts" column, "Awaiting decision only" checkbox.
  - `src/admin/pages/dealers/DealerTabs.tsx` — `OrderModal` shows delivery/timeline; `DealerActivity` gained
    the filter row.
  - `src/dealer/pages/Orders.tsx` — `OrderDetail` shows delivery/timeline; both list and detail subscribe to
    the dealer's realtime channel.
  - This revision — `supabase/functions/_shared/dealer/types.ts`: `OrderRow.tracking_*` columns,
    `ORDER_MILESTONES`/`OrderMilestone`/`MANUAL_TRACKING_MILESTONES`.
    `ports.ts`/`odooPort.ts`/`memory.ts`: `OdooPort.getDelivery` → `DeliveryInfo[]`.
    `engine.ts`: `fetchDeliveries`, `orderMilestone()`, new admin action `orders.trackingUpdate`,
    `order.tracking_updated` added to `DEALER_SAFE_ORDER_EVENTS`, `orderView().tracking`.
    `supabase/migrations/20261207120000_dealer_order_manual_tracking.sql` (+ rollback) — new
    `tracking_carrier/tracking_ref/tracking_url/tracking_milestone/tracking_eta/tracking_note/
    tracking_updated_at/tracking_updated_by` columns on `dealer_orders`, plus a milestone check
    constraint. No new table, no new Realtime policy (reuses the existing `dealer-orders:{dealerId}`
    channel/policy).
    `src/dealer/lib/dealerApi.ts` / `adminDealerApi.ts`: `OrderMilestone`, `MILESTONE_LABELS`,
    `MANUAL_TRACKING_MILESTONES`, `OrderSummary.tracking`, `order()` response renamed `delivery` →
    `deliveries: DeliveryInfo[]` + new `milestone`; `adminDealers.updateTracking()`.
    `src/dealer/lib/realtime.ts`: `useDealerOrderRealtime` gained an optional third `onPayload` callback.
    `src/dealer/components/DealerToastProvider.tsx` (new, mirrors `AdminToastProvider.tsx`); mounted via a
    new `OrderUpdateToast` in `DealerShell.tsx`.
    `src/dealer/ui.tsx`: `OrderStatusBadge({ status, rejected })`; `ORDER_STATUS` exported.
    `src/dealer/pages/Orders.tsx`: milestone ladder + multi-shipment + manual-tracking display on the order
    detail page.
    `src/admin/pages/dealers/DealerTabs.tsx`: tracking editor form in `OrderModal`, multi-shipment display.
    `src/dealer/pages/OrderPrint.tsx`: "Order confirmation" labeling, acceptance timestamp, confirmation
    disclaimer.

## Interfaces / data

- `DealerRow`/session `me` response: `dealer.id` (new, additive).
- `admin.orders.get` / `dealer.orders.get` responses: `deliveries: DeliveryInfo[]` (was singular `delivery`,
  this revision), `milestone: OrderMilestone` (new, this revision),
  `timeline: { at, event, by, newValue }[]` (dealer-safe subset for the dealer call). Order summaries
  (`orderView()`) gained `tracking: { carrier, ref, url, milestone, eta, note, updatedAt } | null`.
- New admin action `orders.pendingCount` → `{ count: number }` (capability `orders.view`, same as
  `orders.list`/`orders.get`).
- New admin action `orders.trackingUpdate` (this revision) → `{ order, milestone }` (capability
  `orders.manage`, dealer-scoped). Request: `{ id, carrier?, trackingRef?, trackingUrl?, milestone?, eta?,
  note? }`; `milestone` must be one of `MANUAL_TRACKING_MILESTONES` (`processing|packed|shipped|delivered`)
  when present; `trackingUrl` must start with `https://`; only valid once the order is
  `confirmed`/`completed`.
- `admin.dealers.list` request gained `awaitingOrder?: boolean`; response rows gained
  `pendingOrder: { id, orderNumber, status } | null`.
- `admin.audit.list` request gained `category?`, `search?`, `from?`, `to?` (ISO or `YYYY-MM-DD`).
- New dealer actions `notifications.list` → `{ seenBefore, items: { id, at, event, orderId, orderNumber, unread }[] }`
  and `notifications.markSeen` → `{ ok: true }`.
- Realtime broadcast events (payload never contains order/dealer content):
  - `dealer-orders:{dealerId}` / `order_updated` — `{ orderId, status, cause?: "accepted" | "rejected" }`
    (`cause` is set only by `orders.accept`/`orders.reject`; `orders.trackingUpdate` and the Odoo-drift
    status refresh omit it)
  - `admin-dealer-orders` / `pending_count_changed` — `{}`

## Dependencies

- `@supabase/supabase-js`'s Realtime client (already a dependency) — broadcast channels with
  `{ config: { private: true } }`, which depends on the new `realtime.messages` RLS policies being applied
  before Realtime subscriptions will actually authorize in production.
- No new environment variables or secrets.
- Builds on dealer-portal.md's engine/ports architecture and the Accept/Reject decision flow — not usable
  standalone.

## Testing / verification

- `supabase/functions/_shared/dealer/engine.e2e.test.ts`, new `describe("Phase 6 — order tracking, dealer
  notifications, realtime signals")` block (6 new tests, 114 total in the dealer suite, all passing):
  - delivery/timeline on `orders.get` for both admin and dealer, including the "no picking yet → null,
    never fabricated" case and a real `FakeOdoo.deliveries` entry appearing verbatim.
  - a dealer's timeline never contains `order.sync_failed` or `security.*` events; the admin's does.
  - `notifications.list`/`markSeen` round-trip, including that a fresh `resolveSession` (i.e. a new request)
    is what reflects the mark-seen write — the per-request session object is a snapshot, matching how a
    real Edge Function invocation works.
  - `orders.pendingCount` and the `dealers.list` `awaitingOrder` filter agree with each other and with
    `dealerStats.pendingOrder`, before and after an accept.
  - `audit.list` category/search/date-range filters, including the inclusive-whole-day `to` semantics.
  - `RecordingRealtime` assertions: `orders.place` (synced straight to quotation) and
    `orders.accept`/`orders.reject` publish the expected channel/event/payload combinations.
  - This revision, 4 new tests in the same file: `getDelivery` returns every shipment (partial-delivery
    case never collapsed, milestone = `processing` while one picking is still `confirmed`); an all-`done`
    picking maps to `shipped`, never a fabricated `delivered`; `orders.trackingUpdate` end to end (admin
    sets carrier/ref/milestone/eta/note → dealer sees it immediately via `orders.get`, `order.tracking_updated`
    audited and dealer-safe, published on `dealer-orders:{dealerId}`); `orders.trackingUpdate` validation
    (`CONFLICT` before confirmation, `VALIDATION` on an unsettable milestone or a non-`https://` URL,
    `FORBIDDEN` for `support`). Plus one more assertion added to `engine.completion.test.ts`'s existing
    dealer-scope test: `orders.trackingUpdate` follows the same dealer-scope rule as `orders.accept/reject`.
- Full suite: `npx vitest run supabase/functions/_shared/dealer` → 118/118 passing (up from 114).
- `npx tsc -b` (frontend, project references) and `npm run typecheck:server` both clean after this revision.
- Not done: live browser click-through (no running Supabase project configured in this session to point the
  dev server at), live Realtime subscription exercise, live Odoo `stock.picking` read, live Odoo invoice
  lookup (not built — see "Explicitly not included").

## Known issues / follow-ups

- Before any of this is usable live: apply migration `20261207110000_dealer_portal_order_tracking.sql` and
  redeploy `admin-dealers`/`dealer-portal`.
- Verify the Odoo API user can actually read `stock.picking` (search_read on
  `carrier_tracking_ref`/`carrier_tracking_url`/`date_done`/`state`) for orders linked to `sale.order` —
  this was assumed from the existing `customer-order-detail` function's working pattern, not re-verified
  against this project's specific Odoo instance.
- Realtime Authorization (the two RLS policies on `realtime.messages`) must be confirmed live — Supabase
  Realtime's authorization model for private channels is young enough that a dry run against the actual
  project is worth doing before relying on it for anything dealer-decision-critical. If it turns out not to
  authorize correctly, the engine's `notifyRealtime` calls are all best-effort/non-fatal, so the rest of the
  portal keeps working either way — dealers would just fall back to seeing updates on next page load/refetch
  instead of live.
- No automated frontend/component tests were added for the bell, badge, or filter UI — only the backend
  engine behavior they call into is covered.
- This revision: before `20261207120000_dealer_order_manual_tracking.sql` goes live, run it the same way
  `20261207110000` was (`supabase db query --remote -f ... --project-ref ...`) and redeploy `admin-dealers`/
  `dealer-portal` — exactly the same two functions, no new ones.
- Whether the live Odoo API key can read every `stock.picking` on an order (not just one) at the field
  level requested here has still never been verified against the real instance — same open item as the
  original delivery-read capability, now extended to the multi-shipment read.
- Odoo invoice linking ("link an Odoo invoice only if Odoo actually created one") remains unbuilt: no
  `account.move` read capability exists anywhere in this codebase yet, and whether this Odoo instance
  generates invoices for dealer quotations at all is unconfirmed. Needs a live-Odoo-config answer before
  it's worth building.

## Revision log

| Date       | Author | Change                                  |
|------------|--------|------------------------------------------|
| 2026-12-07 | Claude | Initial version: order tracking (delivery + timeline), dealer notification bell, admin Order-alerts column/badge, Activity tab filters, Supabase Realtime broadcast signals. Built and verified locally per instruction; not deployed. |
| 2026-12-07 | Claude | Base order tracking migration applied live and both Edge Functions redeployed, per instruction. |
| 2026-12-07 | Claude | Manual admin-entered tracking (`orders.trackingUpdate`) pushed live to the dealer over the existing realtime channel; multi-shipment `DeliveryInfo[]`; milestone-ladder mapping (never fabricates "delivered"); dealer-facing Rejected-vs-Cancelled badge fix; dealer toast provider; Order Confirmation document labeling/acceptance-timestamp/disclaimer. 4 new engine tests (118 total) + 1 extended; built and verified locally only — migration not applied, nothing deployed, per instruction. |
| 2026-12-07 | Claude | Migration `20261207120000` applied live and `admin-dealers`/`dealer-portal` redeployed with the security release. The website part of manual tracking is still not deployed. |
| 2026-12-07 | Claude | `orders.accept`/`orders.reject` now tag the existing `dealer-orders:{dealerId}` `order_updated` realtime broadcast with `cause: "accepted" | "rejected"` (`orders.trackingUpdate` and the Odoo-drift status refresh still omit it). `DealerToastProvider`’s toast shows a specific accepted/rejected message when `cause` is set, falling back to the existing generic message otherwise — the durable notification bell already distinguished these events correctly and needed no change. Extended the existing accept/reject realtime-signal test rather than adding a new one (136 dealer engine tests, same count), `tsc -b` and `typecheck:server` both clean. Not deployed — local-only, per standing instruction. |
| 2026-12-07 | Claude | Deployed the `cause` field to live Supabase ("Yes, deploy it") — no migration needed (payload-only addition, no schema change); redeployed `admin-dealers` and `dealer-portal`, both verified responding (`OPTIONS` 200). The dealer-portal toast now shows the real accepted/rejected message live, once the (still local-only) frontend is built and deployed. |
| 2026-12-07 | Claude | **Fixed a real live bug reported by the user**: accepting an order (no manual tracking entered) made the dealer tracker jump straight to "Packed / ready", because `orderMilestone()` treated Odoo's `stock.picking` `"assigned"` state (mere stock reservation, Odoo's own "Ready") as a packing confirmation. Removed that auto-inference — `"packed"` is now reachable only via an admin's manual tracking entry, same as `"delivered"`; the ladder falls back to `"confirmed"` until Odoo actually ships (`"done"` → `"shipped"`) or an admin says otherwise. Also closed a real-time gap: `orders.trackingUpdate` now fires the admin `pending_count_changed` "go refetch" signal too (previously only accept/reject/a synced placement did), and the admin's single-order modal now subscribes to it — so both portals (dealer and every open admin view) stay live-in-sync with no page refresh and no mismatch between them. 136 dealer engine tests (1 updated), `tsc -b`/`typecheck:server` clean. Deployed live (no migration needed, logic-only change); verified live in the browser: an order with Odoo `"assigned"` and no manual override now correctly shows "Confirmed", not "Packed / ready". |
| 2026-12-07 | Claude | Admin timeline now shows what changed on each `order.tracking_updated` entry (carrier/ref/milestone/ETA/note from that entry's `newValue`, already returned by the API but previously unrendered) — user reported three identical-looking "tracking updated" rows with no way to tell them apart. Dealer's own timeline is untouched (still the bare event name), per explicit instruction. Frontend-only, `tsc -b` clean, 136 dealer engine tests unaffected. Verified live in the browser. |
