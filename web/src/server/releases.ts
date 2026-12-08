import { createServerFn } from '@tanstack/react-start'
import { z } from 'zod'
import { FALLBACK_RELEASE, SITE, type ReleaseInfo } from '../data/site'
import { parseAllowedGitHubDownloadUrl, readBoundedText } from './urlPolicy'

const SEMVER_TAG_RE = /^v?\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.-]+)?$/

const GitHubAssetSchema = z.object({
  name: z.string().optional(),
  browser_download_url: z.string().optional(),
  size: z.number().finite().nonnegative().optional(),
})

const GitHubReleaseSchema = z.object({
  tag_name: z
    .string()
    .transform((s) => s.trim())
    .refine((s) => SEMVER_TAG_RE.test(s), 'Invalid semver tag_name'),
  html_url: z.string().optional(),
  assets: z.array(GitHubAssetSchema).optional(),
})

type GitHubReleaseResponse = z.infer<typeof GitHubReleaseSchema>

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

export function formatMegabytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) {
    return FALLBACK_RELEASE.sizeLabel
  }
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB · Universal macOS`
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

  return {
    version,
    tag: safeTag,
    releaseUrl,
    dmgUrl,
    sizeLabel: typeof dmgAsset?.size === 'number' ? formatMegabytes(dmgAsset.size) : FALLBACK_RELEASE.sizeLabel,
  }
}

function isValidReleasePayload(payload: unknown): payload is GitHubReleaseResponse {
  return GitHubReleaseSchema.safeParse(payload).success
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
      const parsed: unknown = JSON.parse(rawText)
      if (!isValidReleasePayload(parsed)) {
        cachedRelease = {
          value: staleValue,
          expiresAt: Date.now() + FAILURE_BACKOFF_TTL_MS,
        }
        return staleValue
      }
      const mapped = mapGitHubRelease(parsed)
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
