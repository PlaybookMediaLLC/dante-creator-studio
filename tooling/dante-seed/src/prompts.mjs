// SPDX-License-Identifier: Apache-2.0
// Unified single-command interactive @clack/prompts Dev Control Center +
// non-interactive scriptable runner for Dante Cloud local development.

import * as p from '@clack/prompts'
import {
  ALL_MODULES,
  formatHelpText,
  modulesForPreset,
  parseCliArgs,
} from './cliArgs.mjs'
import { DanteSeedClient } from './client.mjs'
import {
  assertAllOriginsSafe,
  assertOriginResolvesToLoopback,
  validateLoopbackDatabaseUrl,
  validateLoopbackOrigin,
} from './safety.mjs'
import { runWorkspaceSeed } from './seeder.mjs'
import {
  ensureLocalViteServer,
  inspectDockerStack,
  startDockerBackendStack,
  stopDockerBackendStack,
} from './stack.mjs'

const MODULE_LABELS = [
  { value: 'teams', label: 'Teams (Production Crew, Editing Desk, Client Review Pod)' },
  { value: 'brandKits', label: 'Channel Brand Kits (YouTube 4K, Shorts Lab, Enterprise Keynote)' },
  { value: 'scripts', label: 'Synced Teleprompter Scripts (3 scripts w/ cues & A/B hooks)' },
  { value: 'reviews', label: 'Client Approval Links (1 open + 1 SHA-256 locked)' },
  { value: 'handoff', label: 'Zero-Drift Editor Handoff Pack (23.976fps FCPXML/EDL/CSV/SRT/VTT)' },
  { value: 'apiKey', label: 'Org-Scoped Automation API Key (scripts:read, director:control)' },
  { value: 'director', label: 'Live Remote Director Room (ephemeral 6-digit PIN + WS)' },
]

/**
 * Formats the complete local workspace reference (every link, seeded account,
 * organization, team, brand kit, script, client review, handoff pack, live
 * Remote Director room, org API key, and backend endpoint) for Clack's `note()`.
 * Strictly respects redaction produced by `runWorkspaceSeed()`.
 * @param {any} report
 */
