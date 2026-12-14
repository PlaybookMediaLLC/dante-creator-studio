/**
 * Cloudflare Durable Object (`DirectorRoomDO`) & pure testable `DirectorRoomController`
 * powering Dante Cloud's Global Remote Internet Director Console.
 *
 * Security & Reliability Parity with `DirectorServer.swift` & `StudioRemoteProtocol.swift`:
 * - 6-digit Pairing PIN with constant-time verification & 5-failure per-IP lockout.
 * - Cryptographic 256-bit Bearer session token minted on PIN auth (never trusts clientId alone).
 * - GET snapshot strictly requires authenticated host or producer Bearer session token (INV-05).
 * - Strict 5-client max authenticated cap, 64 KiB frame cap, bounded command queue (`CWE-400`).
 * - Server-side `sanitizeProducerCue()` matching Swift's `StudioProducerCueSanitizer`
 *   (200 UTF-8 byte cap, 120 Unicode-scalar cap, strips `\p{Cf}/\p{Co}/\p{Cs}` + `<...>`/`[...]`,
 *   5-second per-producer cue rate limit).
 * - Staged Non-Jumpy Edit Buffer (`stageTextUpdate` / `applyStagedEdit` / `discardStagedEdit`).
 */

import { constantTimeEqual } from './geminiProxy'

export const MAX_DIRECTOR_FRAME_BYTES = 64 * 1024
export const MAX_STAGED_SCRIPT_BYTES = 512 * 1024
export const MAX_AUTHENTICATED_PRODUCERS = 5
export const MAX_FAILED_PIN_ATTEMPTS = 5
export const PIN_LOCKOUT_SECONDS = 30
export const PRODUCER_CUE_RATE_LIMIT_SECONDS = 5
export const MAX_FORWARDED_COMMAND_QUEUE = 200
export const MAX_IP_FAILURE_BUCKETS = 2048
export const IP_FAILURE_STALE_SECONDS = 300

const FORBIDDEN_FORMAT_RE = /\p{Cf}|\p{Co}|\p{Cs}/gu

/**
 * Exact TypeScript parity with Swift's `StudioProducerCueSanitizer.sanitize(_:)`:
 * - Rejects payloads > 200 UTF-8 bytes
 * - Strips Unicode format/bidi/private-use/surrogate characters (`\p{Cf}`, `\p{Co}`, `\p{Cs}`)
 * - Strips `<...>` XML/SSML tags and `[...]` bracket directives
 * - Strips control chars, collapses whitespace, and caps safely at 120 Unicode codepoints
 */
export function sanitizeProducerCue(raw: unknown): string | null {
  if (typeof raw !== 'string' || raw.length === 0) return null
  if (new TextEncoder().encode(raw).byteLength > 200) return null

  const withoutFormat = raw.replace(FORBIDDEN_FORMAT_RE, '')
  let stripped = ''
  let angleDepth = 0
  let bracketDepth = 0

  for (const ch of withoutFormat) {
    const cp = ch.codePointAt(0) ?? 0
    if (ch === '<') {
      angleDepth += 1
      continue
    }
    if (ch === '>') {
      if (angleDepth > 0) angleDepth -= 1
      continue
    }
    if (ch === '[') {
      bracketDepth += 1
      continue
    }
    if (ch === ']') {
      if (bracketDepth > 0) bracketDepth -= 1
      continue
    }
    if (angleDepth > 0 || bracketDepth > 0) continue

    if (ch === '\n' || ch === '\r' || ch === '\t') {
      stripped += ' '
      continue
    }
    if (cp < 0x20 || cp === 0x7f || (cp >= 0x80 && cp <= 0x9f)) continue
    stripped += ch
  }

  const collapsed = stripped.replace(/\s+/g, ' ').trim()
  if (!collapsed) return null
  const codepoints = Array.from(collapsed)
  return codepoints.length > 120 ? codepoints.slice(0, 120).join('').trim() : collapsed
}

function generateSessionToken(): string {
  const bytes = new Uint8Array(32)
  crypto.getRandomValues(bytes)
  return Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
}

export interface StagedDirectorEdit {
  id: string
  text: string
  authorLabel: string
  stagedAt: number
  readCharCount?: number
}

export interface DirectorCommandPayload {
  type: string
  pin?: string
  text?: string
  label?: string
  delta?: number
  readCharCount?: number
  requestID?: string
}

