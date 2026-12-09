// supabase/functions/_shared/dealer/engine.ts
//
// The dealer-portal business engine. ALL rules live here — tenant isolation, entitlement vs price,
// publish/overlap/volume tiers, quoting, idempotent ordering, credit limits, team users, session
// revocation, rollout flag, audit — behind the ports in ports.ts. The Edge Functions authenticate the
// caller and hand this engine a trusted identity; the engine never accepts a dealer id from a
// dealer-facing payload. See Documentations MD/dealer-portal.md.

import { DealerError } from "./errors.ts";
import { activeTiers, adjustPaiseByPercent, checkReadiness, planPublish, resolveActiveRule, rupeesToPaise, validatePriceInput } from "./pricing.ts";
import { parsePriceCsv } from "./csv.ts";
import { buildDealerQuote, computeLineMoney, type DealerQuote, type DealerQuoteLine } from "./quote.ts";
import {
  asPayload,
  intArray,
  optBool,
  optGstin,
  optInt,
  optMediaPath,
  optPhone,
  optStr,
  pageParams,
  parseAddress,
  reqAccent,
  reqEmail,
  reqInt,
  reqStr,
  reqUuid,
  validIdempotencyKey,
  type Payload,
} from "./payload.ts";
import type { EngineDeps } from "./ports.ts";
import {
  MANUAL_TRACKING_MILESTONES,
  type AccessRow,
  type Address,
  type DealerRow,
  type DealerStatus,
  type DealerUserRow,
  type DeliveryInfo,
  type OdooProductSummary,
  type OdooVariantInfo,
  type OfferRow,
  type OrderItemRow,
  type OrderMilestone,
  type OrderRow,
  type OrderStatus,
  type PortalMode,
  type PriceRuleRow,
} from "./types.ts";

export type AdminRoleName = "owner" | "admin" | "support" | "dealer_manager" | string;

export interface AdminScope {
  /** True = every dealer; otherwise only `dealerIds`. */
  all: boolean;
  dealerIds: string[];
  pricing: boolean;
}

export interface AdminActor {
  id: string;
  role: AdminRoleName;
  requestId?: string;
  /** Filled in by callAdmin; handlers read it. */
  scope?: AdminScope;
}

export interface DealerSession {
  dealer: DealerRow;
  user: DealerUserRow;
  requestId?: string;
}

/** Explicit, separate capabilities (spec §2: pricing management is its own permission, never implied by
 * "can open the admin"). `dealer_manager` holds none of the pricing/portal/roles capabilities by default:
 * pricing comes only from an explicit per-user grant, and dealers are limited to the granted set. The
 * spec's "catalogue manager" is the existing `merchandising` admin role, which has no dealer access. */
export type Capability = "dealers.view" | "dealers.manage" | "pricing.manage" | "orders.view" | "orders.manage" | "portal.manage" | "roles.manage";

const ROLE_CAPABILITIES: Record<string, Capability[]> = {
  owner: ["dealers.view", "dealers.manage", "pricing.manage", "orders.view", "orders.manage", "portal.manage", "roles.manage"],
  admin: ["dealers.view", "dealers.manage", "pricing.manage", "orders.view", "orders.manage"],
  dealer_manager: ["dealers.view", "dealers.manage", "orders.view", "orders.manage"],
  support: ["dealers.view", "orders.view"],
};

const ALLOWED_TRANSITIONS: Record<DealerStatus, DealerStatus[]> = {
  draft: ["invited", "archived"],
  invited: ["active", "suspended", "archived"],
  active: ["suspended", "archived"],
  suspended: ["active", "invited", "archived"],
  archived: [],
};

const ODOO_STATE_TO_STATUS: Record<string, OrderStatus> = {
  draft: "quotation",
  sent: "quotation",
  sale: "confirmed",
  done: "completed",
  cancel: "cancelled",
};

/** Order-lifecycle events a dealer may see in their own timeline/notifications — never
 * `order.sync_failed` (its `newValue.error` can carry internal Odoo/network error text) or any
 * `security.*` event. Admins see every event; this allowlist only narrows the dealer-facing view. */
const DEALER_SAFE_ORDER_EVENTS = new Set(["order.placed", "order.synced", "order.accepted", "order.rejected", "order.status_changed", "order.tracking_updated"]);
/** Of those, the ones worth a bell notification (placing your own order isn't "news" to you). */
const DEALER_NOTIFIABLE_EVENTS = new Set(["order.accepted", "order.rejected", "order.status_changed"]);

const EXPIRING_SOON_MS = 14 * 24 * 60 * 60 * 1000;
const MAX_CART_QTY = 100_000;
const MAX_CART_LINES = 200;
const MAX_TEAM = 10;
const PENDING_STALE_MS = 15 * 60 * 1000;

/** Actions whose `id` payload field IS a dealer id (everything else uses `dealerId`). */
const ID_IS_DEALER = new Set(["dealers.get", "dealers.update", "dealers.branding", "dealers.setStatus", "dealers.invite", "dealers.createTemporaryLogin", "dealers.addUser", "dealers.setUserStatus", "dealers.sendReset", "dealers.revokeSessions"]);

export interface DealerEngine {
  callAdmin(actor: AdminActor, action: string, payload: unknown): Promise<unknown>;
  callDealer(session: DealerSession, action: string, payload: unknown): Promise<unknown>;
  /** `tokenIssuedAtSec` = the `iat` claim of the caller's verified access token (for session revocation). */
  resolveSession(authUserId: string, requestId?: string, tokenIssuedAtSec?: number): Promise<DealerSession>;
  recordDenied(args: { actorId: string | null; reason: string; requestId?: string }): Promise<void>;
  /** Unauthenticated: only what a dealer's own branded landing/login page may show. null = no such portal. */
  publicBrand(slug: string): Promise<PublicBrand | null>;
}

export interface PublicBrand {
  slug: string;
  displayName: string;
  logoPath: string | null;
  coverPath: string | null;
  accentColor: string;
  tagline: string | null;
  welcomeText: string | null;
}

/** Reserved so a dealer can never take an address that looks like Delite infrastructure. */
const RESERVED_SLUGS = new Set(["www", "admin", "api", "app", "dealers", "dealer", "staging", "mail", "support", "static", "assets", "cdn", "auth", "login", "portal", "delite", "deliteauto", "odoo", "test"]);

export function parsePortalSlug(raw: unknown): string | null {
  if (raw === null || raw === undefined || raw === "") return null;
  if (typeof raw !== "string") throw new DealerError("VALIDATION", "Portal address must be text");
  const slug = raw.trim().toLowerCase();
  if (!/^[a-z0-9](?:[a-z0-9-]{1,28}[a-z0-9])$/.test(slug)) throw new DealerError("VALIDATION", "Portal address must be 3–30 characters: letters, numbers and hyphens, not starting or ending with a hyphen");
  if (RESERVED_SLUGS.has(slug)) throw new DealerError("VALIDATION", "That portal address is reserved — choose another");
  return slug;
}

type AdminHandler = (actor: AdminActor, p: Payload) => Promise<unknown>;
type DealerHandler = (s: DealerSession, p: Payload) => Promise<unknown>;