export function formatSeedSummaryNote(report) {
  const lines = [
    '── Web App & Studio Console Links ──────────────────────────────────────',
    `  Studio Overview:    ${report.urls.studioApp}`,
    `  Scripts Studio:     ${report.urls.scriptsStudio}`,
    `  Org & Teams:        ${report.urls.orgConsole}`,
    `  Security & NDA:     ${report.urls.securityNda}`,
    `  Trust Billing:      ${report.urls.billing}`,
    `  Reset Password:     ${report.urls.resetPassword}`,
    `  Marketing Home:     ${report.urls.marketingHome}`,
    '',
    '── Local Backend Service Endpoints ─────────────────────────────────────',
    `  dante-auth Ready:   ${report.urls.authReadyz}`,
    `  dante-auth JWKS:    ${report.urls.authJwks}`,
    `  dante-api Ready:    ${report.urls.apiReadyz}`,
    `  dante-api Version:  ${report.urls.apiVersion}`,
    '',
    `── Seeded Dev Accounts (Password: ${report.credentials.devPasswordDisplay}) ──`,
    ...report.credentials.users.map(
      (u) =>
        `  • ${u.email}  [${u.role}] — ${u.name} (${u.title || 'Member'})${u.id ? `  id=${u.id}` : ''} (${u.created ? 'created' : 'existing'})`,
    ),
    '',
    '── Organizations, Teams & Brand Kits ───────────────────────────────────',
  ]

  for (const org of report.orgs) {
    lines.push(
      `  • ${org.name}  [slug: ${org.slug}]  id=${org.id} (${org.created ? 'created' : 'existing'})`,
    )
    if (Array.isArray(org.members) && org.members.length > 0) {
      lines.push(
        `      Members (${org.members.length}): ${org.members.map((m) => `${m.email} (${m.role})`).join(', ')}`,
      )
    }
    if (Array.isArray(org.teams) && org.teams.length > 0) {
      for (const team of org.teams) {
        const roster =
          Array.isArray(team.memberEmails) && team.memberEmails.length > 0
            ? ` → ${team.memberEmails.join(', ')}`
            : ''
        lines.push(`      Team: ${team.name} (id=${team.id})${roster}`)
      }
    }
    if (Array.isArray(org.brandKits) && org.brandKits.length > 0) {
      for (const kit of org.brandKits) {
        const meta = [kit.channelHandle, kit.primaryColorHex, kit.accentColorHex]
          .filter(Boolean)
          .join(' · ')
        lines.push(`      Brand Kit: ${kit.name}${meta ? ` (${meta})` : ''}`)
      }
    }
  }

  if (report.scripts) {
    lines.push(
      '',
      `── Synced Teleprompter Scripts (revisionSeq=${report.scripts.nextRevisionSeq}) ──`,
    )
    if (Array.isArray(report.scripts.items) && report.scripts.items.length > 0) {
      for (const script of report.scripts.items) {
        lines.push(
          `  • ${script.title}`,
          `      id=${script.id} · project="${script.project}" · ${script.targetWpm} WPM · ${script.hookCount} hook(s)`,
        )
      }
    } else {
      lines.push(`  • ${report.scripts.savedCount} script(s) synced`)
    }
  }

  if (Array.isArray(report.reviews) && report.reviews.length > 0) {
    lines.push('', '── Client Approval Links (Zero-Login Review Portal) ────────────────────')
    let hasMissingToken = false
    for (const r of report.reviews) {
      const badge = r.locked ? 'SHA-256 LOCKED' : 'OPEN REVIEW'
      if (r.url) {
        lines.push(`  • [${badge}] ${r.title}`, `      ${r.url}  (id=${r.id})`)
      } else {
        hasMissingToken = true
        lines.push(
          `  • [${badge}] ${r.title}`,
          `      id=${r.id} (existing — one-time token not re-issued; pick "Mint fresh links" or pass --fresh-reviews)`,
        )
      }
    }
    if (hasMissingToken) {
      lines.push('  Tip: Run `npm run dev` → "Mint fresh clickable links" (or `--fresh-reviews`).')
    }
  }

  if (report.handoff) {
    lines.push(
      '',
      '── Zero-Drift 23.976fps Editor Handoff Pack ────────────────────────────',
      `  URL:    ${report.handoff.url}`,
      `  ID:     ${report.handoff.id}`,
      `  Files (${report.handoff.fileCount}): ${(report.handoff.files || []).join(', ')}`,
    )
  }

  if (report.director) {
    lines.push(
      '',
      '── Live Remote Director Room (WebSocket) ───────────────────────────────',
      `  URL:    ${report.director.url}`,
      `  PIN:    ${report.director.pinDisplay}`,
      `  Room:   ${report.director.roomId}`,
      `  WS:     ${report.director.wsUrl}`,
    )
  }

  if (report.apiKey) {
    lines.push(
      '',
      '── Org-Scoped Automation API Key ───────────────────────────────────────',
      `  Key:    ${report.apiKey.keyDisplay}`,
      `  ID:     ${report.apiKey.id}`,
      `  Scopes: ${report.apiKey.scopes.join(', ')}`,
    )
  }

  if (report.secretsRedacted) {
    lines.push(
      '',
      'Note: Sensitive tokens, dev password & PIN are redacted. Re-run with --show-secrets to print raw values.',
    )
  }

  if (!report.webReachable) {
    lines.push(
      '',
      `Tip: Vite web server is not running yet on ${report.origins.webOrigin}.`,
      `Run \`npm run dev\` and pick "Start full local stack & seed workspace".`,
    )
  }

  return lines.join('\n')
}

/**
 * Formats a concise stack health status note for Clack's `note()`.
 * @param {{ docker: any, health: any, origins: { webOrigin: string, authOrigin: string, apiOrigin: string } }} status
 */
