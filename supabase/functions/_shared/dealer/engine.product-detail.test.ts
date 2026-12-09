// Dealer product-detail page (image gallery + description + dealer-only recommendations) — see
// Documentations MD/dealer-product-detail.md. Same engine, same in-memory fakes as the other
// dealer suites (engine.e2e.test.ts, engine.completion.test.ts).

import { beforeEach, describe, expect, it } from "vitest";
import { createDealerEngine, type AdminActor, type DealerSession } from "./engine.ts";
import { FakeAuth, FakeOdoo, MemoryRepo, RecordingNotifier } from "./memory.ts";

const OWNER: AdminActor = { id: "11111111-1111-4111-8111-111111111111", role: "owner" };

let clock: Date;
let repo: MemoryRepo;
let odoo: FakeOdoo;
let auth: FakeAuth;
let engine: ReturnType<typeof createDealerEngine>;

const admin = <T = any>(action: string, payload: Record<string, unknown> = {}, actor: AdminActor = OWNER) => engine.callAdmin(actor, action, payload) as Promise<T>;
const call = <T = any>(s: DealerSession, action: string, payload: Record<string, unknown> = {}) => engine.callDealer(s, action, payload) as Promise<T>;

beforeEach(() => {
  clock = new Date("2026-10-28T10:00:00.000Z");
  repo = new MemoryRepo(undefined, () => clock);
  odoo = new FakeOdoo();
  auth = new FakeAuth();
  engine = createDealerEngine({ repo, odoo, auth, notifier: new RecordingNotifier(), now: () => clock });
});

/** Assigns and prices every [variantId, pricePaise] pair for a fresh dealer, same pattern as the
 * other dealer suites' `newDealer`/`setupPricedDealer` helpers. */
async function newDealer(name: string, email: string, products: [number, number][] = []) {
  const { dealer } = await admin("dealers.create", { displayName: name, legalName: `${name} Pvt Ltd`, contactEmail: email });
  if (products.length) {
    await admin("catalog.assign", { dealerId: dealer.id, variantIds: products.map(([v]) => v) });
    for (const [variantId, pricePaise] of products) await admin("prices.saveDraft", { dealerId: dealer.id, variantId, pricePaise, taxBasis: "exclusive" });
    await admin("prices.publish", { dealerId: dealer.id });
  }
  return dealer as { id: string; dealer_code: string };
}
async function activate(dealerId: string, email: string): Promise<DealerSession> {
  await admin("dealers.invite", { id: dealerId });
  return engine.resolveSession(auth.users.get(email)!);
}

describe("product detail: image gallery", () => {
  it("a single-product read carries the full gallery (primary + every product.image), a list read stays lightweight", async () => {
    const d = await newDealer("Apex", "a@apex.test", [[1011, 400000]]); // template 101, galleryCount defaults to 2
    const s = await activate(d.id, "a@apex.test");

    const { product } = await call(s, "catalog.get", { templateId: 101 });
    expect(product.media.length).toBe(3); // primary + 2 gallery images
    expect(product.media[0].id).toBe("101-primary");
    expect(product.media.every((m: any) => typeof m.url === "string" && m.url.length > 0)).toBe(true);

    const { items } = await call(s, "catalog.list");
    expect(items[0].media).toEqual([]); // list stays lightweight — no gallery round trip
  });

  it("a product with no real Odoo gallery still carries a usable primary image, not a broken one", async () => {
    const d = await newDealer("Apex", "a@apex.test", [[1061, 50000]]); // template 106 — galleryCount: 0
    const s = await activate(d.id, "a@apex.test");
    const { product } = await call(s, "catalog.get", { templateId: 106 });
    expect(product.media.length).toBe(1);
    expect(product.media[0].id).toBe("106-primary");
  });
});

describe("product detail: dealer-only recommendations", () => {
  it("hides the rail when the dealer has only one eligible assigned product", async () => {
    const d = await newDealer("Apex", "a@apex.test", [[1011, 400000]]); // only template 101
    const s = await activate(d.id, "a@apex.test");
    const { related } = await call(s, "catalog.get", { templateId: 101 });
    expect(related).toEqual([]);
  });

  it("hides the rail when a second product is assigned but has no published price (not actually recommendable)", async () => {
    const d = await newDealer("Apex", "a@apex.test", [[1011, 400000]]); // template 101, priced
    const s = await activate(d.id, "a@apex.test");
    // Assigned AFTER activation (readiness only gates the invite itself) — template 102, never priced.
    await admin("catalog.assign", { dealerId: d.id, variantIds: [1021] });
    const { related } = await call(s, "catalog.get", { templateId: 101 });
    expect(related).toEqual([]);
  });

  it("shows other recommendable assigned products, excludes the one being viewed, never another dealer's assignments", async () => {
    const a = await newDealer("Apex", "a@apex.test", [[1011, 400000], [1021, 90000]]); // templates 101, 102
    const b = await newDealer("Bolt", "b@bolt.test", [[1031, 150000]]); // template 103 — dealer B only
    const sa = await activate(a.id, "a@apex.test");

    const { related } = await call(sa, "catalog.get", { templateId: 101 });
    expect(related.map((p: any) => p.templateId)).toEqual([102]); // the dealer's OTHER product
    expect(related.some((p: any) => p.templateId === 101)).toBe(false); // never the product being viewed
    expect(related.some((p: any) => p.templateId === 103)).toBe(false); // never dealer B's assignment

    // Symmetric from template 102's own detail page.
    const sym = await call(sa, "catalog.get", { templateId: 102 });
    expect(sym.related.map((p: any) => p.templateId)).toEqual([101]);
  });

  it("uses the dealer's own resolved contract price for recommended products, not the public list price", async () => {
    const d = await newDealer("Apex", "a@apex.test", [[1011, 400000], [1021, 123400]]);
    const s = await activate(d.id, "a@apex.test");
    const { related } = await call(s, "catalog.get", { templateId: 101 });
    expect(related[0].fromPricePaise).toBe(123400);
    expect(related[0].variants.every((v: any) => v.orderable)).toBe(true);
  });

  it("caps the rail and only ever includes variants with an orderable, priced variant", async () => {
    // Five more products beyond the one being viewed — only the recommendable (priced) ones count.
    const d = await newDealer("Apex", "a@apex.test", [
      [1011, 400000], // 101 — current
      [1021, 80000], // 102
      [1031, 120000], // 103
      [1041, 6500], // 104 (variant 1)
      [1051, 95000], // 105
    ]);
    const s = await activate(d.id, "a@apex.test");
    await admin("catalog.assign", { dealerId: d.id, variantIds: [1071] }); // 107 assigned AFTER activation, unpriced
    const { related } = await call(s, "catalog.get", { templateId: 101 });
    const ids = related.map((p: any) => p.templateId);
    expect(ids).not.toContain(101);
    expect(ids).not.toContain(107); // unpriced — not recommendable
    expect(ids.sort()).toEqual([102, 103, 104, 105]);
  });
});
