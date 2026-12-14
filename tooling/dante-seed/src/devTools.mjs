// SPDX-License-Identifier: Apache-2.0
// Developer ergonomics utilities: Dev Doctor prerequisite checks, safe loopback
// browser launcher, service log reader, and curated local test suite runner.

import { execFile, spawn } from 'node:child_process'
import { existsSync, readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { promisify } from 'node:util'
import { DanteSeedClient } from './client.mjs'
import { loadManagedViteProcess } from './devState.mjs'
import { assertAllOriginsSafe, validateLoopbackOrigin } from './safety.mjs'
import { inspectDockerStack, isLocalPortFree, REPO_ROOT, resolveOriginPort } from './stack.mjs'

const execFileAsync = promisify(execFile)
const ASCII_CTRL_RE = /[\u0000-\u001f\u007f]/

export const LOG_SERVICES = /** @type {const} */ ([
  'dante-auth',
  'dante-api',
  'postgres',
  'redis',
  'vite',
  'all',
])

export const TEST_SUITES = /** @type {const} */ ([
  {
    key: 'seed-cli',
    label: 'Clack Dev CLI Tests (tooling/dante-seed)',
    hint: '~0.5s · Node native test runner',
  },
  {
    key: 'web-unit',
    label: 'Web App & Better Auth Tests (web/ Vitest)',
    hint: '~10s · Typecheck + Vitest',
  },
  {
    key: 'go-backend',
    label: 'Go Backend Vet & Race Tests (backend/)',
    hint: '~8s · go vet + go test -race',
  },
  {
    key: 'guardrails-fast',
    label: 'Repository Guardrails (integrity anti-tamper check)',
    hint: '~1s · Golden Path & AGENTS.md integrity check',
  },
])

/**
 * Validates that a full URL (including path) targets strictly a safe local loopback
 * origin with zero credentials and zero control characters before handing it to OS launchers.
 * @param {string} rawUrl
 * @returns {{ ok: true, url: string } | { ok: false, error: string }}
 */
export function validateSafeLoopbackBrowserUrl(rawUrl) {
  const trimmed = typeof rawUrl === 'string' ? rawUrl.trim() : ''
  if (!trimmed || ASCII_CTRL_RE.test(trimmed)) {
    return { ok: false, error: 'URL is empty or contains control characters.' }
  }
  let parsed
  try {
    parsed = new URL(trimmed)
  } catch {
    return { ok: false, error: `Invalid URL: ${trimmed}` }
  }
  if (parsed.username || parsed.password) {
    return { ok: false, error: 'Browser URL must not contain embedded credentials.' }
  }
  const originCheck = validateLoopbackOrigin(parsed.origin, 'Browser target origin')
  if (!originCheck.ok) {
    return { ok: false, error: originCheck.error }
  }
  return { ok: true, url: parsed.toString() }
}

/**
 * Opens a strictly validated loopback URL in the developer's default browser using
 * shell-free `execFile`.
 * @param {string} rawUrl
 * @param {{ platform?: string, execFileImpl?: typeof execFileAsync }} [opts]
 */
export async function openUrlInBrowser(rawUrl, opts = {}) {
  const checked = validateSafeLoopbackBrowserUrl(rawUrl)
  if (!checked.ok) {
    throw new Error(checked.error)
  }

  const platform = opts.platform ?? process.platform
  const run = opts.execFileImpl ?? execFileAsync

  if (platform === 'darwin') {
    await run('open', [checked.url], { timeout: 5_000 })
    return { opened: true, url: checked.url, launcher: 'open' }
  }
  if (platform === 'linux') {
    await run('xdg-open', [checked.url], { timeout: 5_000 })
    return { opened: true, url: checked.url, launcher: 'xdg-open' }
  }
  return {
    opened: false,
    url: checked.url,
    launcher: null,
    reason: `Automatic browser launch is not configured on platform "${platform}". Open manually: ${checked.url}`,
  }
}

/**
 * Runs a comprehensive local Dev Doctor check covering prerequisites, Docker daemon,
 * local ports, `web/node_modules`, `web/.dev.vars`, and live service readiness.
 *
 * @param {{
 *   origins: { webOrigin: string, authOrigin: string, apiOrigin: string }
 *   repoRoot?: string
 *   execFileImpl?: typeof execFileAsync
 *   portProbeImpl?: (port: number) => Promise<boolean>
 *   fetchImpl?: typeof fetch
 * }} opts
 */
export async function runDevDoctor(opts) {
  const safe = assertAllOriginsSafe(opts.origins)
  const cwd = opts.repoRoot ?? REPO_ROOT
  const run = opts.execFileImpl ?? execFileAsync
  const probePort = opts.portProbeImpl ?? isLocalPortFree

  /** @type {Array<{ name: string, status: 'ok' | 'warn' | 'fail', detail: string, fix?: string }>} */
  const checks = []

  // 1. Node.js >= 22
  const nodeMajor = Number(process.versions.node.split('.')[0] || 0)
  checks.push({
    name: 'Node.js runtime',
    status: nodeMajor >= 22 ? 'ok' : 'fail',
    detail: `v${process.versions.node}`,
    ...(nodeMajor < 22 ? { fix: 'Install Node.js 22+ (e.g. brew install node@22 or nvm use 22)' } : {}),
  })

  // 2. Docker daemon + Compose v2
  const docker = await inspectDockerStack({ repoRoot: cwd, execFileImpl: run })
  checks.push({
    name: 'Docker Engine & Compose',
    status: docker.dockerAvailable ? 'ok' : 'fail',
    detail: docker.dockerAvailable
      ? `Running (${docker.services.filter((s) => s.state === 'running').length}/${docker.services.length} stack containers up)`
      : docker.error || 'Docker daemon unreachable',
    ...(docker.dockerAvailable ? {} : { fix: 'Start Docker Desktop or OrbStack, then re-run `npm run dev`' }),
  })

  // 3. Go toolchain (optional for Docker-only devs, needed for backend tests)
  try {
    const { stdout } = await run('go', ['version'], { cwd, timeout: 5_000 })
    checks.push({
      name: 'Go toolchain',
      status: 'ok',
      detail: String(stdout || '').trim(),
    })
  } catch {
    checks.push({
      name: 'Go toolchain',
      status: 'warn',
      detail: 'not found on PATH (optional when running dante-api via Docker Compose)',
      fix: 'Install Go 1.25+ (`brew install go`) to run local `go test`',
    })
  }

  // 4. web/node_modules & web/.dev.vars
  const hasWebModules = existsSync(resolve(cwd, 'web', 'node_modules'))
  checks.push({
    name: 'web/ dependencies',
    status: hasWebModules ? 'ok' : 'warn',
    detail: hasWebModules ? 'web/node_modules installed' : 'web/node_modules missing (auto-installed on Express Start)',
    ...(hasWebModules ? {} : { fix: 'Run `npm --prefix web ci` or pick Express Start in `npm run dev`' }),
  })

  const devVarsPath = resolve(cwd, 'web', '.dev.vars')
  const hasDevVars = existsSync(devVarsPath)
  checks.push({
    name: 'web/.dev.vars local proxy config',
    status: hasDevVars ? 'ok' : 'warn',
    detail: hasDevVars
      ? 'present (gitignored)'
      : 'not created yet (auto-created on Express Start)',
  })

  // 5. Local service readiness probes
  const client = new DanteSeedClient({ ...safe, fetchImpl: opts.fetchImpl })
  const health = await client.checkHealth()
  checks.push({
    name: 'dante-auth readiness',
    status: health.auth.healthy ? 'ok' : 'warn',
    detail: health.auth.healthy ? `READY (${safe.authOrigin}/readyz)` : `offline (${safe.authOrigin}/readyz)`,
  })
  checks.push({
    name: 'dante-api readiness',
    status: health.api.healthy ? 'ok' : 'warn',
    detail: health.api.healthy ? `READY (${safe.apiOrigin}/readyz)` : `offline (${safe.apiOrigin}/readyz)`,
  })
  checks.push({
    name: 'Vite web app',
    status: health.web.healthy ? 'ok' : 'warn',
    detail: health.web.healthy ? `READY (${safe.webOrigin}/app)` : `offline (${safe.webOrigin})`,
  })

  // 6. Port availability summary
  const portsToCheck = [4173, 9899, 9898, 9999, 5432, 6379]
  const portStates = await Promise.all(
    portsToCheck.map(async (port) => ({ port, free: await probePort(port) })),
  )
  const portSummary = portStates.map((p) => `${p.port}:${p.free ? 'free' : 'in-use'}`).join('  ')
  checks.push({
    name: 'Local TCP ports (127.0.0.1)',
    status: 'ok',
    detail: portSummary,
  })

  const hasFailure = checks.some((c) => c.status === 'fail')
  return {
    ok: !hasFailure,
    origins: safe,
    checks,
    docker,
    health,
  }
}

/**
 * Formats the Dev Doctor check list cleanly for Clack's `note()`.
 * @param {{ checks: Array<{ name: string, status: string, detail: string, fix?: string }> }} report
 */
export function formatDevDoctorNote(report) {
  const icon = (s) => (s === 'ok' ? '[OK]  ' : s === 'warn' ? '[WARN]' : '[FAIL]')
  const lines = []
  for (const c of report.checks) {
    lines.push(`${icon(c.status)} ${c.name}: ${c.detail}`)
    if (c.fix) {
      lines.push(`         Fix: ${c.fix}`)
    }
  }
  return lines.join('\n')
}

/**
 * Reads the last `tailLines` of logs from a Docker Compose service or the managed Vite log file.
 * @param {{
 *   service: typeof LOG_SERVICES[number]
 *   webOrigin: string
 *   tailLines?: number
 *   repoRoot?: string
 *   stateDir?: string
 *   execFileImpl?: typeof execFileAsync
 * }} opts
 */
export async function readServiceLogs(opts) {
  if (!LOG_SERVICES.includes(opts.service)) {
    throw new Error(`Unknown log service "${opts.service}". Expected one of: ${LOG_SERVICES.join(', ')}.`)
  }
  const tail = Math.min(200, Math.max(10, Number(opts.tailLines ?? 60)))

  if (opts.service === 'vite') {
    const port = resolveOriginPort(opts.webOrigin)
    const meta = loadManagedViteProcess(port, opts.stateDir)
    if (!meta?.logPath || !existsSync(meta.logPath)) {
      return {
        service: 'vite',
        source: meta?.logPath ?? '(not managed by CLI)',
        lines: [
          'No managed Vite log file found for this port.',
          'If Vite was started in another terminal, check that terminal directly.',
        ],
      }
    }
    const raw = readFileSync(meta.logPath, 'utf8')
    const allLines = raw.split(/\r?\n/)
    return {
      service: 'vite',
      source: meta.logPath,
      lines: allLines.slice(-tail),
    }
  }

  const cwd = opts.repoRoot ?? REPO_ROOT
  const run = opts.execFileImpl ?? execFileAsync
  const args = ['compose', 'logs', '--no-color', '--tail', String(tail)]
  if (opts.service !== 'all') {
    args.push(opts.service)
  }
  const { stdout, stderr } = await run('docker', args, { cwd, timeout: 15_000 })
  const combined = `${stdout || ''}${stderr ? `\n${stderr}` : ''}`.trim()
  return {
    service: opts.service,
    source: `docker compose logs (${opts.service})`,
    lines: combined ? combined.split(/\r?\n/).slice(-tail) : ['(no logs yet)'],
  }
}

/**
 * Runs one of the curated local developer verification suites with inherited stdio.
 * @param {'seed-cli' | 'web-unit' | 'go-backend' | 'guardrails-fast'} suiteKey
 * @param {{ repoRoot?: string }} [opts]
 * @returns {Promise<{ suite: string, exitCode: number }>}
 */
export async function runDevTestSuite(suiteKey, opts = {}) {
  const cwd = opts.repoRoot ?? REPO_ROOT
  const npmExecPath = process.env.npm_execpath
  const npmCmd =
    npmExecPath && existsSync(npmExecPath)
      ? process.execPath
      : process.platform === 'win32'
        ? 'npm.cmd'
        : 'npm'
  const npmPrefix = npmExecPath && existsSync(npmExecPath) ? [npmExecPath] : []

  /** @type {{ cmd: string, args: string[], cwd: string, env?: NodeJS.ProcessEnv }} */
  let spec
  switch (suiteKey) {
    case 'seed-cli':
      spec = {
        cmd: process.execPath,
        args: ['--test', resolve(cwd, 'tooling', 'dante-seed', 'tests', 'dante-seed.test.mjs')],
        cwd: resolve(cwd, 'tooling', 'dante-seed'),
      }
      break
    case 'web-unit':
      spec = {
        cmd: npmCmd,
        args: [...npmPrefix, '--prefix', resolve(cwd, 'web'), 'run', 'test', '--', '--no-file-parallelism'],
        cwd,
      }
      break
    case 'go-backend':
      spec = {
        cmd: 'go',
        args: ['test', '-count=1', '-race', './...'],
        cwd: resolve(cwd, 'backend'),
        env: { ...process.env, GOTOOLCHAIN: 'local' },
      }
      break
    case 'guardrails-fast':
      spec = {
        cmd: 'python3',
        args: ['-B', 'tooling/guardrails/cli.py', 'integrity', '--base-ref', 'origin/master'],
        cwd,
      }
      break
    default:
      throw new Error(`Unknown test suite "${suiteKey}".`)
  }

  return new Promise((resolveRun, rejectRun) => {
    const child = spawn(spec.cmd, spec.args, {
      cwd: spec.cwd,
      env: spec.env ?? process.env,
      stdio: 'inherit',
    })
    child.once('error', rejectRun)
    child.once('close', (code) => {
      resolveRun({ suite: suiteKey, exitCode: code ?? 1 })
    })
  })
}