export interface DirectorRoomSnapshot {
  roomId: string
  hostConnected: boolean
  authenticatedProducers: number
  pendingStagedEdit: StagedDirectorEdit | null
  lastBroadcastState: Record<string, unknown> | null
}

interface IPFailureBucket {
  failedCount: number
  lockedUntil: number
  lastAttemptAt: number
}

interface ProducerSession {
  clientId: string
  ip: string
  sessionToken: string
  lastCueAt: number
}

export class DirectorRoomController {
  readonly roomId: string
  private readonly hostToken: string
  private readonly pairingPin: string
  private hostConnected = false
  private readonly producers = new Map<string, ProducerSession>()
  private readonly ipFailures = new Map<string, IPFailureBucket>()
  private pendingStagedEdit: StagedDirectorEdit | null = null
  private lastBroadcastState: Record<string, unknown> | null = null
  private readonly forwardedHostCommands: DirectorCommandPayload[] = []

  constructor(roomId: string, hostToken: string, pairingPin: string) {
    this.roomId = roomId
    this.hostToken = hostToken
    this.pairingPin = pairingPin
  }

  async authenticateHost(candidateToken: string): Promise<boolean> {
    const ok = await constantTimeEqual(candidateToken, this.hostToken)
    if (ok) this.hostConnected = true
    return ok
  }

  async isAuthorizedBearer(candidateToken: string): Promise<{ role: 'host' | 'producer'; clientId: string } | null> {
    if (!candidateToken) return null
    if (await constantTimeEqual(candidateToken, this.hostToken)) {
      return { role: 'host', clientId: 'host' }
    }
    for (const session of this.producers.values()) {
      if (await constantTimeEqual(candidateToken, session.sessionToken)) {
        return { role: 'producer', clientId: session.clientId }
      }
    }
    return null
  }

  disconnectHost(): void {
    this.hostConnected = false
    this.pendingStagedEdit = null
  }

  get ipFailureBucketCount(): number {
    return this.ipFailures.size
  }

  private pruneIpFailures(nowSeconds: number): void {
    for (const [ip, bucket] of this.ipFailures.entries()) {
      const lockoutExpired = bucket.lockedUntil > 0 && nowSeconds >= bucket.lockedUntil
      const staleIdle =
        bucket.lockedUntil === 0 && nowSeconds - bucket.lastAttemptAt > IP_FAILURE_STALE_SECONDS
      if (lockoutExpired || staleIdle) {
        this.ipFailures.delete(ip)
      }
    }
    while (this.ipFailures.size > MAX_IP_FAILURE_BUCKETS) {
      const oldestKey = this.ipFailures.keys().next().value
      if (oldestKey === undefined) break
      this.ipFailures.delete(oldestKey)
    }
  }

  private recordIpFailure(ip: string, nowSeconds: number): IPFailureBucket {
    this.pruneIpFailures(nowSeconds)
    const latest = this.ipFailures.get(ip)
    const priorCount =
      latest && (latest.lockedUntil === 0 || nowSeconds < latest.lockedUntil)
        ? latest.failedCount
        : 0
    const nextCount = priorCount + 1
    const lockedUntil =
      latest && nowSeconds < latest.lockedUntil
        ? latest.lockedUntil
        : nextCount >= MAX_FAILED_PIN_ATTEMPTS
          ? nowSeconds + PIN_LOCKOUT_SECONDS
          : 0
    const nextBucket: IPFailureBucket = {
      failedCount: nextCount,
      lockedUntil,
      lastAttemptAt: nowSeconds,
    }

    // Refresh insertion order for LRU eviction and enforce hard map cap.
    this.ipFailures.delete(ip)
    if (this.ipFailures.size >= MAX_IP_FAILURE_BUCKETS) {
      let evicted = false
      for (const [candidateIp, candidateBucket] of this.ipFailures.entries()) {
        if (candidateBucket.lockedUntil === 0 || nowSeconds >= candidateBucket.lockedUntil) {
          this.ipFailures.delete(candidateIp)
          evicted = true
          break
        }
      }
      if (!evicted) {
        const oldestKey = this.ipFailures.keys().next().value
        if (oldestKey !== undefined) {
          this.ipFailures.delete(oldestKey)
        }
      }
    }
    this.ipFailures.set(ip, nextBucket)
    return nextBucket
  }

