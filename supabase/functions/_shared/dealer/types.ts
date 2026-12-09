// supabase/functions/_shared/dealer/types.ts
//
// Pure domain types for the dealer (B2B) portal — no Deno/Node/browser APIs, so the exact same
// engine runs in the Edge Functions, in Vitest, and in the in-browser demo backend.
// See Documentations MD/dealer-portal.md.

export type DealerStatus = "draft" | "invited" | "active" | "suspended" | "archived";
export type DealerUserStatus = "invited" | "active" | "disabled";
export type TaxBasis = "exclusive" | "inclusive";
export type PriceStatus = "draft" | "active" | "expired";
export type OrderStatus = "pending_sync" | "quotation" | "confirmed" | "completed" | "cancelled";

export interface Address {
  name?: string;
  phone?: string;
  line1?: string;
  line2?: string;
  city?: string;
  state?: string;
  pincode?: string;
}

export interface DealerRow {
  id: string;
  dealer_code: string;
  legal_name: string;
  display_name: string;
  contact_name: string | null;
  contact_email: string;
  contact_phone: string | null;
  gstin: string | null;
  billing_address: Address;
  shipping_address: Address;
  currency: "INR";
  status: DealerStatus;
  linked_odoo_partner_id: number | null;
  purchase_method: "request_order" | "po_required";
  shipping_policy: "as_agreed" | "free" | "flat";
  flat_shipping_paise: number;
  payment_terms: string | null;
  credit_limit_paise: number | null;
  is_pilot: boolean;
  /** Own address: `<portal_slug>.<dealer base domain>`; null = only the shared dealer portal address. */
  portal_slug: string | null;
  /** The Delite person this dealer contacts; unset = the general Delite contact. */
  support_name?: string | null;
  support_email?: string | null;
  support_phone?: string | null;
  created_by: string | null;
  created_at: string;
  updated_at: string;
}

export interface DealerUserRow {
  id: string;
  dealer_id: string;
  auth_user_id: string;
  email: string;
  role: "owner" | "buyer";
  status: DealerUserStatus;
  invited_at: string;
  last_login_at: string | null;
  sessions_revoked_before: string | null;
  /** Lifecycle notifications (order accepted/rejected/fulfillment) with `created_at` at or before this
   * are "seen" — drives the dealer notification bell's unread count. Null = nothing seen yet. */
  notifications_seen_before: string | null;
}

export interface BrandingRow {
  dealer_id: string;
  logo_path: string | null;
  cover_path: string | null;
  accent_color: string;
  tagline: string | null;
  welcome_text: string | null;
  show_public_price: boolean;
  updated_at: string;
}

export interface AccessRow {
  id: string;
  dealer_id: string;
  odoo_template_id: number;
  odoo_variant_id: number;
  sku: string | null;
  product_name: string;
  is_visible: boolean;
  is_orderable: boolean;
  minimum_quantity: number;
  quantity_multiple: number;
  featured_rank: number | null;
  updated_by: string | null;
  updated_at: string;
}

export interface PriceRuleRow {
  id: string;
  dealer_id: string;
  odoo_variant_id: number;
  /** Volume tier: this price applies from this quantity up (1 = the base price). */
  min_quantity: number;
  unit_price_paise: number;
  currency: "INR";
  tax_basis: TaxBasis;
  starts_at: string | null;
  ends_at: string | null;
  status: PriceStatus;
  deal_note: string | null;
  version: number;
  created_by: string | null;
  created_at: string;
  updated_at: string;
}

export interface CartItemRow {
  id: string;
  dealer_id: string;
  odoo_variant_id: number;
  quantity: number;
  quoted_price_paise: number | null;
  updated_at: string;
}

export interface OrderRow {
  id: string;
  dealer_id: string;
  order_number: string;
  idempotency_key: string;
  status: OrderStatus;
  odoo_sale_order_id: number | null;
  odoo_order_name: string | null;
  currency: "INR";
  subtotal_paise: number;
  tax_paise: number;
  shipping_paise: number;
  total_paise: number;
  shipping_address: Address;
  po_reference: string | null;
  notes: string | null;
  quote_fingerprint: string | null;
  placed_by: string | null;
  retry_count: number;
  last_sync_error: string | null;
  /** Set only when an admin rejects this order (status -> cancelled via orders.reject). */
  rejection_reason: string | null;
  /** Manual fulfillment tracking an admin enters directly (carrier doesn't always reach Odoo, or
   * the admin wants to supplement/override what Odoo's stock.picking reports). Null fields fall
   * back to the Odoo-derived delivery facts. Set only via orders.trackingUpdate. */
  tracking_carrier: string | null;
  tracking_ref: string | null;
  tracking_url: string | null;
  /** One of ORDER_MILESTONES, restricted to the post-confirmation stages an admin may assert by
   * hand (never "placed"/"awaiting_confirmation" — those follow order.status automatically). */
  tracking_milestone: OrderMilestone | null;
  tracking_eta: string | null;
  tracking_note: string | null;
  tracking_updated_at: string | null;
  tracking_updated_by: string | null;
  created_at: string;
  updated_at: string;
}

