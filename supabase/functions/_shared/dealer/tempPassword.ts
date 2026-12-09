// Rules for an admin-created temporary login. The marker lives in app_metadata, which only the service
// role can write (user_metadata can be edited by the signed-in user, so it can't enforce anything).
// Pure, so it is unit-tested.

export const TEMP_PASSWORD_TTL_MS = 72 * 60 * 60 * 1000;
export const TEMP_PASSWORD_MARKER = "temp_password_issued_at";

export type TempPasswordState = "none" | "must_change" | "expired";

export function tempPasswordState(appMetadata: Record<string, unknown> | null | undefined, now: number): TempPasswordState {
  const issued = appMetadata?.[TEMP_PASSWORD_MARKER];
  if (typeof issued !== "string") return "none";
  const at = Date.parse(issued);
  return Number.isNaN(at) || now - at > TEMP_PASSWORD_TTL_MS ? "expired" : "must_change";
}

/** True when the access token came from a password sign-in rather than an emailed link. */
export function signedInWithPassword(jwt: string): boolean {
  try {
    const payload = JSON.parse(atob(jwt.split(".")[1].replace(/-/g, "+").replace(/_/g, "/"))) as { amr?: { method?: string }[] };
    return !Array.isArray(payload.amr) || payload.amr.some((a) => a.method === "password");
  } catch {
    return true;
  }
}

/** Same policy as the browser (src/lib/passwordPolicy.ts). */
export function passwordProblem(pw: string): string | null {
  if (pw.length < 10) return "Use at least 10 characters.";
  if (pw.length > 72) return "Use at most 72 characters.";
  if (!/[A-Za-z]/.test(pw) || !/\d/.test(pw)) return "Include at least one letter and one number.";
  return null;
}
