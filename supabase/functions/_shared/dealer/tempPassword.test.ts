import { describe, expect, it } from "vitest";
import { passwordProblem, signedInWithPassword, TEMP_PASSWORD_TTL_MS, tempPasswordState } from "./tempPassword.ts";

const NOW = Date.parse("2026-12-07T12:00:00Z");
const jwt = (claims: object) => `h.${btoa(JSON.stringify(claims))}.s`;

describe("temporary passwords", () => {
  it("must be changed while fresh and expire after 72 hours", () => {
    const at = (ms: number) => ({ temp_password_issued_at: new Date(NOW - ms).toISOString() });
    expect(tempPasswordState({}, NOW)).toBe("none");
    expect(tempPasswordState(at(1000), NOW)).toBe("must_change");
    expect(tempPasswordState(at(TEMP_PASSWORD_TTL_MS + 1), NOW)).toBe("expired");
    expect(tempPasswordState({ temp_password_issued_at: "garbage" }, NOW)).toBe("expired");
  });
  it("tells a password sign-in from an emailed link, assuming password when unsure", () => {
    expect(signedInWithPassword(jwt({ amr: [{ method: "password" }] }))).toBe(true);
    expect(signedInWithPassword(jwt({ amr: [{ method: "otp" }] }))).toBe(false);
    expect(signedInWithPassword(jwt({}))).toBe(true);
    expect(signedInWithPassword("not-a-token")).toBe(true);
  });
  it("enforces the password policy", () => {
    expect(passwordProblem("short1")).not.toBeNull();
    expect(passwordProblem("allletterslong")).not.toBeNull();
    expect(passwordProblem("goodpassword1")).toBeNull();
  });
});
