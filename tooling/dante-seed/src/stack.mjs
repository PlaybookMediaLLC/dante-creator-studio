// SPDX-License-Identifier: Apache-2.0
// Safe, loopback-only local Docker Compose & Vite stack lifecycle helpers for
// the unified single-command Clack dev CLI.

import { execFile, spawn } from 'node:child_process'
import {
  closeSync,
  constants as fsConstants,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  writeFileSync,
} from 'node:fs'
import { createServer as createNetServer } from 'node:net'
import { tmpdir } from 'node:os'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'
import { assertAllOriginsSafe, assertOriginResolvesToLoopback } from './safety.mjs'
import {
  clearManagedViteProcess,
  loadManagedViteProcess,
  saveManagedViteProcess,
} from './devState.mjs'

const execFileAsync = promisify(execFile)
const __dirname = dirname(fileURLToPath(import.meta.url))
export const REPO_ROOT = resolve(__dirname, '..', '..', '..')

/**
 * Resolves a shell-free `(command, prefixArgs)` pair for running npm across macOS/Linux/Windows.
 * @returns {{ cmd: string, prefixArgs: string[] }}
 */
function resolveNpmCommand() {
  const npmExecPath = process.env.npm_execpath
  if (npmExecPath && existsSync(npmExecPath)) {
    return { cmd: process.execPath, prefixArgs: [npmExecPath] }
  }
  return { cmd: process.platform === 'win32' ? 'npm.cmd' : 'npm', prefixArgs: [] }
}

/**
 * Resolves the effective TCP port string for an HTTP(S) origin.
 * @param {string} origin
 * @returns {string}
 */
export function resolveOriginPort(origin) {
  const parsed = new URL(origin)
  return parsed.port || (parsed.protocol === 'https:' ? '443' : '80')
}

/**
 * Checks whether a local TCP port on 127.0.0.1 is free to bind.
 * @param {number} port
 * @returns {Promise<boolean>}
 */
export function isLocalPortFree(port) {
  return new Promise((resolveFree) => {
    const srv = createNetServer()
    srv.once('error', () => resolveFree(false))
    srv.once('listening', () => {
      srv.close(() => resolveFree(true))
    })
    srv.listen(port, '127.0.0.1')
  })
}

/**
 * Picks the first free port on 127.0.0.1 from the candidate list (or ephemeral fallback).
 * @param {number[]} candidates
 * @param {(port: number) => Promise<boolean>} [probeImpl]
 * @returns {Promise<number>}
 */
export async function pickAvailablePort(candidates, probeImpl = isLocalPortFree) {
  for (const port of candidates) {
    if (await probeImpl(port)) return port
  }
  return new Promise((resolvePort, reject) => {
    const srv = createNetServer()
    srv.once('error', reject)
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address()
      const picked = typeof addr === 'object' && addr ? addr.port : 0
      srv.close(() => resolvePort(picked))
    })
  })
}

/**
 * Inspects Docker Compose services in `repoRoot`.
 * @param {{ repoRoot?: string, execFileImpl?: typeof execFileAsync }} [opts]
 */
export async function inspectDockerStack(opts = {}) {
  const cwd = opts.repoRoot ?? REPO_ROOT
  const run = opts.execFileImpl ?? execFileAsync
  try {
    const { stdout } = await run('docker', ['compose', 'ps', '--format', 'json'], {
      cwd,
      timeout: 10_000,
    })
    const lines = String(stdout || '')
      .split('\n')
      .map((l) => l.trim())
      .filter(Boolean)
    const services = []
    for (const line of lines) {
      try {
        const parsed = JSON.parse(line)
        if (Array.isArray(parsed)) {
          services.push(...parsed)
        } else {
          services.push(parsed)
        }
      } catch {
        // Ignore non-JSON lines
      }
    }
    return {
      dockerAvailable: true,
      services: services.map((s) => ({
        service: String(s.Service || s.Name || ''),
        state: String(s.State || ''),
        health: String(s.Health || ''),
        publishers: Array.isArray(s.Publishers) ? s.Publishers : [],
      })),
    }
  } catch (err) {
    return {
      dockerAvailable: false,
      services: [],
      error: err instanceof Error ? err.message : String(err),
    }
  }
}

