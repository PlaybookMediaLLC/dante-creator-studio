// SPDX-License-Identifier: Apache-2.0
// Interactive @clack/prompts UI + non-interactive runner for @dante/dev-seed-cli.

import * as p from '@clack/prompts'
import {
  ALL_MODULES,
  formatHelpText,
  modulesForPreset,
  parseCliArgs,
} from './cliArgs.mjs'
import { validateLoopbackOrigin } from './safety.mjs'
import { runWorkspaceSeed } from './seeder.mjs'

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
 * Formats a concise human-readable cheat-sheet summary for Clack's `note()`.
 * Strictly respects redaction produced by `runWorkspaceSeed()`.
 * @param {any} report
 */
export function formatSeedSummaryNote(report) {
  const lines = [
    `Web App Console:   ${report.urls.studioApp}`,
    `Scripts Studio:    ${report.urls.scriptsStudio}`,
    `Org & Teams:       ${report.urls.orgConsole}`,
    `Security & NDA:    ${report.urls.securityNda}`,
    `Billing Console:   ${report.urls.billing}`,
    '',
    `Dev Accounts (password: ${report.credentials.devPasswordDisplay}):`,
    ...report.credentials.users.map(
      (u) => `  • ${u.email} (${u.role}${u.created ? ', new' : ', existing'})`,
    ),
    '',
    `Organizations:`,
    ...report.orgs.map(
      (o) =>
        `  • ${o.name} [${o.slug}] — ${o.teams.length} team(s), ${o.brandKits.length} brand kit(s)`,
    ),
  ]

  if (report.urls.reviews.length > 0) {
    lines.push('', 'Client Approval Links:')
    for (const r of report.urls.reviews) {
      lines.push(`  • [${r.locked ? 'SHA-256 LOCKED' : 'OPEN REVIEW'}] ${r.url}`)
    }
  } else if (report.reviews.length > 0) {
    lines.push('', 'Client Approval Links: existing reviews preserved (tokens are one-time only).')
  }

  if (report.urls.handoff) {
    lines.push('', `Editor Handoff Pack (23.976fps NLE):`, `  • ${report.urls.handoff}`)
  }

  if (report.director) {
    lines.push(
      '',
      `Live Remote Director Room:`,
      `  • ${report.director.url}  (PIN: ${report.director.pinDisplay})`,
    )
  }

  if (report.apiKey) {
    lines.push(
      '',
      `Org-Scoped Automation API Key (${report.apiKey.scopes.join(', ')}):`,
      `  • ${report.apiKey.keyDisplay}`,
    )
  }

  if (report.secretsRedacted) {
    lines.push(
      '',
      `Note: Sensitive tokens, dev password & PIN are redacted. Re-run with --show-secrets to print raw values.`,
    )
  }

  if (!report.webReachable) {
    lines.push(
      '',
      `Tip: Vite web server is not running yet on ${report.origins.webOrigin}.`,
      `Start it with: npm run web:dev`,
    )
  }

  return lines.join('\n')
}

/**
 * Main CLI entrypoint.
 * @param {string[]} argv
 */
