// CORS for admin-only and diagnostic functions: never `*`. The handler keeps its own headers; this
// wrapper replaces Access-Control-Allow-Origin with the caller's origin only when it is on the list.
// Server-to-server callers send no Origin and are unaffected. CORS is not authentication.

import { isAllowedOrigin } from "../dealer/origins.ts";

function configuredOrigins(): string[] {
  // `Deno` is absent under Vitest.
  const env = (globalThis as { Deno?: { env: { get(name: string): string | undefined } } }).Deno?.env;
  return [env?.get("ADMIN_ALLOWED_ORIGINS"), env?.get("DEALER_ALLOWED_ORIGINS")]
    .join(",")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
}

export function restrictCors(handler: (req: Request) => Response | Promise<Response>): (req: Request) => Promise<Response> {
  return async (req) => {
    const res = await handler(req);
    const headers = new Headers(res.headers);
    headers.delete("Access-Control-Allow-Origin");
    const origin = req.headers.get("Origin");
    if (origin && isAllowedOrigin(origin, configuredOrigins())) headers.set("Access-Control-Allow-Origin", origin);
    headers.append("Vary", "Origin");
    return new Response(res.body, { status: res.status, headers });
  };
}
