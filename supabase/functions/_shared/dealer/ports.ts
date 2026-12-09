// supabase/functions/_shared/dealer/ports.ts
//
// The seams between the dealer engine (all business rules) and the outside world. The engine only
// ever talks to these interfaces, which is what lets one engine run against Postgres+Odoo in the
// Edge Functions, against in-memory fakes in Vitest, and against the same fakes in the browser demo.

import type { PublishPlan } from "./pricing.ts";
import type {
  AccessRow,
  AdminGrantRow,
  AuditRow,
  BrandingRow,
  CartItemRow,
  DealerRow,
  DealerStatus,
  DealerUserRow,
  DeliveryInfo,
  InsightItem,
  OdooProductSummary,
  OdooVariantInfo,
  OrderItemRow,
  OrderRow,
  OfferRow,
  OrderStatus,
  PortalMode,
  PriceRuleRow,
  PriceStatus,
} from "./types.ts";

export interface DealerStats {
  assignedCount: number;
  lastOrderAt: string | null;
  lastLoginAt: string | null;
  ownerEmail: string | null;
  /** The dealer's most recent order still awaiting an admin decision (status = quotation), for the
   * Dealers list "Order alerts" column. Null = no new orders. */
  pendingOrder: { id: string; orderNumber: string; status: OrderStatus } | null;
}

export type NewDealer = Omit<DealerRow, "id" | "created_at" | "updated_at">;
export type NewRule = Omit<PriceRuleRow, "id" | "created_at" | "updated_at" | "version">;
export type NewAccess = Omit<AccessRow, "id" | "updated_at">;
export type NewOrder = Omit<OrderRow, "id" | "order_number" | "created_at" | "updated_at">;
export type NewOrderItem = Omit<OrderItemRow, "id" | "order_id">;
export type NewAudit = Omit<AuditRow, "id" | "created_at">;

export interface DealerRepo {
  listDealers(f: { search?: string; status?: DealerStatus; offset: number; limit: number; sortBy?: "name" | "status" | "code" | "created" | "updated"; sortDir?: "asc" | "desc"; onlyIds?: string[] }): Promise<{ rows: DealerRow[]; total: number }>;
  getDealer(id: string): Promise<DealerRow | null>;
  getDealerBySlug(slug: string): Promise<DealerRow | null>;
  insertDealer(row: NewDealer): Promise<DealerRow>;
  updateDealer(id: string, patch: Partial<DealerRow>): Promise<DealerRow>;
  dealerStats(ids: string[]): Promise<Map<string, DealerStats>>;
  getBranding(dealerId: string): Promise<BrandingRow | null>;
  upsertBranding(dealerId: string, patch: Partial<Omit<BrandingRow, "dealer_id" | "updated_at">>): Promise<BrandingRow>;

  listDealerUsers(dealerId: string): Promise<DealerUserRow[]>;
  getDealerUserByAuthId(authUserId: string): Promise<DealerUserRow | null>;
  insertDealerUser(row: Omit<DealerUserRow, "id">): Promise<DealerUserRow>;
  updateDealerUser(id: string, patch: Partial<DealerUserRow>): Promise<DealerUserRow>;

  listAccess(dealerId: string): Promise<AccessRow[]>;
  /** Upsert keyed by (dealer_id, odoo_variant_id). */
  upsertAccess(rows: NewAccess[]): Promise<void>;
  deleteAccess(dealerId: string, variantIds: number[]): Promise<void>;

  listRules(dealerId: string, opts?: { statuses?: PriceStatus[]; variantIds?: number[] }): Promise<PriceRuleRow[]>;
  insertRule(row: NewRule): Promise<PriceRuleRow>;
  /** Only ever deletes DRAFT rules (published history is immutable). */
  deleteDraftRules(dealerId: string, ids: string[]): Promise<void>;
  applyPricePlan(dealerId: string, plan: PublishPlan): Promise<void>;

