// Pure input rules for public checkout endpoints and Odoo lookups (no imports: unit-testable).

/** Odoo's `=ilike` passes `%` and `_` through as wildcards. Escape them so an email address can
 * only ever match itself. */
export function escapeLike(value: string): string {
  return value.replace(/[\\%_]/g, "\\$&");
}

/** Last 10 digits, for comparing two spellings of the same phone number. */
export function phoneKey(phone: string | null | undefined | false): string {
  return String(phone || "").replace(/\D/g, "").slice(-10);
}

const LIMITS: [string, number][] = [
  ["shippingName", 100],
  ["shippingPhone", 20],
  ["guestEmail", 254],
  ["address.line1", 200],
  ["address.line2", 200],
  ["address.city", 100],
  ["address.state", 100],
  ["address.pincode", 12],
  ["address.country", 60],
];
const LINK_RE = /:\/\/|www\./i;
export const MAX_CART_LINES = 50;

/** Contact fields end up in Odoo and in an email sent from the store's own domain, so they are
 * bounded and may not carry links. Returns a customer-safe message, or null. */
export function checkoutFieldProblem(body: unknown): string | null {
  const root = (body ?? {}) as Record<string, unknown>;
  for (const [path, max] of LIMITS) {
    const value = path.split(".").reduce<unknown>((obj, key) => (obj as Record<string, unknown> | undefined)?.[key], root);
    if (value === undefined || value === null) continue;
    if (typeof value !== "string") return "Invalid delivery details";
    if (value.length > max) return "Delivery details are too long";
    if (path !== "guestEmail" && LINK_RE.test(value)) return "Delivery details cannot contain web links";
  }
  if (Array.isArray(root.lines) && root.lines.length > MAX_CART_LINES) return "Too many items in cart";
  return null;
}
