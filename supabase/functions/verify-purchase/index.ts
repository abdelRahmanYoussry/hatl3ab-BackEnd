// verify-purchase: PLACEHOLDER until the In-App Purchase phase.
//
// Planned flow:
//   1. App sends { platform: 'ios' | 'android', product_id, receipt/purchase_token }.
//   2. This function verifies it with the store using secrets stored as
//      Supabase function secrets (never in the repo):
//        - iOS:     App Store Server API (transaction lookup)
//        - Android: Google Play Developer API (purchases.products.get)
//   3. On success it calls public.credit_purchase(...) with the service role.
//      credit_purchase is idempotent per store_transaction_id.
//   4. The app then acknowledges / finishes the store transaction.

Deno.serve(() =>
  new Response(JSON.stringify({ error: "not_implemented" }), {
    status: 501,
    headers: { "Content-Type": "application/json" },
  })
);