  async authenticateProducer(
    clientId: string,
    ip: string,
    candidatePin: string,
    nowSeconds: number = Math.floor(Date.now() / 1000),
  ): Promise<{ ok: boolean; status: number; sessionToken?: string; error?: string }> {
    this.pruneIpFailures(nowSeconds)
    const preBucket = this.ipFailures.get(ip)
    if (preBucket && nowSeconds < preBucket.lockedUntil) {
      return { ok: false, status: 429, error: 'Too many failed PIN attempts. Try again shortly.' }
    }
    if (this.producers.size >= MAX_AUTHENTICATED_PRODUCERS && !this.producers.has(clientId)) {
      return { ok: false, status: 503, error: 'Director room is at maximum producer capacity (5).' }
    }

    const pinMatch = await constantTimeEqual(candidatePin.trim(), this.pairingPin)

    // Re-read lockout bucket and capacity AFTER async constantTimeEqual to close TOCTOU races
    // under concurrent wrong-PIN floods or concurrent valid-PIN joins.
    this.pruneIpFailures(nowSeconds)
    const postBucket = this.ipFailures.get(ip)
    if (postBucket && nowSeconds < postBucket.lockedUntil) {
      return { ok: false, status: 429, error: 'Too many failed PIN attempts. Try again shortly.' }
    }

    if (!pinMatch) {
      const updated = this.recordIpFailure(ip, nowSeconds)
      return {
        ok: false,
        status: updated.lockedUntil > 0 ? 429 : 401,
        error:
          updated.lockedUntil > 0
            ? 'PIN locked out after repeated failures.'
            : 'Invalid 6-digit pairing PIN.',
      }
    }

    if (this.producers.size >= MAX_AUTHENTICATED_PRODUCERS && !this.producers.has(clientId)) {
      return { ok: false, status: 503, error: 'Director room is at maximum producer capacity (5).' }
    }

    this.ipFailures.delete(ip)
    const sessionToken = generateSessionToken()
    this.producers.set(clientId, { clientId, ip, sessionToken, lastCueAt: 0 })
    return { ok: true, status: 200, sessionToken }
  }

  disconnectProducer(clientId: string): void {
    this.producers.delete(clientId)
  }

  updateHostState(state: Record<string, unknown>): void {
    this.lastBroadcastState = state
  }

  private enqueueHostCommand(cmd: DirectorCommandPayload): void {
    if (this.forwardedHostCommands.length >= MAX_FORWARDED_COMMAND_QUEUE) {
      this.forwardedHostCommands.shift()
    }
    this.forwardedHostCommands.push(cmd)
  }

