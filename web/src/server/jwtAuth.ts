/**
 * Pure WebCrypto ES256 (ECDSA P-256 + SHA-256) JWT verification & signing for
 * Dante Cloud multi-tenant authentication. Zero external runtime dependencies.
 */

export type DantePlanTier = 'free' | 'pro' | 'studio' | 'enterprise'

export interface DanteJwtClaims {
  sub: string
  wid: string
  tier: DantePlanTier
  iss?: string
  aud?: string
  iat?: number
  nbf?: number
  exp: number
}

export interface ES256VerifyOptions {
  expectedIssuer?: string
  expectedAudience?: string
  nowEpochSeconds?: number
  clockSkewSeconds?: number
}

const VALID_TIERS = new Set<DantePlanTier>(['free', 'pro', 'studio', 'enterprise'])

export function base64UrlEncode(bytes: Uint8Array): string {
  let binary = ''
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i] ?? 0)
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

export function base64UrlDecode(input: string): Uint8Array<ArrayBuffer> {
  if (!/^[A-Za-z0-9_-]+$/.test(input)) {
    throw new Error('Invalid base64url characters')
  }
  const padded = input.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (input.length % 4)) % 4)
  const binary = atob(padded)
  const out = new Uint8Array(new ArrayBuffer(binary.length))
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i)
  }
  return out
}

export async function importES256PublicKey(jwkOrJson: string | JsonWebKey): Promise<CryptoKey> {
  const jwk: JsonWebKey = typeof jwkOrJson === 'string' ? (JSON.parse(jwkOrJson) as JsonWebKey) : jwkOrJson
  if (jwk.kty !== 'EC' || jwk.crv !== 'P-256') {
    throw new Error('Public JWK must be EC P-256')
  }
  return crypto.subtle.importKey(
    'jwk',
    { kty: 'EC', crv: 'P-256', x: jwk.x, y: jwk.y, ext: true },
    { name: 'ECDSA', namedCurve: 'P-256' },
    false,
    ['verify'],
  )
}

export async function signES256Jwt(
  claims: DanteJwtClaims,
  privateKey: CryptoKey,
): Promise<string> {
  const enc = new TextEncoder()
  const headerB64 = base64UrlEncode(enc.encode(JSON.stringify({ alg: 'ES256', typ: 'JWT' })))
  const payloadB64 = base64UrlEncode(enc.encode(JSON.stringify(claims)))
  const signingInput = `${headerB64}.${payloadB64}`
  const sigBuf = await crypto.subtle.sign(
    { name: 'ECDSA', hash: 'SHA-256' },
    privateKey,
    enc.encode(signingInput),
  )
  return `${signingInput}.${base64UrlEncode(new Uint8Array(sigBuf))}`
}

export async function verifyES256Jwt(
  token: string,
  publicKeyOrJwk: CryptoKey | string | JsonWebKey,
  options?: ES256VerifyOptions,
): Promise<DanteJwtClaims | null> {
  const parts = token.split('.')
  if (parts.length !== 3) return null
  const [headerB64, payloadB64, sigB64] = parts
  if (!headerB64 || !payloadB64 || !sigB64) return null

  try {
    const dec = new TextDecoder()
    const header = JSON.parse(dec.decode(base64UrlDecode(headerB64))) as {
      alg?: unknown
      typ?: unknown
    }
    if (header.alg !== 'ES256') return null

    const sigBytes = base64UrlDecode(sigB64)
    if (sigBytes.byteLength !== 64) return null

    const key =
      publicKeyOrJwk instanceof CryptoKey
        ? publicKeyOrJwk
        : await importES256PublicKey(publicKeyOrJwk)

    const signingBytes = new TextEncoder().encode(`${headerB64}.${payloadB64}`)
    const valid = await crypto.subtle.verify(
      { name: 'ECDSA', hash: 'SHA-256' },
      key,
      sigBytes,
      signingBytes,
    )
    if (!valid) return null

    const payload = JSON.parse(dec.decode(base64UrlDecode(payloadB64))) as Record<string, unknown>
    const sub = typeof payload.sub === 'string' ? payload.sub.trim() : ''
    const wid = typeof payload.wid === 'string' ? payload.wid.trim() : ''
    const tier = typeof payload.tier === 'string' ? (payload.tier as DantePlanTier) : null
    const exp = typeof payload.exp === 'number' ? payload.exp : Number.NaN

    if (!sub || !wid || !tier || !VALID_TIERS.has(tier) || !Number.isFinite(exp)) {
      return null
    }

    const now = options?.nowEpochSeconds ?? Math.floor(Date.now() / 1000)
    const skew = options?.clockSkewSeconds ?? 30
    if (now > exp + skew) return null

    if ('nbf' in payload && payload.nbf !== undefined) {
      if (typeof payload.nbf !== 'number' || !Number.isFinite(payload.nbf)) {
        return null
      }
      if (now + skew < payload.nbf) {
        return null
      }
    }
    if (options?.expectedIssuer && payload.iss !== options.expectedIssuer) {
      return null
    }
    if (options?.expectedAudience && payload.aud !== options.expectedAudience) {
      return null
    }

    return {
      sub,
      wid,
      tier,
      exp,
      iss: typeof payload.iss === 'string' ? payload.iss : undefined,
      aud: typeof payload.aud === 'string' ? payload.aud : undefined,
      iat: typeof payload.iat === 'number' ? payload.iat : undefined,
      nbf: typeof payload.nbf === 'number' ? payload.nbf : undefined,
    }
  } catch {
    return null
  }
}