  listCart(dealerId: string): Promise<CartItemRow[]>;
  upsertCartItem(dealerId: string, variantId: number, quantity: number, quotedPricePaise: number | null): Promise<void>;
  setCartQuotedPrices(dealerId: string, prices: Map<number, number>): Promise<void>;
  deleteCartItem(dealerId: string, variantId: number): Promise<void>;
  clearCart(dealerId: string): Promise<void>;

  /** Returns the existing order when (dealer_id, idempotency_key) already exists (created=false). */
  insertOrder(order: NewOrder, items: NewOrderItem[]): Promise<{ order: OrderRow; created: boolean }>;
  getOrder(id: string): Promise<OrderRow | null>;
  getOrderByKey(dealerId: string, key: string): Promise<OrderRow | null>;
  listOrders(f: { dealerId?: string; dealerIds?: string[]; status?: OrderStatus; offset: number; limit: number }): Promise<{ rows: OrderRow[]; total: number }>;
  /** Orders stored in Delite but not yet created in Odoo, oldest first. */
  listPendingSync(limit: number, dealerIds?: string[]): Promise<OrderRow[]>;
  /** Sum of totals of orders that are still open (pending_sync / quotation / confirmed) — drives the credit limit. */
  sumOpenOrders(dealerId: string): Promise<number>;
  /** Line items of non-cancelled orders since `sinceIso` — drives dealer spend insights. */
  listInsightItems(dealerId: string, sinceIso: string): Promise<InsightItem[]>;
  listOrderItems(orderId: string): Promise<OrderItemRow[]>;
  updateOrder(id: string, patch: Partial<OrderRow>): Promise<OrderRow>;
  /** Atomic conditional update (`WHERE id = ? AND status = ?`) — returns null if the order no longer
   * has `expectedStatus` (changed concurrently), so a duplicate/overlapping accept or reject never
   * silently double-applies. Used by orders.accept / orders.reject. */
  updateOrderIfStatus(id: string, expectedStatus: OrderStatus, patch: Partial<OrderRow>): Promise<OrderRow | null>;
  countOrdersByStatus(dealerId: string): Promise<Record<string, number>>;
  /** Dealers (within `dealerIds`, or every dealer when omitted) that currently have at least one
   * order awaiting an admin decision (status = quotation) — for the Dealers list order-status filter. */
  dealerIdsWithPendingOrders(dealerIds?: string[]): Promise<Set<string>>;
  /** Count of orders awaiting an admin decision (status = quotation), scoped to `dealerIds` when
   * given — drives the admin sidebar "Dealers" badge. */
  countOrdersAwaitingDecision(dealerIds?: string[]): Promise<number>;

  appendAudit(entry: NewAudit): Promise<void>;
  listAudit(f: {
    dealerId: string;
    offset: number;
    limit: number;
    /** e.g. "order" — matches event types like "order.accepted" (event_type LIKE 'order.%'). */
    category?: string;
    entity?: string;
    entityId?: string;
    fromIso?: string;
    toIso?: string;
    /** Free-text match against the event type (e.g. "reject"). */
    search?: string;
  }): Promise<{ rows: AuditRow[]; total: number }>;
  countAudit(f: { eventTypes: string[]; sinceIso: string; dealerIds?: string[] }): Promise<Record<string, number>>;

  listOffers(dealerId: string): Promise<OfferRow[]>;
  insertOffer(row: Omit<OfferRow, "id" | "created_at">): Promise<OfferRow>;
  deleteOffer(dealerId: string, id: string): Promise<void>;

  getPortalMode(): Promise<PortalMode>;
  setPortalMode(mode: PortalMode): Promise<void>;

  getAdminGrant(userId: string): Promise<AdminGrantRow | null>;
  upsertAdminGrant(row: Omit<AdminGrantRow, "updated_at">): Promise<AdminGrantRow>;
  /** Admin accounts holding `role` (for the grants screen). */
  listAdminsByRole(role: string): Promise<{ id: string; fullName: string | null }[]>;
}

