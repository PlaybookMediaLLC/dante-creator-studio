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
          `      id=${r.id} (existing — one-time token not re-issued; run with --fresh-reviews for new links)`,
        )
      }
    }
    if (hasMissingToken) {
      lines.push('  Tip: Run `npm run dev:seed -- --yes --fresh-reviews` to mint fresh clickable review URLs.')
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
      freshReviews: opts.freshReviews,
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

    p.note(formatSeedSummaryNote(report), 'Seeded Local Workspace — Full Reference')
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