export async function runCli(argv = process.argv.slice(2)) {
  const wantsJsonEarly = argv.includes('--json')
  let spinner = null
  let activeStage = false

  try {
    const opts = parseCliArgs(argv)
    if (opts.help) {
      console.log(formatHelpText())
      return 0
    }

    const interactive = !opts.yes && Boolean(process.stdin.isTTY && process.stdout.isTTY)

    let chosenPreset = opts.preset
    let chosenModules = opts.modules
    let webOrigin = opts.webOrigin
    let authOrigin = opts.authOrigin
    let apiOrigin = opts.apiOrigin
    const dryRun = opts.dryRun

    if (interactive) {
      p.intro('Dante Cloud — Local Workspace Seeder')

      const presetAnswer = await p.select({
        message: 'Which local development workspace preset do you want to seed?',
        initialValue: opts.preset,
        options: [
          {
            value: 'full',
            label: 'Full SaaS Studio (Recommended)',
            hint: '3 users, 2 orgs, teams, brand kits, scripts, reviews, NLE handoff, API key & Director room',
          },
          {
            value: 'agency',
            label: 'Agency Multi-Client',
            hint: '3 users, 2 orgs, teams, brand kits, scripts, reviews, NLE handoff & Director room',
          },
          {
            value: 'solo',
            label: 'Solo Creator',
            hint: '1 owner account, 1 flagship org, brand kits, scripts, reviews & NLE handoff',
          },
        ],
      })
      if (p.isCancel(presetAnswer)) {
        p.cancel('Workspace seed cancelled.')
        return 0
      }
      chosenPreset = /** @type {'full' | 'agency' | 'solo'} */ (presetAnswer)

      const defaultOptional = modulesForPreset(chosenPreset).filter(
        (m) => m !== 'users' && m !== 'orgs',
      )
      const modulesAnswer = await p.multiselect({
        message: 'Select workspace modules to seed (users + orgs are always included):',
        initialValues: defaultOptional,
        required: false,
        options: MODULE_LABELS,
      })
      if (p.isCancel(modulesAnswer)) {
        p.cancel('Workspace seed cancelled.')
        return 0
      }
      const merged = new Set(['users', 'orgs', .../** @type {string[]} */ (modulesAnswer)])
      chosenModules = ALL_MODULES.filter((m) => merged.has(m))

      const customEndpoints = await p.confirm({
        message: `Use default local endpoints? (Web ${webOrigin}, Auth ${authOrigin}, API ${apiOrigin})`,
        initialValue: true,
      })
      if (p.isCancel(customEndpoints)) {
        p.cancel('Workspace seed cancelled.')
        return 0
      }

      if (!customEndpoints) {
        const validateInput = (label) => (value) => {
          const check = validateLoopbackOrigin(value ?? '', label)
          return check.ok ? undefined : check.error
        }

        const webAnswer = await p.text({
          message: 'Local Vite Web App origin (loopback only):',
          initialValue: webOrigin,
          validate: validateInput('Web origin'),
        })
        if (p.isCancel(webAnswer)) {
          p.cancel('Workspace seed cancelled.')
          return 0
        }
        webOrigin = String(webAnswer).trim()

        const authAnswer = await p.text({
          message: 'Local Better Auth (dante-auth) origin (loopback only):',
          initialValue: authOrigin,
          validate: validateInput('Auth origin'),
        })
        if (p.isCancel(authAnswer)) {
          p.cancel('Workspace seed cancelled.')
          return 0
        }
        authOrigin = String(authAnswer).trim()

        const apiAnswer = await p.text({
          message: 'Local Go API (dante-api) origin (loopback only):',
          initialValue: apiOrigin,
          validate: validateInput('Go API origin'),
        })
        if (p.isCancel(apiAnswer)) {
          p.cancel('Workspace seed cancelled.')
          return 0
        }
        apiOrigin = String(apiAnswer).trim()
      }

      const proceed = await p.confirm({
        message: dryRun
          ? 'Preview seed plan in dry-run mode?'
          : `Seed local workspace against ${authOrigin} & ${apiOrigin}?`,
        initialValue: true,
      })
      if (p.isCancel(proceed) || !proceed) {
        p.cancel('Workspace seed cancelled.')
        return 0
      }
    } else if (!opts.json) {
      p.intro('Dante Cloud — Local Workspace Seeder (non-interactive)')
    }

    spinner = !opts.json ? p.spinner() : null

    const report = await runWorkspaceSeed({
      preset: chosenPreset,
      modules: chosenModules,
      webOrigin,
      authOrigin,
      apiOrigin,
      databaseUrl: opts.databaseUrl,
      password: opts.password,
      dryRun,
      showSecrets: opts.showSecrets,
      onStageStart: (_stage, msg) => {
        if (spinner) {
          spinner.start(msg)
          activeStage = true
        }
      },
      onStageDone: (_stage, msg) => {
        if (spinner && activeStage) {
          spinner.stop(msg)
          activeStage = false
        }
      },
    })

    if (opts.json) {
      console.log(JSON.stringify(report, null, 2))
      return 0
    }

    if (report.dryRun) {
      p.note(JSON.stringify(report.planned, null, 2), 'Dry-Run Seed Plan (No Writes Performed)')
      p.outro('Dry-run complete. Re-run without --dry-run to seed your local workspace.')
      return 0
    }

    p.note(formatSeedSummaryNote(report), 'Seeded Local Workspace Ready')
    p.outro(`Open ${report.urls.studioApp} in your browser to start developing!`)
    return 0
  } catch (err) {
    if (spinner && activeStage) {
      spinner.stop('Failed')
    }
    const message = err instanceof Error ? err.message : String(err)
    if (wantsJsonEarly) {
      console.error(JSON.stringify({ ok: false, error: message }))
    } else {
      p.log.error(message)
      p.outro('Seed aborted — no remote/production systems were touched.')
    }
    return 1
  }
}
