// End-to-end test of the purchase functions (verify-purchase and
// store-notifications) on the LOCAL stack.
//
// It runs the real functions in Supabase's edge runtime (Docker) and points them
// at fake Google Play / App Store servers started here, with throwaway keys
// generated for this run. The fakes check the function's signed JWTs, so key
// handling is tested too. No real store and no real secret is used.
//
//   npm run fn:test        (needs `npm run db:start` first)

import assert from "node:assert/strict";
import { execSync, spawn } from "node:child_process";
import { createServer } from "node:http";
import { generateKeyPairSync, createVerify } from "node:crypto";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const PORT = 54390;
const FAKE = `http://host.docker.internal:${PORT}`;
const PACKAGE = "com.test.hatl3ab";
const BUNDLE = "com.test.hatl3ab";
const PUBSUB_TOKEN = "test-pubsub-token-0123456789";

// ---------------------------------------------------------------------------
// Local stack + throwaway keys
// ---------------------------------------------------------------------------
const status = JSON.parse(execSync("npx supabase status -o json", { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] })
  .replace(/^[^{]*/, ""));
const API = status.API_URL;
const ANON = status.ANON_KEY;
const SERVICE = status.SERVICE_ROLE_KEY;

const rsa = generateKeyPairSync("rsa", { modulusLength: 2048 });
const ec = generateKeyPairSync("ec", { namedCurve: "P-256" });
const pem = (key) => key.export({ type: "pkcs8", format: "pem" });

// ---------------------------------------------------------------------------
// Fake stores
// ---------------------------------------------------------------------------
const googlePurchases = new Map(); // token -> purchase JSON
const consumed = [];
const appleProduction = new Map(); // transactionId -> payload
const appleSandbox = new Map();
const jwtFailures = [];

const b64url = (v) => Buffer.from(JSON.stringify(v)).toString("base64url");
const unsignedJws = (payload) => `${b64url({ alg: "ES256" })}.${b64url(payload)}.sig`;

function verifyJwt(token, publicKey, alg) {
  const [h, p, s] = token.split(".");
  const verifier = createVerify("SHA256");
  verifier.update(`${h}.${p}`);
  const ok = alg === "RS256"
    ? verifier.verify(publicKey, Buffer.from(s, "base64url"))
    : verifier.verify({ key: publicKey, dsaEncoding: "ieee-p1363" }, Buffer.from(s, "base64url"));
  return ok ? JSON.parse(Buffer.from(p, "base64url").toString()) : null;
}

const server = createServer(async (req, res) => {
  const send = (code, body) => { res.writeHead(code, { "Content-Type": "application/json" }); res.end(body ? JSON.stringify(body) : ""); };
  let body = "";
  for await (const chunk of req) body += chunk;
  const url = new URL(req.url, "http://x");

  if (req.method === "POST" && url.pathname === "/google/token") {
    const assertion = new URLSearchParams(body).get("assertion");
    const claims = verifyJwt(assertion, rsa.publicKey, "RS256");
    if (!claims || claims.scope !== "https://www.googleapis.com/auth/androidpublisher") {
      jwtFailures.push("google"); return send(401, { error: "bad assertion" });
    }
    return send(200, { access_token: "fake-google-token", expires_in: 3600 });
  }

  const g = url.pathname.match(/^\/google\/androidpublisher\/v3\/applications\/([^/]+)\/purchases\/products\/([^/]+)\/tokens\/([^/:]+)(:consume)?$/);
  if (g) {
    if (req.headers.authorization !== "Bearer fake-google-token") return send(401, {});
    if (decodeURIComponent(g[1]) !== PACKAGE) return send(404, {});
    const token = decodeURIComponent(g[3]);
    const purchase = googlePurchases.get(token);
    if (!purchase || purchase.productId !== decodeURIComponent(g[2])) return send(404, { error: "not found" });
    if (g[4]) { consumed.push(token); purchase.consumptionState = 1; return send(204); }
    return send(200, purchase);
  }

  const a = url.pathname.match(/^\/apple-(prod|sandbox)\/inApps\/v1\/transactions\/(\d+)$/);
  if (a) {
    const claims = verifyJwt((req.headers.authorization ?? "").replace("Bearer ", ""), ec.publicKey, "ES256");
    if (!claims || claims.aud !== "appstoreconnect-v1" || claims.bid !== BUNDLE) {
      jwtFailures.push("apple"); return send(401, {});
    }
    const store = a[1] === "prod" ? appleProduction : appleSandbox;
    const tx = store.get(a[2]);
    return tx ? send(200, { signedTransactionInfo: unsignedJws(tx) }) : send(404, {});
  }

  send(404, { error: "no route" });
});
await new Promise((r) => server.listen(PORT, "0.0.0.0", r));

