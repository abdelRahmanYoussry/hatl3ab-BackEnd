// store-notifications: Apple and Google call this when something happens to a
// purchase. We act on refunds: the games of that purchase are removed
// (public.refund_purchase; the balance may go negative, decided 2026-12-01).
//
// JWT verification is off (config.toml): the stores have no Supabase user.
//
// Apple: App Store Server Notifications V2. In App Store Connect, set
//   https://<project>.supabase.co/functions/v1/store-notifications?store=apple
//   The body is { signedPayload } (a JWS). We do not trust it: we take the
//   transaction id from it and ask the App Store Server API ourselves, and only
//   refund when Apple says the transaction is revoked. A forged call can only
//   trigger that check.
//
// Google: Real-time developer notifications through a Pub/Sub push
//   subscription with the endpoint
//   https://<project>.supabase.co/functions/v1/store-notifications?store=google&token=<GOOGLE_PUBSUB_TOKEN>
//   GOOGLE_PUBSUB_TOKEN is a long random function secret; a call without it is
//   rejected. voidedPurchaseNotification -> refund by orderId.
//
// Replies 200 when handled or ignored (so the store stops retrying) and 5xx
// when it should retry later.

import { createClient } from "npm:@supabase/supabase-js@2.49.4";
import { decodeJwsPayload } from "../_shared/jwt.ts";
import { AppStore, StoreError } from "../_shared/stores.ts";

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
  for (let i = 0; i < Math.max(ea.length, eb.length); i++) diff |= (ea[i] ?? 0) ^ (eb[i] ?? 0);
  return diff === 0;
};

const apple = new AppStore();
const admin = () =>
  createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });

/** Refunds a purchase. A purchase we never credited is nothing to undo. */
async function refund(storeTransactionId: string): Promise<string> {
  const { error } = await admin().rpc("refund_purchase", { p_store_transaction_id: storeTransactionId });
  if (!error) return "refunded";
  if (error.message === "purchase_not_found") return "not_found";
  throw new StoreError("server_error", 500, error.message);
}

async function handleApple(body: { signedPayload?: string }) {
  if (!body.signedPayload) return json(400, { error: "invalid_request" });
  const payload = decodeJwsPayload<{
    notificationType?: string;
    data?: { bundleId?: string; signedTransactionInfo?: string };
  }>(body.signedPayload);

  if (payload.notificationType !== "REFUND") return json(200, { result: "ignored", type: payload.notificationType });
  if (!apple.configured) throw new StoreError("store_not_configured", 503);

  const info = payload.data?.signedTransactionInfo;
  const claimedId = info ? String(decodeJwsPayload<{ transactionId?: string }>(info).transactionId ?? "") : "";
  if (!/^\d+$/.test(claimedId)) return json(400, { error: "invalid_request" });

  // Ask Apple: only a transaction Apple itself reports as revoked is refunded.
  const tx = await apple.getTransaction(claimedId);
  if (tx.bundleId !== apple.bundleId) return json(200, { result: "ignored", reason: "wrong_app" });
  if (!tx.revocationDate) return json(200, { result: "ignored", reason: "not_revoked" });
  return json(200, { result: await refund(tx.transactionId) });
}

async function handleGoogle(req: Request, body: { message?: { data?: string } }) {
  const expected = Deno.env.get("GOOGLE_PUBSUB_TOKEN") ?? "";
  const given = new URL(req.url).searchParams.get("token") ?? "";
  if (expected.length < 16 || !sameSecret(given, expected)) return json(401, { error: "unauthorized" });

  if (!body.message?.data) return json(400, { error: "invalid_request" });
  const event = JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(body.message.data), (c) => c.charCodeAt(0)))) as {
    packageName?: string;
    voidedPurchaseNotification?: { purchaseToken?: string; orderId?: string; productType?: number };
  };

  const voided = event.voidedPurchaseNotification;
  if (!voided) return json(200, { result: "ignored" });
  const packageName = Deno.env.get("ANDROID_PACKAGE_NAME") ?? "";
  if (packageName && event.packageName !== packageName) return json(200, { result: "ignored", reason: "wrong_app" });

  // verify-purchase stores orderId, or token:<purchaseToken> when there is none.
  const ids = [voided.orderId, voided.purchaseToken && `token:${voided.purchaseToken}`].filter(Boolean) as string[];
  for (const id of ids) {
    const result = await refund(id);
    if (result === "refunded") return json(200, { result });
  }
  return json(200, { result: "not_found" });
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json(405, { error: "method_not_allowed" });
  const store = new URL(req.url).searchParams.get("store");

  let body: Record<string, unknown>;
  try {
    body = await req.json();
  } catch {
    return json(400, { error: "invalid_request" });
  }

  try {
    if (store === "apple") return await handleApple(body as { signedPayload?: string });
    if (store === "google") return await handleGoogle(req, body as { message?: { data?: string } });
    return json(400, { error: "invalid_request" });
  } catch (e) {
    if (e instanceof StoreError) {
      console.error("store-notifications", e.code, e.message);
      // purchase_not_found from Apple: nothing to refund, do not retry.
      if (e.code === "purchase_not_found") return json(200, { result: "not_found" });
      return json(e.status, { error: e.code });
    }
    // Unreadable payload (bad JWS, base64 or JSON): retrying will not help.
    if (e instanceof SyntaxError || (e as Error).message === "invalid_jws" || (e as Error).name === "InvalidCharacterError") {
      return json(400, { error: "invalid_request" });
    }
    console.error("store-notifications failed", e);
    return json(500, { error: "server_error" });
  }
});