/** The dealer-visible fulfillment ladder (spec: "Order placed → Awaiting confirmation → Confirmed →
 * Processing → Packed/Ready → Shipped → Delivered"). "delivered" is reachable only by an admin's
 * manual tracking entry or a carrier-confirmed signal — Odoo's own stock.picking "done" state means
 * goods left the warehouse (shipped), never customer-confirmed delivery, so the system itself never
 * advances past "shipped" on its own. See Documentations MD/dealer-order-tracking.md. */
export const ORDER_MILESTONES = ["placed", "awaiting_confirmation", "confirmed", "processing", "packed", "shipped", "delivered"] as const;
export type OrderMilestone = typeof ORDER_MILESTONES[number];
/** Milestones an admin may set by hand via orders.trackingUpdate — only the post-confirmation ones. */
export const MANUAL_TRACKING_MILESTONES = ["processing", "packed", "shipped", "delivered"] as const satisfies readonly OrderMilestone[];

export interface OrderItemRow {
  id: string;
  order_id: string;
  odoo_template_id: number;
  odoo_variant_id: number;
  sku: string | null;
  product_name: string;
  quantity: number;
  unit_price_paise: number;
  tax_basis: TaxBasis;
  subtotal_paise: number;
  tax_paise: number;
  line_total_paise: number;
  price_rule_id: string | null;
  price_rule_version: number | null;
}

export interface AuditRow {
  id: number;
  dealer_id: string | null;
  actor_type: "admin" | "dealer" | "system";
  actor_id: string | null;
  event_type: string;
  entity: string | null;
  entity_id: string | null;
  old_value: unknown;
  new_value: unknown;
  request_id: string | null;
  created_at: string;
}

export interface TaxRecordLite {
  id: number;
  amount: number;
  amount_type: "percent" | "fixed" | "division" | "group" | "code";
  price_include?: boolean;
}

/** Live Odoo facts about one sellable variant — the authoritative side of every quote. */
export interface OdooVariantInfo {
  variantId: number;
  templateId: number;
  name: string;
  sku: string | null;
  /** Public reference price (list_price) in paise — never shown to a dealer unless opted in. */
  publicPricePaise: number;
  /** Variant AND template active/sale_ok/published in Odoo (master archival overrides assignment). */
  purchasable: boolean;
  taxes: TaxRecordLite[];
  attributes: { attribute: string; value: string }[];
  /** Only meaningful when the store tracks inventory (see odooPort); undefined = not tracked. */
  inStock?: boolean;
  inventoryTracked?: boolean;
}

/** One gallery entry — mirrors `_shared/odoo/catalog.ts`'s `CatalogMediaItem` (the public
 * storefront's shape), trimmed to what the dealer portal needs (no video). */
export interface OdooProductMediaItem {
  id: string;
  url: string;
  alt: string;
}

export interface OdooProductSummary {
  templateId: number;
  name: string;
  sku: string | null;
  imageUrl: string | null;
  categories: string[];
  description?: string;
  /** Full gallery (primary + product.image rows) — only populated on a single-product `detail`
   * read (see OdooPort.searchProducts); a plain list/search read leaves this undefined to stay
   * lightweight, same as `description` already does implicitly via TEMPLATE_LIST_FIELDS. */
  media?: OdooProductMediaItem[];
  variants: OdooVariantInfo[];
}

export type PortalMode = "off" | "pilot" | "on";

export interface OfferRow {
  id: string;
  dealer_id: string;
  title: string;
  body: string | null;
  starts_at: string | null;
  ends_at: string | null;
  is_active: boolean;
  created_by: string | null;
  created_at: string;
}

/** What a `dealer_manager` admin may touch. dealer_ids = null means every dealer. */
export interface AdminGrantRow {
  auth_user_id: string;
  dealer_ids: string[] | null;
  can_manage_pricing: boolean;
  granted_by: string | null;
  updated_at: string;
}

/** Real Odoo delivery/fulfillment facts only — never a fabricated "Shipped"/"Delivered" state.
 * Mirrors the same stock.picking fields `customer-order-detail` already proves work on this
 * instance (see Documentations MD/dealer-order-tracking.md). */
export interface DeliveryInfo {
  state: string;
  doneAt: string | null;
  trackingRef: string | null;
  trackingUrl: string | null;
}

export interface InsightItem {
  order_id: string;
  created_at: string;
  odoo_variant_id: number;
  product_name: string;
  quantity: number;
  line_total_paise: number;
}