/**
 * Non-destructively upserts ONLY `DANTE_AUTH_ORIGIN` and `DANTE_GO_API_ORIGIN`
 * in gitignored `web/.dev.vars`, preserving all unrelated developer secrets,
 * comments, and blank lines untouched. Uses `0o600` file permissions.
 *
 * @param {{ webOrigin: string, authOrigin: string, apiOrigin: string }} origins
 * @param {string} [repoRoot]
 */
export function ensureLocalWebDevVars(origins, repoRoot = REPO_ROOT) {
  const safe = assertAllOriginsSafe(origins)
  const devVarsPath = resolve(repoRoot, 'web', '.dev.vars')
  const updates = new Map([
    ['DANTE_AUTH_ORIGIN', safe.authOrigin],
    ['DANTE_GO_API_ORIGIN', safe.apiOrigin],
  ])

  if (!existsSync(devVarsPath)) {
    const fresh = `DANTE_AUTH_ORIGIN=${safe.authOrigin}\nDANTE_GO_API_ORIGIN=${safe.apiOrigin}\n`
    writeFileSync(devVarsPath, fresh, { encoding: 'utf8', mode: 0o600 })
    return { path: devVarsPath, updated: true }
  }

  const existing = readFileSync(devVarsPath, 'utf8')
  const lines = existing.split(/\r?\n/)
  // Preserve trailing newline normalization without inserting spurious empty entries
  if (lines.length > 0 && lines[lines.length - 1] === '') {
    lines.pop()
  }

  /** @type {Set<string>} */
  const seen = new Set()
  let changed = false

  const nextLines = lines.map((line) => {
    const match = /^\s*([A-Z0-9_]+)\s*=(.*)$/.exec(line)
    if (!match) return line
    const key = match[1]
    if (!updates.has(key)) return line
    seen.add(key)
    const desiredLine = `${key}=${updates.get(key)}`
    if (line !== desiredLine) {
      changed = true
      return desiredLine
    }
    return line
  })

  for (const [key, val] of updates.entries()) {
    if (!seen.has(key)) {
      nextLines.push(`${key}=${val}`)
      changed = true
    }
  }

  if (!changed) {
    return { path: devVarsPath, updated: false }
  }

  writeFileSync(devVarsPath, `${nextLines.join('\n')}\n`, { encoding: 'utf8', mode: 0o600 })
  return { path: devVarsPath, updated: true }
}

/**
 * Waits for an HTTP endpoint to return a 2xx (or 2xx/3xx when `allowRedirect` is true)
 * using bounded per-probe abort timeouts and optional early-abort callback.
 *
 * @param {string} url
 * @param {{
 *   timeoutMs?: number
 *   intervalMs?: number
 *   allowRedirect?: boolean
 *   fetchImpl?: typeof fetch
 *   getAbortError?: () => string | null
 * }} [opts]
 */
export async function waitForEndpoint(url, opts = {}) {
  const timeoutMs = opts.timeoutMs ?? 60_000
  const intervalMs = opts.intervalMs ?? 500
  const allowRedirect = opts.allowRedirect ?? false
  const fetchImpl = opts.fetchImpl ?? globalThis.fetch
  const deadline = Date.now() + timeoutMs
  let lastError = 'no response'

  while (Date.now() < deadline) {
    const abortReason = opts.getAbortError?.()
    if (abortReason) {
      throw new Error(abortReason)
    }
    const remaining = deadline - Date.now()
    const probeTimeoutMs = Math.min(5_000, Math.max(250, remaining))
    const controller = new AbortController()
    const timer = setTimeout(() => controller.abort(), probeTimeoutMs)
    try {
      const res = await fetchImpl(url, {
        method: 'GET',
        redirect: 'manual',
        signal: controller.signal,
      })
      const ok = allowRedirect
        ? res.status >= 200 && res.status < 400
        : res.status >= 200 && res.status < 300
      if (ok) return true
      lastError = `HTTP ${res.status}`
    } catch (err) {
      lastError = err instanceof Error ? err.message : String(err)
    } finally {
      clearTimeout(timer)
    }
    await new Promise((r) => setTimeout(r, intervalMs))
  }

  throw new Error(`Timed out waiting for ${url} (${lastError})`)
}

