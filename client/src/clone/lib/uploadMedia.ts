import { supabase } from "./supabaseClient";

/** Uploads an image through the `media-upload` function, which checks what the file really is.
 * Returns the storage path, or null if it was refused. */
export async function uploadMedia(bucket: "marketing-media" | "review-media", file: File): Promise<string | null> {
  if (!supabase) return null;
  const form = new FormData();
  form.set("bucket", bucket);
  form.set("file", file);
  const { data, error } = await supabase.functions.invoke<{ path?: string }>("media-upload", { body: form });
  return error ? null : (data?.path ?? null);
}
