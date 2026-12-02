// Store clients for in-app purchases: Google Play Developer API and App Store
// Server API. Secrets come from function secrets (never the repo):
//
//   Google: GOOGLE_SERVICE_ACCOUNT_JSON  (the whole JSON key file)
//           ANDROID_PACKAGE_NAME         (e.g. com.client.hatl3ab)
//   Apple:  APPLE_ISSUER_ID, APPLE_KEY_ID, APPLE_PRIVATE_KEY (.p8 content)
//           APPLE_BUNDLE_ID              (e.g. com.client.hatl3ab)
//
// The *_URL / *_BASE overrides exist only so tests can point at a fake store.

import { decodeJwsPayload, signJwt } from "./jwt.ts";

/** A store problem with a stable code the app understands. */
export class StoreError extends Error {
  constructor(readonly code: string, readonly status = 400, detail?: string) {
    super(detail ?? code);
  }
}

const env = (name: string) => Deno.env.get(name) ?? "";

async function storeFetch(url: string, init: RequestInit): Promise<Response> {
  try {
    return await fetch(url, init);
  } catch (e) {
    throw new StoreError("store_unavailable", 503, String(e));
  }
}

// ---------------------------------------------------------------------------
// Google Play
// ---------------------------------------------------------------------------

export interface GooglePurchase {
  orderId: string;
  productId: string;
  /** 0 purchased, 1 canceled, 2 pending */
  purchaseState: number;
  /** 0 not consumed yet, 1 consumed */
  consumptionState: number;
  obfuscatedExternalAccountId?: string;
  raw: Record<string, unknown>;
}

export class GooglePlay {
  private token?: { value: string; expires: number };

  constructor(
    private readonly packageName = env("ANDROID_PACKAGE_NAME"),
    private readonly serviceAccountJson = env("GOOGLE_SERVICE_ACCOUNT_JSON"),
    private readonly apiBase = env("GOOGLE_API_BASE") || "https://androidpublisher.googleapis.com",
    private readonly tokenUrl = env("GOOGLE_TOKEN_URL") || "https://oauth2.googleapis.com/token",
  ) {}

  get configured(): boolean {
    return this.packageName.length > 0 && this.serviceAccountJson.length > 0;
  }

  private async accessToken(): Promise<string> {
    if (this.token && this.token.expires > Date.now() + 60_000) return this.token.value;
    const account = JSON.parse(this.serviceAccountJson) as { client_email: string; private_key: string };
    const now = Math.floor(Date.now() / 1000);
    const assertion = await signJwt("RS256", {}, {
      iss: account.client_email,
      scope: "https://www.googleapis.com/auth/androidpublisher",
      aud: this.tokenUrl,
      iat: now,
      exp: now + 3600,
    }, account.private_key);
    const res = await storeFetch(this.tokenUrl, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion }),
    });
    if (!res.ok) throw new StoreError("store_auth_failed", 503, await res.text());
    const body = await res.json() as { access_token: string; expires_in?: number };
    this.token = { value: body.access_token, expires: Date.now() + (body.expires_in ?? 3600) * 1000 };
    return body.access_token;
  }

  private productUrl(productId: string, purchaseToken: string) {
    return `${this.apiBase}/androidpublisher/v3/applications/${encodeURIComponent(this.packageName)}` +
      `/purchases/products/${encodeURIComponent(productId)}/tokens/${encodeURIComponent(purchaseToken)}`;
  }

  /** purchases.products.get */
  async getProductPurchase(productId: string, purchaseToken: string): Promise<GooglePurchase> {
    const res = await storeFetch(this.productUrl(productId, purchaseToken), {
      headers: { Authorization: `Bearer ${await this.accessToken()}` },
    });
    if (res.status === 404 || res.status === 400 || res.status === 410) {
      throw new StoreError("purchase_not_found", 404, await res.text());
    }
    if (!res.ok) throw new StoreError("store_unavailable", 503, await res.text());
    const raw = await res.json() as Record<string, unknown>;
    return {
      orderId: String(raw.orderId ?? ""),
      productId: String(raw.productId ?? productId),
      purchaseState: Number(raw.purchaseState ?? -1),
      consumptionState: Number(raw.consumptionState ?? 0),
      obfuscatedExternalAccountId: raw.obfuscatedExternalAccountId as string | undefined,
      raw,
    };
  }

  /** purchases.products.consume: lets the player buy the same pack again. */
  async consume(productId: string, purchaseToken: string): Promise<void> {
    const res = await storeFetch(`${this.productUrl(productId, purchaseToken)}:consume`, {
      method: "POST",
      headers: { Authorization: `Bearer ${await this.accessToken()}` },
    });
    if (!res.ok) throw new StoreError("store_unavailable", 503, await res.text());
  }
}

// ---------------------------------------------------------------------------
// App Store
// ---------------------------------------------------------------------------

export interface AppleTransaction {
  transactionId: string;
  originalTransactionId?: string;
  bundleId: string;
  productId: string;
  type?: string;
  appAccountToken?: string;
  revocationDate?: number;
  environment?: string;
  raw: Record<string, unknown>;
}

export class AppStore {
  constructor(
    private readonly issuerId = env("APPLE_ISSUER_ID"),
    private readonly keyId = env("APPLE_KEY_ID"),
    private readonly privateKey = env("APPLE_PRIVATE_KEY"),
    readonly bundleId = env("APPLE_BUNDLE_ID"),
    private readonly productionBase = env("APPLE_API_BASE") || "https://api.storekit.itunes.apple.com",
    private readonly sandboxBase = env("APPLE_SANDBOX_API_BASE") || "https://api.storekit-sandbox.itunes.apple.com",
  ) {}

  get configured(): boolean {
    return [this.issuerId, this.keyId, this.privateKey, this.bundleId].every((v) => v.length > 0);
  }

  private async authHeader(): Promise<string> {
    const now = Math.floor(Date.now() / 1000);
    const token = await signJwt("ES256", { kid: this.keyId }, {
      iss: this.issuerId,
      iat: now,
      exp: now + 15 * 60,
      aud: "appstoreconnect-v1",
      bid: this.bundleId,
    }, this.privateKey);
    return `Bearer ${token}`;
  }

  /** Get Transaction Info. Tries production, then sandbox (Apple's advice). */
  async getTransaction(transactionId: string): Promise<AppleTransaction> {
    const auth = await this.authHeader();
    for (const base of [this.productionBase, this.sandboxBase]) {
      const res = await storeFetch(`${base}/inApps/v1/transactions/${encodeURIComponent(transactionId)}`, {
        headers: { Authorization: auth },
      });
      if (res.status === 404) continue;
      if (res.status === 401) throw new StoreError("store_auth_failed", 503, await res.text());
      if (!res.ok) throw new StoreError("store_unavailable", 503, await res.text());
      const { signedTransactionInfo } = await res.json() as { signedTransactionInfo: string };
      const raw = decodeJwsPayload(signedTransactionInfo);
      return {
        transactionId: String(raw.transactionId ?? ""),
        originalTransactionId: raw.originalTransactionId as string | undefined,
        bundleId: String(raw.bundleId ?? ""),
        productId: String(raw.productId ?? ""),
        type: raw.type as string | undefined,
        appAccountToken: raw.appAccountToken as string | undefined,
        revocationDate: raw.revocationDate as number | undefined,
        environment: raw.environment as string | undefined,
        raw,
      };
    }
    throw new StoreError("purchase_not_found", 404);
  }
}
