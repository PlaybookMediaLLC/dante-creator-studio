import { createServerFn } from '@tanstack/react-start'
import { z } from 'zod'
import { FALLBACK_RELEASE, SITE, type ReleaseInfo } from '../data/site'
import { parseAllowedGitHubDownloadUrl, readBoundedText } from './urlPolicy'

const SEMVER_TAG_RE = /^v?\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.-]+)?$/

interface GitHubAssetPayload {
  name?: string
  browser_download_url?: string
  size?: number
}

interface GitHubReleaseResponse {
  tag_name?: string
  html_url?: string
  assets?: GitHubAssetPayload[]
}

let cachedReleaseSchema: z.ZodType<GitHubReleaseResponse> | null = null

/**
 * Lazily constructs the Zod schema on the server so module evaluation has zero top-level
 * side effects and Vite tree-shakes `zod` (~76 KB + `Function('')` eval probe) out of
 * the browser bundle.
 */
function getGitHubReleaseSchema(): z.ZodType<GitHubReleaseResponse> {
  if (!cachedReleaseSchema) {
    const assetSchema = z.object({
      name: z.string().optional(),
      browser_download_url: z.string().optional(),
      size: z.number().finite().nonnegative().optional(),
    })
    cachedReleaseSchema = z.object({
      tag_name: z
        .string()
        .max(64)
        .transform((s) => s.trim())
        .refine((s) => SEMVER_TAG_RE.test(s), 'Invalid semver tag_name'),
      html_url: z.string().optional(),
      assets: z.array(assetSchema).optional(),
    })
  }
  return cachedReleaseSchema
}

const SUCCESS_CACHE_TTL_MS = 10 * 60 * 1000
const FAILURE_BACKOFF_TTL_MS = 60 * 1000
const FETCH_TIMEOUT_MS = 1500
const MAX_RELEASE_JSON_BYTES = 512 * 1024

let cachedRelease: { value: ReleaseInfo; expiresAt: number } | null = null
let inflightFetch: Promise<ReleaseInfo> | null = null

export function _resetReleaseCacheForTests() {
  cachedRelease = null
  inflightFetch = null
}

/** Single-parse URL sanitizer delegating strictly to canonical urlPolicy.ts (ADR-001). */
export function sanitizeGitHubUrl(raw: string | undefined, fallback: string): string {
  return parseAllowedGitHubDownloadUrl(raw) ?? fallback
}

export function formatMegabytes(bytes: number, archLabel = 'Universal macOS'): string {
  if (!Number.isFinite(bytes) || bytes <= 0) {
    return FALLBACK_RELEASE.sizeLabel
  }
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB · ${archLabel}`
}

export function mapGitHubRelease(payload: Partial<GitHubReleaseResponse>): ReleaseInfo {
  const rawTag = typeof payload.tag_name === 'string' ? payload.tag_name.trim() : undefined
  const safeTag = rawTag && SEMVER_TAG_RE.test(rawTag)
    ? rawTag
    : FALLBACK_RELEASE.tag
  const version = safeTag.replace(/^v/i, '')
  const assets = Array.isArray(payload.assets) ? payload.assets : []
  const dmgAsset = assets.find(
    (asset) => typeof asset?.name === 'string' && asset.name.toLowerCase().endsWith('.dmg'),
  )

  const releaseUrl = sanitizeGitHubUrl(
    typeof payload.html_url === 'string' ? payload.html_url : undefined,
    FALLBACK_RELEASE.releaseUrl,
  )
  const dmgUrl = sanitizeGitHubUrl(
    typeof dmgAsset?.browser_download_url === 'string'
      ? dmgAsset.browser_download_url
      : typeof payload.html_url === 'string'
        ? payload.html_url
        : undefined,
    FALLBACK_RELEASE.dmgUrl,
  )

  const archLabel =
    typeof dmgAsset?.name === 'string' && dmgAsset.name.toLowerCase().includes('arm64')
      ? 'Apple Silicon macOS'
      : 'Universal macOS'

  return {
    version,
    tag: safeTag,
    releaseUrl,
    dmgUrl,
    sizeLabel: typeof dmgAsset?.size === 'number' ? formatMegabytes(dmgAsset.size, archLabel) : FALLBACK_RELEASE.sizeLabel,
  }
}

export async function fetchLatestRelease(
  fetchImpl: typeof fetch = fetch,
): Promise<ReleaseInfo> {
  const now = Date.now()
  if (cachedRelease && cachedRelease.expiresAt > now) {
    return cachedRelease.value
  }

  if (inflightFetch) {
    return inflightFetch
  }

  const staleValue = cachedRelease?.value ?? FALLBACK_RELEASE

  inflightFetch = (async () => {
    try {
      const requestInit: RequestInit & {
        cf?: {
          cacheEverything: boolean
          cacheTtlByStatus: Record<string, number>
        }
      } = {
        headers: {
          Accept: 'application/vnd.github+json',
          'User-Agent': 'dante-for-creators-web/1.0',
        },
        redirect: 'manual',
        signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
        cf: {
          cacheEverything: true,
          cacheTtlByStatus: { '200-299': 600, '400-599': 60 },
        },
      }

      const response = await fetchImpl(
        `https://api.github.com/repos/${SITE.githubRepo}/releases/latest`,
        requestInit,
      )

      if (!response.ok) {
        await response.body?.cancel().catch(() => {})
        cachedRelease = {
          value: staleValue,
          expiresAt: Date.now() + FAILURE_BACKOFF_TTL_MS,
        }
        return staleValue
      }

      const rawText = await readBoundedText(response, MAX_RELEASE_JSON_BYTES)
      if (!rawText) {
        cachedRelease = {
          value: staleValue,
          expiresAt: Date.now() + FAILURE_BACKOFF_TTL_MS,
        }
        return staleValue
      }
      const parsedJson: unknown = JSON.parse(rawText)
      const validated = getGitHubReleaseSchema().safeParse(parsedJson)
      if (!validated.success) {
        cachedRelease = {
          value: staleValue,
          expiresAt: Date.now() + FAILURE_BACKOFF_TTL_MS,
        }
        return staleValue
      }
      const mapped = mapGitHubRelease(validated.data)
      cachedRelease = {
        value: mapped,
        expiresAt: Date.now() + SUCCESS_CACHE_TTL_MS,
      }
      return mapped
    } catch {
      cachedRelease = {
        value: staleValue,
        expiresAt: Date.now() + FAILURE_BACKOFF_TTL_MS,
      }
      return staleValue
    } finally {
      inflightFetch = null
    }
  })()

  return inflightFetch
}

export const getLatestRelease = createServerFn({ method: 'GET' }).handler(
  async (): Promise<ReleaseInfo> => fetchLatestRelease(),
)
