// Request limiting for Edge Function handlers. Pure (the counter is injected) so it is unit-tested.
// This is abuse control, not authorization: if the counter can't be reached the request goes through.

export interface LimitRule {
  name: string;
  limit: number;
  windowSeconds: number;
}

/** Returns 0 when allowed, otherwise the seconds to wait. */
export type HitCounter = (key: string, limit: number, windowSeconds: number) => Promise<number>;

const DEFAULT_CORS = (): Record<string, string> => ({
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
});

/** Cloudflare's header can't be set by the caller; X-Forwarded-For is only the fallback. */
export function clientIp(req: Request): string {
  return (req.headers.get("cf-connecting-ip") ?? req.headers.get("x-forwarded-for")?.split(",")[0] ?? "unknown").trim().slice(0, 64);
}

export function limitedHandler(
  count: HitCounter,
  rule: LimitRule,
  handler: (req: Request) => Response | Promise<Response>,
  cors: (req: Request) => Record<string, string> = DEFAULT_CORS,
): (req: Request) => Promise<Response> {
  return async (req) => {
    if (req.method !== "OPTIONS") {
      let wait = 0;
      try {
        wait = await count(`${rule.name}:${clientIp(req)}`, rule.limit, rule.windowSeconds);
      } catch (err) {
        console.error("[rate-limit] counter unavailable:", err instanceof Error ? err.message : err);
      }
      if (wait > 0) {
        const message = `Too many requests — please try again in ${wait} seconds`;
        // `error` is an object for the dealer client and carries the same text for the others.
        return new Response(JSON.stringify({ error: { code: "RATE_LIMITED", message }, message }), {
          status: 429,
          headers: { ...cors(req), "Content-Type": "application/json", "Retry-After": String(wait), "Access-Control-Expose-Headers": "Retry-After" },
        });
      }
    }
    return handler(req);
  };
}
