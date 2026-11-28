import { createServerFn } from '@tanstack/react-start'
import { FALLBACK_RELEASE, SITE, type ReleaseInfo } from '../data/site'

interface GitHubAsset {
  name: string
  browser_download_url: string
  size: number
}

interface GitHubReleaseResponse {
  tag_name?: string
  html_url?: string
  assets?: GitHubAsset[]
}

const ALLOWED_DOWNLOAD_HOSTS = new Set([
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
])

const SUCCESS_CACHE_TTL_MS = 10 * 60 * 1000
const FAILURE_BACKOFF_TTL_MS = 60 * 1000
const FETCH_TIMEOUT_MS = 1500

let cachedRelease: { value: ReleaseInfo; expiresAt: number } | null = null
let inflightFetch: Promise<ReleaseInfo> | null = null

export function _resetReleaseCacheForTests() {
  cachedRelease = null
  inflightFetch = null
}

export function sanitizeGitHubUrl(raw: string | undefined, fallback: string): string {
  if (!raw) return fallback
  try {
    const parsed = new URL(raw)
    if (
      parsed.protocol === 'https:' &&
      ALLOWED_DOWNLOAD_HOSTS.has(parsed.hostname.toLowerCase())
    ) {
      return parsed.toString()
    }
  } catch {
    // Fall through to safe fallback
  }
  return fallback
}

export function formatMegabytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) {
    return FALLBACK_RELEASE.sizeLabel
  }
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB · Universal macOS`
}

export function mapGitHubRelease(payload: GitHubReleaseResponse): ReleaseInfo {
  const rawTag = payload.tag_name?.trim()
  const safeTag = rawTag && /^v?\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.-]+)?$/.test(rawTag)
    ? rawTag
    : FALLBACK_RELEASE.tag
  const version = safeTag.replace(/^v/i, '')
  const dmgAsset = payload.assets?.find((asset) =>
    asset.name.toLowerCase().endsWith('.dmg'),
  )

  const releaseUrl = sanitizeGitHubUrl(
    payload.html_url,
    FALLBACK_RELEASE.releaseUrl,
  )
  const dmgUrl = sanitizeGitHubUrl(
    dmgAsset?.browser_download_url ?? payload.html_url,
    FALLBACK_RELEASE.dmgUrl,
  )

  return {
    version,
    tag: safeTag,
    releaseUrl,
    dmgUrl,
    sizeLabel: dmgAsset ? formatMegabytes(dmgAsset.size) : FALLBACK_RELEASE.sizeLabel,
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
        cachedRelease = {
          value: staleValue,
          expiresAt: Date.now() + FAILURE_BACKOFF_TTL_MS,
        }
        return staleValue
      }

      const payload = (await response.json()) as GitHubReleaseResponse
      const mapped = mapGitHubRelease(payload)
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
