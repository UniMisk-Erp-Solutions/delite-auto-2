// POST /functions/v1/media-upload   multipart form: bucket, file
//
// The only way an image gets into the public `marketing-media` / `review-media` buckets: the file's
// real format is read from its bytes, and the stored name and content type come from that, never
// from what the browser claims. See Documentations MD/system-security-hardening-audit.md.

import { createClient } from "npm:@supabase/supabase-js@2";
import { requireAdmin } from "../_shared/auth/requireAdmin.ts";
import { withRateLimit } from "../_shared/limit/index.ts";
import { MAX_UPLOAD_BYTES, sniffImage } from "../_shared/uploads/sniff.ts";

const CORS_HEADERS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", ...CORS_HEADERS } });
}

Deno.serve(withRateLimit({ name: "media-upload", limit: 60, windowSeconds: 600 }, async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: CORS_HEADERS });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);
  // Refused before the body is read; the exact size is checked again below.
  if (Number(req.headers.get("content-length") ?? 0) > MAX_UPLOAD_BYTES + 65536) return json({ error: "File too large (max 8MB)" }, 413);

  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!jwt) return json({ error: "Please sign in" }, 401);
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: userData } = await db.auth.getUser(jwt);
  if (!userData.user) return json({ error: "Your session has expired — please sign in again" }, 401);

  const form = await req.formData().catch(() => null);
  const bucket = form?.get("bucket");
  const file = form?.get("file");
  if ((bucket !== "marketing-media" && bucket !== "review-media") || !(file instanceof File)) return json({ error: "Invalid upload" }, 400);

  if (bucket === "marketing-media") {
    const auth = await requireAdmin(req, ["owner", "admin", "content"]);
    if (auth instanceof Response) return new Response(auth.body, { status: auth.status, headers: { "Content-Type": "application/json", ...CORS_HEADERS } });
  }

  if (file.size > MAX_UPLOAD_BYTES) return json({ error: "File too large (max 8MB)" }, 413);
  const bytes = new Uint8Array(await file.arrayBuffer());
  const kind = sniffImage(bytes);
  if (!kind) return json({ error: "Only JPEG, PNG or WebP images can be uploaded" }, 415);

  const path = `${userData.user.id}/${Date.now()}-${crypto.randomUUID().slice(0, 8)}.${kind.ext}`;
  const { error } = await db.storage.from(bucket).upload(path, bytes, { contentType: kind.mime });
  if (error) {
    console.error("[media-upload] failed:", error.message);
    return json({ error: "Upload failed — please try again" }, 502);
  }
  return json({ path, mime: kind.mime });
}));
