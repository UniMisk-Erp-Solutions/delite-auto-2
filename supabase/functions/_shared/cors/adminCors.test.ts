import { describe, expect, it } from "vitest";
import { restrictCors } from "./adminCors.ts";

const handler = restrictCors(() => new Response("{}", { headers: { "Access-Control-Allow-Origin": "*", "Content-Type": "application/json" } }));
const call = (origin?: string) => handler(new Request("https://fn.test", { method: "POST", headers: origin ? { Origin: origin } : {} }));

describe("restrictCors", () => {
  it("echoes an allowed origin and keeps the handler's other headers", async () => {
    const res = await call("https://www.deliteauto.com");
    expect(res.headers.get("Access-Control-Allow-Origin")).toBe("https://www.deliteauto.com");
    expect(res.headers.get("Content-Type")).toBe("application/json");
  });
  it("never leaves a wildcard for an unknown origin or no origin", async () => {
    expect((await call("https://evil.example")).headers.get("Access-Control-Allow-Origin")).toBeNull();
    expect((await call()).headers.get("Access-Control-Allow-Origin")).toBeNull();
  });
});