/**
 * Reads the published host port for a running Docker Compose service if present.
 * @param {Array<{ service: string, state: string, publishers: any[] }>} services
 * @param {string} serviceName
 * @param {number} targetPort
 * @returns {string | null}
 */
function findPublishedPort(services, serviceName, targetPort) {
  const svc = services.find((s) => s.service === serviceName && s.state === 'running')
  if (!svc || !Array.isArray(svc.publishers)) return null
  const pub = svc.publishers.find(
    (entry) => Number(entry?.TargetPort) === targetPort && Number(entry?.PublishedPort) > 0,
  )
  return pub ? String(pub.PublishedPort) : null
}

/**
 * Starts the local Docker Compose backend stack (`postgres`, `redis`, `dante-auth`, `dante-api`),
 * verifying DNS loopback resolution, automatically choosing free local host ports for
 * Postgres/Redis if 5432/6379 are busy, and waiting for `/readyz` on both services.
 *
 * @param {{
 *   origins: { webOrigin: string, authOrigin: string, apiOrigin: string }
 *   build?: boolean
 *   repoRoot?: string
 *   dnsLookupImpl?: (hostname: string, opts: { all: true }) => Promise<Array<{ address: string }>>
 *   onProgress?: (msg: string) => void
 * }} opts
 */
export async function startDockerBackendStack(opts) {
  const safe = assertAllOriginsSafe(opts.origins)
  await Promise.all([
    assertOriginResolvesToLoopback(safe.webOrigin, opts.dnsLookupImpl),
    assertOriginResolvesToLoopback(safe.authOrigin, opts.dnsLookupImpl),
    assertOriginResolvesToLoopback(safe.apiOrigin, opts.dnsLookupImpl),
  ])

  const cwd = opts.repoRoot ?? REPO_ROOT

  const status = await inspectDockerStack({ repoRoot: cwd })
  if (!status.dockerAvailable) {
    throw new Error(
      `Docker Engine is not reachable (${status.error || 'docker compose failed'}). Start Docker Desktop / OrbStack and try again.`,
    )
  }

  const runningServices = new Set(
    status.services.filter((s) => s.state === 'running').map((s) => s.service),
  )

  const env = { ...process.env }
  const existingPgPort = findPublishedPort(status.services, 'postgres', 5432)
  const existingRedisPort = findPublishedPort(status.services, 'redis', 6379)

  if (!env.POSTGRES_HOST_PORT) {
    if (existingPgPort) {
      env.POSTGRES_HOST_PORT = existingPgPort
    } else {
      const pgPort = await pickAvailablePort([5432, 5434, 5435, 5436, 5437])
      env.POSTGRES_HOST_PORT = String(pgPort)
    }
  }
  if (!env.REDIS_HOST_PORT) {
    if (existingRedisPort) {
      env.REDIS_HOST_PORT = existingRedisPort
    } else {
      const redisPort = await pickAvailablePort([6379, 6380, 6381, 6382])
      env.REDIS_HOST_PORT = String(redisPort)
    }
  }

  const resolvedPgPort = env.POSTGRES_HOST_PORT
  const resolvedRedisPort = env.REDIS_HOST_PORT

  const allCoreRunning =
    runningServices.has('postgres') &&
    runningServices.has('redis') &&
    runningServices.has('dante-auth') &&
    runningServices.has('dante-api')

  if (!allCoreRunning || opts.build) {
    const args = ['compose', 'up', '-d']
    if (opts.build) args.push('--build')

    opts.onProgress?.(
      `Starting Docker Compose services (Postgres:${resolvedPgPort}, Redis:${resolvedRedisPort})...`,
    )
    await execFileAsync('docker', args, { cwd, env, timeout: 300_000 })
  }

  opts.onProgress?.('Waiting for dante-auth & dante-api /readyz...')
  await Promise.all([
    waitForEndpoint(`${safe.authOrigin}/readyz`, { timeoutMs: 60_000 }),
    waitForEndpoint(`${safe.apiOrigin}/readyz`, { timeoutMs: 60_000 }),
  ])

  return {
    postgresPort: resolvedPgPort,
    redisPort: resolvedRedisPort,
  }
}

