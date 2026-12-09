// Cross-tenant (IDOR) matrix over EVERY action of both portals. The action lists are read from the
// engine's source, so adding an action without classifying it here fails the suite.

import { readFileSync } from "node:fs";
import { beforeEach, describe, expect, it } from "vitest";
import { createDealerEngine, type AdminActor, type DealerSession } from "./engine.ts";
import { FakeAuth, FakeOdoo, MemoryRepo, RecordingNotifier, RecordingRealtime } from "./memory.ts";

const OWNER: AdminActor = { id: "11111111-1111-4111-8111-111111111111", role: "owner" };
const MANAGER: AdminActor = { id: "33333333-3333-4333-8333-333333333333", role: "dealer_manager" };
const ADDRESS = { name: "Ravi Shah", phone: "9876543210", line1: "12 MG Road", city: "Ahmedabad", state: "Gujarat", pincode: "380001" };

const source = readFileSync(new URL("./engine.ts", import.meta.url), "utf8");
/** Keys of one handler table in engine.ts. */
function actionsOf(start: string, end: string): string[] {
  const block = source.slice(source.indexOf(start), source.indexOf(end));
  return [...block.matchAll(/^ {4}(?:"([\w.]+)"|(\w+)): async/gm)].map((m) => m[1] ?? m[2]);
}

let engine: ReturnType<typeof createDealerEngine>;
let repo: MemoryRepo;
let auth: FakeAuth;

const admin = <T = any>(action: string, payload: Record<string, unknown> = {}, actor: AdminActor = OWNER) => engine.callAdmin(actor, action, payload) as Promise<T>;
const call = <T = any>(s: DealerSession, action: string, payload: Record<string, unknown> = {}) => engine.callDealer(s, action, payload) as Promise<T>;

beforeEach(() => {
  const clock = new Date("2026-10-28T10:00:00.000Z");
  repo = new MemoryRepo(undefined, () => clock);
  auth = new FakeAuth();
  let seed = 0.12;
  engine = createDealerEngine({ repo, odoo: new FakeOdoo(), auth, notifier: new RecordingNotifier(), realtime: new RecordingRealtime(), now: () => clock, random: () => (seed = (seed * 7.3) % 1) });
});

async function dealer(name: string, email: string, variantId: number, pricePaise: number) {
  const { dealer: d } = await admin("dealers.create", { displayName: name, legalName: `${name} Pvt Ltd`, contactEmail: email, contactPhone: "9988776655", gstin: "24ABCDE1234F1Z5" });
  await admin("catalog.assign", { dealerId: d.id, variantIds: [variantId] });
  await admin("prices.saveDraft", { dealerId: d.id, variantId, pricePaise, taxBasis: "exclusive" });
  await admin("prices.publish", { dealerId: d.id });
  await admin("dealers.invite", { id: d.id });
  const session = await engine.resolveSession(auth.users.get(email)!);
  return { id: d.id as string, session };
}

/** Dealer A has an order, a cart, an offer and a price rule that nobody else may reach. */
async function world() {
  const a = await dealer("Apex Motors", "owner@apex.test", 1011, 380000);
  const b = await dealer("Beta Cars", "owner@beta.test", 1031, 410000);
  await call(a.session, "cart.setItem", { variantId: 1011, quantity: 1 });
  const { quote } = await call(a.session, "cart.get");
  const { order } = await call(a.session, "orders.place", { idempotencyKey: "key-aaaaaaaaaaaaaaaa", acceptedFingerprint: quote.fingerprint, shippingAddress: ADDRESS });
  await call(a.session, "cart.setItem", { variantId: 1011, quantity: 2 });
  const aUser = (await repo.listDealerUsers(a.id))[0];
  const rule = (await repo.listRules(a.id))[0];
  return { a, b, orderId: order.id as string, orderNumber: order.orderNumber as string, aUserId: aUser.id, ruleId: rule.id };
}

const code = (p: Promise<unknown>) => p.then(() => "OK", (e) => (e as { code?: string }).code ?? "THREW");

describe("dealer portal: every action, called by dealer B with dealer A's identifiers", () => {
  /** Actions that take an id of something: calling with A's id must be refused. */
  const BY_ID = ["catalog.get", "cart.setItem", "orders.get", "orders.reorder", "team.setStatus"];
  /** Actions that act only on the session's own dealer: A's ids in the payload are ignored. */
  const OWN_SCOPE = ["me", "me.essential", "me.extra", "notifications.list", "notifications.markSeen", "catalog.list", "catalog.categories", "cart.get", "cart.acknowledge", "cart.removeInvalid", "cart.clear", "orders.place", "orders.list", "insights", "team.list", "team.invite", "account.get", "account.update"];

  it("every dealer action is classified", () => {
    expect([...BY_ID, ...OWN_SCOPE].sort()).toEqual(actionsOf("const dealerActions:", "async function scopeFor").sort());
  });

  it("refuses A's records by id", async () => {
    const w = await world();
    const attempts: Record<string, Record<string, unknown>> = {
      "catalog.get": { templateId: 101 },
      "cart.setItem": { variantId: 1011, quantity: 1 },
      "orders.get": { id: w.orderId },
      "orders.reorder": { id: w.orderId },
      "team.setStatus": { userId: w.aUserId, status: "disabled" },
    };
    for (const action of BY_ID) expect(await code(call(w.b.session, action, attempts[action])), action).toBe("NOT_FOUND");
  });

  it("never returns or changes A's data from the other actions", async () => {
    const w = await world();
    const smuggled = { dealerId: w.a.id, id: w.orderId, orderId: w.orderId, userId: w.aUserId, email: "new@beta.test", idempotencyKey: "key-aaaaaaaaaaaaaaaa", acceptedFingerprint: "x", shippingAddress: ADDRESS, contactName: "B person" };
    const cartBefore = await repo.listCart(w.a.id);
    const dealerBefore = await repo.getDealer(w.a.id);
    for (const action of OWN_SCOPE) {
      const result = await call(w.b.session, action, smuggled).catch((e) => ({ error: e.message }));
      const text = JSON.stringify(result);
      for (const secret of [w.a.id, w.orderId, w.orderNumber, "Apex", "owner@apex.test", "380000"]) expect(text, `${action} leaked ${secret}`).not.toContain(secret);
    }
    expect(await repo.listCart(w.a.id)).toEqual(cartBefore);
    expect(await repo.getDealer(w.a.id)).toEqual(dealerBefore);
  });
});

