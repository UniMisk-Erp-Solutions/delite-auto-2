import { describe, expect, it } from "vitest";
import { checkoutFieldProblem, escapeLike, phoneKey } from "./inputRules.ts";

const body = { shippingName: "A Patel", shippingPhone: "+91 98250 12345", address: { line1: "1 Ring Road", city: "Surat", state: "Gujarat", pincode: "395003" }, lines: [{ qty: 1 }] };

describe("checkout input rules", () => {
  it("escapes Odoo wildcard characters", () => {
    expect(escapeLike("%@gmail.com")).toBe("\\%@gmail.com");
    expect(escapeLike("a_b@x.in")).toBe("a\\_b@x.in");
    expect(escapeLike("a\\b")).toBe("a\\\\b");
    expect(escapeLike("plain@x.in")).toBe("plain@x.in");
  });

  it("compares phone numbers by their last ten digits", () => {
    expect(phoneKey("+91 98250-12345")).toBe(phoneKey("9825012345"));
    expect(phoneKey(false)).toBe("");
  });

  it("accepts a normal order", () => {
    expect(checkoutFieldProblem(body)).toBeNull();
  });

  it("rejects oversized fields, links, wrong types and huge carts", () => {
    expect(checkoutFieldProblem({ ...body, shippingName: "x".repeat(101) })).toMatch(/too long/);
    expect(checkoutFieldProblem({ ...body, address: { ...body.address, line1: "win at http://evil.test" } })).toMatch(/links/);
    expect(checkoutFieldProblem({ ...body, shippingName: "visit www.evil.test" })).toMatch(/links/);
    expect(checkoutFieldProblem({ ...body, address: { ...body.address, city: { $ne: 1 } } })).toMatch(/Invalid/);
    expect(checkoutFieldProblem({ ...body, lines: Array.from({ length: 51 }, () => ({ qty: 1 })) })).toMatch(/Too many/);
  });
});