/**
 * Ensures the local Vite web server is running on `origins.webOrigin`. If not
 * already responding, upserts `web/.dev.vars` safely and launches Vite in the
 * background bound strictly to the loopback host and port.
 *
 * @param {{
 *   origins: { webOrigin: string, authOrigin: string, apiOrigin: string }
 *   repoRoot?: string
 *   dnsLookupImpl?: (hostname: string, opts: { all: true }) => Promise<Array<{ address: string }>>
 *   onProgress?: (msg: string) => void
 * }} opts
 */
export async function ensureLocalViteServer(opts) {
  const safe = assertAllOriginsSafe(opts.origins)
  await Promise.all([
    assertOriginResolvesToLoopback(safe.webOrigin, opts.dnsLookupImpl),
    assertOriginResolvesToLoopback(safe.authOrigin, opts.dnsLookupImpl),
    assertOriginResolvesToLoopback(safe.apiOrigin, opts.dnsLookupImpl),
  ])

  const cwd = opts.repoRoot ?? REPO_ROOT
  const webUrl = new URL(safe.webOrigin)
  const host = webUrl.hostname.replace(/^\[|\]$/g, '')
  const port = resolveOriginPort(safe.webOrigin)

  ensureLocalWebDevVars(safe, cwd)

  // Already running? (Bounded 3s probe)
  const probeCtrl = new AbortController()
  const probeTimer = setTimeout(() => probeCtrl.abort(), 3_000)
  try {
    const probe = await fetch(`${safe.webOrigin}/`, {
      method: 'GET',
      redirect: 'manual',
      signal: probeCtrl.signal,
    })
    if (probe.status >= 200 && probe.status < 400) {
      return { started: false, logPath: null }
    }
  } catch {
    // Not running yet — start below.
  } finally {
    clearTimeout(probeTimer)
  }

  const webDir = resolve(cwd, 'web')
  const webModules = resolve(webDir, 'node_modules')
  const { cmd: npmCmd, prefixArgs } = resolveNpmCommand()

  if (!existsSync(webModules)) {
    opts.onProgress?.('Installing web/ dependencies (first run)...')
    await execFileAsync(npmCmd, [...prefixArgs, 'ci', '--no-audit', '--no-fund'], {
      cwd: webDir,
      timeout: 300_000,
    })
  }

  // Create a user-private temp directory (0o700) and open log file with 0o600 + O_NOFOLLOW (CWE-377)
  const uidTag = typeof process.getuid === 'function' ? String(process.getuid()) : 'local'
  const logDir = resolve(tmpdir(), `dante-dev-logs-${uidTag}`)
  mkdirSync(logDir, { recursive: true, mode: 0o700 })
  const logPath = resolve(logDir, `dante-vite-dev-${port}.log`)
  const openFlags =
    fsConstants.O_CREAT |
    fsConstants.O_APPEND |
    fsConstants.O_WRONLY |
    (fsConstants.O_NOFOLLOW ?? 0)
  const logFd = openSync(logPath, openFlags, 0o600)

  let child
  let earlyExitReason = null
  try {
    opts.onProgress?.(`Starting local Vite dev server on ${safe.webOrigin}...`)
    child = spawn(
      npmCmd,
      [
        ...prefixArgs,
        '--prefix',
        webDir,
        'run',
        'dev',
        '--',
        '--host',
        host,
        '--port',
        port,
        '--strictPort',
      ],
      {
        cwd,
        detached: true,
        stdio: ['ignore', logFd, logFd],
      },
    )
    child.once('exit', (code, signal) => {
      earlyExitReason = `Vite dev server exited early (code=${code}, signal=${signal}). Inspect log: ${logPath}`
    })
    child.unref()
  } finally {
    closeSync(logFd)
  }

  await waitForEndpoint(`${safe.webOrigin}/`, {
    timeoutMs: 45_000,
    allowRedirect: true,
    getAbortError: () => earlyExitReason,
  })
  if (typeof child.pid === 'number' && child.pid > 0) {
    saveManagedViteProcess(port, { pid: child.pid, logPath, origin: safe.webOrigin })
  }
  return { started: true, pid: child.pid, logPath }
}