describe("admin portal: a dealer manager granted only dealer B", () => {
  /** Act on one dealer, named by `id` or `dealerId`: must be refused for A. */
  const BY_DEALER = ["dealers.get", "dealers.update", "dealers.branding", "dealers.setStatus", "dealers.invite", "dealers.createTemporaryLogin", "dealers.addUser", "dealers.setUserStatus", "dealers.sendReset", "dealers.revokeSessions", "offers.list", "offers.save", "offers.delete", "catalog.searchMaster", "catalog.get", "catalog.assign", "catalog.unassign", "catalog.updateAccess", "prices.saveDraft", "prices.discardDraft", "prices.removeTier", "prices.applyToVariants", "prices.publish", "prices.history", "prices.revert", "prices.bulkAdjust", "prices.copyFrom", "prices.importPreview", "prices.importCommit", "preview.catalog", "audit.list"];
  const BY_ORDER = ["orders.get", "orders.retrySync", "orders.accept", "orders.reject", "orders.trackingUpdate"];
  /** Lists and counts: must be filtered to the granted dealers. */
  const FILTERED = ["dealers.list", "dealers.bulkSuspend", "orders.list", "orders.reconcile", "orders.pendingCount", "security.summary"];
  /** Not available to a dealer manager at all. */
  const NOT_ALLOWED = ["dealers.create", "portal.setMode", "roles.listManagers", "roles.setGrant"];
  /** Portal-wide, holds no dealer data. */
  const GLOBAL = ["portal.getMode"];

  const grant = (bId: string) => repo.upsertAdminGrant({ auth_user_id: MANAGER.id, dealer_ids: [bId], can_manage_pricing: true, granted_by: OWNER.id });

  it("every admin action is classified", () => {
    expect([...BY_DEALER, ...BY_ORDER, ...FILTERED, ...NOT_ALLOWED, ...GLOBAL].sort()).toEqual(actionsOf("const admin: Record", "async function saveDraft").sort());
  });

  it("is refused on every action that names dealer A or A's order", async () => {
    const w = await world();
    await grant(w.b.id);
    for (const action of BY_DEALER) {
      const byId = action.startsWith("dealers.");
      const payload = { ...(byId ? { id: w.a.id } : { dealerId: w.a.id }), userId: w.aUserId, ruleId: w.ruleId, variantId: 1011, fromDealerId: w.b.id, status: "suspended" };
      expect(await code(admin(action, payload, MANAGER)), action).toBe("NOT_FOUND");
    }
    // Copying FROM an unseen dealer into the manager's own one is just as closed.
    expect(await code(admin("prices.copyFrom", { dealerId: w.b.id, fromDealerId: w.a.id }, MANAGER))).toBe("NOT_FOUND");
    for (const action of BY_ORDER) expect(await code(admin(action, { id: w.orderId, reason: "x" }, MANAGER)), action).toBe("NOT_FOUND");
    for (const action of NOT_ALLOWED) expect(await code(admin(action, { id: w.a.id }, MANAGER)), action).toBe("FORBIDDEN");
  });

  it("cannot reach A's price rule by pairing it with dealer B", async () => {
    const w = await world();
    await grant(w.b.id);
    const before = await repo.listRules(w.a.id);
    for (const action of ["prices.removeTier", "prices.revert"]) expect(await code(admin(action, { dealerId: w.b.id, ruleId: w.ruleId }, MANAGER)), action).not.toBe("OK");
    expect(await repo.listRules(w.a.id)).toEqual(before);
  });

  it("sees only dealer B in lists and counts", async () => {
    const w = await world();
    await grant(w.b.id);
    await call(w.b.session, "orders.get", { id: w.orderId }).catch(() => undefined); // one denial, recorded against B
    await engine.recordDenied({ actorId: "99999999-9999-4999-8999-999999999999", reason: "not_a_dealer_user" }); // not B's
    expect((await admin("dealers.list", {}, MANAGER)).rows.map((r: any) => r.id)).toEqual([w.b.id]);
    expect((await admin("orders.list", {}, MANAGER)).total).toBe(0);
    expect((await admin("orders.reconcile", {}, MANAGER)).checked).toBe(0);
    expect((await admin("orders.pendingCount", {}, MANAGER)).count).toBe(0);
    expect(await admin("security.summary", {}, MANAGER)).toMatchObject({ denied: 0, crossTenant: 1 });
    expect(await admin("security.summary")).toMatchObject({ denied: 1, crossTenant: 1 });
    await admin("dealers.bulkSuspend", { ids: [w.a.id] }, MANAGER).catch(() => undefined);
    expect((await repo.getDealer(w.a.id))!.status).toBe("active");
  });
});