export interface OdooPort {
  /** Live facts per variant id; ids Odoo doesn't know are simply absent from the map. */
  getVariantInfo(variantIds: number[]): Promise<Map<number, OdooVariantInfo>>;
  /**
   * Published/sellable products only. `templateIds` restricts the search server-side (scoping).
   * `detail` requests the extra fields (e.g. description) a single-product page needs — list
   * pages omit it to keep the common-case payload/Odoo-field-read lightweight (perf pass).
   */
  searchProducts(q: { text?: string; templateIds?: number[]; excludeTemplateIds?: number[]; offset: number; limit: number; detail?: boolean }): Promise<{ items: OdooProductSummary[]; total: number }>;
  /** Public categories per product template (one batched read) — for the dealer's category navigation. */
  templateCategories(templateIds: number[]): Promise<Map<number, { id: number; name: string }[]>>;
  findVariantsBySku(skus: string[]): Promise<Map<string, OdooVariantInfo[]>>;
  ensurePartner(dealer: DealerRow): Promise<number>;
  createQuotation(args: {
    partnerId: number;
    clientOrderRef: string;
    lines: { variantId: number; quantity: number; unitPrice: number }[];
    note?: string;
  }): Promise<{ saleOrderId: number; name: string; amountTotal: number }>;
  getOrderStates(ids: number[]): Promise<Map<number, { state: string; amountTotalPaise: number }>>;
  /** Confirms a draft/sent quotation (`sale.order.action_confirm`) — moves it to Odoo's "sale" state. */
  confirmOrder(saleOrderId: number): Promise<{ state: string; amountTotalPaise: number }>;
  /** Cancels a quotation (`sale.order.action_cancel`) — moves it to Odoo's "cancel" state. */
  cancelOrder(saleOrderId: number): Promise<{ state: string; amountTotalPaise: number }>;
  /** Real fulfillment facts from EVERY stock.picking on the order — one entry per shipment, so a
   * partial delivery (some lines shipped, some still packing) is never collapsed into a single
   * "best" record. Empty array = no picking yet. Best-effort — a failure here must never fail an
   * order read. */
  getDelivery(saleOrderId: number): Promise<DeliveryInfo[]>;
}

export interface AuthPort {
  /** Creates (or finds) the auth user and emails a single-use, expiring invite/setup link. */
  inviteDealerUser(email: string, meta: { dealerCode: string; displayName: string; portalSlug?: string | null }): Promise<{ authUserId: string; existing: boolean }>;
  /** Creates a confirmed login with a SERVER-GENERATED random password (never chosen by an admin) that must be changed at first sign-in. Refuses an email that already has an account. The password is returned once and never stored or logged. */
  createTemporaryLogin(email: string, meta: { dealerCode: string; displayName: string }): Promise<{ authUserId: string; password: string }>;
  /** Single-use password reset email (spec §3.1 / FR-01). */
  sendPasswordReset(email: string, portalSlug?: string | null): Promise<void>;
  /** Ends every Supabase session of these users (refresh tokens deleted) — spec FR-01 "session revoke". */
  revokeSessions(authUserIds: string[]): Promise<void>;
}

export interface NotifierPort {
  orderPlaced(args: { dealer: DealerRow; order: OrderRow; items: OrderItemRow[] }): Promise<void>;
  /** Tells the dealer their order was accepted or rejected (with the admin's reason, if rejected). */
  orderDecision(args: { dealer: DealerRow; order: OrderRow; decision: "accepted" | "rejected"; reason?: string | null }): Promise<void>;
}

/** Push "something changed, go refetch" signals only — never raw order/dealer data (so a
 * broadcast topic can be unauthenticated-adjacent without ever leaking content; the receiving
 * client still has to call back through the normal capability-checked engine action to read the
 * real data). Best-effort: a failure here must never fail the action that triggered it. */
export interface RealtimePort {
  publish(channel: string, event: string, payload: Record<string, unknown>): Promise<void>;
}

export interface EngineDeps {
  repo: DealerRepo;
  odoo: OdooPort;
  auth: AuthPort;
  notifier?: NotifierPort;
  realtime?: RealtimePort;
  now?: () => Date;
  /** Injectable for deterministic tests. */
  random?: () => number;
}