export function createDealerEngine(deps: EngineDeps): DealerEngine {
  const { repo, odoo, auth } = deps;
  const now = (): Date => (deps.now ? deps.now() : new Date());
  const random = deps.random ?? Math.random;

  // ------------------------------------------------------------------------------------------
  // shared helpers
  // ------------------------------------------------------------------------------------------

  async function audit(args: {
    dealerId: string | null;
    actorType: "admin" | "dealer" | "system";
    actorId: string | null;
    event: string;
    entity?: string;
    entityId?: string;
    oldValue?: unknown;
    newValue?: unknown;
    requestId?: string;
  }): Promise<void> {
    await repo.appendAudit({
      dealer_id: args.dealerId,
      actor_type: args.actorType,
      actor_id: args.actorId,
      event_type: args.event,
      entity: args.entity ?? null,
      entity_id: args.entityId ?? null,
      old_value: args.oldValue ?? null,
      new_value: args.newValue ?? null,
      request_id: args.requestId ?? null,
    });
  }

  async function mustDealer(id: string): Promise<DealerRow> {
    const dealer = await repo.getDealer(id);
    if (!dealer) throw new DealerError("NOT_FOUND", "Dealer not found");
    return dealer;
  }

  function assertTransition(from: DealerStatus, to: DealerStatus): void {
    if (!ALLOWED_TRANSITIONS[from].includes(to)) throw new DealerError("CONFLICT", `A ${from} dealer cannot become ${to}`);
  }

  function genDealerCode(displayName: string): string {
    const letters = displayName.replace(/[^A-Za-z]/g, "").toUpperCase().slice(0, 3).padEnd(3, "X");
    const digits = String(Math.floor(random() * 9000) + 1000);
    return `${letters}-${digits}`;
  }

  function priceView(rule: PriceRuleRow | null) {
    return rule
      ? { id: rule.id, minQty: rule.min_quantity ?? 1, pricePaise: rule.unit_price_paise, taxBasis: rule.tax_basis, startsAt: rule.starts_at, endsAt: rule.ends_at, note: rule.deal_note, version: rule.version, status: rule.status }
      : null;
  }

  function snapshotAccess(a: Pick<AccessRow, "odoo_variant_id" | "is_visible" | "is_orderable" | "minimum_quantity" | "quantity_multiple">) {
    return { variantId: a.odoo_variant_id, visible: a.is_visible, orderable: a.is_orderable, min: a.minimum_quantity, multiple: a.quantity_multiple };
  }

  async function variantInfoOrThrow(ids: number[]): Promise<Map<number, OdooVariantInfo>> {
    try {
      return await odoo.getVariantInfo(ids);
    } catch {
      throw new DealerError("ODOO_UNAVAILABLE", "The product catalogue is temporarily unavailable — please try again shortly");
    }
  }

  async function wrapOdoo<T>(fn: () => Promise<T>): Promise<T> {
    try {
      return await fn();
    } catch (err) {
      if (err instanceof DealerError) throw err;
      throw new DealerError("ODOO_UNAVAILABLE", "The product catalogue is temporarily unavailable — please try again shortly");
    }
  }

  /** Overlay DRAFT rules over the active ones (admin "preview as dealer" shows what publishing would
   * produce; the real dealer API never sees drafts). Per variant+tier, a draft replaces the active rule. */
  function effectiveRules(rules: PriceRuleRow[], includeDrafts: boolean): PriceRuleRow[] {
    if (!includeDrafts) return rules.filter((r) => r.status === "active");
    const drafts = rules.filter((r) => r.status === "draft");
    const draftKeys = new Set(drafts.map((d) => `${d.odoo_variant_id}:${d.min_quantity ?? 1}`));
    const past = new Date(0).toISOString();
    return [
      ...rules.filter((r) => r.status === "active" && !draftKeys.has(`${r.odoo_variant_id}:${r.min_quantity ?? 1}`)),
      ...drafts.map((d) => ({ ...d, status: "active" as const, starts_at: d.starts_at ?? past })),
    ];
  }

  function shippingFor(dealer: DealerRow): { paise: number; label: string } {
    if (dealer.shipping_policy === "free") return { paise: 0, label: "Free" };
    if (dealer.shipping_policy === "flat") return { paise: dealer.flat_shipping_paise, label: "Flat rate" };
    return { paise: 0, label: "As agreed with Delite" };
  }

  function parseTerms(p: Payload): Partial<DealerRow> {
    const out: Partial<DealerRow> = {};
    if ("purchaseMethod" in p) {
      const v = reqStr(p, "purchaseMethod", 20, "Order method");
      if (v !== "request_order" && v !== "po_required") throw new DealerError("VALIDATION", "Order method must be request_order or po_required");
      out.purchase_method = v;
    }
    if ("shippingPolicy" in p) {
      const v = reqStr(p, "shippingPolicy", 20, "Shipping policy");
      if (v !== "as_agreed" && v !== "free" && v !== "flat") throw new DealerError("VALIDATION", "Shipping policy must be as_agreed, free or flat");
      out.shipping_policy = v;
    }
    if ("flatShippingPaise" in p) out.flat_shipping_paise = reqInt(p, "flatShippingPaise", 0, 10_000_000, "Flat shipping");
    if ("paymentTerms" in p) out.payment_terms = optStr(p, "paymentTerms", 120, "Payment terms");
    if ("creditLimitPaise" in p) out.credit_limit_paise = p.creditLimitPaise === null || p.creditLimitPaise === "" ? null : reqInt(p, "creditLimitPaise", 1, 100_000_000_000, "Credit limit");
    if ("isPilot" in p) out.is_pilot = optBool(p, "isPilot") === true;
    return out;
  }

  function assertTermsConsistent(d: Pick<DealerRow, "shipping_policy" | "flat_shipping_paise">): void {
    if (d.shipping_policy === "flat" && !(d.flat_shipping_paise > 0)) throw new DealerError("VALIDATION", "A flat shipping rate needs an amount greater than zero");
  }

  /** The dealer's own Delite contact; only keys present in the request are changed. */
  const parseSupport = (p: Payload): Partial<DealerRow> => {
    const out: Partial<DealerRow> = {};
    if ("supportName" in p) out.support_name = optStr(p, "supportName", 120, "Support contact name");
    if ("supportEmail" in p) out.support_email = optStr(p, "supportEmail", 200, "Support email") ? reqEmail(p, "supportEmail", "Support email") : null;
    if ("supportPhone" in p) out.support_phone = optPhone(p, "supportPhone");
    return out;
  };

  const termsView = (d: DealerRow) => ({ purchaseMethod: d.purchase_method, shippingPolicy: d.shipping_policy, flatShippingPaise: d.flat_shipping_paise, paymentTerms: d.payment_terms, creditLimitPaise: d.credit_limit_paise, isPilot: d.is_pilot });

  const inScope = (actor: AdminActor, dealerId: string): boolean => !actor.scope || actor.scope.all || actor.scope.dealerIds.includes(dealerId);
  const scopeIds = (actor: AdminActor): string[] | undefined => (!actor.scope || actor.scope.all ? undefined : actor.scope.dealerIds);

  // ------------------------------------------------------------------------------------------
  // the dealer-facing catalogue — assignment-scoped BEFORE any product data is fetched
  // ------------------------------------------------------------------------------------------

  interface CatalogOptions {
    q?: string | null;
    page: number;
    pageSize: number;
    includeDrafts?: boolean;
    templateId?: number;
    featuredOnly?: boolean;
    categoryId?: number | null;
    /** Related-products fetch: restrict to this dealer's OTHER assigned products, never the one being viewed. */
    excludeTemplateId?: number;
  }

  async function assignedTemplates(dealer: DealerRow, opts: { templateId?: number; featuredOnly?: boolean } = {}) {
    const [allAccess, allRules, branding] = await Promise.all([repo.listAccess(dealer.id), repo.listRules(dealer.id), repo.getBranding(dealer.id)]);
    let access = allAccess.filter((a) => a.is_visible);
    if (opts.templateId !== undefined) access = access.filter((a) => a.odoo_template_id === opts.templateId);
    if (opts.featuredOnly) {
      const featured = access.filter((a) => a.featured_rank !== null).sort((a, b) => (a.featured_rank ?? 0) - (b.featured_rank ?? 0));
      if (featured.length > 0) access = featured;
    }
    const ordered: number[] = [];
    for (const a of [...access].sort((x, y) => x.product_name.localeCompare(y.product_name))) if (!ordered.includes(a.odoo_template_id)) ordered.push(a.odoo_template_id);
    return { access, allRules, branding, ordered };
  }

  async function buildCatalog(dealer: DealerRow, opts: CatalogOptions) {
    const { access, allRules, branding, ordered } = await assignedTemplates(dealer, opts);
    const showPublic = branding?.show_public_price ?? false;
    const rules = effectiveRules(allRules, opts.includeDrafts ?? false);

    let orderedTemplates = opts.excludeTemplateId !== undefined ? ordered.filter((id) => id !== opts.excludeTemplateId) : ordered;
    if (orderedTemplates.length > 0 && opts.categoryId) {
      // Category navigation is scoped to the dealer's own assigned products — never the master catalogue.
      const cats = await wrapOdoo(() => odoo.templateCategories(orderedTemplates));
      orderedTemplates = orderedTemplates.filter((id) => (cats.get(id) ?? []).some((c) => c.id === opts.categoryId));
    }
    if (orderedTemplates.length === 0) return { items: [], page: opts.page, pageSize: opts.pageSize, total: 0, totalPages: 1 };

    const offset = (opts.page - 1) * opts.pageSize;
    let products: OdooProductSummary[];
    let total: number;
    if (opts.q) {
      // Scoped by the assigned template ids IN the Odoo query — a search can never surface an
      // unassigned product, its count, or its suggestion (FR-11).
      const res = await wrapOdoo(() => odoo.searchProducts({ text: opts.q ?? undefined, templateIds: orderedTemplates, offset, limit: opts.pageSize }));
      products = res.items;
      total = res.total;
    } else {
      const slice = orderedTemplates.slice(offset, offset + opts.pageSize);
      // A single-product fetch (catalog.get) is the only caller that needs the real Odoo
      // description — plain listings (incl. the dashboard's featured strip) stay lightweight.
      const detail = opts.templateId !== undefined;
      const res = slice.length ? await wrapOdoo(() => odoo.searchProducts({ templateIds: slice, offset: 0, limit: slice.length, detail })) : { items: [] as OdooProductSummary[] };
      const byId = new Map(res.items.map((p) => [p.templateId, p]));
      products = slice.map((id) => byId.get(id)).filter((p): p is OdooProductSummary => !!p);
      total = orderedTemplates.length;
    }

    const accessByVariant = new Map(access.map((a) => [a.odoo_variant_id, a]));
    const t = now();
    const items = products
      .map((product) => {
        const variants = product.variants
          .filter((v) => accessByVariant.has(v.variantId))
          .map((v) => {
            const a = accessByVariant.get(v.variantId)!;
            const rule = resolveActiveRule(rules, v.variantId, t, a.minimum_quantity);
            const outOfStock = v.inventoryTracked === true && v.inStock === false;
            const reason = !v.purchasable ? "unavailable" : outOfStock ? "out_of_stock" : !a.is_orderable ? "not_orderable" : !rule ? "no_price" : null;
            return {
              variantId: v.variantId,
              sku: v.sku ?? a.sku,
              name: v.name,
              attributes: v.attributes,
              pricePaise: rule ? rule.unit_price_paise : null,
              taxBasis: rule ? rule.tax_basis : null,
              tiers: activeTiers(rules, v.variantId, t).map((r) => ({ minQty: r.min_quantity ?? 1, pricePaise: r.unit_price_paise })),
              orderable: reason === null,
              unavailableReason: reason,
              minQty: a.minimum_quantity,
              qtyMultiple: a.quantity_multiple,
              publicPricePaise: showPublic ? v.publicPricePaise : null,
            };
          });
        const prices = variants.map((v) => v.pricePaise).filter((p): p is number => p !== null);
        return {
          templateId: product.templateId,
          name: product.name,
          sku: product.sku,
          imageUrl: product.imageUrl,
          media: product.media ?? [],
          categories: product.categories,
          description: product.description ?? null,
          fromPricePaise: prices.length ? Math.min(...prices) : null,
          variants,
        };
      })
      .filter((p) => p.variants.length > 0);

    return { items, page: opts.page, pageSize: opts.pageSize, total, totalPages: Math.max(1, Math.ceil(total / opts.pageSize)) };
  }

  /** Dealer-only "More products in your catalogue" rail for the product-detail page (spec §product
   * detail). Restricted server-side to THIS dealer's own assigned+visible catalogue (via
   * buildCatalog -> assignedTemplates(dealer), never another dealer's assignments or the public
   * list price) and never the product currently being viewed. Hidden entirely (empty array)
   * unless the dealer has at least 2 eligible assigned products total AND at least one OTHER one
   * can actually be recommended (has a real, orderable variant — not just "assigned"). Best-effort:
   * a failure here must never fail the product-detail read itself (same contract as
   * decorateQuote's image lookup below). */
  const RELATED_PRODUCTS_LIMIT = 8;
  async function buildRelatedProducts(dealer: DealerRow, currentTemplateId: number) {
    try {
      const { ordered } = await assignedTemplates(dealer);
      if (ordered.length < 2) return [];
      const otherIds = ordered.filter((id) => id !== currentTemplateId);
      if (otherIds.length === 0) return [];
      const res = await buildCatalog(dealer, { page: 1, pageSize: Math.min(otherIds.length, RELATED_PRODUCTS_LIMIT), excludeTemplateId: currentTemplateId });
      return res.items.filter((p) => p.variants.some((v) => v.orderable)).slice(0, RELATED_PRODUCTS_LIMIT);
    } catch {
      return [];
    }
  }

  // ------------------------------------------------------------------------------------------
  // cart / quote
  // ------------------------------------------------------------------------------------------

  async function quoteForCart(dealer: DealerRow) {
    const [cart, access, rules] = await Promise.all([repo.listCart(dealer.id), repo.listAccess(dealer.id), repo.listRules(dealer.id, { statuses: ["active"] })]);
    const variants = cart.length ? await variantInfoOrThrow(cart.map((c) => c.odoo_variant_id)) : new Map<number, OdooVariantInfo>();
    const shipping = shippingFor(dealer);
    const quote = await buildDealerQuote({
      lines: cart.map((c) => ({ variantId: c.odoo_variant_id, quantity: c.quantity, quotedPricePaise: c.quoted_price_paise })),
      access,
      rules,
      variants,
      now: now(),
      shippingPaise: cart.length ? shipping.paise : 0,
    });
    return { quote, cart, access, variants, shipping };
  }

  async function decorateQuote(quote: DealerQuote, variants: Map<number, OdooVariantInfo>, dealer: DealerRow, shippingLabel: string) {
    const templateIds = [...new Set(quote.lines.map((l) => l.templateId).filter((x): x is number => x !== null))];
    const images = new Map<number, string | null>();
    if (templateIds.length) {
      try {
        const res = await odoo.searchProducts({ templateIds, offset: 0, limit: templateIds.length });
        for (const p of res.items) images.set(p.templateId, p.imageUrl);
      } catch {
        /* images are decoration only — never fail a quote over them */
      }
    }
    const used = quote.lines.length ? await repo.sumOpenOrders(dealer.id) : 0;
    return {
      ...quote,
      shippingLabel,
      purchaseMethod: dealer.purchase_method,
      paymentTerms: dealer.payment_terms,
      credit: dealer.credit_limit_paise ? { limitPaise: dealer.credit_limit_paise, usedPaise: used, availablePaise: Math.max(0, dealer.credit_limit_paise - used), wouldExceed: used + quote.totalPaise > dealer.credit_limit_paise } : null,
      lines: quote.lines.map((l: DealerQuoteLine) => ({
        ...l,
        imageUrl: l.templateId !== null ? (images.get(l.templateId) ?? null) : null,
        attributes: variants.get(l.variantId)?.attributes ?? [],
      })),
    };
  }

  // ------------------------------------------------------------------------------------------
  // Odoo sync of a stored order (placement, admin retry, automatic retry)
  // ------------------------------------------------------------------------------------------

  async function syncOrderToOdoo(dealer: DealerRow, order: OrderRow, items: OrderItemRow[], actor: { type: "dealer" | "admin" | "system"; id: string | null }): Promise<OrderRow> {
    try {
      const infos = await odoo.getVariantInfo(items.map((i) => i.odoo_variant_id));
      const lines = items.map((item) => {
        const info = infos.get(item.odoo_variant_id);
        if (!info) throw new Error(`Variant ${item.odoo_variant_id} is not mapped in Odoo`);
        const money = computeLineMoney(item.unit_price_paise, item.quantity, item.tax_basis, info.taxes);
        if (!money.ok) throw new Error(`Unsupported tax configuration for variant ${item.odoo_variant_id}`);
        return { variantId: item.odoo_variant_id, quantity: item.quantity, unitPrice: money.odooUnitPrice };
      });
      let partnerId = dealer.linked_odoo_partner_id;
      if (!partnerId) {
        partnerId = await odoo.ensurePartner(dealer);
        await repo.updateDealer(dealer.id, { linked_odoo_partner_id: partnerId });
        await audit({ dealerId: dealer.id, actorType: "system", actorId: null, event: "odoo.partner_linked", entity: "dealer", entityId: dealer.id, newValue: { partnerId } });
      }
      const a = order.shipping_address;
      const shipTo = [a.name, a.phone, a.line1, a.line2, a.city, a.state, a.pincode].filter(Boolean).join(", ");
      const note = [`Dealer order ${order.order_number}`, order.po_reference ? `Dealer PO: ${order.po_reference}` : null, dealer.payment_terms ? `Terms: ${dealer.payment_terms}` : null, shipTo ? `Ship to: ${shipTo}` : null, order.notes].filter(Boolean).join("\n");
      const created = await odoo.createQuotation({ partnerId, clientOrderRef: order.order_number, lines, note });
      const updated = await repo.updateOrder(order.id, { status: "quotation", odoo_sale_order_id: created.saleOrderId, odoo_order_name: created.name, last_sync_error: null });
      await audit({ dealerId: dealer.id, actorType: actor.type, actorId: actor.id, event: "order.synced", entity: "order", entityId: order.id, newValue: { odooOrder: created.name } });
      return updated;
    } catch (err) {
      const message = (err instanceof Error ? err.message : "Unknown error").slice(0, 300);
      const updated = await repo.updateOrder(order.id, { retry_count: order.retry_count + 1, last_sync_error: message });
      await audit({ dealerId: dealer.id, actorType: actor.type, actorId: actor.id, event: "order.sync_failed", entity: "order", entityId: order.id, newValue: { error: message } });
      return updated;
    }
  }

  /**
   * Fire a promise off the request's critical path. On a real Edge Function isolate, `EdgeRuntime`
   * keeps it running after the response is sent (same pattern already used by catalog-media's
   * cache-fill — see Documentations MD/product-media-cache.md); in environments without it
   * (Vitest, etc.) there's no background-task support, so it just awaits inline — behavior for
   * tests is unchanged (perf pass: see Documentations MD/dealer-portal-performance-2026-12.md).
   */
  async function background(promise: Promise<unknown>): Promise<void> {
    // deno-lint-ignore no-explicit-any
    const runtime = globalThis as any;
    if (typeof runtime.EdgeRuntime?.waitUntil === "function") {
      runtime.EdgeRuntime.waitUntil(promise.catch(() => {}));
    } else {
      await promise;
    }
  }

  /** Automatic retry (spec §11 "retry queue"): orders stuck in pending_sync are re-sent with exponential
   * backoff (1, 2, 4 … 60 min) whenever someone lists orders — no separate worker needed, and the real
   * Odoo port is idempotent on the order number so a retry can never create a second quotation. */
  async function retryDue(dealerIds?: string[], max = 2): Promise<number> {
    let done = 0;
    for (const o of await repo.listPendingSync(20, dealerIds)) {
      if (done >= max) break;
      if (o.retry_count >= 12) continue;
      const waitMs = Math.min(60, 2 ** Math.max(0, o.retry_count - 1)) * 60_000;
      if (o.retry_count > 0 && now().getTime() - Date.parse(o.updated_at) < waitMs) continue;
      const dealer = await repo.getDealer(o.dealer_id);
      if (!dealer) continue;
      await syncOrderToOdoo(dealer, o, await repo.listOrderItems(o.id), { type: "system", id: null });
      done++;
    }
    return done;
  }

  /** Best-effort "something changed" push — never throws, never carries order/dealer content (see
   * RealtimePort). A failure here must never fail the action that triggered it. */
  async function notifyRealtime(channel: string, event: string, payload: Record<string, unknown>): Promise<void> {
    if (!deps.realtime) return;
    try {
      await deps.realtime.publish(channel, event, payload);
    } catch {
      /* best-effort only */
    }
  }

  async function refreshOrderStatus(dealerId: string, order: OrderRow): Promise<OrderRow> {
    if (!order.odoo_sale_order_id || order.status === "completed" || order.status === "cancelled" || order.status === "pending_sync") return order;
    try {
      const states = await odoo.getOrderStates([order.odoo_sale_order_id]);
      const mapped = ODOO_STATE_TO_STATUS[states.get(order.odoo_sale_order_id)?.state ?? ""];
      if (mapped && mapped !== order.status) {
        const updated = await repo.updateOrder(order.id, { status: mapped });
        await audit({ dealerId, actorType: "system", actorId: null, event: "order.status_changed", entity: "order", entityId: order.id, oldValue: { status: order.status }, newValue: { status: mapped } });
        await notifyRealtime(`dealer-orders:${dealerId}`, "order_updated", { orderId: order.id, status: mapped });
        return updated;
      }
    } catch {
      /* status is best-effort — never fail a read because Odoo is slow */
    }
    return order;
  }

  /** Real Odoo fulfillment facts only (see DeliveryInfo) — one entry per shipment, best-effort,
   * never fails an order read. */
  async function fetchDeliveries(order: OrderRow): Promise<DeliveryInfo[]> {
    if (!order.odoo_sale_order_id || order.status === "pending_sync" || order.status === "quotation") return [];
    try {
      return await odoo.getDelivery(order.odoo_sale_order_id);
    } catch {
      return [];
    }
  }

  /** Maps order status + an admin's manual tracking entry + raw Odoo picking states onto the
   * dealer-visible ladder. A manual milestone (set via orders.trackingUpdate) always wins — it's a
   * human asserting a known fact, not the system guessing. Absent that, Odoo's "done" picking state
   * means goods left the warehouse, so it maps to "shipped", never "delivered" — this system never
   * invents a customer-confirmed delivery on its own (see ORDER_MILESTONES doc comment).
   * Odoo's "assigned" picking state only means stock was reserved for the transfer ("Ready" in
   * Odoo's own Inventory app) — it is not a human confirming the order was actually packed, so it
   * deliberately does NOT auto-advance to "packed" (that previously made every order look packed the
   * moment Odoo auto-reserved stock on confirm, before any warehouse action happened). "packed" is
   * reachable only via an admin's manual tracking entry. */
  function orderMilestone(order: OrderRow, deliveries: DeliveryInfo[]): OrderMilestone {
    if (order.status === "pending_sync") return "placed";
    if (order.status === "quotation") return "awaiting_confirmation";
    if (order.status === "cancelled") return "placed";
    if (order.tracking_milestone) return order.tracking_milestone;
    if (deliveries.length === 0) return "confirmed";
    const states = deliveries.map((d) => d.state);
    if (states.every((s) => s === "done")) return "shipped";
    if (states.some((s) => s === "confirmed" || s === "waiting")) return "processing";
    return "confirmed";
  }

  /** The order's lifecycle timeline from the existing audit trail — no new table. `dealerSafe`
   * narrows to events/fields a dealer may see (see DEALER_SAFE_ORDER_EVENTS); an admin sees every
   * event, including internal sync-failure detail. */
  async function orderTimeline(orderId: string, dealerId: string, dealerSafe: boolean) {
    const { rows } = await repo.listAudit({ dealerId, offset: 0, limit: 100, entity: "order", entityId: orderId });
    const visible = dealerSafe ? rows.filter((r) => DEALER_SAFE_ORDER_EVENTS.has(r.event_type)) : rows;
    return visible
      .slice()
      .sort((a, b) => a.id - b.id)
      .map((r) => ({ at: r.created_at, event: r.event_type, by: r.actor_type, newValue: r.new_value }));
  }

  function orderView(order: OrderRow) {
    return {
      id: order.id,
      orderNumber: order.order_number,
      status: order.status,
      odooOrderName: order.odoo_order_name,
      subtotalPaise: order.subtotal_paise,
      taxPaise: order.tax_paise,
      shippingPaise: order.shipping_paise,
      totalPaise: order.total_paise,
      shippingAddress: order.shipping_address,
      poReference: order.po_reference,
      notes: order.notes,
      rejectionReason: order.rejection_reason,
      tracking: order.tracking_carrier || order.tracking_ref || order.tracking_url || order.tracking_milestone || order.tracking_eta || order.tracking_note
        ? {
            carrier: order.tracking_carrier,
            ref: order.tracking_ref,
            url: order.tracking_url,
            milestone: order.tracking_milestone,
            eta: order.tracking_eta,
            note: order.tracking_note,
            updatedAt: order.tracking_updated_at,
          }
        : null,
      createdAt: order.created_at,
      updatedAt: order.updated_at,
      syncPending: order.status === "pending_sync",
    };
  }

  function itemView(item: OrderItemRow) {
    return {
      variantId: item.odoo_variant_id,
      templateId: item.odoo_template_id,
      sku: item.sku,
      name: item.product_name,
      quantity: item.quantity,
      unitPricePaise: item.unit_price_paise,
      taxBasis: item.tax_basis,
      subtotalPaise: item.subtotal_paise,
      taxPaise: item.tax_paise,
      totalPaise: item.line_total_paise,
    };
  }

  async function revokeDealerSessions(dealerId: string): Promise<number> {
    const users = await repo.listDealerUsers(dealerId);
    const ids = users.map((u) => u.auth_user_id);
    if (ids.length === 0) return 0;
    await auth.revokeSessions(ids);
    const t = now().toISOString();
    for (const u of users) await repo.updateDealerUser(u.id, { sessions_revoked_before: t });
    return ids.length;
  }

  async function addTeamUser(dealer: DealerRow, email: string, role: "owner" | "buyer"): Promise<DealerUserRow> {
    const users = await repo.listDealerUsers(dealer.id);
    if (users.length >= MAX_TEAM) throw new DealerError("VALIDATION", `A dealer can have at most ${MAX_TEAM} users`);
    if (users.some((u) => u.email.toLowerCase() === email.toLowerCase())) throw new DealerError("CONFLICT", "That person already has access");
    const invited = await auth.inviteDealerUser(email, { dealerCode: dealer.dealer_code, displayName: dealer.display_name, portalSlug: dealer.portal_slug });
    const mapped = await repo.getDealerUserByAuthId(invited.authUserId);
    if (mapped) throw new DealerError("CONFLICT", "That email already belongs to a dealer account");
    return repo.insertDealerUser({ dealer_id: dealer.id, auth_user_id: invited.authUserId, email, role, status: "invited", invited_at: now().toISOString(), last_login_at: null, sessions_revoked_before: null, notifications_seen_before: null });
  }

  // ------------------------------------------------------------------------------------------
  // ADMIN actions
  // ------------------------------------------------------------------------------------------

  const adminCaps: Record<string, Capability> = {
    "dealers.list": "dealers.view",
    "dealers.get": "dealers.view",
    "dealers.create": "dealers.manage",
    "dealers.update": "dealers.manage",
    "dealers.branding": "dealers.manage",
    "dealers.setStatus": "dealers.manage",
    "dealers.bulkSuspend": "dealers.manage",
    "dealers.invite": "dealers.manage",
    "dealers.createTemporaryLogin": "dealers.manage",
    "dealers.addUser": "dealers.manage",
    "dealers.setUserStatus": "dealers.manage",
    "dealers.sendReset": "dealers.manage",
    "dealers.revokeSessions": "dealers.manage",
    "offers.list": "dealers.view",
    "offers.save": "dealers.manage",
    "offers.delete": "dealers.manage",
    "catalog.searchMaster": "pricing.manage",
    "catalog.get": "dealers.view",
    "catalog.assign": "pricing.manage",
    "catalog.unassign": "pricing.manage",
    "catalog.updateAccess": "pricing.manage",
    "prices.saveDraft": "pricing.manage",
    "prices.discardDraft": "pricing.manage",
    "prices.removeTier": "pricing.manage",
    "prices.applyToVariants": "pricing.manage",
    "prices.publish": "pricing.manage",
    "prices.history": "dealers.view",
    "prices.revert": "pricing.manage",
    "prices.bulkAdjust": "pricing.manage",
    "prices.copyFrom": "pricing.manage",
    "prices.importPreview": "pricing.manage",
    "prices.importCommit": "pricing.manage",
    "preview.catalog": "dealers.view",
    "orders.list": "orders.view",
    "orders.get": "orders.view",
    "orders.retrySync": "orders.manage",
    "orders.accept": "orders.manage",
    "orders.reject": "orders.manage",
    "orders.trackingUpdate": "orders.manage",
    "orders.reconcile": "orders.view",
    "orders.pendingCount": "orders.view",
    "audit.list": "dealers.view",
    "security.summary": "dealers.view",
    "portal.getMode": "dealers.view",
    "portal.setMode": "portal.manage",
    "roles.listManagers": "roles.manage",
    "roles.setGrant": "roles.manage",
  };

  const admin: Record<string, AdminHandler> = {
    "dealers.list": async (a, p) => {
      const { page, pageSize, offset } = pageParams(p, 25, 100);
      const status = optStr(p, "status", 20) as DealerStatus | null;
      const sortBy = optStr(p, "sortBy", 20);
      const sortDir = optStr(p, "sortDir", 4);
      // "Awaiting confirmation" filter: same meaning as the sidebar badge (status = quotation).
      // Scoped to this admin's own dealers first, then narrowed to those with a pending order.
      let onlyIds = scopeIds(a);
      if (optBool(p, "awaitingOrder")) {
        const pending = await repo.dealerIdsWithPendingOrders(onlyIds);
        onlyIds = onlyIds ? onlyIds.filter((id) => pending.has(id)) : [...pending];
      }
      const { rows, total } = await repo.listDealers({
        search: optStr(p, "search", 100) ?? undefined,
        status: status ?? undefined,
        offset,
        limit: pageSize,
        sortBy: sortBy === "name" || sortBy === "status" || sortBy === "code" || sortBy === "created" || sortBy === "updated" ? sortBy : undefined,
        sortDir: sortDir === "asc" || sortDir === "desc" ? sortDir : undefined,
        onlyIds,
      });
      const stats = await repo.dealerStats(rows.map((r) => r.id));
      const branding = await Promise.all(rows.map((r) => repo.getBranding(r.id)));
      return {
        page,
        pageSize,
        total,
        rows: rows.map((r, i) => ({
          id: r.id,
          dealerCode: r.dealer_code,
          displayName: r.display_name,
          legalName: r.legal_name,
          status: r.status,
          isPilot: r.is_pilot,
          logoPath: branding[i]?.logo_path ?? null,
          accentColor: branding[i]?.accent_color ?? null,
          ownerEmail: stats.get(r.id)?.ownerEmail ?? r.contact_email,
          assignedCount: stats.get(r.id)?.assignedCount ?? 0,
          lastOrderAt: stats.get(r.id)?.lastOrderAt ?? null,
          lastLoginAt: stats.get(r.id)?.lastLoginAt ?? null,
          pendingOrder: stats.get(r.id)?.pendingOrder ?? null,
          updatedAt: r.updated_at,
        })),
      };
    },

    "dealers.get": async (_a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      const [branding, users, access, rules, orderCounts, offers] = await Promise.all([
        repo.getBranding(dealer.id),
        repo.listDealerUsers(dealer.id),
        repo.listAccess(dealer.id),
        repo.listRules(dealer.id),
        repo.countOrdersByStatus(dealer.id),
        repo.listOffers(dealer.id),
      ]);
      const readiness = checkReadiness({ ownerEmail: dealer.contact_email, access, rules: rules.filter((r) => r.status === "active"), now: now() });
      return {
        dealer,
        terms: termsView(dealer),
        branding,
        users: users.map((u) => ({ id: u.id, email: u.email, role: u.role, status: u.status, invitedAt: u.invited_at, lastLoginAt: u.last_login_at })),
        offers,
        stats: { assigned: access.length, draftPrices: rules.filter((r) => r.status === "draft").length, activePrices: rules.filter((r) => r.status === "active").length, orders: orderCounts },
        readiness,
        ready: readiness.length === 0,
      };
    },

    "dealers.create": async (a, p) => {
      if (a.scope && !a.scope.all) throw new DealerError("FORBIDDEN", "You can only manage the dealers you were granted");
      const displayName = reqStr(p, "displayName", 120, "Display name");
      const email = reqEmail(p, "contactEmail", "Owner email");
      const terms = parseTerms(p);
      const base: DealerRow["shipping_policy"] = terms.shipping_policy ?? "as_agreed";
      assertTermsConsistent({ shipping_policy: base, flat_shipping_paise: terms.flat_shipping_paise ?? 0 });
      const dealer = await repo.insertDealer({
        dealer_code: genDealerCode(displayName),
        legal_name: reqStr(p, "legalName", 200, "Legal business name"),
        display_name: displayName,
        contact_name: optStr(p, "contactName", 120),
        contact_email: email,
        contact_phone: optPhone(p, "contactPhone"),
        gstin: optGstin(p, "gstin"),
        billing_address: parseAddress(p.billingAddress, false, "Billing address"),
        shipping_address: parseAddress(p.shippingAddress, false, "Shipping address"),
        currency: "INR",
        status: "draft",
        linked_odoo_partner_id: null,
        purchase_method: terms.purchase_method ?? "request_order",
        shipping_policy: base,
        flat_shipping_paise: terms.flat_shipping_paise ?? 0,
        payment_terms: terms.payment_terms ?? null,
        credit_limit_paise: terms.credit_limit_paise ?? null,
        is_pilot: terms.is_pilot ?? false,
        portal_slug: "portalSlug" in p ? parsePortalSlug(p.portalSlug) : null,
        // Only filled-in values are written, so creating a dealer never depends on these optional columns.
        ...Object.fromEntries(Object.entries(parseSupport(p)).filter(([, value]) => value !== null)),
        created_by: a.id,
      });
      await repo.upsertBranding(dealer.id, { accent_color: reqAccent(p, "accentColor") ?? "#10148F" });
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "dealer.created", entity: "dealer", entityId: dealer.id, newValue: { code: dealer.dealer_code, displayName }, requestId: a.requestId });
      return { dealer };
    },

    "dealers.update": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      const expected = optStr(p, "expectedUpdatedAt", 40);
      if (expected && expected !== dealer.updated_at) throw new DealerError("CONFLICT", "This dealer was changed by someone else — reload and try again");
      const patch: Partial<DealerRow> = {};
      if ("legalName" in p) patch.legal_name = reqStr(p, "legalName", 200, "Legal business name");
      if ("displayName" in p) patch.display_name = reqStr(p, "displayName", 120, "Display name");
      if ("contactName" in p) patch.contact_name = optStr(p, "contactName", 120);
      if ("contactEmail" in p) patch.contact_email = reqEmail(p, "contactEmail", "Owner email");
      if ("contactPhone" in p) patch.contact_phone = optPhone(p, "contactPhone");
      if ("gstin" in p) patch.gstin = optGstin(p, "gstin");
      if ("billingAddress" in p) patch.billing_address = parseAddress(p.billingAddress, false, "Billing address");
      if ("shippingAddress" in p) patch.shipping_address = parseAddress(p.shippingAddress, false, "Shipping address");
      Object.assign(patch, parseTerms(p), parseSupport(p));
      if ("portalSlug" in p) {
        patch.portal_slug = parsePortalSlug(p.portalSlug);
        if (patch.portal_slug && patch.portal_slug !== dealer.portal_slug) {
          const taken = await repo.getDealerBySlug(patch.portal_slug);
          if (taken && taken.id !== dealer.id) throw new DealerError("CONFLICT", "That portal address is already taken");
        }
      }
      assertTermsConsistent({ shipping_policy: patch.shipping_policy ?? dealer.shipping_policy, flat_shipping_paise: patch.flat_shipping_paise ?? dealer.flat_shipping_paise });
      const updated = await repo.updateDealer(dealer.id, patch);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "dealer.updated", entity: "dealer", entityId: dealer.id, oldValue: pick(dealer, Object.keys(patch)), newValue: pick(updated, Object.keys(patch)), requestId: a.requestId });
      return { dealer: updated, terms: termsView(updated) };
    },

    "dealers.branding": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      const before = await repo.getBranding(dealer.id);
      const patch: Record<string, unknown> = {};
      const logo = optMediaPath(p, "logoPath");
      if (logo !== undefined) patch.logo_path = logo;
      const cover = optMediaPath(p, "coverPath");
      if (cover !== undefined) patch.cover_path = cover;
      const accent = reqAccent(p, "accentColor");
      if (accent) patch.accent_color = accent;
      if ("tagline" in p) patch.tagline = optStr(p, "tagline", 140, "Tagline");
      if ("welcomeText" in p) patch.welcome_text = optStr(p, "welcomeText", 400, "Welcome message");
      const showPublic = optBool(p, "showPublicPrice");
      if (showPublic !== undefined) patch.show_public_price = showPublic;
      const branding = await repo.upsertBranding(dealer.id, patch);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "branding.updated", entity: "branding", entityId: dealer.id, oldValue: before ? pick(before, Object.keys(patch)) : null, newValue: patch, requestId: a.requestId });
      return { branding };
    },

    "dealers.setStatus": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      const to = reqStr(p, "status", 20) as DealerStatus;
      if (!(to in ALLOWED_TRANSITIONS)) throw new DealerError("VALIDATION", "Unknown status");
      if (to === "invited") throw new DealerError("VALIDATION", "Use “Activate & send invite” to invite a dealer");
      let target: DealerStatus = to;
      if (dealer.status === "suspended" && to === "active") {
        // Re-activating never skips onboarding: a dealer who never signed in goes back to "invited".
        const users = await repo.listDealerUsers(dealer.id);
        target = users.some((u) => u.status === "active") ? "active" : "invited";
      } else assertTransition(dealer.status, to);
      const updated = await repo.updateDealer(dealer.id, { status: target });
      // Suspension/archival also ends every live session, so reactivation always needs a fresh sign-in.
      if (target === "suspended" || target === "archived") await revokeDealerSessions(dealer.id);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: `dealer.${target === "suspended" ? "suspended" : target === "archived" ? "archived" : "reactivated"}`, entity: "dealer", entityId: dealer.id, oldValue: { status: dealer.status }, newValue: { status: target }, requestId: a.requestId });
      return { dealer: updated };
    },

    "dealers.bulkSuspend": async (a, p) => {
      if (optBool(p, "confirm") !== true) throw new DealerError("VALIDATION", "Bulk suspend must be explicitly confirmed");
      const ids = Array.isArray(p.ids) ? p.ids.map(String).slice(0, 100) : [];
      if (ids.length === 0) throw new DealerError("VALIDATION", "Select at least one dealer");
      let suspended = 0;
      const skipped: string[] = [];
      for (const id of ids) {
        const dealer = await repo.getDealer(id);
        if (!dealer || !inScope(a, id) || !ALLOWED_TRANSITIONS[dealer.status].includes("suspended")) {
          skipped.push(id);
          continue;
        }
        await repo.updateDealer(id, { status: "suspended" });
        await revokeDealerSessions(id);
        await audit({ dealerId: id, actorType: "admin", actorId: a.id, event: "dealer.suspended", entity: "dealer", entityId: id, oldValue: { status: dealer.status }, newValue: { status: "suspended", bulk: true }, requestId: a.requestId });
        suspended++;
      }
      return { suspended, skipped };
    },

    "dealers.invite": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      if (dealer.status !== "draft" && dealer.status !== "invited" && dealer.status !== "suspended") {
        throw new DealerError("CONFLICT", dealer.status === "active" ? "This dealer is already active — use password reset instead" : `A ${dealer.status} dealer cannot be invited`);
      }
      if (dealer.status === "suspended") throw new DealerError("CONFLICT", "Reactivate the dealer before sending an invite");
      const [access, rules] = await Promise.all([repo.listAccess(dealer.id), repo.listRules(dealer.id, { statuses: ["active"] })]);
      const issues = checkReadiness({ ownerEmail: dealer.contact_email, access, rules, now: now() });
      if (issues.length > 0) throw new DealerError("NOT_READY", "This dealer isn't ready to activate yet", { issues });

      const invited = await auth.inviteDealerUser(dealer.contact_email, { dealerCode: dealer.dealer_code, displayName: dealer.display_name, portalSlug: dealer.portal_slug });
      const existingMapping = await repo.getDealerUserByAuthId(invited.authUserId);
      if (existingMapping && existingMapping.dealer_id !== dealer.id) throw new DealerError("CONFLICT", "That email already belongs to another dealer account");
      if (!existingMapping) {
        await repo.insertDealerUser({ dealer_id: dealer.id, auth_user_id: invited.authUserId, email: dealer.contact_email, role: "owner", status: "invited", invited_at: now().toISOString(), last_login_at: null, sessions_revoked_before: null, notifications_seen_before: null });
      }
      const updated = dealer.status === "draft" ? await repo.updateDealer(dealer.id, { status: "invited" }) : dealer;
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "invite.sent", entity: "dealer_user", entityId: invited.authUserId, newValue: { email: dealer.contact_email, existingAccount: invited.existing }, requestId: a.requestId });
      return { dealer: updated, existingAccount: invited.existing };
    },

    // Spec 3.1 step 7 alternative: the SYSTEM generates a temporary password, shown once to the admin, never
    // stored or logged, and the dealer must change it at first sign-in. No email is sent.
    "dealers.createTemporaryLogin": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      if (dealer.status !== "draft" && dealer.status !== "invited") throw new DealerError("CONFLICT", `A temporary login can only be created for a draft or invited dealer (this one is ${dealer.status})`);
      const [access, rules] = await Promise.all([repo.listAccess(dealer.id), repo.listRules(dealer.id, { statuses: ["active"] })]);
      const issues = checkReadiness({ ownerEmail: dealer.contact_email, access, rules, now: now() });
      if (issues.length > 0) throw new DealerError("NOT_READY", "This dealer isn't ready to activate yet", { issues });
      const existingOwner = (await repo.listDealerUsers(dealer.id)).find((u) => u.role === "owner");
      if (existingOwner) throw new DealerError("CONFLICT", "This dealer already has an owner login. Use a password-reset link instead.");
      const created = await auth.createTemporaryLogin(dealer.contact_email, { dealerCode: dealer.dealer_code, displayName: dealer.display_name });
      await repo.insertDealerUser({ dealer_id: dealer.id, auth_user_id: created.authUserId, email: dealer.contact_email, role: "owner", status: "invited", invited_at: now().toISOString(), last_login_at: null, sessions_revoked_before: null, notifications_seen_before: null });
      const updated = dealer.status === "draft" ? await repo.updateDealer(dealer.id, { status: "invited" }) : dealer;
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "temp_login.created", entity: "dealer_user", entityId: created.authUserId, newValue: { email: dealer.contact_email }, requestId: a.requestId });
      return { dealer: updated, email: dealer.contact_email, temporaryPassword: created.password, mustChangeAtFirstSignIn: true };
    },

    "dealers.addUser": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      if (dealer.status !== "invited" && dealer.status !== "active") throw new DealerError("CONFLICT", "Invite the dealer's owner first — team members can be added once the dealer is invited or active");
      const email = reqEmail(p, "email");
      const role = optStr(p, "role", 10) === "owner" ? "owner" : "buyer";
      const user = await addTeamUser(dealer, email, role);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "team.user_added", entity: "dealer_user", entityId: user.auth_user_id, newValue: { email, role }, requestId: a.requestId });
      return { user: { id: user.id, email: user.email, role: user.role, status: user.status } };
    },

    "dealers.setUserStatus": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      const userId = reqUuid(p, "userId", "User");
      const to = reqStr(p, "status", 10);
      if (to !== "disabled" && to !== "active") throw new DealerError("VALIDATION", "Status must be disabled or active");
      const users = await repo.listDealerUsers(dealer.id);
      const user = users.find((u) => u.id === userId);
      if (!user) throw new DealerError("NOT_FOUND", "User not found");
      if (to === "disabled" && user.role === "owner" && !users.some((u) => u.id !== user.id && u.role === "owner" && u.status !== "disabled")) throw new DealerError("CONFLICT", "You can't disable the only owner of a dealer");
      const updated = await repo.updateDealerUser(user.id, { status: to === "disabled" ? "disabled" : user.last_login_at ? "active" : "invited" });
      if (to === "disabled") {
        await auth.revokeSessions([user.auth_user_id]);
        await repo.updateDealerUser(user.id, { sessions_revoked_before: now().toISOString() });
      }
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: to === "disabled" ? "team.user_disabled" : "team.user_enabled", entity: "dealer_user", entityId: user.auth_user_id, requestId: a.requestId });
      return { user: { id: updated.id, status: updated.status } };
    },

    "dealers.sendReset": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      const user = (await repo.listDealerUsers(dealer.id)).find((u) => u.id === reqUuid(p, "userId", "User"));
      if (!user) throw new DealerError("NOT_FOUND", "User not found");
      if (user.status === "disabled") throw new DealerError("CONFLICT", "Enable this user before sending a reset");
      await auth.sendPasswordReset(user.email, dealer.portal_slug);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "auth.reset_sent", entity: "dealer_user", entityId: user.auth_user_id, newValue: { email: user.email }, requestId: a.requestId });
      return { sent: true };
    },

    "dealers.revokeSessions": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "id"));
      const count = await revokeDealerSessions(dealer.id);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "auth.sessions_revoked", entity: "dealer", entityId: dealer.id, newValue: { users: count }, requestId: a.requestId });
      return { revoked: count };
    },

    "offers.list": async (_a, p) => ({ offers: await repo.listOffers((await mustDealer(reqUuid(p, "dealerId"))).id) }),

    "offers.save": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const startsAt = optStr(p, "startsAt", 40);
      const endsAt = optStr(p, "endsAt", 40);
      if ((startsAt && Number.isNaN(Date.parse(startsAt))) || (endsAt && Number.isNaN(Date.parse(endsAt)))) throw new DealerError("VALIDATION", "Offer dates are not valid");
      if (startsAt && endsAt && Date.parse(endsAt) <= Date.parse(startsAt)) throw new DealerError("VALIDATION", "Offer end must be after its start");
      const offer = await repo.insertOffer({ dealer_id: dealer.id, title: reqStr(p, "title", 120, "Title"), body: optStr(p, "body", 600, "Details"), starts_at: startsAt ? new Date(startsAt).toISOString() : null, ends_at: endsAt ? new Date(endsAt).toISOString() : null, is_active: optBool(p, "isActive") ?? true, created_by: a.id });
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "offer.created", entity: "offer", entityId: offer.id, newValue: { title: offer.title }, requestId: a.requestId });
      return { offer };
    },

    "offers.delete": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const id = reqUuid(p, "offerId", "Offer");
      await repo.deleteOffer(dealer.id, id);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "offer.deleted", entity: "offer", entityId: id, requestId: a.requestId });
      return { ok: true };
    },

    "catalog.searchMaster": async (_a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const { page, pageSize, offset } = pageParams(p, 20, 50);
      const access = await repo.listAccess(dealer.id);
      const assigned = new Set(access.map((x) => x.odoo_variant_id));
      // "Unassigned" view (spec §5.4 filter): products with no variant assigned to this dealer yet.
      const exclude = optBool(p, "unassignedOnly") ? [...new Set(access.map((x) => x.odoo_template_id))] : undefined;
      const res = await wrapOdoo(() => odoo.searchProducts({ text: optStr(p, "q", 100) ?? undefined, excludeTemplateIds: exclude, offset, limit: pageSize }));
      return {
        page,
        pageSize,
        total: res.total,
        totalPages: Math.max(1, Math.ceil(res.total / pageSize)),
        items: res.items.map((prod) => ({
          templateId: prod.templateId,
          name: prod.name,
          sku: prod.sku,
          imageUrl: prod.imageUrl,
          variants: prod.variants.map((v) => ({ variantId: v.variantId, sku: v.sku, name: v.name, attributes: v.attributes, publicPricePaise: v.publicPricePaise, purchasable: v.purchasable, assigned: assigned.has(v.variantId) })),
        })),
      };
    },

    "catalog.get": async (_a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const { page, pageSize, offset } = pageParams(p, 50, 200);
      const filter = optStr(p, "filter", 20) ?? "all";
      const q = (optStr(p, "q", 100) ?? "").toLowerCase();
      const [access, rules] = await Promise.all([repo.listAccess(dealer.id), repo.listRules(dealer.id)]);
      const t = now();
      const rows = access
        .filter((a) => !q || a.product_name.toLowerCase().includes(q) || (a.sku ?? "").toLowerCase().includes(q))
        .map((a) => {
          const active = resolveActiveRule(rules, a.odoo_variant_id, t, a.minimum_quantity);
          const drafts = rules.filter((r) => r.status === "draft" && r.odoo_variant_id === a.odoo_variant_id).sort((x, y) => (x.min_quantity ?? 1) - (y.min_quantity ?? 1));
          const draft = drafts.find((d) => (d.min_quantity ?? 1) === (active?.min_quantity ?? 1)) ?? drafts[0] ?? null;
          const expiring = !!active && !!active.ends_at && Date.parse(active.ends_at) - t.getTime() < EXPIRING_SOON_MS;
          const state = !active ? (draft ? "draft_only" : "missing_price") : expiring ? "expiring" : draft ? "draft_pending" : "ok";
          const tiers = [...activeTiers(rules, a.odoo_variant_id, t), ...drafts].map((r) => priceView(r)!).filter((r) => r.minQty > 1 || r.status === "draft" || activeTiers(rules, a.odoo_variant_id, t).length > 1);
          return {
            variantId: a.odoo_variant_id,
            templateId: a.odoo_template_id,
            sku: a.sku,
            name: a.product_name,
            isVisible: a.is_visible,
            isOrderable: a.is_orderable,
            minQty: a.minimum_quantity,
            qtyMultiple: a.quantity_multiple,
            featuredRank: a.featured_rank,
            activePrice: priceView(active),
            draftPrice: priceView(draft),
            tiers,
            state,
          };
        })
        .filter((r) => filter === "all" || filter === "assigned" || (filter === "missing_price" && (r.state === "missing_price" || r.state === "draft_only")) || (filter === "expiring" && r.state === "expiring") || (filter === "drafts" && (!!r.draftPrice || r.tiers.some((x) => x.status === "draft"))))
        .sort((x, y) => x.name.localeCompare(y.name));
      const slice = rows.slice(offset, offset + pageSize);
      // Public reference price is live Odoo data — fetched for the visible page only, best-effort.
      let infos = new Map<number, OdooVariantInfo>();
      try {
        infos = slice.length ? await odoo.getVariantInfo(slice.map((r) => r.variantId)) : infos;
      } catch {
        /* admin grid stays usable when Odoo is slow */
      }
      return {
        page,
        pageSize,
        total: rows.length,
        totalPages: Math.max(1, Math.ceil(rows.length / pageSize)),
        rows: slice.map((r) => ({ ...r, publicPricePaise: infos.get(r.variantId)?.publicPricePaise ?? null, availableInOdoo: infos.has(r.variantId) ? infos.get(r.variantId)!.purchasable : null })),
      };
    },

    "catalog.assign": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const variantIds = intArray(p, "variantIds", 200, "Products");
      const infos = await variantInfoOrThrow(variantIds);
      const missing = variantIds.filter((id) => !infos.has(id));
      if (missing.length) throw new DealerError("VALIDATION", `${missing.length} selected product${missing.length === 1 ? " is" : "s are"} not in the Odoo catalogue`, { variantIds: missing });
      const existing = new Set((await repo.listAccess(dealer.id)).map((x) => x.odoo_variant_id));
      const fresh = variantIds.filter((id) => !existing.has(id));
      if (fresh.length === 0) return { assigned: 0 };
      await repo.upsertAccess(
        fresh.map((id) => {
          const info = infos.get(id)!;
          return { dealer_id: dealer.id, odoo_template_id: info.templateId, odoo_variant_id: id, sku: info.sku, product_name: info.name, is_visible: true, is_orderable: true, minimum_quantity: 1, quantity_multiple: 1, featured_rank: null, updated_by: a.id };
        })
      );
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "access.assigned", entity: "product_access", newValue: { variantIds: fresh }, requestId: a.requestId });
      return { assigned: fresh.length };
    },

    "catalog.unassign": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const variantIds = intArray(p, "variantIds", 500, "Products");
      const before = (await repo.listAccess(dealer.id)).filter((x) => variantIds.includes(x.odoo_variant_id));
      await repo.deleteAccess(dealer.id, variantIds);
      await repo.deleteDraftRules(dealer.id, (await repo.listRules(dealer.id, { statuses: ["draft"], variantIds })).map((r) => r.id));
      // Cart lines for a variant that is no longer assigned are dropped immediately (fail closed).
      for (const id of variantIds) await repo.deleteCartItem(dealer.id, id);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "access.unassigned", entity: "product_access", oldValue: before.map(snapshotAccess), requestId: a.requestId });
      return { removed: before.length };
    },

    "catalog.updateAccess": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const variantId = reqInt(p, "variantId");
      const row = (await repo.listAccess(dealer.id)).find((x) => x.odoo_variant_id === variantId);
      if (!row) throw new DealerError("NOT_FOUND", "That product isn't assigned to this dealer");
      const next = {
        ...row,
        is_visible: optBool(p, "isVisible") ?? row.is_visible,
        is_orderable: optBool(p, "isOrderable") ?? row.is_orderable,
        minimum_quantity: optInt(p, "minQty", 1, 100_000) ?? row.minimum_quantity,
        quantity_multiple: optInt(p, "qtyMultiple", 1, 100_000) ?? row.quantity_multiple,
        featured_rank: "featuredRank" in p ? optInt(p, "featuredRank", 1, 1000) : row.featured_rank,
        updated_by: a.id,
      };
      const { id: _id, updated_at: _u, ...rest } = next;
      await repo.upsertAccess([rest]);
      if (!next.is_visible) await repo.deleteCartItem(dealer.id, variantId);
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "access.updated", entity: "product_access", entityId: String(variantId), oldValue: snapshotAccess(row), newValue: snapshotAccess(next), requestId: a.requestId });
      return { ok: true };
    },

    "prices.saveDraft": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const variantId = reqInt(p, "variantId");
      const input = {
        pricePaise: reqInt(p, "pricePaise", 1, 1_000_000_000_000, "Price"),
        taxBasis: reqStr(p, "taxBasis", 12) as "exclusive" | "inclusive",
        startsAt: optStr(p, "startsAt", 40),
        endsAt: optStr(p, "endsAt", 40),
        note: optStr(p, "note", 500),
        minQuantity: optInt(p, "minQuantity", 1, 100_000, "Tier quantity") ?? 1,
      };
      validatePriceInput(input);
      return saveDraft(dealer.id, variantId, input, a);
    },

    "prices.discardDraft": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const variantIds = intArray(p, "variantIds", 500, "Products");
      const drafts = await repo.listRules(dealer.id, { statuses: ["draft"], variantIds });
      await repo.deleteDraftRules(dealer.id, drafts.map((d) => d.id));
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "price.draft_discarded", entity: "price_rule", oldValue: drafts.map((d) => ({ variantId: d.odoo_variant_id, pricePaise: d.unit_price_paise })), requestId: a.requestId });
      return { discarded: drafts.length };
    },

    "prices.removeTier": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const ruleId = reqUuid(p, "ruleId", "Price");
      const rule = (await repo.listRules(dealer.id)).find((r) => r.id === ruleId);
      if (!rule) throw new DealerError("NOT_FOUND", "That price doesn't exist");
      if (rule.status === "draft") await repo.deleteDraftRules(dealer.id, [rule.id]);
      else if (rule.status === "active") await repo.applyPricePlan(dealer.id, { at: now().toISOString(), expireIds: [rule.id], activate: [] });
      else throw new DealerError("CONFLICT", "That price has already ended");
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "price.tier_removed", entity: "price_rule", entityId: rule.id, oldValue: { variantId: rule.odoo_variant_id, minQty: rule.min_quantity, pricePaise: rule.unit_price_paise, status: rule.status }, requestId: a.requestId });
      return { ok: true };
    },

    "prices.applyToVariants": async (a, p) => {
      // Spec §7 "product-level price covering variants": copy one variant's price to every other
      // assigned variant of the same product, as drafts (so it stays reviewable and audited).
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const variantId = reqInt(p, "variantId");
      const tier = optInt(p, "minQuantity", 1, 100_000) ?? 1;
      const [access, rules] = await Promise.all([repo.listAccess(dealer.id), repo.listRules(dealer.id)]);
      const source = access.find((x) => x.odoo_variant_id === variantId);
      if (!source) throw new DealerError("NOT_FOUND", "That product isn't assigned to this dealer");
      const rule = rules.find((r) => r.status === "draft" && r.odoo_variant_id === variantId && r.min_quantity === tier) ?? activeTiers(rules, variantId, now()).find((r) => r.min_quantity === tier);
      if (!rule) throw new DealerError("VALIDATION", "Set a price on this variant first");
      let drafted = 0;
      for (const sibling of access.filter((x) => x.odoo_template_id === source.odoo_template_id && x.odoo_variant_id !== variantId)) {
        await saveDraft(dealer.id, sibling.odoo_variant_id, { pricePaise: rule.unit_price_paise, taxBasis: rule.tax_basis, startsAt: rule.starts_at, endsAt: rule.ends_at, note: `Same as variant ${variantId}`, minQuantity: tier }, a, true);
        drafted++;
      }
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "price.applied_to_variants", entity: "price_rule", newValue: { fromVariantId: variantId, drafted }, requestId: a.requestId });
      return { drafted };
    },

    "prices.publish": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const only = Array.isArray(p.variantIds) ? intArray(p, "variantIds", 500, "Products") : undefined;
      return publish(dealer.id, only, a, "price.published");
    },

    "prices.history": async (_a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const variantId = optInt(p, "variantId");
      const rules = await repo.listRules(dealer.id, variantId ? { variantIds: [variantId] } : undefined);
      return { rules: rules.sort((x, y) => y.created_at.localeCompare(x.created_at)).slice(0, 200).map((r) => ({ id: r.id, variantId: r.odoo_variant_id, minQty: r.min_quantity ?? 1, status: r.status, pricePaise: r.unit_price_paise, taxBasis: r.tax_basis, startsAt: r.starts_at, endsAt: r.ends_at, note: r.deal_note, version: r.version, createdAt: r.created_at })) };
    },

    "prices.revert": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const ruleId = reqUuid(p, "ruleId");
      const old = (await repo.listRules(dealer.id)).find((r) => r.id === ruleId);
      if (!old) throw new DealerError("NOT_FOUND", "That price record doesn't exist");
      if (old.status === "draft") throw new DealerError("VALIDATION", "Only published prices can be restored");
      const access = (await repo.listAccess(dealer.id)).find((x) => x.odoo_variant_id === old.odoo_variant_id);
      if (!access) throw new DealerError("VALIDATION", "That product is no longer assigned to this dealer");
      // A revert is a NEW price effective now (history stays immutable), audited as its own event.
      await saveDraft(dealer.id, old.odoo_variant_id, { pricePaise: old.unit_price_paise, taxBasis: old.tax_basis, startsAt: null, endsAt: null, note: `Restored from ${old.created_at.slice(0, 10)}`, minQuantity: old.min_quantity ?? 1 }, a);
      return publish(dealer.id, [old.odoo_variant_id], a, "price.reverted");
    },

    "prices.bulkAdjust": async (a, p) => {
      if (optBool(p, "confirm") !== true) throw new DealerError("VALIDATION", "A bulk price change must be explicitly confirmed");
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const variantIds = intArray(p, "variantIds", 500, "Products");
      const percent = Number(p.percent);
      const rules = await repo.listRules(dealer.id, { statuses: ["active"], variantIds });
      const t = now();
      let drafted = 0;
      const skipped: number[] = [];
      for (const id of variantIds) {
        const tiers = activeTiers(rules, id, t);
        if (tiers.length === 0) {
          skipped.push(id);
          continue;
        }
        for (const tier of tiers) {
          await saveDraft(dealer.id, id, { pricePaise: adjustPaiseByPercent(tier.unit_price_paise, percent), taxBasis: tier.tax_basis, startsAt: null, endsAt: null, note: `Bulk ${percent > 0 ? "+" : ""}${percent}%`, minQuantity: tier.min_quantity ?? 1 }, a, true);
        }
        drafted++;
      }
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "price.bulk_adjusted", entity: "price_rule", newValue: { percent, drafted, skipped: skipped.length }, requestId: a.requestId });
      return { drafted, skipped };
    },

    "prices.copyFrom": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const source = await mustDealer(reqUuid(p, "fromDealerId", "Source dealer"));
      if (source.id === dealer.id) throw new DealerError("VALIDATION", "Choose a different dealer to copy from");
      if (!inScope(a, source.id)) throw new DealerError("NOT_FOUND", "Dealer not found");
      const withPrices = optBool(p, "withPrices") ?? true;
      const [srcAccess, srcRules, mine] = await Promise.all([repo.listAccess(source.id), repo.listRules(source.id, { statuses: ["active"] }), repo.listAccess(dealer.id)]);
      const have = new Set(mine.map((x) => x.odoo_variant_id));
      const fresh = srcAccess.filter((x) => !have.has(x.odoo_variant_id));
      if (fresh.length) {
        await repo.upsertAccess(fresh.map((x) => ({ dealer_id: dealer.id, odoo_template_id: x.odoo_template_id, odoo_variant_id: x.odoo_variant_id, sku: x.sku, product_name: x.product_name, is_visible: x.is_visible, is_orderable: x.is_orderable, minimum_quantity: x.minimum_quantity, quantity_multiple: x.quantity_multiple, featured_rank: x.featured_rank, updated_by: a.id })));
      }
      let drafted = 0;
      if (withPrices) {
        const t = now();
        for (const x of fresh) {
          const tiers = activeTiers(srcRules, x.odoo_variant_id, t);
          for (const rule of tiers) {
            await saveDraft(dealer.id, x.odoo_variant_id, { pricePaise: rule.unit_price_paise, taxBasis: rule.tax_basis, startsAt: null, endsAt: null, note: `Copied from ${source.dealer_code}`, minQuantity: rule.min_quantity ?? 1 }, a, true);
          }
          if (tiers.length) drafted++;
        }
      }
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "catalog.copied", entity: "dealer", entityId: source.id, newValue: { assigned: fresh.length, drafted, withPrices }, requestId: a.requestId });
      return { assigned: fresh.length, drafted };
    },

    "prices.importPreview": async (_a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      return resolveImport(dealer.id, reqStr(p, "csv", 1_000_000, "CSV"));
    },

    "prices.importCommit": async (a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const skipInvalid = optBool(p, "skipInvalid") === true;
      const preview = await resolveImport(dealer.id, reqStr(p, "csv", 1_000_000, "CSV"));
      if (preview.fatal) throw new DealerError("VALIDATION", preview.fatal);
      const bad = preview.rows.filter((r) => r.status === "error");
      if (bad.length > 0 && !skipInvalid) throw new DealerError("VALIDATION", `${bad.length} row${bad.length === 1 ? " has" : "s have"} errors — fix the file or choose to skip invalid rows`, { errorRows: bad.map((r) => r.line) });
      const good = preview.rows.filter((r) => r.status === "ok" && r.variantId !== null);
      const existing = new Set((await repo.listAccess(dealer.id)).map((x) => x.odoo_variant_id));
      const infos = await variantInfoOrThrow(good.map((r) => r.variantId!));
      const toAssign = good.filter((r) => !existing.has(r.variantId!));
      if (toAssign.length) {
        await repo.upsertAccess(
          toAssign.map((r) => {
            const info = infos.get(r.variantId!)!;
            return { dealer_id: dealer.id, odoo_template_id: info.templateId, odoo_variant_id: r.variantId!, sku: info.sku, product_name: info.name, is_visible: true, is_orderable: true, minimum_quantity: r.minQty ?? 1, quantity_multiple: r.qtyMultiple ?? 1, featured_rank: null, updated_by: a.id };
          })
        );
      }
      for (const r of good.filter((x) => existing.has(x.variantId!) && (x.minQty || x.qtyMultiple))) {
        const row = (await repo.listAccess(dealer.id)).find((x) => x.odoo_variant_id === r.variantId)!;
        const { id: _i, updated_at: _u, ...rest } = row;
        await repo.upsertAccess([{ ...rest, minimum_quantity: r.minQty ?? row.minimum_quantity, quantity_multiple: r.qtyMultiple ?? row.quantity_multiple, updated_by: a.id }]);
      }
      let drafted = 0;
      for (const r of good) {
        if (r.action === "unchanged") continue;
        await saveDraft(dealer.id, r.variantId!, { pricePaise: r.newPricePaise!, taxBasis: r.taxBasis!, startsAt: r.startsAt, endsAt: r.endsAt, note: r.note ?? "CSV import", minQuantity: r.tierQty }, a, true);
        drafted++;
      }
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "price.imported", entity: "price_rule", newValue: { rows: good.length, drafted, assigned: toAssign.length, skipped: bad.length }, requestId: a.requestId });
      return { drafted, assigned: toAssign.length, skipped: bad.length };
    },

    "preview.catalog": async (_a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const { page, pageSize } = pageParams(p, 12, 48);
      const branding = await repo.getBranding(dealer.id);
      const catalog = await buildCatalog(dealer, { q: optStr(p, "q", 100), page, pageSize, includeDrafts: true });
      // Read-only by construction: this action has no cart/order counterpart, and the dealer-facing
      // API is the only way to place an order — and it needs a real dealer session.
      return { preview: true, dealer: { displayName: dealer.display_name, legalName: dealer.legal_name }, branding, catalog };
    },

    "orders.list": async (a, p) => {
      const { page, pageSize, offset } = pageParams(p, 25, 100);
      const dealerId = p.dealerId ? reqUuid(p, "dealerId") : undefined;
      if (dealerId && !inScope(a, dealerId)) throw new DealerError("NOT_FOUND", "Dealer not found");
      const status = optStr(p, "status", 20) as OrderStatus | null;
      // Pending-sync retries still run on every list read (preserving the "no separate worker
      // needed" design) but no longer block the HTTP response on the live Edge Function runtime
      // (perf pass) — `background()` hands the retry to EdgeRuntime.waitUntil there, so the
      // response goes out as soon as `listOrders` resolves and a retried order's new status shows
      // up on the NEXT read, matching how a real background worker would behave. In environments
      // without EdgeRuntime (tests), `background()` still awaits inline, so behavior is unchanged.
      await background(retryDue(dealerId ? [dealerId] : scopeIds(a)));
      const { rows, total } = await repo.listOrders({ dealerId, dealerIds: dealerId ? undefined : scopeIds(a), status: status ?? undefined, offset, limit: pageSize });
      const dealers = new Map<string, DealerRow | null>();
      for (const r of rows) if (!dealers.has(r.dealer_id)) dealers.set(r.dealer_id, await repo.getDealer(r.dealer_id));
      return { page, pageSize, total, rows: rows.map((r) => ({ ...orderView(r), dealerId: r.dealer_id, dealerName: dealers.get(r.dealer_id)?.display_name ?? "—", dealerCode: dealers.get(r.dealer_id)?.dealer_code ?? null, lastSyncError: r.last_sync_error, retryCount: r.retry_count })) };
    },

    "orders.get": async (a, p) => {
      const order = await repo.getOrder(reqUuid(p, "id"));
      if (!order || !inScope(a, order.dealer_id)) throw new DealerError("NOT_FOUND", "Order not found");
      const refreshed = await refreshOrderStatus(order.dealer_id, order);
      const [items, dealer, deliveries, timeline] = await Promise.all([repo.listOrderItems(order.id), repo.getDealer(order.dealer_id), fetchDeliveries(refreshed), orderTimeline(order.id, order.dealer_id, false)]);
      return { order: { ...orderView(refreshed), dealerId: order.dealer_id, dealerName: dealer?.display_name ?? "—", lastSyncError: refreshed.last_sync_error, retryCount: refreshed.retry_count }, deliveries, milestone: orderMilestone(refreshed, deliveries), items: items.map(itemView), timeline };
    },

    "orders.retrySync": async (a, p) => {
      const order = await repo.getOrder(reqUuid(p, "id"));
      if (!order || !inScope(a, order.dealer_id)) throw new DealerError("NOT_FOUND", "Order not found");
      if (order.status !== "pending_sync") throw new DealerError("CONFLICT", "Only an order waiting for Odoo can be retried");
      const [dealer, items] = await Promise.all([mustDealer(order.dealer_id), repo.listOrderItems(order.id)]);
      const updated = await syncOrderToOdoo(dealer, order, items, { type: "admin", id: a.id });
      return { order: orderView(updated), synced: updated.status !== "pending_sync" };
    },

    // Accept/reject a draft quotation (spec §9 "confirm or cancel the linked Odoo quotation"). Both
    // actions: (1) re-check the order is STILL a quotation against Odoo's live state (never trust a
    // stale admin screen), (2) call the one Odoo write this needs, (3) only then write the portal
    // status — derived from what Odoo actually reports back, never assumed. If the Odoo call throws,
    // nothing is written and the order stays exactly as it was. The final write is an atomic
    // conditional update (WHERE status = 'quotation'): a second accept/reject racing the first gets a
    // clean CONFLICT instead of silently double-applying. The one residual race this doesn't close —
    // two concurrent admin actions on the SAME order, one confirming and one cancelling, each passing
    // their pre-check before either writes — is the same class of drift "Odoo reconciliation"
    // (orders.reconcile) already exists to catch; see Documentations MD/dealer-portal.md.
    "orders.accept": async (a, p) => {
      const order = await repo.getOrder(reqUuid(p, "id"));
      if (!order || !inScope(a, order.dealer_id)) throw new DealerError("NOT_FOUND", "Order not found");
      if (!order.odoo_sale_order_id) throw new DealerError("CONFLICT", "This order hasn't synced to Odoo yet — retry the sync first");
      const dealer = await mustDealer(order.dealer_id);
      const fresh = await refreshOrderStatus(order.dealer_id, order);
      if (fresh.status !== "quotation") {
        throw new DealerError("CONFLICT", fresh.status === "confirmed" ? "This order is already confirmed" : `An order that is ${fresh.status} can't be accepted`);
      }
      let result: { state: string; amountTotalPaise: number };
      try {
        result = await odoo.confirmOrder(fresh.odoo_sale_order_id!);
      } catch (err) {
        console.error(`[dealer-orders] accept failed for ${order.id}:`, err instanceof Error ? err.message : err);
        throw new DealerError("ODOO_UNAVAILABLE", "Couldn't confirm this order in Odoo right now — please try again shortly");
      }
      const mapped = ODOO_STATE_TO_STATUS[result.state] ?? "confirmed";
      const updated = await repo.updateOrderIfStatus(fresh.id, "quotation", { status: mapped });
      if (!updated) throw new DealerError("CONFLICT", "This order was just updated by someone else — reload and try again");
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "order.accepted", entity: "order", entityId: order.id, oldValue: { status: "quotation" }, newValue: { status: updated.status }, requestId: a.requestId });
      if (deps.notifier) {
        try {
          await deps.notifier.orderDecision({ dealer, order: updated, decision: "accepted" });
        } catch {
          /* a failed email never fails the decision */
        }
      }
      // `cause` lets the dealer's toast distinguish "an admin just decided this" from a routine
      // Odoo-drift status refresh or a tracking update — both also fire this same event/channel.
      await notifyRealtime(`dealer-orders:${dealer.id}`, "order_updated", { orderId: order.id, status: updated.status, cause: "accepted" });
      await notifyRealtime("admin-dealer-orders", "pending_count_changed", {});
      return { order: orderView(updated) };
    },

    "orders.reject": async (a, p) => {
      const order = await repo.getOrder(reqUuid(p, "id"));
      if (!order || !inScope(a, order.dealer_id)) throw new DealerError("NOT_FOUND", "Order not found");
      const reason = reqStr(p, "reason", 500, "Rejection reason");
      if (!order.odoo_sale_order_id) throw new DealerError("CONFLICT", "This order hasn't synced to Odoo yet — retry the sync first");
      const dealer = await mustDealer(order.dealer_id);
      const fresh = await refreshOrderStatus(order.dealer_id, order);
      if (fresh.status !== "quotation") {
        throw new DealerError("CONFLICT", fresh.status === "cancelled" ? "This order was already rejected or cancelled" : `An order that is ${fresh.status} can't be rejected`);
      }
      let result: { state: string; amountTotalPaise: number };
      try {
        result = await odoo.cancelOrder(fresh.odoo_sale_order_id!);
      } catch (err) {
        console.error(`[dealer-orders] reject failed for ${order.id}:`, err instanceof Error ? err.message : err);
        throw new DealerError("ODOO_UNAVAILABLE", "Couldn't cancel this order in Odoo right now — please try again shortly");
      }
      const mapped = ODOO_STATE_TO_STATUS[result.state] ?? "cancelled";
      const updated = await repo.updateOrderIfStatus(fresh.id, "quotation", { status: mapped, rejection_reason: reason });
      if (!updated) throw new DealerError("CONFLICT", "This order was just updated by someone else — reload and try again");
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "order.rejected", entity: "order", entityId: order.id, oldValue: { status: "quotation" }, newValue: { status: updated.status, reason }, requestId: a.requestId });
      if (deps.notifier) {
        try {
          await deps.notifier.orderDecision({ dealer, order: updated, decision: "rejected", reason });
        } catch {
          /* a failed email never fails the decision */
        }
      }
      await notifyRealtime(`dealer-orders:${dealer.id}`, "order_updated", { orderId: order.id, status: updated.status, cause: "rejected" });
      await notifyRealtime("admin-dealer-orders", "pending_count_changed", {});
      return { order: orderView(updated) };
    },

    // Manual fulfillment tracking (spec: "manual tracking stuff should be in admin portal"): an
    // admin sets carrier/reference/milestone/ETA/note by hand — real human-entered data, not the
    // system guessing — which the dealer sees immediately over the same realtime channel already
    // used for status changes (order_updated on dealer-orders:{dealerId}), no separate push needed.
    "orders.trackingUpdate": async (a, p) => {
      const order = await repo.getOrder(reqUuid(p, "id"));
      if (!order || !inScope(a, order.dealer_id)) throw new DealerError("NOT_FOUND", "Order not found");
      if (order.status !== "confirmed" && order.status !== "completed") {
        throw new DealerError("CONFLICT", "Tracking can only be set once an order is confirmed");
      }
      const carrier = optStr(p, "carrier", 80, "Carrier");
      const ref = optStr(p, "trackingRef", 100, "Tracking reference");
      const url = optStr(p, "trackingUrl", 500, "Tracking URL");
      if (url && !/^https:\/\//i.test(url)) throw new DealerError("VALIDATION", "Tracking URL must start with https://");
      const milestoneRaw = optStr(p, "milestone", 30, "Milestone");
      if (milestoneRaw && !(MANUAL_TRACKING_MILESTONES as readonly string[]).includes(milestoneRaw)) {
        throw new DealerError("VALIDATION", `Milestone must be one of: ${MANUAL_TRACKING_MILESTONES.join(", ")}`);
      }
      const eta = optStr(p, "eta", 10, "Estimated delivery");
      const note = optStr(p, "note", 500, "Note");
      const dealer = await mustDealer(order.dealer_id);
      const before = { carrier: order.tracking_carrier, ref: order.tracking_ref, url: order.tracking_url, milestone: order.tracking_milestone, eta: order.tracking_eta, note: order.tracking_note };
      const updated = await repo.updateOrder(order.id, {
        tracking_carrier: carrier,
        tracking_ref: ref,
        tracking_url: url,
        tracking_milestone: (milestoneRaw as OrderMilestone) || null,
        tracking_eta: eta,
        tracking_note: note,
        tracking_updated_at: now().toISOString(),
        tracking_updated_by: a.id,
      });
      const after = { carrier: updated.tracking_carrier, ref: updated.tracking_ref, url: updated.tracking_url, milestone: updated.tracking_milestone, eta: updated.tracking_eta, note: updated.tracking_note };
      await audit({ dealerId: dealer.id, actorType: "admin", actorId: a.id, event: "order.tracking_updated", entity: "order", entityId: order.id, oldValue: before, newValue: after, requestId: a.requestId });
      await notifyRealtime(`dealer-orders:${dealer.id}`, "order_updated", { orderId: order.id, status: updated.status });
      // Also tells any other open admin view (another tab, another admin, the sidebar/tab badges) to
      // refetch — the same generic "something changed" signal orders.accept/reject already send, so a
      // tracking edit from one admin session is reflected live everywhere else too, not just the dealer.
      await notifyRealtime("admin-dealer-orders", "pending_count_changed", {});
      const deliveries = await fetchDeliveries(updated);
      return { order: orderView(updated), milestone: orderMilestone(updated, deliveries) };
    },

    // Reconciliation report (spec §11): every dealer order vs. the authoritative Odoo record.
    "orders.reconcile": async (a) => {
      const { rows } = await repo.listOrders({ dealerIds: scopeIds(a), offset: 0, limit: 200 });
      const withOdoo = rows.filter((o) => o.odoo_sale_order_id);
      let states = new Map<number, { state: string; amountTotalPaise: number }>();
      let odooReachable = true;
      try {
        states = withOdoo.length ? await odoo.getOrderStates(withOdoo.map((o) => o.odoo_sale_order_id!)) : states;
      } catch {
        odooReachable = false;
      }
      const dealers = new Map<string, string>();
      for (const o of rows) if (!dealers.has(o.dealer_id)) dealers.set(o.dealer_id, (await repo.getDealer(o.dealer_id))?.display_name ?? "—");
      const issues: { orderId: string; orderNumber: string; dealerName: string; kind: string; detail: string }[] = [];
      const t = now().getTime();
      for (const o of rows) {
        const base = { orderId: o.id, orderNumber: o.order_number, dealerName: dealers.get(o.dealer_id) ?? "—" };
        if (o.status === "pending_sync" && t - Date.parse(o.created_at) > PENDING_STALE_MS) issues.push({ ...base, kind: "pending_too_long", detail: `Not in Odoo after ${Math.round((t - Date.parse(o.created_at)) / 60000)} min${o.last_sync_error ? ` — ${o.last_sync_error}` : ""}` });
        if (!o.odoo_sale_order_id || !odooReachable) continue;
        const od = states.get(o.odoo_sale_order_id);
        if (!od) {
          issues.push({ ...base, kind: "missing_in_odoo", detail: `Odoo order ${o.odoo_order_name ?? o.odoo_sale_order_id} was not found (deleted?)` });
          continue;
        }
        const mapped = ODOO_STATE_TO_STATUS[od.state];
        if (mapped && mapped !== o.status) issues.push({ ...base, kind: "status_mismatch", detail: `Portal says ${o.status}, Odoo says ${od.state}` });
        if (Math.abs(od.amountTotalPaise - o.total_paise) > 100) issues.push({ ...base, kind: "amount_mismatch", detail: `Portal total ${o.total_paise / 100}, Odoo total ${od.amountTotalPaise / 100}` });
      }
      return { checkedAt: now().toISOString(), checked: rows.length, odooReachable, issues };
    },

    // Admin sidebar "Dealers" badge + the Dealers list "Order alerts" column share this exact
    // meaning: orders synced to Odoo and still awaiting an admin accept/reject decision.
    "orders.pendingCount": async (a) => ({ count: await repo.countOrdersAwaitingDecision(scopeIds(a)) }),

    "audit.list": async (_a, p) => {
      const dealer = await mustDealer(reqUuid(p, "dealerId"));
      const { page, pageSize, offset } = pageParams(p, 50, 200);
      const category = optStr(p, "category", 30);
      const search = optStr(p, "search", 100);
      const fromRaw = optStr(p, "from", 40);
      const toRaw = optStr(p, "to", 40);
      const fromIso = fromRaw && !Number.isNaN(Date.parse(fromRaw)) ? new Date(fromRaw).toISOString() : undefined;
      // A bare date (no time, e.g. "2026-12-07" from a <input type="date">) means "through the end of
      // that day" for a "to" bound — otherwise it would cut off at that day's midnight UTC.
      const toIso = toRaw && !Number.isNaN(Date.parse(toRaw)) ? new Date(Date.parse(toRaw) + (/^\d{4}-\d{2}-\d{2}$/.test(toRaw) ? 24 * 60 * 60 * 1000 - 1 : 0)).toISOString() : undefined;
      const { rows, total } = await repo.listAudit({ dealerId: dealer.id, offset, limit: pageSize, category: category ?? undefined, fromIso, toIso, search: search ?? undefined });
      return { page, pageSize, total, rows: rows.map((r) => ({ id: r.id, at: r.created_at, actorType: r.actor_type, actorId: r.actor_id, event: r.event_type, entity: r.entity, entityId: r.entity_id, oldValue: r.old_value, newValue: r.new_value })) };
    },

    // Alerting for unusual failed access (spec §10): denied/cross-tenant attempts in the last 24 h.
    "security.summary": async (a) => {
      const since = new Date(now().getTime() - 24 * 60 * 60 * 1000).toISOString();
      const counts = await repo.countAudit({ eventTypes: ["security.denied", "security.cross_tenant_denied"], sinceIso: since, dealerIds: scopeIds(a) });
      const denied = counts["security.denied"] ?? 0;
      const cross = counts["security.cross_tenant_denied"] ?? 0;
      return { sinceHours: 24, denied, crossTenant: cross, alert: denied + cross >= 5 || cross > 0 };
    },

    "portal.getMode": async () => ({ mode: await repo.getPortalMode() }),

    "portal.setMode": async (a, p) => {
      const mode = reqStr(p, "mode", 8) as PortalMode;
      if (mode !== "off" && mode !== "pilot" && mode !== "on") throw new DealerError("VALIDATION", "Mode must be off, pilot or on");
      const before = await repo.getPortalMode();
      await repo.setPortalMode(mode);
      await audit({ dealerId: null, actorType: "admin", actorId: a.id, event: "portal.mode_changed", entity: "portal", oldValue: { mode: before }, newValue: { mode }, requestId: a.requestId });
      return { mode };
    },

    "roles.listManagers": async () => {
      const managers = await repo.listAdminsByRole("dealer_manager");
      const grants = await Promise.all(managers.map((m) => repo.getAdminGrant(m.id)));
      return { managers: managers.map((m, i) => ({ userId: m.id, name: m.fullName, dealerIds: grants[i]?.dealer_ids ?? null, hasGrant: !!grants[i], canManagePricing: grants[i]?.can_manage_pricing ?? false })) };
    },

    "roles.setGrant": async (a, p) => {
      const userId = reqUuid(p, "userId", "User");
      const managers = await repo.listAdminsByRole("dealer_manager");
      if (!managers.some((m) => m.id === userId)) throw new DealerError("VALIDATION", "That account doesn't have the Dealer manager role — assign it under Settings → Admin users first");
      let dealerIds: string[] | null = null;
      if (Array.isArray(p.dealerIds)) {
        dealerIds = [...new Set(p.dealerIds.map(String))].slice(0, 500);
        for (const id of dealerIds) await mustDealer(id);
      }
      const grant = await repo.upsertAdminGrant({ auth_user_id: userId, dealer_ids: dealerIds, can_manage_pricing: optBool(p, "canManagePricing") === true, granted_by: a.id });
      await audit({ dealerId: null, actorType: "admin", actorId: a.id, event: "roles.grant_set", entity: "admin_grant", entityId: userId, newValue: { dealerIds: grant.dealer_ids === null ? "all" : grant.dealer_ids.length, pricing: grant.can_manage_pricing }, requestId: a.requestId });
      return { grant };
    },
  };

  async function saveDraft(dealerId: string, variantId: number, input: { pricePaise: number; taxBasis: "exclusive" | "inclusive"; startsAt?: string | null; endsAt?: string | null; note?: string | null; minQuantity?: number }, a: AdminActor, quiet = false) {
    validatePriceInput(input);
    const tier = input.minQuantity ?? 1;
    const access = (await repo.listAccess(dealerId)).find((x) => x.odoo_variant_id === variantId);
    if (!access) throw new DealerError("VALIDATION", "Assign this product to the dealer before setting a price");
    const existingDrafts = (await repo.listRules(dealerId, { statuses: ["draft"], variantIds: [variantId] })).filter((d) => (d.min_quantity ?? 1) === tier);
    await repo.deleteDraftRules(dealerId, existingDrafts.map((d) => d.id));
    const rule = await repo.insertRule({
      dealer_id: dealerId,
      odoo_variant_id: variantId,
      min_quantity: tier,
      unit_price_paise: input.pricePaise,
      currency: "INR",
      tax_basis: input.taxBasis,
      starts_at: input.startsAt ? new Date(input.startsAt).toISOString() : null,
      ends_at: input.endsAt ? new Date(input.endsAt).toISOString() : null,
      status: "draft",
      deal_note: input.note ?? null,
      created_by: a.id,
    });
    if (!quiet) {
      await audit({ dealerId, actorType: "admin", actorId: a.id, event: "price.draft_saved", entity: "price_rule", entityId: rule.id, newValue: { variantId, minQty: tier, pricePaise: input.pricePaise, taxBasis: input.taxBasis, startsAt: rule.starts_at, endsAt: rule.ends_at }, requestId: a.requestId });
    }
    return { rule: priceView(rule) };
  }

  async function publish(dealerId: string, only: number[] | undefined, a: AdminActor, event: string) {
    const [draftsAll, actives] = await Promise.all([repo.listRules(dealerId, { statuses: ["draft"] }), repo.listRules(dealerId, { statuses: ["active"] })]);
    const drafts = only ? draftsAll.filter((d) => only.includes(d.odoo_variant_id)) : draftsAll;
    if (drafts.length === 0) throw new DealerError("VALIDATION", "There are no draft prices to publish");
    const plan = planPublish(drafts, actives, now());
    await repo.applyPricePlan(dealerId, plan);
    const t = now();
    await audit({
      dealerId,
      actorType: "admin",
      actorId: a.id,
      event,
      entity: "price_rule",
      oldValue: drafts.map((d) => ({ variantId: d.odoo_variant_id, minQty: d.min_quantity ?? 1, pricePaise: resolveActiveRule(actives, d.odoo_variant_id, t, d.min_quantity ?? 1)?.unit_price_paise ?? null })),
      newValue: drafts.map((d) => ({ variantId: d.odoo_variant_id, minQty: d.min_quantity ?? 1, pricePaise: d.unit_price_paise, taxBasis: d.tax_basis, startsAt: d.starts_at, endsAt: d.ends_at })),
      requestId: a.requestId,
    });
    return { published: drafts.length, expired: plan.expireIds.length };
  }

  async function resolveImport(dealerId: string, csv: string) {
    const parsed = parsePriceCsv(csv);
    if (parsed.fatal) return { fatal: parsed.fatal, rows: [] as ImportRow[], summary: { total: 0, ok: 0, errors: 0 } };
    const [access, rules] = await Promise.all([repo.listAccess(dealerId), repo.listRules(dealerId, { statuses: ["active"] })]);
    const t = now();
    const skus = [...new Set(parsed.rows.map((r) => r.sku).filter(Boolean))];
    const found = await wrapOdoo(() => odoo.findVariantsBySku(skus));
    const seen = new Set<string>();
    const rows: ImportRow[] = parsed.rows.map((r) => {
      const errors = [...r.errors];
      const matches = found.get(r.sku) ?? [];
      let variant: OdooVariantInfo | null = null;
      if (r.sku && matches.length === 0) errors.push(`SKU "${r.sku}" was not found in the catalogue`);
      else if (matches.length > 1) errors.push(`SKU "${r.sku}" matches ${matches.length} variants — use a variant-level SKU`);
      else if (matches.length === 1) variant = matches[0];
      if (variant && !variant.purchasable) errors.push(`${variant.name} is not available in the catalogue (archived or unpublished)`);
      if (variant) {
        const key = `${variant.variantId}:${r.tierQty}`;
        if (seen.has(key)) errors.push("This product appears more than once in the file");
        seen.add(key);
      }
      const current = variant ? (activeTiers(rules, variant.variantId, t).find((x) => (x.min_quantity ?? 1) === r.tierQty) ?? null) : null;
      const newPricePaise = r.priceRupees !== null ? rupeesToPaise(r.priceRupees) : null;
      const taxBasis = r.taxBasis ?? current?.tax_basis ?? "exclusive";
      const assigned = variant ? access.some((x) => x.odoo_variant_id === variant!.variantId) : false;
      const action: ImportRow["action"] = errors.length ? "error" : !current ? "create" : current.unit_price_paise === newPricePaise && current.tax_basis === taxBasis && !r.startsAt && !r.endsAt ? "unchanged" : "update";
      return {
        line: r.line,
        sku: r.sku,
        status: errors.length ? "error" : "ok",
        errors,
        productName: variant?.name ?? null,
        variantId: variant?.variantId ?? null,
        assigned,
        currentPricePaise: current?.unit_price_paise ?? null,
        newPricePaise,
        taxBasis,
        tierQty: r.tierQty,
        minQty: r.minQty,
        qtyMultiple: r.qtyMultiple,
        startsAt: r.startsAt,
        endsAt: r.endsAt,
        note: r.note,
        action,
      };
    });
    const errorCount = rows.filter((r) => r.status === "error").length;
    return { fatal: null, rows, summary: { total: rows.length, ok: rows.length - errorCount, errors: errorCount } };
  }

  // ------------------------------------------------------------------------------------------
  // DEALER actions — identity always comes from the session
  // ------------------------------------------------------------------------------------------

  const requireOwner = (s: DealerSession): void => {
    if (s.user.role !== "owner") throw new DealerError("FORBIDDEN", "Only the account owner can do that");
  };

  const dealerActions: Record<string, DealerHandler> = {
    me: async (s) => {
      const { dealer } = s;
      const [branding, access, rules, cart, orders, offers] = await Promise.all([repo.getBranding(dealer.id), repo.listAccess(dealer.id), repo.listRules(dealer.id, { statuses: ["active"] }), repo.listCart(dealer.id), repo.listOrders({ dealerId: dealer.id, offset: 0, limit: 5 }), repo.listOffers(dealer.id)]);
      const t = now();
      const visible = access.filter((a) => a.is_visible);
      const orderable = visible.filter((a) => a.is_orderable && resolveActiveRule(rules, a.odoo_variant_id, t, a.minimum_quantity)).length;
      const counts = await repo.countOrdersByStatus(dealer.id);
      const open = (counts.pending_sync ?? 0) + (counts.quotation ?? 0) + (counts.confirmed ?? 0);
      const used = dealer.credit_limit_paise ? await repo.sumOpenOrders(dealer.id) : 0;
      let featured: Awaited<ReturnType<typeof buildCatalog>>["items"] = [];
      try {
        featured = (await buildCatalog(dealer, { page: 1, pageSize: 4, featuredOnly: true })).items;
      } catch {
        /* the dashboard still renders without the featured strip */
      }
      return {
        dealer: { id: dealer.id, code: dealer.dealer_code, displayName: dealer.display_name, legalName: dealer.legal_name, status: dealer.status, portalSlug: dealer.portal_slug },
        user: { email: s.user.email, role: s.user.role },
        branding: branding ? { logoPath: branding.logo_path, coverPath: branding.cover_path, accentColor: branding.accent_color, tagline: branding.tagline, welcomeText: branding.welcome_text } : null,
        terms: { purchaseMethod: dealer.purchase_method, paymentTerms: dealer.payment_terms, shippingLabel: shippingFor(dealer).label },
        support: { name: dealer.support_name ?? null, email: dealer.support_email ?? null, phone: dealer.support_phone ?? null },
        credit: dealer.credit_limit_paise ? { limitPaise: dealer.credit_limit_paise, usedPaise: used, availablePaise: Math.max(0, dealer.credit_limit_paise - used) } : null,
        offers: offers.filter((o) => o.is_active && (!o.starts_at || Date.parse(o.starts_at) <= t.getTime()) && (!o.ends_at || t.getTime() < Date.parse(o.ends_at))).map((o: OfferRow) => ({ id: o.id, title: o.title, body: o.body, endsAt: o.ends_at })),
        stats: { assignedProducts: visible.length, orderableProducts: orderable, totalOrders: Object.values(counts).reduce((x, y) => x + y, 0), openOrders: open, cartLines: cart.length },
        recentOrders: orders.rows.map(orderView),
        featured,
      };
    },


    // Bell notifications: derived from the existing audit trail (no new table) — order decisions
    // and fulfillment milestones only (DEALER_NOTIFIABLE_EVENTS), never a dealer's own `order.placed`
    // or internal sync-failure detail. Read state is a single timestamp, same pattern as the
    // existing `sessions_revoked_before`.
    "notifications.list": async (s) => {
      const { rows } = await repo.listAudit({ dealerId: s.dealer.id, offset: 0, limit: 30, entity: "order" });
      const notifiable = rows.filter((r) => DEALER_NOTIFIABLE_EVENTS.has(r.event_type));
      const orderIds = [...new Set(notifiable.map((r) => r.entity_id).filter((x): x is string => !!x))];
      const orders = await Promise.all(orderIds.map((id) => repo.getOrder(id)));
      const orderById = new Map(orders.filter((o): o is OrderRow => !!o).map((o) => [o.id, o]));
      const seenBefore = s.user.notifications_seen_before;
      return {
        seenBefore,
        items: notifiable.map((r) => ({
          id: r.id,
          at: r.created_at,
          event: r.event_type,
          orderId: r.entity_id,
          orderNumber: r.entity_id ? orderById.get(r.entity_id)?.order_number ?? null : null,
          unread: !seenBefore || r.created_at > seenBefore,
        })),
      };
    },
    "notifications.markSeen": async (s) => {
      await repo.updateDealerUser(s.user.id, { notifications_seen_before: now().toISOString() });
      return { ok: true };
    },

    // Fast path for the dealer shell's first paint: everything needed to render the chrome
    // (header/branding/nav/cart badge) with zero Odoo calls — pure DB reads only. The shell no
    // longer blocks on `me`'s featured-catalog Odoo round trip before showing anything (perf
    // pass — see Documentations MD/dealer-portal-performance-2026-12.md).
    "me.essential": async (s) => {
      const { dealer } = s;
      const [branding, cart] = await Promise.all([repo.getBranding(dealer.id), repo.listCart(dealer.id)]);
      return {
        dealer: { id: dealer.id, code: dealer.dealer_code, displayName: dealer.display_name, legalName: dealer.legal_name, status: dealer.status, portalSlug: dealer.portal_slug },
        user: { email: s.user.email, role: s.user.role },
        branding: branding ? { logoPath: branding.logo_path, coverPath: branding.cover_path, accentColor: branding.accent_color, tagline: branding.tagline, welcomeText: branding.welcome_text } : null,
        terms: { purchaseMethod: dealer.purchase_method, paymentTerms: dealer.payment_terms, shippingLabel: shippingFor(dealer).label },
        support: { name: dealer.support_name ?? null, email: dealer.support_email ?? null, phone: dealer.support_phone ?? null },
        cartLines: cart.length,
      };
    },

    // Slower, non-essential dashboard data — order counts, credit, offers, recent orders, and the
    // featured-products strip (the one part of `me` that hits Odoo). The shell fetches this AFTER
    // first paint, in the background; a failure here must never block or break the portal.
    "me.extra": async (s) => {
      const { dealer } = s;
      const [access, rules, orders, offers] = await Promise.all([repo.listAccess(dealer.id), repo.listRules(dealer.id, { statuses: ["active"] }), repo.listOrders({ dealerId: dealer.id, offset: 0, limit: 5 }), repo.listOffers(dealer.id)]);
      const t = now();
      const visible = access.filter((a) => a.is_visible);
      const orderable = visible.filter((a) => a.is_orderable && resolveActiveRule(rules, a.odoo_variant_id, t, a.minimum_quantity)).length;
      const counts = await repo.countOrdersByStatus(dealer.id);
      const open = (counts.pending_sync ?? 0) + (counts.quotation ?? 0) + (counts.confirmed ?? 0);
      const used = dealer.credit_limit_paise ? await repo.sumOpenOrders(dealer.id) : 0;
      let featured: Awaited<ReturnType<typeof buildCatalog>>["items"] = [];
      try {
        featured = (await buildCatalog(dealer, { page: 1, pageSize: 4, featuredOnly: true })).items;
      } catch {
        /* the dashboard still renders without the featured strip */
      }
      return {
        credit: dealer.credit_limit_paise ? { limitPaise: dealer.credit_limit_paise, usedPaise: used, availablePaise: Math.max(0, dealer.credit_limit_paise - used) } : null,
        offers: offers.filter((o) => o.is_active && (!o.starts_at || Date.parse(o.starts_at) <= t.getTime()) && (!o.ends_at || t.getTime() < Date.parse(o.ends_at))).map((o: OfferRow) => ({ id: o.id, title: o.title, body: o.body, endsAt: o.ends_at })),
        stats: { assignedProducts: visible.length, orderableProducts: orderable, totalOrders: Object.values(counts).reduce((x, y) => x + y, 0), openOrders: open },
        recentOrders: orders.rows.map(orderView),
        featured,
      };
    },

    "catalog.list": async (s, p) => {
      const { page, pageSize } = pageParams(p, 12, 48);
      return buildCatalog(s.dealer, { q: optStr(p, "q", 100), page, pageSize, categoryId: optInt(p, "categoryId") });
    },

    // Category navigation scoped to THIS dealer's assigned products only.
    "catalog.categories": async (s) => {
      const { ordered } = await assignedTemplates(s.dealer);
      if (ordered.length === 0) return { categories: [] };
      const cats = await wrapOdoo(() => odoo.templateCategories(ordered));
      const counts = new Map<number, { id: number; name: string; count: number }>();
      for (const id of ordered) for (const c of cats.get(id) ?? []) counts.set(c.id, { id: c.id, name: c.name, count: (counts.get(c.id)?.count ?? 0) + 1 });
      return { categories: [...counts.values()].sort((x, y) => x.name.localeCompare(y.name)) };
    },

    "catalog.get": async (s, p) => {
      const templateId = reqInt(p, "templateId");
      const res = await buildCatalog(s.dealer, { page: 1, pageSize: 1, templateId });
      // Unassigned / hidden / unpublished are all the same safe 404 — never a hint that it exists.
      if (res.items.length === 0) throw new DealerError("NOT_FOUND", "Product not found");
      const related = await buildRelatedProducts(s.dealer, templateId);
      return { product: res.items[0], related };
    },

    "cart.get": async (s) => {
      const { quote, variants, shipping } = await quoteForCart(s.dealer);
      return { quote: await decorateQuote(quote, variants, s.dealer, shipping.label) };
    },

    "cart.setItem": async (s, p) => {
      const variantId = reqInt(p, "variantId");
      const quantity = reqInt(p, "quantity", 0, MAX_CART_QTY, "Quantity");
      const dealerId = s.dealer.id;
      if (quantity === 0) {
        await repo.deleteCartItem(dealerId, variantId);
        return dealerActions["cart.get"](s, {});
      }
      const [access, rules, cart] = await Promise.all([repo.listAccess(dealerId), repo.listRules(dealerId, { statuses: ["active"] }), repo.listCart(dealerId)]);
      const row = access.find((a) => a.odoo_variant_id === variantId && a.is_visible);
      // Assignment is re-validated on every write: a variant that isn't this dealer's is indistinguishable from one that doesn't exist.
      if (!row) throw new DealerError("NOT_FOUND", "Product not found");
      if (!row.is_orderable) throw new DealerError("VALIDATION", "This product can't be ordered right now");
      if (quantity < row.minimum_quantity) throw new DealerError("VALIDATION", `Minimum order quantity is ${row.minimum_quantity}`);
      if (quantity % row.quantity_multiple !== 0) throw new DealerError("VALIDATION", `Quantity must be a multiple of ${row.quantity_multiple}`);
      const rule = resolveActiveRule(rules, variantId, now(), quantity);
      if (!rule) throw new DealerError("VALIDATION", "Pricing for this product isn't available — it can't be ordered yet");
      if (!cart.some((c) => c.odoo_variant_id === variantId) && cart.length >= MAX_CART_LINES) throw new DealerError("VALIDATION", `A cart can hold at most ${MAX_CART_LINES} different products`);
      const info = (await variantInfoOrThrow([variantId])).get(variantId);
      if (!info || !info.purchasable) throw new DealerError("VALIDATION", "This product is currently unavailable");
      if (info.inventoryTracked && info.inStock === false) throw new DealerError("VALIDATION", "This product is out of stock");
      await repo.upsertCartItem(dealerId, variantId, quantity, rule.unit_price_paise);
      return dealerActions["cart.get"](s, {});
    },

    "cart.acknowledge": async (s) => {
      const { quote } = await quoteForCart(s.dealer);
      const prices = new Map<number, number>();
      for (const l of quote.lines) if (l.unitPricePaise !== null) prices.set(l.variantId, l.unitPricePaise);
      await repo.setCartQuotedPrices(s.dealer.id, prices);
      return dealerActions["cart.get"](s, {});
    },

    "cart.removeInvalid": async (s) => {
      const { quote } = await quoteForCart(s.dealer);
      for (const l of quote.lines) if (l.issues.some((i) => i === "not_assigned" || i === "hidden" || i === "no_price" || i === "unavailable" || i === "not_orderable" || i === "out_of_stock")) await repo.deleteCartItem(s.dealer.id, l.variantId);
      return dealerActions["cart.get"](s, {});
    },

    "cart.clear": async (s) => {
      await repo.clearCart(s.dealer.id);
      return dealerActions["cart.get"](s, {});
    },

    "orders.place": async (s, p) => {
      const dealer = s.dealer;
      if (dealer.status !== "active") throw new DealerError("DEALER_INACTIVE", "This account can't place orders right now");
      const key = reqStr(p, "idempotencyKey", 80, "Idempotency key");
      if (!validIdempotencyKey(key)) throw new DealerError("VALIDATION", "Invalid idempotency key");
      // Replay (double-click / back-button / network retry) resolves to the one real order.
      const replay = await repo.getOrderByKey(dealer.id, key);
      if (replay) return { order: orderView(replay), items: (await repo.listOrderItems(replay.id)).map(itemView), replayed: true, odooSynced: replay.status !== "pending_sync" };

      const accepted = reqStr(p, "acceptedFingerprint", 100, "Quote");
      const address = parseAddress(p.shippingAddress, true, "Delivery address");
      const poReference = optStr(p, "poReference", 60, "PO reference");
      const notes = optStr(p, "notes", 500, "Notes");
      if (dealer.purchase_method === "po_required" && !poReference) throw new DealerError("VALIDATION", "Your account requires a purchase order reference on every order");

      const { quote } = await quoteForCart(dealer);
      if (quote.lines.length === 0) throw new DealerError("VALIDATION", "Your cart is empty");
      if (!quote.canOrder) throw new DealerError("QUOTE_INVALID", "Some items in your cart can't be ordered — review your cart", { quote });
      if (quote.fingerprint !== accepted) throw new DealerError("CHECKOUT_CHANGED", "Prices or availability changed — please review the updated total", { quote });
      if (dealer.credit_limit_paise) {
        const used = await repo.sumOpenOrders(dealer.id);
        if (used + quote.totalPaise > dealer.credit_limit_paise) {
          throw new DealerError("CREDIT_LIMIT", "This order would exceed your credit limit — please contact Delite to confirm or settle earlier orders", { limitPaise: dealer.credit_limit_paise, usedPaise: used, orderPaise: quote.totalPaise });
        }
      }

      const { order, created } = await repo.insertOrder(
        {
          dealer_id: dealer.id,
          idempotency_key: key,
          status: "pending_sync",
          odoo_sale_order_id: null,
          odoo_order_name: null,
          currency: "INR",
          subtotal_paise: quote.subtotalPaise,
          tax_paise: quote.taxPaise,
          shipping_paise: quote.shippingPaise,
          total_paise: quote.totalPaise,
          shipping_address: address,
          po_reference: poReference,
          notes,
          quote_fingerprint: quote.fingerprint,
          placed_by: s.user.auth_user_id,
          retry_count: 0,
          last_sync_error: null,
          rejection_reason: null,
          tracking_carrier: null,
          tracking_ref: null,
          tracking_url: null,
          tracking_milestone: null,
          tracking_eta: null,
          tracking_note: null,
          tracking_updated_at: null,
          tracking_updated_by: null,
        },
        quote.lines.map((l) => ({
          odoo_template_id: l.templateId ?? 0,
          odoo_variant_id: l.variantId,
          sku: l.sku,
          product_name: l.name,
          quantity: l.quantity,
          unit_price_paise: l.unitPricePaise ?? 0,
          tax_basis: l.taxBasis ?? "exclusive",
          subtotal_paise: l.subtotalPaise,
          tax_paise: l.taxPaise,
          line_total_paise: l.totalPaise,
          price_rule_id: l.ruleId,
          price_rule_version: l.ruleVersion,
        }))
      );
      let items = await repo.listOrderItems(order.id);
      if (!created) return { order: orderView(order), items: items.map(itemView), replayed: true, odooSynced: order.status !== "pending_sync" };

      await audit({ dealerId: dealer.id, actorType: "dealer", actorId: s.user.auth_user_id, event: "order.placed", entity: "order", entityId: order.id, newValue: { orderNumber: order.order_number, totalPaise: order.total_paise, lines: items.length }, requestId: s.requestId });
      await repo.clearCart(dealer.id);
      const synced = await syncOrderToOdoo(dealer, order, items, { type: "dealer", id: s.user.auth_user_id });
      items = await repo.listOrderItems(order.id);
      if (deps.notifier) {
        try {
          await deps.notifier.orderPlaced({ dealer, order: synced, items });
        } catch {
          /* a failed email never fails an order */
        }
      }
      if (synced.status === "quotation") await notifyRealtime("admin-dealer-orders", "pending_count_changed", {});
      return { order: orderView(synced), items: items.map(itemView), replayed: false, odooSynced: synced.status !== "pending_sync" };
    },

    "orders.list": async (s, p) => {
      const { page, pageSize, offset } = pageParams(p, 20, 100);
      const status = optStr(p, "status", 20) as OrderStatus | null;
      await background(retryDue([s.dealer.id], 1));
      const { rows, total } = await repo.listOrders({ dealerId: s.dealer.id, status: status ?? undefined, offset, limit: pageSize });
      return { page, pageSize, total, totalPages: Math.max(1, Math.ceil(total / pageSize)), rows: rows.map(orderView) };
    },

    "orders.get": async (s, p) => {
      const order = await repo.getOrder(reqUuid(p, "id"));
      // Someone else's order is indistinguishable from a missing one.
      if (!order || order.dealer_id !== s.dealer.id) {
        if (order) await audit({ dealerId: s.dealer.id, actorType: "dealer", actorId: s.user.auth_user_id, event: "security.cross_tenant_denied", entity: "order", entityId: order.id, requestId: s.requestId });
        throw new DealerError("NOT_FOUND", "Order not found");
      }
      const refreshed = await refreshOrderStatus(s.dealer.id, order);
      const [items, deliveries, timeline] = await Promise.all([repo.listOrderItems(order.id), fetchDeliveries(refreshed), orderTimeline(order.id, s.dealer.id, true)]);
      return { order: orderView(refreshed), items: items.map(itemView), deliveries, milestone: orderMilestone(refreshed, deliveries), timeline, dealer: { legalName: s.dealer.legal_name, displayName: s.dealer.display_name, gstin: s.dealer.gstin, billingAddress: s.dealer.billing_address, paymentTerms: s.dealer.payment_terms } };
    },

    "orders.reorder": async (s, p) => {
      const order = await repo.getOrder(reqUuid(p, "id"));
      if (!order || order.dealer_id !== s.dealer.id) throw new DealerError("NOT_FOUND", "Order not found");
      const items = await repo.listOrderItems(order.id);
      const [access, rules] = await Promise.all([repo.listAccess(s.dealer.id), repo.listRules(s.dealer.id, { statuses: ["active"] })]);
      const infos = await variantInfoOrThrow(items.map((i) => i.odoo_variant_id));
      const t = now();
      const added: string[] = [];
      const skipped: { name: string; reason: string }[] = [];
      for (const item of items) {
        const row = access.find((a) => a.odoo_variant_id === item.odoo_variant_id && a.is_visible && a.is_orderable);
        const info = infos.get(item.odoo_variant_id);
        const multiple = row?.quantity_multiple ?? 1;
        const qty = row ? Math.min(MAX_CART_QTY, Math.max(row.minimum_quantity, Math.ceil(item.quantity / multiple) * multiple)) : item.quantity;
        const rule = row ? resolveActiveRule(rules, item.odoo_variant_id, t, qty) : null;
        if (!row || !rule || !info?.purchasable) {
          skipped.push({ name: item.product_name, reason: !row ? "no longer in your catalogue" : !rule ? "no current price" : "currently unavailable" });
          continue;
        }
        await repo.upsertCartItem(s.dealer.id, item.odoo_variant_id, qty, rule.unit_price_paise);
        added.push(item.product_name);
      }
      return { added, skipped };
    },

    // Spend insights (spec Phase 4): totals, monthly trend and top products from the order snapshots.
    insights: async (s, p) => {
      const days = Math.min(365, Math.max(7, Math.floor(Number(p.days) || 90)));
      const since = new Date(now().getTime() - days * 24 * 60 * 60 * 1000).toISOString();
      const items = await repo.listInsightItems(s.dealer.id, since);
      const orderIds = new Set(items.map((i) => i.order_id));
      const spend = items.reduce((sum, i) => sum + i.line_total_paise, 0);
      const byMonth = new Map<string, number>();
      const byProduct = new Map<number, { name: string; qty: number; spendPaise: number }>();
      for (const i of items) {
        const month = i.created_at.slice(0, 7);
        byMonth.set(month, (byMonth.get(month) ?? 0) + i.line_total_paise);
        const cur = byProduct.get(i.odoo_variant_id) ?? { name: i.product_name, qty: 0, spendPaise: 0 };
        cur.qty += i.quantity;
        cur.spendPaise += i.line_total_paise;
        byProduct.set(i.odoo_variant_id, cur);
      }
      return {
        days,
        orders: orderIds.size,
        spendPaise: spend,
        averageOrderPaise: orderIds.size ? Math.round(spend / orderIds.size) : 0,
        monthly: [...byMonth.entries()].sort(([x], [y]) => x.localeCompare(y)).map(([month, paise]) => ({ month, spendPaise: paise })),
        topProducts: [...byProduct.values()].sort((x, y) => y.spendPaise - x.spendPaise).slice(0, 5),
      };
    },

    "team.list": async (s) => {
      const users = await repo.listDealerUsers(s.dealer.id);
      return { canManage: s.user.role === "owner", users: users.map((u) => ({ id: u.id, email: u.email, role: u.role, status: u.status, lastLoginAt: u.last_login_at, isYou: u.id === s.user.id })) };
    },

    "team.invite": async (s, p) => {
      requireOwner(s);
      const email = reqEmail(p, "email");
      const user = await addTeamUser(s.dealer, email, "buyer");
      await audit({ dealerId: s.dealer.id, actorType: "dealer", actorId: s.user.auth_user_id, event: "team.user_added", entity: "dealer_user", entityId: user.auth_user_id, newValue: { email, role: "buyer" }, requestId: s.requestId });
      return { user: { id: user.id, email: user.email, role: user.role, status: user.status } };
    },

    "team.setStatus": async (s, p) => {
      requireOwner(s);
      const userId = reqUuid(p, "userId", "User");
      const to = reqStr(p, "status", 10);
      if (to !== "disabled" && to !== "active") throw new DealerError("VALIDATION", "Status must be disabled or active");
      const users = await repo.listDealerUsers(s.dealer.id);
      const user = users.find((u) => u.id === userId);
      if (!user) throw new DealerError("NOT_FOUND", "User not found");
      if (user.id === s.user.id) throw new DealerError("CONFLICT", "You can't change your own access");
      if (user.role === "owner") throw new DealerError("FORBIDDEN", "Only Delite can change an owner's access");
      const updated = await repo.updateDealerUser(user.id, { status: to === "disabled" ? "disabled" : user.last_login_at ? "active" : "invited" });
      if (to === "disabled") {
        await auth.revokeSessions([user.auth_user_id]);
        await repo.updateDealerUser(user.id, { sessions_revoked_before: now().toISOString() });
      }
      await audit({ dealerId: s.dealer.id, actorType: "dealer", actorId: s.user.auth_user_id, event: to === "disabled" ? "team.user_disabled" : "team.user_enabled", entity: "dealer_user", entityId: user.auth_user_id, requestId: s.requestId });
      return { user: { id: updated.id, status: updated.status } };
    },

    "account.get": async (s) => ({
      dealer: { legalName: s.dealer.legal_name, displayName: s.dealer.display_name, code: s.dealer.dealer_code, gstin: s.dealer.gstin, contactName: s.dealer.contact_name, contactEmail: s.dealer.contact_email, contactPhone: s.dealer.contact_phone, billingAddress: s.dealer.billing_address, shippingAddress: s.dealer.shipping_address, paymentTerms: s.dealer.payment_terms, purchaseMethod: s.dealer.purchase_method },
      role: s.user.role,
    }),

    "account.update": async (s, p) => {
      // Dealers may change contact + delivery details only — legal name, GSTIN and billing address are Delite-managed.
      requireOwner(s);
      const patch: Partial<DealerRow> = {};
      if ("contactName" in p) patch.contact_name = optStr(p, "contactName", 120);
      if ("contactPhone" in p) patch.contact_phone = optPhone(p, "contactPhone");
      if ("shippingAddress" in p) patch.shipping_address = parseAddress(p.shippingAddress, false, "Delivery address");
      const updated = await repo.updateDealer(s.dealer.id, patch);
      await audit({ dealerId: s.dealer.id, actorType: "dealer", actorId: s.user.auth_user_id, event: "account.updated", entity: "dealer", entityId: s.dealer.id, oldValue: pick(s.dealer, Object.keys(patch)), newValue: pick(updated, Object.keys(patch)), requestId: s.requestId });
      return dealerActions["account.get"]({ ...s, dealer: updated }, {});
    },
  };

  // ------------------------------------------------------------------------------------------
  // dispatch + session
  // ------------------------------------------------------------------------------------------

  async function scopeFor(actor: AdminActor): Promise<{ caps: Capability[]; scope: AdminScope }> {
    const base = ROLE_CAPABILITIES[actor.role] ?? [];
    if (actor.role !== "dealer_manager") return { caps: base, scope: { all: true, dealerIds: [], pricing: base.includes("pricing.manage") } };
    // A dealer manager has no power until an owner grants it: the grant says WHICH dealers and whether
    // they may also change prices (spec §2: "authorized dealers only", pricing "only if explicitly granted").
    const grant = await repo.getAdminGrant(actor.id);
    if (!grant) throw new DealerError("FORBIDDEN", "No dealers have been assigned to you yet — ask an owner to grant access");
    const caps: Capability[] = grant.can_manage_pricing ? [...base, "pricing.manage"] : base;
    return { caps, scope: { all: grant.dealer_ids === null, dealerIds: grant.dealer_ids ?? [], pricing: grant.can_manage_pricing } };
  }

  return {
    async callAdmin(actor, action, payload) {
      const handler = admin[action];
      const cap = adminCaps[action];
      if (!handler || !cap) throw new DealerError("NOT_FOUND", "Unknown action");
      const { caps, scope } = await scopeFor(actor);
      if (!caps.includes(cap)) throw new DealerError("FORBIDDEN", "You don't have permission to do that");
      const p = asPayload(payload);
      const scoped: AdminActor = { ...actor, scope };
      const targetRaw = ID_IS_DEALER.has(action) ? p.id : p.dealerId;
      if (typeof targetRaw === "string" && !inScope(scoped, targetRaw)) throw new DealerError("NOT_FOUND", "Dealer not found");
      return handler(scoped, p);
    },

    async callDealer(session, action, payload) {
      const handler = dealerActions[action];
      if (!handler) throw new DealerError("NOT_FOUND", "Unknown action");
      const p = asPayload(payload);
      // A dealer's own address only serves that dealer: a sign-in from another dealer is refused (the
      // identity still comes from the session; this just stops cross-portal use). The shared address sends none.
      if (typeof p.portalSlug === "string" && p.portalSlug && p.portalSlug !== session.dealer.portal_slug) {
        await audit({ dealerId: session.dealer.id, actorType: "dealer", actorId: session.user.auth_user_id, event: "security.denied", entity: "dealer_portal", newValue: { reason: "wrong_portal", portal: p.portalSlug }, requestId: session.requestId });
        throw new DealerError("FORBIDDEN", "This account belongs to a different dealer portal. Please use your own portal address.");
      }
      // The payload is parsed but any `dealerId` the caller sends is simply never read.
      return handler(session, p);
    },

    async resolveSession(authUserId, requestId, tokenIssuedAtSec) {
      const user = await repo.getDealerUserByAuthId(authUserId);
      if (!user || user.status === "disabled") {
        await audit({ dealerId: user?.dealer_id ?? null, actorType: "dealer", actorId: authUserId, event: "security.denied", entity: "dealer_session", newValue: { reason: user ? "user_disabled" : "not_a_dealer_user" }, requestId });
        throw new DealerError("FORBIDDEN", user ? "Your access to this portal has ended. Please contact Delite." : "This account doesn't have dealer access");
      }
      let dealer = await mustDealer(user.dealer_id);
      if (dealer.status === "suspended" || dealer.status === "archived") throw new DealerError("DEALER_INACTIVE", dealer.status === "suspended" ? "This dealer account is suspended. Please contact Delite." : "This dealer account is closed.");
      if (dealer.status === "draft") throw new DealerError("FORBIDDEN", "This dealer account isn't active yet");
      // Rollout flag (spec §12): off = nobody; pilot = only dealers flagged as pilots; on = everyone.
      const mode = await repo.getPortalMode();
      if (mode === "off" || (mode === "pilot" && !dealer.is_pilot)) {
        throw new DealerError("DEALER_INACTIVE", mode === "off" ? "The dealer portal isn't open yet. We'll let you know when it is." : "The dealer portal is currently open to our pilot partners only. We'll let you know when your account is ready.");
      }
      // Real session revocation: a token issued before the revoke time is refused outright.
      if (user.sessions_revoked_before && tokenIssuedAtSec !== undefined && tokenIssuedAtSec * 1000 < Date.parse(user.sessions_revoked_before)) {
        throw new DealerError("UNAUTHENTICATED", "Your session has ended — please sign in again");
      }
      const t = now().toISOString();
      let current = user;
      if (user.status === "invited" || dealer.status === "invited") {
        current = await repo.updateDealerUser(user.id, { status: "active", last_login_at: t });
        if (dealer.status === "invited") dealer = await repo.updateDealer(dealer.id, { status: "active" });
        await audit({ dealerId: dealer.id, actorType: "dealer", actorId: authUserId, event: "dealer.activated", entity: "dealer", entityId: dealer.id, requestId });
      } else if (!user.last_login_at || Date.parse(t) - Date.parse(user.last_login_at) > 5 * 60 * 1000) {
        current = await repo.updateDealerUser(user.id, { last_login_at: t });
      }
      return { dealer, user: current, requestId };
    },

    async recordDenied({ actorId, reason, requestId }) {
      await audit({ dealerId: null, actorType: "dealer", actorId, event: "security.denied", entity: "dealer_session", newValue: { reason }, requestId });
    },

    async publicBrand(rawSlug) {
      let slug: string | null;
      try {
        slug = parsePortalSlug(rawSlug);
      } catch {
        return null;
      }
      if (!slug) return null;
      const dealer = await repo.getDealerBySlug(slug);
      // Only live accounts have a landing page; drafts, suspended and closed ones look exactly like "no such portal".
      if (!dealer || (dealer.status !== "invited" && dealer.status !== "active")) return null;
      const b = await repo.getBranding(dealer.id);
      return { slug, displayName: dealer.display_name, logoPath: b?.logo_path ?? null, coverPath: b?.cover_path ?? null, accentColor: b?.accent_color ?? "#10148F", tagline: b?.tagline ?? null, welcomeText: b?.welcome_text ?? null };
    },
  };
}

interface ImportRow {
  line: number;
  sku: string;
  status: "ok" | "error";
  errors: string[];
  productName: string | null;
  variantId: number | null;
  assigned: boolean;
  currentPricePaise: number | null;
  newPricePaise: number | null;
  taxBasis: "exclusive" | "inclusive" | null;
  tierQty: number;
  minQty: number | null;
  qtyMultiple: number | null;
  startsAt: string | null;
  endsAt: string | null;
  note: string | null;
  action: "create" | "update" | "unchanged" | "error";
}

function pick(obj: object, keys: string[]): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const k of keys) out[k] = (obj as Record<string, unknown>)[k];
  return out;
}

export type { Address };