export function formatStackStatusNote(status) {
  const badge = (ok) => (ok ? 'READY' : 'OFFLINE')
  const lines = [
    '── Local HTTP / Readiness Probes ───────────────────────────────────────',
    `  Vite Web App:   [${badge(status.health.web.healthy)}]  ${status.origins.webOrigin}/app`,
    `  dante-auth:     [${badge(status.health.auth.healthy)}]  ${status.origins.authOrigin}/readyz`,
    `  dante-api:      [${badge(status.health.api.healthy)}]  ${status.origins.apiOrigin}/readyz`,
    '',
    '── Docker Compose Services ─────────────────────────────────────────────',
  ]

  if (!status.docker.dockerAvailable) {
    lines.push(`  Docker unavailable: ${status.docker.error || 'daemon not running'}`)
  } else if (status.docker.services.length === 0) {
    lines.push('  No Dante Compose containers running yet.')
  } else {
    for (const svc of status.docker.services) {
      const healthStr = svc.health ? ` (${svc.health})` : ''
      lines.push(`  • ${svc.service}: ${svc.state}${healthStr}`)
    }
  }

  return lines.join('\n')
}

/**
 * Prompts the user through all workspace seed options inside Clack so every single
 * flag/option is discoverable from the 1-command interactive launcher.
 * @param {import('./cliArgs.mjs').CliOptions} defaults
 * @param {{ showBuildPrompt?: boolean }} [ctx]
 */
async function promptSeedOptions(defaults, ctx = {}) {
  const presetAnswer = await p.select({
    message: 'Workspace seed preset:',
    initialValue: defaults.preset,
    options: [
      {
        value: 'full',
        label: 'Full SaaS Studio (Recommended)',
        hint: '3 accounts, 2 orgs, teams, brand kits, scripts, reviews, 23.976fps handoff, API key & Director room',
      },
      {
        value: 'agency',
        label: 'Agency Multi-Client',
        hint: '3 accounts, 2 orgs, teams, brand kits, scripts, reviews, handoff & Director room',
      },
      {
        value: 'solo',
        label: 'Solo Creator',
        hint: '1 owner account, 1 flagship org, brand kits, scripts, reviews & handoff',
      },
    ],
  })
  if (p.isCancel(presetAnswer)) return null
  const preset = /** @type {'full' | 'agency' | 'solo'} */ (presetAnswer)

  const defaultOptional = modulesForPreset(preset).filter((m) => m !== 'users' && m !== 'orgs')
  const modulesAnswer = await p.multiselect({
    message: 'Workspace modules to seed (users + orgs are always included):',
    initialValues: defaultOptional,
    required: false,
    options: MODULE_LABELS,
  })
  if (p.isCancel(modulesAnswer)) return null
  const merged = new Set(['users', 'orgs', .../** @type {string[]} */ (modulesAnswer)])
  const modules = ALL_MODULES.filter((m) => merged.has(m))

  const optionChoices = [
    {
      value: 'showSecrets',
      label: 'Print full clickable links, dev password, room PIN & API key in terminal',
    },
    {
      value: 'freshReviews',
      label: 'Mint fresh clickable /review/<token> links even if reviews already exist',
    },
    ...(ctx.showBuildPrompt
      ? [{ value: 'build', label: 'Rebuild Docker images before starting containers (--build)' }]
      : []),
    {
      value: 'dryRun',
      label: 'Dry-run preview only (validate safety & print plan without writing)',
    },
    {
      value: 'customEndpoints',
      label: 'Customize local loopback endpoints / dev password / Postgres URL',
    },
  ]

  const initialFlags = []
  if (defaults.showSecrets) initialFlags.push('showSecrets')
  if (defaults.freshReviews) initialFlags.push('freshReviews')
  if (defaults.build && ctx.showBuildPrompt) initialFlags.push('build')
  if (defaults.dryRun) initialFlags.push('dryRun')

  const flagsAnswer = await p.multiselect({
    message: 'Workspace & output options (space to toggle, enter to continue):',
    initialValues: initialFlags,
    required: false,
    options: optionChoices,
  })
  if (p.isCancel(flagsAnswer)) return null
  const flagSet = new Set(/** @type {string[]} */ (flagsAnswer))

  let webOrigin = defaults.webOrigin
  let authOrigin = defaults.authOrigin
  let apiOrigin = defaults.apiOrigin
  let databaseUrl = defaults.databaseUrl
  let password = defaults.password

  if (flagSet.has('customEndpoints')) {
    const validateOrigin = (label) => (value) => {
      const check = validateLoopbackOrigin(value ?? '', label)
      return check.ok ? undefined : check.error
    }

    const webAns = await p.text({
      message: 'Local Vite Web App origin (loopback only):',
      initialValue: webOrigin,
      validate: validateOrigin('Web origin'),
    })
    if (p.isCancel(webAns)) return null
    webOrigin = String(webAns).trim()

    const authAns = await p.text({
      message: 'Local Better Auth (dante-auth) origin (loopback only):',
      initialValue: authOrigin,
      validate: validateOrigin('Auth origin'),
    })
    if (p.isCancel(authAns)) return null
    authOrigin = String(authAns).trim()

    const apiAns = await p.text({
      message: 'Local Go API (dante-api) origin (loopback only):',
      initialValue: apiOrigin,
      validate: validateOrigin('Go API origin'),
    })
    if (p.isCancel(apiAns)) return null
    apiOrigin = String(apiAns).trim()

    const dbAns = await p.text({
      message: 'Optional local loopback Postgres URL (leave blank to use Docker Compose postgres):',
      initialValue: databaseUrl ?? '',
      validate: (value) => {
        const trimmed = (value ?? '').trim()
        if (!trimmed) return undefined
        const check = validateLoopbackDatabaseUrl(trimmed)
        return check.ok ? undefined : check.error
      },
    })
    if (p.isCancel(dbAns)) return null
    databaseUrl = String(dbAns).trim() || null

    const pwAns = await p.password({
      message: 'Local dev password for seeded accounts (leave blank to keep current default):',
      validate: (value) => {
        if (!value) return undefined
        if (value.length < 12) return 'Password must be at least 12 characters.'
        return undefined
      },
    })
    if (p.isCancel(pwAns)) return null
    if (typeof pwAns === 'string' && pwAns.length >= 12) {
      password = pwAns
    }
  }

  return {
    preset,
    modules,
    webOrigin,
    authOrigin,
    apiOrigin,
    databaseUrl,
    password,
    showSecrets: flagSet.has('showSecrets'),
    freshReviews: flagSet.has('freshReviews'),
    build: flagSet.has('build'),
    dryRun: flagSet.has('dryRun'),
  }
}

