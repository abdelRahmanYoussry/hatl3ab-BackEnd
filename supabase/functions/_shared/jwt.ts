// Minimal JWT helpers on WebCrypto (no dependencies).

const encoder = new TextEncoder();

export const base64UrlEncode = (bytes: Uint8Array): string => {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};

export const base64UrlDecode = (text: string): Uint8Array => {
  const b64 = text.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(text.length / 4) * 4, "=");
  const binary = atob(b64);
  return Uint8Array.from(binary, (c) => c.charCodeAt(0));
};

const jsonPart = (value: unknown) => base64UrlEncode(encoder.encode(JSON.stringify(value)));

/** PEM ("-----BEGIN PRIVATE KEY-----...") -> DER bytes. Accepts literal "\n" too. */
const pemToDer = (pem: string): Uint8Array =>
  base64UrlDecode(
    pem.replace(/\\n/g, "\n").replace(/-----[^-]+-----/g, "").replace(/\s+/g, "")
      .replace(/\+/g, "-").replace(/\//g, "_"),
  );

/** Signs a JWT. RS256 for Google service accounts, ES256 for App Store Connect keys (.p8). */
export async function signJwt(
  alg: "RS256" | "ES256",
  header: Record<string, unknown>,
  payload: Record<string, unknown>,
  privateKeyPem: string,
): Promise<string> {
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToDer(privateKeyPem),
    alg === "RS256"
      ? { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }
      : { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const input = `${jsonPart({ ...header, alg, typ: "JWT" })}.${jsonPart(payload)}`;
  const signature = await crypto.subtle.sign(
    alg === "RS256" ? { name: "RSASSA-PKCS1-v1_5" } : { name: "ECDSA", hash: "SHA-256" },
    key,
    encoder.encode(input),
  );
  // WebCrypto ECDSA already returns r||s (the JWS format).
  return `${input}.${base64UrlEncode(new Uint8Array(signature))}`;
}

/** Reads a JWS payload WITHOUT checking its signature. Only for data fetched
 * from the store over TLS (the store is the source, not the client). */
export function decodeJwsPayload<T = Record<string, unknown>>(jws: string): T {
  const part = jws.split(".")[1];
  if (!part) throw new Error("invalid_jws");
  return JSON.parse(new TextDecoder().decode(base64UrlDecode(part))) as T;
}