// ---------------------------------------------------------------------------
// Serve the function with the fake-store env
// ---------------------------------------------------------------------------
const dir = mkdtempSync(join(tmpdir(), "verify-purchase-"));
const envFile = join(dir, ".env");
writeFileSync(envFile, [
  `ANDROID_PACKAGE_NAME=${PACKAGE}`,
  `GOOGLE_SERVICE_ACCOUNT_JSON=${JSON.stringify({ client_email: "test@fake.iam", private_key: pem(rsa.privateKey) })}`,
  `GOOGLE_API_BASE=${FAKE}/google`,
  `GOOGLE_TOKEN_URL=${FAKE}/google/token`,
  `APPLE_ISSUER_ID=fake-issuer`,
  `APPLE_KEY_ID=FAKEKEY123`,
  `APPLE_PRIVATE_KEY=${JSON.stringify(pem(ec.privateKey)).slice(1, -1)}`,
  `APPLE_BUNDLE_ID=${BUNDLE}`,
  `APPLE_API_BASE=${FAKE}/apple-prod`,
  `APPLE_SANDBOX_API_BASE=${FAKE}/apple-sandbox`,
  `GOOGLE_PUBSUB_TOKEN=${PUBSUB_TOKEN}`,
].join("\n"));

const serve = spawn("npx", ["supabase", "functions", "serve", "--env-file", envFile], {
  shell: true, stdio: ["ignore", "pipe", "pipe"],
});
let serveLog = "";
serve.stdout.on("data", (d) => (serveLog += d));
serve.stderr.on("data", (d) => (serveLog += d));