  handleProducerCommand(
    clientId: string,
    command: DirectorCommandPayload,
    nowSeconds: number = Math.floor(Date.now() / 1000),
  ): { ok: boolean; status: number; forwarded?: DirectorCommandPayload; error?: string } {
    const producer = this.producers.get(clientId)
    if (!producer) {
      return { ok: false, status: 401, error: 'Producer session is not authenticated.' }
    }

    switch (command.type) {
      case 'stageTextUpdate': {
        if (typeof command.text !== 'string' || !command.text.trim()) {
          return { ok: false, status: 400, error: 'Staged edit text must not be empty.' }
        }
        if (new TextEncoder().encode(command.text).byteLength > MAX_STAGED_SCRIPT_BYTES) {
          return { ok: false, status: 413, error: 'Staged script exceeds 512 KiB limit.' }
        }
        const safeAuthor =
          typeof command.label === 'string' && command.label.trim()
            ? command.label.trim().slice(0, 48)
            : 'Remote Producer'
        this.pendingStagedEdit = {
          id: crypto.randomUUID(),
          text: command.text,
          authorLabel: safeAuthor,
          stagedAt: nowSeconds,
          readCharCount:
            typeof command.readCharCount === 'number' &&
            Number.isFinite(command.readCharCount) &&
            command.readCharCount >= 0
              ? Math.floor(command.readCharCount)
              : undefined,
        }
        const forwarded: DirectorCommandPayload = {
          type: 'stageTextUpdate',
          text: command.text,
          label: safeAuthor,
          readCharCount: this.pendingStagedEdit.readCharCount,
          requestID: command.requestID,
        }
        this.enqueueHostCommand(forwarded)
        return { ok: true, status: 200, forwarded }
      }

      case 'applyStagedEdit': {
        if (!this.pendingStagedEdit) {
          return { ok: false, status: 409, error: 'No staged script edit is pending.' }
        }
        this.pendingStagedEdit = null
        const forwarded: DirectorCommandPayload = {
          type: 'applyStagedEdit',
          requestID: command.requestID,
        }
        this.enqueueHostCommand(forwarded)
        return { ok: true, status: 200, forwarded }
      }

      case 'discardStagedEdit': {
        this.pendingStagedEdit = null
        const forwarded: DirectorCommandPayload = {
          type: 'discardStagedEdit',
          requestID: command.requestID,
        }
        this.enqueueHostCommand(forwarded)
        return { ok: true, status: 200, forwarded }
      }

      case 'speakProducerCue': {
        if (producer.lastCueAt > 0 && nowSeconds - producer.lastCueAt < PRODUCER_CUE_RATE_LIMIT_SECONDS) {
          return { ok: false, status: 429, error: 'Producer cue rate limit exceeded (1 cue per 5 seconds).' }
        }
        const sanitized = sanitizeProducerCue(command.text)
        if (!sanitized) {
          return { ok: false, status: 400, error: 'Producer cue is empty or invalid after sanitization.' }
        }
        producer.lastCueAt = nowSeconds
        const forwarded: DirectorCommandPayload = {
          type: 'speakProducerCue',
          text: sanitized,
          requestID: command.requestID,
        }
        this.enqueueHostCommand(forwarded)
        return { ok: true, status: 200, forwarded }
      }

      case 'dropMarker':
      case 'pause':
      case 'resume':
      case 'rewindSentence':
      case 'nextPage':
      case 'previousPage': {
        const forwarded: DirectorCommandPayload = {
          type: command.type,
          label: typeof command.label === 'string' ? command.label.trim().slice(0, 80) : undefined,
          requestID: command.requestID,
        }
        this.enqueueHostCommand(forwarded)
        return { ok: true, status: 200, forwarded }
      }

      case 'adjustSpeed': {
        if (
          typeof command.delta !== 'number' ||
          !Number.isFinite(command.delta) ||
          command.delta === 0 ||
          Math.abs(command.delta) > 8.0
        ) {
          return { ok: false, status: 400, error: 'Speed delta must be finite and within ±8.0 wps.' }
        }
        const forwarded: DirectorCommandPayload = {
          type: 'adjustSpeed',
          delta: command.delta,
          requestID: command.requestID,
        }
        this.enqueueHostCommand(forwarded)
        return { ok: true, status: 200, forwarded }
      }

      default:
        return { ok: false, status: 403, error: 'Command not permitted over remote Director relay.' }
    }
  }

  drainForwardedHostCommands(): DirectorCommandPayload[] {
    return this.forwardedHostCommands.splice(0, this.forwardedHostCommands.length)
  }

  snapshot(): DirectorRoomSnapshot {
    return {
      roomId: this.roomId,
      hostConnected: this.hostConnected,
      authenticatedProducers: this.producers.size,
      pendingStagedEdit: this.pendingStagedEdit,
      lastBroadcastState: this.lastBroadcastState,
    }
  }
}

const DIRECTOR_JSON_HEADERS: Record<string, string> = {
  'Content-Type': 'application/json; charset=utf-8',
  'Cache-Control': 'no-store',
  'X-Content-Type-Options': 'nosniff',
  'X-Robots-Tag': 'noindex, nofollow',
}

const runtimeDirectorRooms = new Map<string, DirectorRoomController>()

export function registerDirectorRoom(controller: DirectorRoomController): void {
  runtimeDirectorRooms.set(controller.roomId, controller)
}

function extractBearerToken(request: Request): string {
  const header = request.headers.get('authorization')?.trim() ?? ''
  const match = /^Bearer\s+(.+)$/i.exec(header)
  return match?.[1]?.trim() ?? ''
}

