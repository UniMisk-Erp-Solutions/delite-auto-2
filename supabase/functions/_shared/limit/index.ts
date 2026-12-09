// The database-backed counter for limitedHandler(). Deno-only.

import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";
import { limitedHandler, type HitCounter, type LimitRule } from "./core.ts";

let db: SupabaseClient | null = null;

const countInDatabase: HitCounter = async (key, limit, windowSeconds) => {
  db ??= createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data, error } = await db.rpc("rate_limit_hit", { p_key: key, p_limit: limit, p_window_seconds: windowSeconds });
  if (error) throw new Error(error.message);
  return typeof data === "number" ? data : 0;
};

export function withRateLimit(rule: LimitRule, handler: (req: Request) => Response | Promise<Response>, cors?: (req: Request) => Record<string, string>) {
  return limitedHandler(countInDatabase, rule, handler, cors);
}
