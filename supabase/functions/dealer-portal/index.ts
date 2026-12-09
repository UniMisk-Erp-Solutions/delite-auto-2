// supabase/functions/dealer-portal/index.ts
//
// POST /functions/v1/dealer-portal   { "action": "catalog.list", "payload": { ... } }
//
// The ONE Edge Function behind dealers.deliteauto.com. The dealer is derived from the caller's
// verified Supabase session via `dealer_users` — a `dealerId` in the payload is never read. A signed-in
// consumer or admin account with no dealer_users row gets 403 (and a security.denied audit entry).
// Responses are `private, no-store` and CORS is an explicit origin allow-list: contract prices are
// never cacheable by a shared cache. See Documentations MD/dealer-portal.md.

import { createClient, type SupabaseClient, type User } from "npm:@supabase/supabase-js@2";
import { passwordProblem, signedInWithPassword, TEMP_PASSWORD_MARKER, tempPasswordState, type TempPasswordState } from "../_shared/dealer/tempPassword.ts";
import { adminClient, buildDeps, corsHeaders, errorResponse, jsonResponse, rateLimit, readJsonBody } from "../_shared/dealer/deps.ts";
import { DealerError } from "../_shared/dealer/errors.ts";
import { createDealerEngine } from "../_shared/dealer/engine.ts";
import { withRateLimit } from "../_shared/limit/index.ts";

/** `iat` of the (already verified by getUser) access token — used to refuse tokens issued before a revoke. */
function tokenIssuedAt(authHeader: string): number | undefined {
  try {
    const payload = authHeader.replace(/^Bearer\s+/i, "").split(".")[1];
    const json = JSON.parse(atob(payload.replace(/-/g, "+").replace(/_/g, "/")));
    return typeof json.iat === "number" ? json.iat : undefined;
  } catch {
    return undefined;
  }
}

async function replaceTemporaryPassword(db: SupabaseClient, user: User, jwt: string, state: TempPasswordState, password: unknown): Promise<void> {
  if (state === "none") throw new DealerError("VALIDATION", "This account has no temporary password");
  // After expiry only an emailed reset link may set the password, not the old temporary one.
  if (state === "expired" && signedInWithPassword(jwt)) throw new DealerError("FORBIDDEN", "Your temporary password has expired. Use “Forgot your password?” to set a new one.");
  if (typeof password !== "string") throw new DealerError("VALIDATION", "Enter a new password");
  const weak = passwordProblem(password);
  if (weak) throw new DealerError("VALIDATION", weak);
  // A throwaway client, so a successful probe never replaces the service client's own credentials.
  const probe = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false, autoRefreshToken: false } });
  const same = await probe.auth.signInWithPassword({ email: user.email!, password });
  if (!same.error) throw new DealerError("VALIDATION", "Choose a password different from the temporary one");
  const { error } = await db.auth.admin.updateUserById(user.id, {
    password,
    app_metadata: { [TEMP_PASSWORD_MARKER]: null },
    user_metadata: { must_change_password: false },
  });
  if (error) {
    console.error("[dealer-auth] password change failed:", error.message);
    throw new DealerError("VALIDATION", "Couldn't save that password — try a different one");
  }
}

Deno.serve(withRateLimit({ name: "dealer-portal", limit: 300, windowSeconds: 60 }, async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders(req) });
  const requestId = crypto.randomUUID();
  if (req.method !== "POST") return jsonResponse(req, { error: { code: "VALIDATION", message: "Method not allowed" } }, 405, requestId);

  try {
    const { action, payload } = await readJsonBody(req);
    const db = adminClient();
    const engine = createDealerEngine(buildDeps(db));

    // The one unauthenticated action: the branded landing/login page of a dealer's own address
    // (<slug>.dealers...). It returns display name, logo, accent colour and welcome text only - never
    // products, prices or users - and an unknown / inactive portal is indistinguishable from "none".
    if (action === "public.brand") {
      const ip = (req.headers.get("x-forwarded-for") ?? "unknown").split(",")[0].trim();
      rateLimit(`dealer-brand:${ip}`, 60);
      const brand = await engine.publicBrand(String((payload as { slug?: unknown } | null)?.slug ?? ""));
      if (!brand) throw new DealerError("NOT_FOUND", "This dealer portal doesn't exist");
      return jsonResponse(req, { brand }, 200, requestId);
    }

    const authHeader = req.headers.get("Authorization");
    if (!authHeader) throw new DealerError("UNAUTHENTICATED", "Please sign in");
    const { data, error } = await db.auth.getUser(authHeader.replace(/^Bearer\s+/i, ""));
    if (error || !data.user) throw new DealerError("UNAUTHENTICATED", "Your session has expired — please sign in again");
    rateLimit(`dealer:${data.user.id}`, 180);

    // An admin-issued temporary password opens nothing until the dealer has replaced it.
    const jwt = authHeader.replace(/^Bearer\s+/i, "");
    const temp = tempPasswordState(data.user.app_metadata, Date.now());
    if (action === "account.setInitialPassword") {
      // Still enforces dealer membership, suspension and revocation before touching the password.
      await engine.resolveSession(data.user.id, requestId, tokenIssuedAt(authHeader));
      await replaceTemporaryPassword(db, data.user, jwt, temp, (payload as { password?: unknown } | null)?.password);
      return jsonResponse(req, { ok: true }, 200, requestId);
    }
    if (temp === "expired") throw new DealerError("FORBIDDEN", "Your temporary password has expired. Use “Forgot your password?” to set a new one.");
    if (temp === "must_change") throw new DealerError("FORBIDDEN", "Choose your own password before continuing.");

    const session = await engine.resolveSession(data.user.id, requestId, tokenIssuedAt(authHeader));
    const result = await engine.callDealer(session, action, payload);
    return jsonResponse(req, result, 200, requestId);
  } catch (err) {
    return errorResponse(req, err, requestId);
  }
}, corsHeaders));