async function readBoundedDirectorBody(request: Request, maxBytes: number): Promise<string | null> {
  const contentLengthHeader = request.headers.get('content-length')
  if (contentLengthHeader !== null) {
    const declared = Number(contentLengthHeader)
    if (Number.isFinite(declared) && declared > maxBytes) {
      await request.body?.cancel().catch(() => {})
      return null
    }
  }

  if (!request.body) {
    return ''
  }

  const reader = request.body.getReader()
  const chunks: Uint8Array[] = []
  let total = 0
  try {
    while (true) {
      const { done, value } = await reader.read()
      if (done) break
      if (!value) continue
      total += value.byteLength
      if (total > maxBytes) {
        await reader.cancel().catch(() => {})
        return null
      }
      chunks.push(value)
    }
  } finally {
    reader.releaseLock()
  }

  const combined = new Uint8Array(total)
  let offset = 0
  for (const chunk of chunks) {
    combined.set(chunk, offset)
    offset += chunk.byteLength
  }
  return new TextDecoder('utf-8').decode(combined)
}

export async function handleDirectorRoomRequest(
  request: Request,
  roomId: string,
): Promise<Response> {
  if (!/^[A-Za-z0-9_-]{6,64}$/.test(roomId)) {
    return new Response(JSON.stringify({ error: { code: 400, message: 'Invalid room ID.' } }), {
      status: 400,
      headers: DIRECTOR_JSON_HEADERS,
    })
  }

  const room = runtimeDirectorRooms.get(roomId)
  if (!room) {
    return new Response(
      JSON.stringify({ error: { code: 404, message: 'Director room not found.' } }),
      { status: 404, headers: DIRECTOR_JSON_HEADERS },
    )
  }

  // GET strictly requires authenticated host or producer Bearer session token (INV-05).
  if (request.method === 'GET') {
    const token = extractBearerToken(request)
    const auth = await room.isAuthorizedBearer(token)
    if (!auth) {
      return new Response(
        JSON.stringify({ error: { code: 401, message: 'Authentication required to inspect Director room.' } }),
        { status: 401, headers: DIRECTOR_JSON_HEADERS },
      )
    }
    return new Response(JSON.stringify({ ok: true, room: room.snapshot() }), {
      status: 200,
      headers: DIRECTOR_JSON_HEADERS,
    })
  }

  if (request.method === 'POST') {
    const rawText = await readBoundedDirectorBody(request, MAX_DIRECTOR_FRAME_BYTES)
    if (rawText === null) {
      return new Response(
        JSON.stringify({ error: { code: 413, message: 'Command payload exceeds 64 KiB frame cap.' } }),
        { status: 413, headers: DIRECTOR_JSON_HEADERS },
      )
    }

    let body: DirectorCommandPayload & { clientId?: string }
    try {
      body = JSON.parse(rawText) as DirectorCommandPayload & { clientId?: string }
    } catch {
      return new Response(
        JSON.stringify({ error: { code: 400, message: 'Invalid JSON payload.' } }),
        { status: 400, headers: DIRECTOR_JSON_HEADERS },
      )
    }

    const ip = request.headers.get('cf-connecting-ip') ?? 'unknown'
    if (body.type === 'auth') {
      const clientId =
        typeof body.clientId === 'string' && body.clientId.trim() ? body.clientId.trim().slice(0, 64) : ''
      if (!clientId) {
        return new Response(
          JSON.stringify({ error: { code: 400, message: 'Missing clientId.' } }),
          { status: 400, headers: DIRECTOR_JSON_HEADERS },
        )
      }
      const authRes = await room.authenticateProducer(clientId, ip, String(body.pin ?? ''))
      return new Response(JSON.stringify(authRes), {
        status: authRes.status,
        headers: DIRECTOR_JSON_HEADERS,
      })
    }

    // All non-auth commands MUST present the minted cryptographic Bearer session token.
    const bearer = extractBearerToken(request)
    const verified = await room.isAuthorizedBearer(bearer)
    if (!verified || verified.role !== 'producer') {
      return new Response(
        JSON.stringify({ error: { code: 401, message: 'Valid producer Bearer session token required.' } }),
        { status: 401, headers: DIRECTOR_JSON_HEADERS },
      )
    }

    const cmdRes = room.handleProducerCommand(verified.clientId, body)
    return new Response(JSON.stringify(cmdRes), {
      status: cmdRes.status,
      headers: DIRECTOR_JSON_HEADERS,
    })
  }

  return new Response(
    JSON.stringify({ error: { code: 405, message: 'Method not allowed.' } }),
    { status: 405, headers: DIRECTOR_JSON_HEADERS },
  )
}