const FN = `${API}/functions/v1/verify-purchase`;
async function waitForFunction() {
  // The stack's default runtime answers too, without our env: wait until the
  // serve command has replaced it.
  for (let i = 0; i < 120 && !serveLog.includes("Serving functions on"); i++) {
    await new Promise((r) => setTimeout(r, 1000));
  }
  if (!serveLog.includes("Serving functions on")) throw new Error(`functions serve did not start:\n${serveLog}`);
  for (let i = 0; i < 90; i++) {
    try {
      const r = await fetch(FN, { method: "POST", headers: { Authorization: `Bearer ${ANON}` }, body: "{}" });
      if (r.status !== 502 && r.status !== 503 && r.status !== 404) return;
    } catch { /* not up yet */ }
    await new Promise((r) => setTimeout(r, 1000));
  }
  throw new Error(`function did not start:\n${serveLog}`);
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------
async function signUp(tag) {
  const stamp = Date.now();
  const res = await fetch(`${API}/auth/v1/signup`, {
    method: "POST", headers: { apikey: ANON, "Content-Type": "application/json" },
    body: JSON.stringify({ email: `${tag}_${stamp}@example.com`, password: `pass${stamp}x`, data: {
      first_name: "Buyer", last_name: tag, country_code: "+20", phone: `15${String(stamp).slice(-8)}`,
      birth_date: "1990-01-01", terms_accepted: true } }),
  }).then((r) => r.json());
  assert.ok(res.access_token, JSON.stringify(res));
  return { id: res.user.id, token: res.access_token };
}

const verify = (user, body) => fetch(FN, {
  method: "POST",
  headers: { apikey: ANON, Authorization: `Bearer ${user?.token ?? ANON}`, "Content-Type": "application/json" },
  body: typeof body === "string" ? body : JSON.stringify(body),
}).then(async (r) => ({ status: r.status, body: await r.json() }));

let passed = 0;
async function check(name, fn) {
  await fn();
  passed++;
  console.log(`ok ${passed} - ${name}`);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
const users = [];
const txIds = [];
try {
  await waitForFunction();
  const [buyer, other] = [await signUp("buyer"), await signUp("other")];
  users.push(buyer, other);

  googlePurchases.set("g-ok", { orderId: "GPA.TEST-0001", productId: "hatl3ab_games_3", purchaseState: 0, consumptionState: 0, obfuscatedExternalAccountId: buyer.id });
  googlePurchases.set("g-pending", { orderId: "GPA.TEST-0002", productId: "hatl3ab_games_1", purchaseState: 2, consumptionState: 0, obfuscatedExternalAccountId: buyer.id });
  googlePurchases.set("g-other-user", { orderId: "GPA.TEST-0003", productId: "hatl3ab_games_1", purchaseState: 0, consumptionState: 0, obfuscatedExternalAccountId: other.id });
  googlePurchases.set("g-unknown-product", { orderId: "GPA.TEST-0004", productId: "not_a_pack", purchaseState: 0, consumptionState: 0, obfuscatedExternalAccountId: buyer.id });
  appleSandbox.set("2000000000000001", { transactionId: "2000000000000001", bundleId: BUNDLE, productId: "hatl3ab_games_1", type: "Consumable", appAccountToken: buyer.id.toUpperCase(), environment: "Sandbox" });
  appleProduction.set("2000000000000002", { transactionId: "2000000000000002", bundleId: BUNDLE, productId: "hatl3ab_games_2", appAccountToken: buyer.id, revocationDate: 1764000000000 });
  appleProduction.set("2000000000000003", { transactionId: "2000000000000003", bundleId: "com.someone.else", productId: "hatl3ab_games_2", appAccountToken: buyer.id });
  appleProduction.set("2000000000000004", { transactionId: "2000000000000004", bundleId: BUNDLE, productId: "hatl3ab_games_2", appAccountToken: other.id });
  txIds.push("GPA.TEST-0001", "2000000000000001");

  await check("no login -> 401", async () => {
    const r = await verify(null, { platform: "android", product_id: "hatl3ab_games_3", purchase_token: "g-ok" });
    assert.equal(r.status, 401);
  });
  await check("bad body -> invalid_request", async () => {
    assert.deepEqual((await verify(buyer, "not json")).body, { error: "invalid_request" });
    assert.deepEqual((await verify(buyer, { platform: "android" })).body, { error: "invalid_request" });
    assert.deepEqual((await verify(buyer, { platform: "ios", transaction_id: "abc" })).body, { error: "invalid_request" });
  });

  await check("android: a real purchase adds 3 games and is consumed", async () => {
    const r = await verify(buyer, { platform: "android", product_id: "hatl3ab_games_3", purchase_token: "g-ok" });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.credited, true);
    assert.equal(r.body.games_added, 3);
    assert.equal(r.body.balance, 3);
    assert.deepEqual(consumed, ["g-ok"]);
  });
  await check("android: the same purchase again adds nothing and is not consumed twice", async () => {
    const r = await verify(buyer, { platform: "android", product_id: "hatl3ab_games_3", purchase_token: "g-ok" });
    assert.equal(r.status, 200);
    assert.equal(r.body.credited, false);
    assert.equal(r.body.balance, 3);
    assert.deepEqual(consumed, ["g-ok"]);
  });
  await check("android: pending payment -> purchase_pending", async () => {
    const r = await verify(buyer, { platform: "android", product_id: "hatl3ab_games_1", purchase_token: "g-pending" });
    assert.deepEqual([r.status, r.body.error], [409, "purchase_pending"]);
  });
  await check("android: another player's purchase -> purchase_wrong_user", async () => {
    const r = await verify(buyer, { platform: "android", product_id: "hatl3ab_games_1", purchase_token: "g-other-user" });
    assert.deepEqual([r.status, r.body.error], [403, "purchase_wrong_user"]);
  });
  await check("android: a made-up token -> purchase_not_found", async () => {
    const r = await verify(buyer, { platform: "android", product_id: "hatl3ab_games_1", purchase_token: "forged" });
    assert.deepEqual([r.status, r.body.error], [404, "purchase_not_found"]);
  });
  await check("android: a product that is not a package -> unknown_product", async () => {
    const r = await verify(buyer, { platform: "android", product_id: "not_a_pack", purchase_token: "g-unknown-product" });
    assert.deepEqual([r.status, r.body.error], [400, "unknown_product"]);
  });

  await check("ios: a sandbox purchase (not in production) adds 1 game", async () => {
    const r = await verify(buyer, { platform: "ios", transaction_id: "2000000000000001" });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual([r.body.credited, r.body.games_added, r.body.balance], [true, 1, 4]);
  });
  await check("ios: a refunded transaction -> purchase_refunded", async () => {
    const r = await verify(buyer, { platform: "ios", transaction_id: "2000000000000002" });
    assert.deepEqual([r.status, r.body.error], [409, "purchase_refunded"]);
  });
  await check("ios: another app's transaction -> wrong_app", async () => {
    const r = await verify(buyer, { platform: "ios", transaction_id: "2000000000000003" });
    assert.deepEqual([r.status, r.body.error], [403, "wrong_app"]);
  });
  await check("ios: another player's transaction -> purchase_wrong_user", async () => {
    const r = await verify(buyer, { platform: "ios", transaction_id: "2000000000000004" });
    assert.deepEqual([r.status, r.body.error], [403, "purchase_wrong_user"]);
  });
  await check("ios: unknown transaction -> purchase_not_found", async () => {
    const r = await verify(buyer, { platform: "ios", transaction_id: "2999999999999999" });
    assert.deepEqual([r.status, r.body.error], [404, "purchase_not_found"]);
  });

  await check("the database has exactly the two credited purchases, and the balance agrees", async () => {
    const rows = await fetch(`${API}/rest/v1/purchases?select=store_transaction_id,platform,games_count&user_id=eq.${buyer.id}&order=store_transaction_id`,
      { headers: { apikey: SERVICE, Authorization: `Bearer ${SERVICE}` } }).then((r) => r.json());
    assert.deepEqual(rows.map((p) => [p.store_transaction_id, p.platform, p.games_count]),
      [["2000000000000001", "ios", 1], ["GPA.TEST-0001", "android", 3]]);
    const balance = await fetch(`${API}/rest/v1/rpc/get_balance`, {
      method: "POST", headers: { apikey: ANON, Authorization: `Bearer ${buyer.token}`, "Content-Type": "application/json" }, body: "{}",
    }).then((r) => r.json());
    assert.equal(balance.paid_games, 4);
  });
  // -------------------------------------------------------------------------
  // Refund notifications (store-notifications)
  // -------------------------------------------------------------------------
  const balanceOf = (user) => fetch(`${API}/rest/v1/rpc/get_balance`, {
    method: "POST", headers: { apikey: ANON, Authorization: `Bearer ${user.token}`, "Content-Type": "application/json" }, body: "{}",
  }).then((r) => r.json()).then((b) => b.paid_games);
  const notify = (query, body) => fetch(`${API}/functions/v1/store-notifications?${query}`, {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: typeof body === "string" ? body : JSON.stringify(body),
  }).then(async (r) => ({ status: r.status, body: await r.json() }));
  const appleNotice = (type, transactionId) => ({
    signedPayload: unsignedJws({ notificationType: type, data: { bundleId: BUNDLE, signedTransactionInfo: unsignedJws({ transactionId }) } }),
  });
  const googleNotice = (event) => ({
    message: { data: Buffer.from(JSON.stringify({ packageName: PACKAGE, ...event })).toString("base64"), messageId: "1" },
    subscription: "projects/test/subscriptions/rtdn",
  });

  await check("apple: a TEST notification is ignored", async () => {
    const r = await notify("store=apple", appleNotice("TEST", "2000000000000001"));
    assert.deepEqual([r.status, r.body.result], [200, "ignored"]);
  });
  await check("apple: a REFUND that Apple does not confirm changes nothing (forged call)", async () => {
    const r = await notify("store=apple", appleNotice("REFUND", "2000000000000001"));
    assert.deepEqual([r.status, r.body.result, r.body.reason], [200, "ignored", "not_revoked"]);
    assert.equal(await balanceOf(buyer), 4);
  });
  await check("apple: a confirmed REFUND removes the pack's games", async () => {
    appleSandbox.get("2000000000000001").revocationDate = Date.now();
    const r = await notify("store=apple", appleNotice("REFUND", "2000000000000001"));
    assert.deepEqual([r.status, r.body.result], [200, "refunded"]);
    assert.equal(await balanceOf(buyer), 3);
  });
  await check("apple: the same REFUND again does nothing", async () => {
    const r = await notify("store=apple", appleNotice("REFUND", "2000000000000001"));
    assert.deepEqual([r.status, r.body.result], [200, "not_found"]);
    assert.equal(await balanceOf(buyer), 3);
  });
  await check("apple: a refund for a purchase we never credited is ignored", async () => {
    const r = await notify("store=apple", appleNotice("REFUND", "2000000000000002"));
    assert.deepEqual([r.status, r.body.result], [200, "not_found"]);
  });
  await check("apple: an unreadable payload -> 400", async () => {
    const r = await notify("store=apple", { signedPayload: "garbage" });
    assert.equal(r.status, 400);
  });

  await check("google: without the secret token -> 401", async () => {
    const event = { voidedPurchaseNotification: { orderId: "GPA.TEST-0001", purchaseToken: "g-ok", productType: 2 } };
    assert.equal((await notify("store=google", googleNotice(event))).status, 401);
    assert.equal((await notify("store=google&token=wrong-token-0123456789", googleNotice(event))).status, 401);
    assert.equal(await balanceOf(buyer), 3);
  });
  await check("google: a non-refund event is ignored", async () => {
    const r = await notify(`store=google&token=${PUBSUB_TOKEN}`, googleNotice({ testNotification: { version: "1.0" } }));
    assert.deepEqual([r.status, r.body.result], [200, "ignored"]);
  });
  await check("google: another app's refund is ignored", async () => {
    const r = await notify(`store=google&token=${PUBSUB_TOKEN}`, googleNotice({
      packageName: "com.other.app", voidedPurchaseNotification: { orderId: "GPA.TEST-0001", purchaseToken: "g-ok" } }));
    assert.deepEqual([r.status, r.body.result], [200, "ignored"]);
    assert.equal(await balanceOf(buyer), 3);
  });
  await check("google: a voided purchase removes the pack's games (balance 3 - 3 = 0)", async () => {
    const r = await notify(`store=google&token=${PUBSUB_TOKEN}`, googleNotice({
      voidedPurchaseNotification: { orderId: "GPA.TEST-0001", purchaseToken: "g-ok", productType: 2, refundType: 1 } }));
    assert.deepEqual([r.status, r.body.result], [200, "refunded"]);
    assert.equal(await balanceOf(buyer), 0);
  });
  await check("google: the same refund again does nothing", async () => {
    const r = await notify(`store=google&token=${PUBSUB_TOKEN}`, googleNotice({
      voidedPurchaseNotification: { orderId: "GPA.TEST-0001", purchaseToken: "g-ok" } }));
    assert.deepEqual([r.status, r.body.result], [200, "not_found"]);
    assert.equal(await balanceOf(buyer), 0);
  });
  await check("refunded purchases are marked in the database", async () => {
    const rows = await fetch(`${API}/rest/v1/purchases?select=store_transaction_id,status&user_id=eq.${buyer.id}&order=store_transaction_id`,
      { headers: { apikey: SERVICE, Authorization: `Bearer ${SERVICE}` } }).then((r) => r.json());
    assert.deepEqual(rows.map((p) => [p.store_transaction_id, p.status]),
      [["2000000000000001", "refunded"], ["GPA.TEST-0001", "refunded"]]);
  });

  await check("the functions signed valid JWTs for both stores", async () => {
    assert.deepEqual(jwtFailures, []);
  });

  console.log(`\nall ${passed} checks passed`);
} catch (e) {
  console.error(`\nFAILED after ${passed} checks:`, e.message);
  console.error(serveLog.split("\n").slice(-30).join("\n"));
  process.exitCode = 1;
} finally {
  // Clean up: test users (their ledger goes with them), then the purchases
  // that account deletion keeps without a user.
  const h = { apikey: SERVICE, Authorization: `Bearer ${SERVICE}` };
  for (const u of users) await fetch(`${API}/auth/v1/admin/users/${u.id}`, { method: "DELETE", headers: h }).catch(() => {});
  if (txIds.length) {
    await fetch(`${API}/rest/v1/purchases?store_transaction_id=in.(${txIds.map((t) => `"${t}"`).join(",")})`, { method: "DELETE", headers: h }).catch(() => {});
  }
  // Stop the whole process tree (npx -> supabase -> runtime) before the shell.
  if (process.platform === "win32") { try { execSync(`taskkill /pid ${serve.pid} /T /F`, { stdio: "ignore" }); } catch { /* gone */ } }
  serve.kill();
  server.closeAllConnections();
  server.close();
  rmSync(dir, { recursive: true, force: true });
  process.exit(process.exitCode ?? 0);
}
