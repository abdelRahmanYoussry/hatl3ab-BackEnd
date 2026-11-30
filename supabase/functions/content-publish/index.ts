// content-publish: called by the Google Sheet (Apps Script) to publish content.
//
// Auth: header `x-publish-secret` must equal the CONTENT_PUBLISH_SECRET
// function secret. JWT verification is off for this function (config.toml),
// because the sheet has no Supabase user.
//
// POST body:
//   { "action": "media-plan", "items": [{ source, version, bucket, ext }] }
//     -> { items: [{ source, version, bucket, path, media_type, needs_upload,
//                    upload_url? /* relative: prefix with the project URL, PUT the file */ }
//                  | { ..., error }] }
//   { "action": "publish", "payload": { sections, categories, questions } }
//     -> { changed, errors: [{ tab, row, code, message }] }
//
// It never deletes anything (see public.content_publish).

import { createClient } from "npm:@supabase/supabase-js@2.49.4";

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8" },
  });

// Constant-time string comparison for the shared secret.
const sameSecret = (a: string, b: string) => {
  const ea = new TextEncoder().encode(a);
  const eb = new TextEncoder().encode(b);
  let diff = ea.length ^ eb.length;
  for (let i = 0; i < Math.max(ea.length, eb.length); i++) {
    diff |= (ea[i] ?? 0) ^ (eb[i] ?? 0);
  }
  return diff === 0;
};

Deno.serve(async (req) => {
  if (req.method !== "POST") {
    return json(405, { error: "method_not_allowed" });
  }

  const expected = Deno.env.get("CONTENT_PUBLISH_SECRET") ?? "";
  const given = req.headers.get("x-publish-secret") ?? "";
  if (expected.length < 16 || !sameSecret(given, expected)) {
    return json(401, { error: "unauthorized" });
  }

  let body: { action?: string; items?: unknown[]; payload?: unknown };
  try {
    body = await req.json();
  } catch {
    return json(400, { error: "invalid_json" });
  }

  const admin = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    { auth: { persistSession: false } },
  );

  if (body.action === "media-plan") {
    const { data, error } = await admin.rpc("content_media_plan", { p_items: body.items ?? [] });
    if (error) {
      console.error("content_media_plan failed", error);
      return json(500, { error: "media_plan_failed" });
    }

    const items = [];
    for (const item of data as Array<Record<string, unknown>>) {
      if (item.error || !item.needs_upload) {
        items.push(item);
        continue;
      }
      const bucket = item.bucket as string;
      const path = item.path as string;
      const signed = await admin.storage.from(bucket).createSignedUploadUrl(path, { upsert: true });
      if (signed.error) {
        console.error("createSignedUploadUrl failed", signed.error);
        items.push({ ...item, error: "تعذّر تجهيز رفع الملف، جرّب تاني" });
        continue;
      }
      // Relative URL: the sheet prefixes its project URL (the function's own
      // SUPABASE_URL can be an internal address).
      const encodedPath = path.split("/").map(encodeURIComponent).join("/");
      items.push({
        ...item,
        upload_url: `/storage/v1/object/upload/sign/${bucket}/${encodedPath}?token=${signed.data.token}`,
      });
    }
    return json(200, { items });
  }

  if (body.action === "publish") {
    const { data, error } = await admin.rpc("content_publish", { p_payload: body.payload ?? {} });
    if (error) {
      console.error("content_publish failed", error);
      return json(500, { error: "publish_failed" });
    }
    return json(200, data);
  }

  return json(400, { error: "unknown_action" });
});