/**
 * Cleanly stops a background Vite dev server previously launched by this CLI on
 * `origins.webOrigin`. Verifies `pid > 1`, `pid !== process.pid`, and that the
 * recorded PID still matches a Vite/Dante dev server command line before sending
 * `SIGTERM` so a recycled OS PID for an unrelated Node process is never signalled.
 *
 * @param {{ webOrigin: string, authOrigin: string, apiOrigin: string }} origins
 * @param {{
 *   stateDir?: string
 *   execFileImpl?: typeof execFileAsync
 *   killImpl?: (pid: number, signal: string) => void
 *   platform?: string
 * }} [opts]
 */
export async function stopLocalViteServer(origins, opts = {}) {
  const safe = assertAllOriginsSafe(origins)
  const port = resolveOriginPort(safe.webOrigin)
  const meta = loadManagedViteProcess(port, opts.stateDir)
  if (!meta) {
    return { stopped: false, reason: 'no managed Vite process recorded for this port' }
  }
  if (!Number.isInteger(meta.pid) || meta.pid <= 1 || meta.pid === process.pid) {
    clearManagedViteProcess(port, opts.stateDir)
    return { stopped: false, reason: 'invalid or self PID ignored safely' }
  }

  const run = opts.execFileImpl ?? execFileAsync
  const sendKill = opts.killImpl ?? ((pid, sig) => process.kill(pid, sig))
  const platform = opts.platform ?? process.platform

  try {
    if (platform !== 'win32') {
      const { stdout } = await run('ps', ['-p', String(meta.pid), '-o', 'command='], {
        timeout: 3_000,
      })
      const cmdLine = String(stdout || '').toLowerCase()
      const hasRuntime =
        cmdLine.includes('vite') || cmdLine.includes('node') || cmdLine.includes('npm')
      const hasViteSignature =
        cmdLine.includes('vite') ||
        (cmdLine.includes('--strictport') && cmdLine.includes(String(port))) ||
        (cmdLine.includes('dante-creator-studio') && cmdLine.includes('dev'))
      if (!cmdLine || !hasRuntime || !hasViteSignature) {
        clearManagedViteProcess(port, opts.stateDir)
        return { stopped: false, reason: 'recorded PID is no longer running Dante Vite' }
      }
      try {
        // Send SIGTERM to the detached process group first so child vite/esbuild exits cleanly
        sendKill(-meta.pid, 'SIGTERM')
      } catch {
        sendKill(meta.pid, 'SIGTERM')
      }
    } else {
      sendKill(meta.pid, 'SIGTERM')
    }
    clearManagedViteProcess(port, opts.stateDir)
    return { stopped: true, pid: meta.pid }
  } catch {
    clearManagedViteProcess(port, opts.stateDir)
    return { stopped: false, reason: 'process already exited' }
  }
}

/**
 * Stops local Docker Compose services (optionally wiping volumes for a clean slate).
 * @param {{ volumes?: boolean, repoRoot?: string }} [opts]
 */
export async function stopDockerBackendStack(opts = {}) {
  const cwd = opts.repoRoot ?? REPO_ROOT
  const args = ['compose', 'down']
  if (opts.volumes) args.push('-v')
  await execFileAsync('docker', args, { cwd, timeout: 60_000 })
}
