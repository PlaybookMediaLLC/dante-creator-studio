// SPDX-License-Identifier: Apache-2.0
// User-private (0o700 dir, 0o600 files) local runtime state cache for the
// single-command Dante Dev Control Center. Keeps the git working tree 100% clean.

import {
  closeSync,
  constants as fsConstants,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  unlinkSync,
  writeSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { resolve } from 'node:path'
import { redactCapabilityUrl, redactToken } from './safety.mjs'

/**
 * Returns the user-private (`0o700`) runtime state directory under `os.tmpdir()`.
 * @param {string} [baseDir]
 * @returns {string}
 */
export function getDevStateDir(baseDir) {
  const uidTag = typeof process.getuid === 'function' ? String(process.getuid()) : 'local'
  const dir = baseDir ? resolve(baseDir) : resolve(tmpdir(), `dante-dev-state-${uidTag}`)
  mkdirSync(dir, { recursive: true, mode: 0o700 })
  return dir
}

/**
 * Safely writes a UTF-8 file using `O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW` and `0o600` mode.
 * @param {string} filePath
 * @param {string} content
 */
function writePrivateFile(filePath, content) {
  const flags =
    fsConstants.O_CREAT |
    fsConstants.O_TRUNC |
    fsConstants.O_WRONLY |
    (fsConstants.O_NOFOLLOW ?? 0)
  const fd = openSync(filePath, flags, 0o600)
  try {
    writeSync(fd, content, 0, 'utf8')
  } finally {
    closeSync(fd)
  }
}

/**
 * Persists the last seeded workspace report so `npm run dev` -> "Show Last Seeded Links"
 * can reprint every clickable URL, account, and room PIN instantaneously.
 * @param {Record<string, unknown>} report
 * @param {string} [baseDir]
 */
export function saveLastWorkspaceSnapshot(report, baseDir) {
  const dir = getDevStateDir(baseDir)
  const filePath = resolve(dir, 'last-workspace.json')
  const payload = {
    savedAt: new Date().toISOString(),
    report,
  }
  writePrivateFile(filePath, `${JSON.stringify(payload, null, 2)}\n`)
  return filePath
}

/**
 * Loads the last saved local workspace seed snapshot if present and valid.
 * @param {string} [baseDir]
 * @returns {{ savedAt: string, report: any } | null}
 */
export function loadLastWorkspaceSnapshot(baseDir) {
  const dir = getDevStateDir(baseDir)
  const filePath = resolve(dir, 'last-workspace.json')
  if (!existsSync(filePath)) return null
  try {
    const parsed = JSON.parse(readFileSync(filePath, 'utf8'))
    if (parsed && typeof parsed.savedAt === 'string' && parsed.report) {
      return parsed
    }
    return null
  } catch {
    return null
  }
}

/**
 * Records the PID and log path of a background Vite dev server started by the CLI.
 * @param {string | number} port
 * @param {{ pid: number, logPath: string, origin: string }} info
 * @param {string} [baseDir]
 */
export function saveManagedViteProcess(port, info, baseDir) {
  const safePort = String(port).replace(/[^0-9]/g, '') || '4173'
  const dir = getDevStateDir(baseDir)
  const filePath = resolve(dir, `vite-${safePort}.json`)
  writePrivateFile(
    filePath,
    `${JSON.stringify({ ...info, startedAt: new Date().toISOString() }, null, 2)}\n`,
  )
  return filePath
}

/**
 * Returns a redacted deep copy of a saved workspace report so `--json --action links`
 * and `--redact-secrets --action links` never leak cached credentials or capability tokens.
 * @param {any} report
 */
export function redactWorkspaceReport(report) {
  if (!report || typeof report !== 'object') return report
  const redactedReviews = Array.isArray(report.reviews)
    ? report.reviews.map((r) => ({
        ...r,
        url: r?.url ? redactCapabilityUrl(r.url) : null,
      }))
    : []
  const redactedHandoff = report.handoff
    ? {
        ...report.handoff,
        url: report.handoff.url ? redactCapabilityUrl(report.handoff.url) : null,
      }
    : null
  const redactedDirector = report.director
    ? {
        ...report.director,
        pinDisplay:
          typeof report.director.pinDisplay === 'string' &&
          !report.director.pinDisplay.includes('•') &&
          report.director.pinDisplay.length >= 2
            ? `${report.director.pinDisplay.slice(0, 2)}••••`
            : report.director.pinDisplay || '••••••',
      }
    : null
  const redactedApiKey = report.apiKey
    ? {
        ...report.apiKey,
        keyDisplay:
          typeof report.apiKey.keyDisplay === 'string' &&
          !report.apiKey.keyDisplay.includes('…') &&
          !report.apiKey.keyDisplay.includes('existing')
            ? redactToken(report.apiKey.keyDisplay)
            : report.apiKey.keyDisplay,
      }
    : null

  return {
    ...report,
    secretsRedacted: true,
    credentials: report.credentials
      ? {
          ...report.credentials,
          devPasswordDisplay: '(redacted — pass --show-secrets to print)',
        }
      : report.credentials,
    reviews: redactedReviews,
    handoff: redactedHandoff,
    director: redactedDirector,
    apiKey: redactedApiKey,
    urls: report.urls
      ? {
          ...report.urls,
          reviews: Array.isArray(report.urls.reviews)
            ? report.urls.reviews.map((r) => ({
                ...r,
                url: r?.url ? redactCapabilityUrl(r.url) : null,
              }))
            : [],
          handoff: report.urls.handoff ? redactCapabilityUrl(report.urls.handoff) : null,
        }
      : report.urls,
  }
}

/**
 * Reads managed Vite process metadata for the given port.
 * Strictly requires `pid > 1` so POSIX `kill(-1)` broadcast can never occur.
 * @param {string | number} port
 * @param {string} [baseDir]
 * @returns {{ pid: number, logPath: string, origin: string, startedAt?: string } | null}
 */
export function loadManagedViteProcess(port, baseDir) {
  const safePort = String(port).replace(/[^0-9]/g, '') || '4173'
  const dir = getDevStateDir(baseDir)
  const filePath = resolve(dir, `vite-${safePort}.json`)
  if (!existsSync(filePath)) return null
  try {
    const parsed = JSON.parse(readFileSync(filePath, 'utf8'))
    if (parsed && Number.isInteger(parsed.pid) && parsed.pid > 1) {
      return parsed
    }
    return null
  } catch {
    return null
  }
}

/**
 * Removes managed Vite process metadata for the given port.
 * @param {string | number} port
 * @param {string} [baseDir]
 */
export function clearManagedViteProcess(port, baseDir) {
  const safePort = String(port).replace(/[^0-9]/g, '') || '4173'
  const dir = getDevStateDir(baseDir)
  const filePath = resolve(dir, `vite-${safePort}.json`)
  if (existsSync(filePath)) {
    try {
      unlinkSync(filePath)
    } catch {
      // Ignore already-deleted file
    }
  }
}
