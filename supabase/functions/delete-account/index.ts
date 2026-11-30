// delete-account: permanently deletes the signed-in user (Apple requires
// in-app account deletion).
//
// App call:  supabase.functions.invoke('delete-account', { method: 'POST' })
//
// Deleting the auth user cascades through the database:
//   profiles -> games, game_*, question history, balance_ledger (deleted)
//   purchases.user_id -> null (kept anonymously for revenue reports)
//   free_game_claims.user_id -> null (hashes kept: no second free game)
// The remaining paid balance is lost; the app must warn before calling this.

import { createClient } from "npm:@supabase/supabase-js@2.49.4";

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });

Deno.serve(async (req) => {
  if (req.method !== "POST") {
    return json(405, { error: "method_not_allowed" });
  }

  const authHeader = req.headers.get("Authorization");
  if (!authHeader) {
    return json(401, { error: "not_authenticated" });
  }

  const url = Deno.env.get("SUPABASE_URL")!;
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

  // Identify the caller from their own JWT.
  const userClient = createClient(url, anonKey, {
    global: { headers: { Authorization: authHeader } },
    auth: { persistSession: false },
  });
  const { data: userData, error: userError } = await userClient.auth.getUser();
  if (userError || !userData.user) {
    return json(401, { error: "not_authenticated" });
  }

  // Delete with the service role (never exposed to the app).
  const admin = createClient(url, serviceKey, {
    auth: { persistSession: false },
  });
  const { error: deleteError } = await admin.auth.admin.deleteUser(userData.user.id);
  if (deleteError) {
    console.error("delete-account failed", deleteError);
    return json(500, { error: "delete_failed" });
  }

  return json(200, { deleted: true });
});