/**
 * Main unified CLI entrypoint — `npm run dev` or `npm run dev:seed`.
 * @param {string[]} argv
 */
export async function runCli(argv = process.argv.slice(2)) {
  const wantsJsonEarly = argv.includes('--json')
  let spinner = null
  let activeStage = false

  const startSpinner = (msg) => {
    if (spinner) {
      if (activeStage) spinner.message(msg)
      else {
        spinner.start(msg)
        activeStage = true
      }
    }
  }
  const stopSpinner = (msg) => {
    if (spinner && activeStage) {
      spinner.stop(msg)
      activeStage = false
    }
  }

  try {
    const opts = parseCliArgs(argv)
    if (opts.help) {
      console.log(formatHelpText())
      return 0
    }

    const interactive = !opts.yes && Boolean(process.stdin.isTTY && process.stdout.isTTY)

    /** @type {import('./cliArgs.mjs').CliAction} */
    let action = opts.action ?? 'seed'
    let seedConfig = {
      preset: opts.preset,
      modules: opts.modules,
      webOrigin: opts.webOrigin,
      authOrigin: opts.authOrigin,
      apiOrigin: opts.apiOrigin,
      databaseUrl: opts.databaseUrl,
      password: opts.password,
      showSecrets: opts.showSecrets,
      freshReviews: opts.freshReviews,
      build: opts.build,
      dryRun: opts.dryRun,
    }

    if (interactive) {
      p.intro('Dante Cloud — Local Dev Control Center')

      if (!opts.action) {
        const pickedAction = await p.select({
          message: 'What would you like to do?',
          initialValue: 'start',
          options: [
            {
              value: 'start',
              label: 'Start full local stack & seed workspace (Recommended)',
              hint: 'Starts Postgres, Redis, dante-auth, dante-api & Vite, then seeds & prints all links',
            },
            {
              value: 'seed',
              label: 'Seed workspace (stack already running)',
              hint: 'Choose preset/modules, seed local stack & print full clickable reference',
            },
            {
              value: 'fresh-links',
              label: 'Mint fresh clickable Review, Handoff & Director links',
              hint: 'Quickly generates fresh /review, /handoff & /director URLs + PIN',
            },
            {
              value: 'status',
              label: 'Check local stack status & health',
              hint: 'Inspect Docker containers, /readyz probes & Vite status',
            },
            {
              value: 'reset',
              label: 'Reset & wipe local dev database, then re-seed clean slate',
              hint: 'Runs docker compose down -v, restarts stack & seeds fresh accounts/keys',
            },
            {
              value: 'stop',
              label: 'Stop local Docker Compose stack',
              hint: 'Runs docker compose down (keeps DB volumes intact)',
            },
          ],
        })
        if (p.isCancel(pickedAction)) {
          p.cancel('Cancelled.')
          return 0
        }
        action = /** @type {import('./cliArgs.mjs').CliAction} */ (pickedAction)
      }

      if (action === 'start' || action === 'seed') {
        const chosen = await promptSeedOptions(opts, { showBuildPrompt: action === 'start' })
        if (!chosen) {
          p.cancel('Cancelled.')
          return 0
        }
        seedConfig = chosen
      } else if (action === 'fresh-links') {
        seedConfig = {
          ...seedConfig,
          modules: ['users', 'orgs', 'reviews', 'handoff', 'director'],
          freshReviews: true,
        }
      } else if (action === 'reset') {
        const confirmReset = await p.confirm({
          message:
            'Wipe local Docker Postgres & Redis volumes (`docker compose down -v`) and re-seed fresh data?',
          initialValue: false,
        })
        if (p.isCancel(confirmReset) || !confirmReset) {
          p.cancel('Reset cancelled — local data untouched.')
          return 0
        }
        const chosen = await promptSeedOptions(opts, { showBuildPrompt: true })
        if (!chosen) {
          p.cancel('Cancelled.')
          return 0
        }
        seedConfig = { ...chosen, freshReviews: true }
      } else if (action === 'stop') {
        const confirmStop = await p.confirm({
          message: 'Stop local Docker Compose containers (`docker compose down`)?',
          initialValue: true,
        })
        if (p.isCancel(confirmStop) || !confirmStop) {
          p.cancel('Cancelled.')
          return 0
        }
      }
    } else {
      if (!opts.json) {
        p.intro(`Dante Cloud — Local Dev CLI (${action})`)
      }
      if (action === 'fresh-links') {
        seedConfig = {
          ...seedConfig,
          modules: ['users', 'orgs', 'reviews', 'handoff', 'director'],
          freshReviews: true,
        }
      }
    }

    spinner = !opts.json ? p.spinner() : null

    // Always enforce loopback syntax & DNS safety before ANY action (start/status/seed/reset)
    const safeOrigins = assertAllOriginsSafe({
      webOrigin: seedConfig.webOrigin,
      authOrigin: seedConfig.authOrigin,
      apiOrigin: seedConfig.apiOrigin,
    })
    if (!seedConfig.dryRun && action !== 'stop') {
      await Promise.all([
        assertOriginResolvesToLoopback(safeOrigins.webOrigin),
        assertOriginResolvesToLoopback(safeOrigins.authOrigin),
        assertOriginResolvesToLoopback(safeOrigins.apiOrigin),
      ])
    }

    // --- Action: status ---
    if (action === 'status') {
      startSpinner('Inspecting local Docker services and readiness endpoints...')
      const client = new DanteSeedClient(safeOrigins)
      const [docker, health] = await Promise.all([inspectDockerStack(), client.checkHealth()])
      stopSpinner('Local stack status collected')

      const payload = { action: 'status', origins: safeOrigins, docker, health }
      if (opts.json) {
        console.log(JSON.stringify(payload, null, 2))
        return 0
      }
      p.note(formatStackStatusNote(payload), 'Dante Cloud Local Stack Status')
      p.outro('Done.')
      return 0
    }

    // --- Action: stop ---
    if (action === 'stop') {
      startSpinner('Stopping local Docker Compose stack...')
      await stopDockerBackendStack({ volumes: false })
      stopSpinner('Docker Compose services stopped (volumes preserved)')

      if (opts.json) {
        console.log(JSON.stringify({ ok: true, action: 'stop' }, null, 2))
        return 0
      }
      p.outro('Local Docker Compose stack stopped cleanly (any background Vite server stays running).')
      return 0
    }

    // --- Action: reset (wipe volumes + start fresh) ---
    if (action === 'reset') {
      if (seedConfig.dryRun) {
        const preview = { action: 'reset', dryRun: true, origins: safeOrigins }
        if (opts.json) console.log(JSON.stringify(preview, null, 2))
        else p.outro('Dry-run: would run `docker compose down -v`, restart stack, and re-seed.')
        return 0
      }
      if (!interactive && !opts.confirmReset) {
        throw new Error(
          'SAFETY BLOCK: non-interactive `--action reset` wipes local Docker Postgres & Redis volumes. Pass `--confirm-reset` explicitly to proceed.',
        )
      }
      startSpinner('Wiping local Docker Postgres & Redis volumes (`docker compose down -v`)...')
      await stopDockerBackendStack({ volumes: true })
      stopSpinner('Local dev volumes wiped')
    }

    // --- Actions that start Docker + Vite before seeding ---
    if ((action === 'start' || action === 'reset') && !seedConfig.dryRun) {
      startSpinner('Starting local Docker Compose backend stack...')
      const stackPorts = await startDockerBackendStack({
        origins: safeOrigins,
        build: seedConfig.build,
        onProgress: (msg) => startSpinner(msg),
      })
      stopSpinner(
        `Backend ready (Postgres:${stackPorts.postgresPort}, Redis:${stackPorts.redisPort}, Auth & Go API OK)`,
      )

      startSpinner(`Ensuring local Vite web server on ${safeOrigins.webOrigin}...`)
      const viteInfo = await ensureLocalViteServer({
        origins: safeOrigins,
        onProgress: (msg) => startSpinner(msg),
      })
      stopSpinner(
        viteInfo.started
          ? `Vite web server started on ${safeOrigins.webOrigin} (log: ${viteInfo.logPath})`
          : `Vite web server already running on ${safeOrigins.webOrigin}`,
      )
    }

    // --- Seed workspace (start / seed / fresh-links / reset) ---
    const report = await runWorkspaceSeed({
      preset: seedConfig.preset,
      modules: seedConfig.modules,
      webOrigin: safeOrigins.webOrigin,
      authOrigin: safeOrigins.authOrigin,
      apiOrigin: safeOrigins.apiOrigin,
      databaseUrl: seedConfig.databaseUrl,
      password: seedConfig.password,
      dryRun: seedConfig.dryRun,
      showSecrets: seedConfig.showSecrets,
      freshReviews: seedConfig.freshReviews,
      onStageStart: (_stage, msg) => startSpinner(msg),
      onStageDone: (_stage, msg) => stopSpinner(msg),
    })

    if (opts.json) {
      console.log(JSON.stringify(report, null, 2))
      return 0
    }

    if (report.dryRun) {
      p.note(JSON.stringify(report.planned, null, 2), 'Dry-Run Seed Plan (No Writes Performed)')
      p.outro('Dry-run complete. Re-run without dry-run to seed your local workspace.')
      return 0
    }

    p.note(formatSeedSummaryNote(report), 'Seeded Local Workspace — Full Reference')
    p.outro(`Open ${report.urls.studioApp} in your browser to start developing!`)
    return 0
  } catch (err) {
    stopSpinner('Failed')
    const message = err instanceof Error ? err.message : String(err)
    if (wantsJsonEarly) {
      console.error(JSON.stringify({ ok: false, error: message }))
    } else {
      p.log.error(message)
      p.outro('Aborted — no remote/production systems were touched.')
    }
    return 1
  }
}
