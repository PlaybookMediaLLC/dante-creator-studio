export type JsonObj = Record<string, unknown>

export interface ApiResult<T = unknown> {
  ok: boolean
  status: number
  data: T | null
  error: string | null
}

export function asObj(v: unknown): JsonObj | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as JsonObj) : null
}

export function str(rec: JsonObj | null | undefined, ...keys: string[]): string | undefined {
  if (!rec) return undefined
  for (const k of keys) {
    const v = rec[k]
    if (typeof v === 'string' && v.trim()) return v
  }
  return undefined
}

export function num(rec: JsonObj | null | undefined, ...keys: string[]): number | undefined {
  if (!rec) return undefined
  for (const k of keys) {
    const v = rec[k]
    if (typeof v === 'number' && Number.isFinite(v)) return v
  }
  return undefined
}

export function bool(rec: JsonObj | null | undefined, ...keys: string[]): boolean | undefined {
  if (!rec) return undefined
  for (const k of keys) {
    const v = rec[k]
    if (typeof v === 'boolean') return v
  }
  return undefined
}

export function arr(rec: JsonObj | null | undefined, ...keys: string[]): unknown[] {
  if (!rec) return []
  for (const k of keys) {
    const v = rec[k]
    if (Array.isArray(v)) return v
  }
  return []
}

export function extractErrorMessage(payload: unknown, fallback: string): string {
  const rec = asObj(payload)
  if (!rec) return fallback
  const msg = str(rec, 'message')
  if (msg) return msg
  const errObj = asObj(rec.error)
  const nested = str(errObj, 'message')
  if (nested) return nested
  return str(rec, 'error') ?? fallback
}

async function reqJson<T>(
  method: string,
  url: string,
  body?: unknown,
  opts?: { signal?: AbortSignal; fallbackError?: string },
): Promise<ApiResult<T>> {
  try {
    const init: RequestInit = {
      method,
      credentials: 'include',
      signal: opts?.signal,
    }
    if (method === 'GET') init.cache = 'no-store'
    if (body !== undefined) {
      init.headers = { 'Content-Type': 'application/json' }
      init.body = JSON.stringify(body)
    }
    const res = await fetch(url, init)
    const data = (await res.json().catch(() => null)) as T | null
    if (!res.ok) {
      return {
        ok: false,
        status: res.status,
        data,
        error: extractErrorMessage(data, opts?.fallbackError ?? `Request failed (${res.status}).`),
      }
    }
    return { ok: true, status: res.status, data, error: null }
  } catch {
    return {
      ok: false,
      status: 0,
      data: null,
      error: opts?.fallbackError ?? 'Network error. Please try again.',
    }
  }
}

export const getJson = <T = unknown>(
  url: string,
  opts?: { signal?: AbortSignal; fallbackError?: string },
) => reqJson<T>('GET', url, undefined, opts)

export const postJson = <T = unknown>(
  url: string,
  body?: unknown,
  opts?: { signal?: AbortSignal; fallbackError?: string },
) => reqJson<T>('POST', url, body ?? {}, opts)

export const patchJson = <T = unknown>(
  url: string,
  body?: unknown,
  opts?: { signal?: AbortSignal; fallbackError?: string },
) => reqJson<T>('PATCH', url, body ?? {}, opts)

export const deleteJson = <T = unknown>(
  url: string,
  body?: unknown,
  opts?: { signal?: AbortSignal; fallbackError?: string },
) => reqJson<T>('DELETE', url, body, opts)

export function b64UrlToBuffer(value: string): ArrayBuffer {
  const norm = value.replace(/-/g, '+').replace(/_/g, '/')
  const bin = atob(norm.padEnd(Math.ceil(norm.length / 4) * 4, '='))
  const bytes = new Uint8Array(bin.length)
  for (let i = 0; i < bin.length; i += 1) bytes[i] = bin.charCodeAt(i)
  return bytes.buffer
}

export function bufferToB64Url(buffer: ArrayBuffer): string {
  const bytes = new Uint8Array(buffer)
  let bin = ''
  for (const byte of bytes) bin += String.fromCharCode(byte)
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

export function formatUserAgent(ua: string): {
  label: string
  kind: 'mac' | 'ios' | 'desktop' | 'mobile'
} {
  const s = ua || ''
  const isIos = /iPhone|iPad|iPod/i.test(s)
  const isMac = !isIos && /Macintosh|Mac OS|Darwin/i.test(s)
  const isAndroid = /Android/i.test(s)
  const kind = isIos ? 'ios' : isMac ? 'mac' : isAndroid || /Mobile/i.test(s) ? 'mobile' : 'desktop'
  const os = isIos
    ? /iPad/i.test(s)
      ? 'iPadOS'
      : 'iOS'
    : isMac
      ? 'macOS'
      : isAndroid
        ? 'Android'
        : /Windows/i.test(s)
          ? 'Windows'
          : /Linux/i.test(s)
            ? 'Linux'
            : 'Device'
  const app = /Dante/i.test(s)
    ? 'Dante Studio'
    : /Edg\//i.test(s)
      ? 'Edge'
      : /Firefox\//i.test(s)
        ? 'Firefox'
        : /Chrome\//i.test(s) && !/Chromium/i.test(s)
          ? 'Chrome'
          : /Safari\//i.test(s)
            ? 'Safari'
            : 'Browser'
  return { label: `${app} on ${os}`, kind }
}

const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']

export function formatUtcShort(iso: string): string {
  const d = new Date(iso)
  if (Number.isNaN(d.getTime())) return iso
  const pad = (n: number) => String(n).padStart(2, '0')
  return `${MONTHS[d.getUTCMonth()]} ${d.getUTCDate()} · ${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())} UTC`
}

export function formatDuration(words: number, wpm: number): string {
  if (words <= 0 || wpm <= 0) return '0:00'
  const totalSec = Math.max(1, Math.round((words / wpm) * 60))
  return `${Math.floor(totalSec / 60)}:${String(totalSec % 60).padStart(2, '0')}`
}

function hexLuminance(hex: string): number | null {
  const clean = hex.trim().replace(/^#/, '')
  const full = clean.length === 3 ? clean.replace(/(.)/g, '$1$1') : clean
  if (!/^[0-9a-fA-F]{6}$/.test(full)) return null
  const c = [0, 2, 4].map((i) => {
    const v = Number.parseInt(full.slice(i, i + 2), 16) / 255
    return v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4
  })
  return 0.2126 * (c[0] ?? 0) + 0.7152 * (c[1] ?? 0) + 0.0722 * (c[2] ?? 0)
}

export function getContrastRatio(hexA: string, hexB: string): number {
  const a = hexLuminance(hexA)
  const b = hexLuminance(hexB)
  if (a === null || b === null) return 1
  const hi = Math.max(a, b)
  const lo = Math.min(a, b)
  return Math.round(((hi + 0.05) / (lo + 0.05)) * 100) / 100
}
