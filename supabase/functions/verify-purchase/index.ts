// verify-purchase: the app calls this after the store says a purchase went
// through. The server asks the store itself, then adds the games
// (public.credit_purchase is idempotent per store transaction).
//
// Auth: the player's Supabase JWT (verify_jwt on).
//
// POST body:
//   Android: { "platform": "android", "product_id": "hatl3ab_games_3", "purchase_token": "..." }
//   iOS:     { "platform": "ios", "transaction_id": "2000000123456789" }
//   Demo:    { "platform": "demo", "product_id": "hatl3ab_games_3" }
//            Only where the secret DEMO_PURCHASES is "true" (the Dev project,
//            until the Play products exist): no store, no payment, but the
//            games are really added and the purchase lands in the history,
//            like a real one. Anywhere else: 403 demo_disabled.
// 200: { credited, games_added?, balance }
//      credited = false when this purchase was already counted (safe to retry).
// 4xx/5xx: { error: <code> }
//   invalid_request, not_authenticated, purchase_not_found, purchase_pending,
//   purchase_canceled, purchase_refunded, purchase_wrong_user, wrong_app,
//   unknown_product, store_not_configured, store_auth_failed, store_unavailable,
//   demo_disabled
//
// The app must tie each purchase to the player, or it is rejected:
//   Android: setObfuscatedAccountId(<supabase user id>)
//   iOS:     appAccountToken = <supabase user id> (a UUID)
// Then: Android purchases are consumed here; on iOS the app finishes the
// transaction after a 200.

import { createClient } from "npm:@supabase/supabase-js@2.49.4";
import { AppStore, GooglePlay, StoreError } from "../_shared/stores.ts";

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8" },
  });

const google = new GooglePlay();
const apple = new AppStore();

type Body = { platform?: string; product_id?: string; purchase_token?: string; transaction_id?: string };

Deno.serve(async (req) => {
  if (req.method !== "POST") return json(405, { error: "method_not_allowed" });

  const authHeader = req.headers.get("Authorization") ?? "";
  const userClient = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: authHeader } },
    auth: { persistSession: false },
  });
  const { data: userData } = await userClient.auth.getUser();
  const userId = userData?.user?.id;
  if (!userId) return json(401, { error: "not_authenticated" });

  let body: Body;
  try {
    body = await req.json();
  } catch {
    return json(400, { error: "invalid_request" });
  }

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });

  const credit = async (platform: "ios" | "android", productId: string, transactionId: string, raw: unknown) => {
    const { data, error } = await admin.rpc("credit_purchase", {
      p_user_id: userId,
      p_platform: platform,
      p_product_id: productId,
      p_store_transaction_id: transactionId,
      p_raw_receipt: raw,
    });
    if (error) {
      if (error.message === "unknown_product") throw new StoreError("unknown_product", 400);
      console.error("credit_purchase failed", error);
      throw new StoreError("server_error", 500);
    }
    return data as { credited: boolean; games_added?: number; balance: number };
  };

  try {
    if (body.platform === "android") {
      const productId = body.product_id?.trim() ?? "";
      const token = body.purchase_token?.trim() ?? "";
      if (!productId || !token) return json(400, { error: "invalid_request" });
      if (!google.configured) throw new StoreError("store_not_configured", 503);

      const purchase = await google.getProductPurchase(productId, token);
      if (purchase.purchaseState === 2) throw new StoreError("purchase_pending", 409);
      if (purchase.purchaseState !== 0) throw new StoreError("purchase_canceled", 409);
      if (purchase.obfuscatedExternalAccountId !== userId) throw new StoreError("purchase_wrong_user", 403);

      // orderId is the store transaction; it is missing only for some test
      // purchases, where the token itself is unique.
      const transactionId = purchase.orderId || `token:${token}`;
      const result = await credit("android", purchase.productId, transactionId, purchase.raw);
      if (purchase.consumptionState === 0) {
        try {
          await google.consume(purchase.productId, token);
        } catch (e) {
          // Credited already; the next call (same token) consumes it.
          console.error("consume failed", e);
        }
      }
      return json(200, result);
    }

    if (body.platform === "demo") {
      if (Deno.env.get("DEMO_PURCHASES") !== "true") return json(403, { error: "demo_disabled" });
      const productId = body.product_id?.trim() ?? "";
      if (!productId) return json(400, { error: "invalid_request" });
      // Each demo purchase is a new transaction (it credits once).
      return json(200, await credit("android", productId, `demo:${crypto.randomUUID()}`, { demo: true }));
    }

    if (body.platform === "ios") {
      const transactionId = body.transaction_id?.trim() ?? "";
      if (!/^\d+$/.test(transactionId)) return json(400, { error: "invalid_request" });
      if (!apple.configured) throw new StoreError("store_not_configured", 503);

      const tx = await apple.getTransaction(transactionId);
      if (tx.bundleId !== apple.bundleId) throw new StoreError("wrong_app", 403);
      if (tx.revocationDate) throw new StoreError("purchase_refunded", 409);
      if (tx.appAccountToken?.toLowerCase() !== userId.toLowerCase()) {
        throw new StoreError("purchase_wrong_user", 403);
      }
      return json(200, await credit("ios", tx.productId, tx.transactionId, tx.raw));
    }

    return json(400, { error: "invalid_request" });
  } catch (e) {
    if (e instanceof StoreError) {
      if (e.status >= 500) console.error(e.code, e.message);
      return json(e.status, { error: e.code });
    }
    console.error("verify-purchase failed", e);
    return json(500, { error: "server_error" });
  }
});
