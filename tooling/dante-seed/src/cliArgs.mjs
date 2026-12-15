// SPDX-License-Identifier: Apache-2.0
// Deterministic CLI argument parser for @dante/dev-seed-cli.

export const DEFAULT_WEB_ORIGIN = 'http://127.0.0.1:4173'
export const DEFAULT_AUTH_ORIGIN = 'http://127.0.0.1:9899'
export const DEFAULT_API_ORIGIN = 'http://127.0.0.1:9898'
export const DEFAULT_DEV_PASSWORD = 'DanteDevStudio!2026'

export const VALID_PRESETS = /** @type {const} */ (['full', 'agency', 'solo'])

export const VALID_ACTIONS = /** @type {const} */ ([
  'express',
  'start',
  'seed',
  'links',
  'open',
  'fresh-links',
  'status',
  'doctor',
  'logs',
  'test',
  'reset',
  'stop',
])

export const ALL_MODULES = /** @type {const} */ ([
  'users',
  'orgs',
  'teams',
  'brandKits',
  'scripts',
  'reviews',
  'handoff',
  'apiKey',
  'director',
])

/**
 * @typedef {'full' | 'agency' | 'solo'} SeedPreset
 * @typedef {typeof VALID_ACTIONS[number]} CliAction
 * @typedef {typeof ALL_MODULES[number]} SeedModule
 * @typedef {{
 *   action: CliAction | null
 *   yes: boolean
 *   build: boolean
 *   openBrowser: boolean
 *   confirmReset: boolean
 *   service: string | null
 *   suite: string | null
 *   preset: SeedPreset
 *   modules: SeedModule[]
 *   webOrigin: string
 *   authOrigin: string
 *   apiOrigin: string
 *   databaseUrl: string | null
 *   password: string
 *   dryRun: boolean
 *   json: boolean
 *   help: boolean
 *   showSecrets: boolean
 *   freshReviews: boolean
 * }} CliOptions
 */

/**
 * Returns the default module list enabled for a given preset.
 * @param {SeedPreset} preset
 * @returns {SeedModule[]}
 */
export function modulesForPreset(preset) {
  switch (preset) {
    case 'solo':
      return ['users', 'orgs', 'brandKits', 'scripts', 'reviews', 'handoff']
    case 'agency':
      return ['users', 'orgs', 'teams', 'brandKits', 'scripts', 'reviews', 'handoff', 'director']
    case 'full':
    default:
      return [...ALL_MODULES]
  }
}

/**
 * Parses argv (without node & script path) into validated CliOptions.
 * Defaults to showing full local dev links/accounts/PINs in human terminal output
 * (safe because all origins are strictly loopback-only) and redacting in `--json`
 * mode unless `--show-secrets` is passed. Pass `--redact-secrets` to mask in terminal too.
 *
 * @param {string[]} argv
 * @param {NodeJS.ProcessEnv} [env]
 * @returns {CliOptions}
 */
export function parseCliArgs(argv, env = process.env) {
  /** @type {CliOptions} */
  const opts = {
    action: null,
    yes: false,
    build: false,
    openBrowser: false,
    confirmReset: false,
    service: null,
    suite: null,
    preset: 'full',
    modules: [...ALL_MODULES],
    webOrigin: env.DANTE_SEED_WEB_ORIGIN || DEFAULT_WEB_ORIGIN,
    authOrigin: env.DANTE_SEED_AUTH_ORIGIN || DEFAULT_AUTH_ORIGIN,
    apiOrigin: env.DANTE_SEED_API_ORIGIN || DEFAULT_API_ORIGIN,
    databaseUrl: env.DANTE_SEED_DATABASE_URL || null,
    password: env.DANTE_SEED_PASSWORD ?? DEFAULT_DEV_PASSWORD,
    dryRun: false,
    json: false,
    help: false,
    showSecrets: true,
    freshReviews: false,
  }

  let explicitModules = false
  let explicitShowSecrets = false
  let explicitRedactSecrets = false

  /**
   * @param {number} i
   * @param {string} flag
   * @param {{ allowLeadingDash?: boolean }} [cfg]
   * @returns {string}
   */
  const requireValue = (i, flag, cfg = {}) => {
    const val = argv[i + 1]
    if (val === undefined || (!cfg.allowLeadingDash && val.startsWith('-'))) {
      throw new Error(`Flag ${flag} requires a value.`)
    }
    return val
  }

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--') continue
    if (arg === '-h' || arg === '--help') {
      opts.help = true
    } else if (arg === '-y' || arg === '--yes' || arg === '--non-interactive') {
      opts.yes = true
    } else if (arg === '--build') {
      opts.build = true
    } else if (arg === '--open') {
      opts.openBrowser = true
    } else if (arg === '--confirm-reset') {
      opts.confirmReset = true
    } else if (arg === '--dry-run') {
      opts.dryRun = true
    } else if (arg === '--json') {
      opts.json = true
      opts.yes = true
    } else if (arg === '--show-secrets') {
      explicitShowSecrets = true
      explicitRedactSecrets = false
    } else if (arg === '--redact-secrets') {
      explicitRedactSecrets = true
      explicitShowSecrets = false
    } else if (arg === '--fresh-reviews') {
      opts.freshReviews = true
    } else if (arg === '--action' || arg.startsWith('--action=')) {
      const val = arg.includes('=') ? arg.slice(arg.indexOf('=') + 1) : requireValue(i, '--action')
      if (!arg.includes('=')) i += 1
      if (!VALID_ACTIONS.includes(/** @type {CliAction} */ (val))) {
        throw new Error(`Invalid --action "${val}". Expected one of: ${VALID_ACTIONS.join(', ')}.`)
      }
      opts.action = /** @type {CliAction} */ (val)
    } else if (arg === '--service' || arg.startsWith('--service=')) {
      const val = arg.includes('=') ? arg.slice(arg.indexOf('=') + 1) : requireValue(i, '--service')
      if (!arg.includes('=')) i += 1
      opts.service = val
    } else if (arg === '--suite' || arg.startsWith('--suite=')) {
      const val = arg.includes('=') ? arg.slice(arg.indexOf('=') + 1) : requireValue(i, '--suite')
      if (!arg.includes('=')) i += 1
      opts.suite = val
    } else if (arg === '--preset' || arg.startsWith('--preset=')) {
      const val = arg.includes('=') ? arg.slice(arg.indexOf('=') + 1) : requireValue(i, '--preset')
      if (!arg.includes('=')) i += 1
      if (!VALID_PRESETS.includes(/** @type {SeedPreset} */ (val))) {
        throw new Error(`Invalid --preset "${val}". Expected one of: ${VALID_PRESETS.join(', ')}.`)
      }
      opts.preset = /** @type {SeedPreset} */ (val)
      if (!explicitModules) {
        opts.modules = modulesForPreset(opts.preset)
      }
    } else if (arg === '--modules' || arg.startsWith('--modules=')) {
      const val = arg.includes('=') ? arg.slice(arg.indexOf('=') + 1) : requireValue(i, '--modules')
      if (!arg.includes('=')) i += 1
      const requested = val
        .split(',')
        .map((m) => m.trim())
        .filter(Boolean)
      if (requested.length === 0) {
        throw new Error('--modules must specify at least one module.')
      }
      for (const mod of requested) {
        if (!ALL_MODULES.includes(/** @type {SeedModule} */ (mod))) {
          throw new Error(`Unknown module "${mod}". Valid modules: ${ALL_MODULES.join(', ')}.`)
        }
      }
      // Users + orgs are foundational whenever any org-scoped resource is selected
      const merged = new Set(requested)
      merged.add('users')
      merged.add('orgs')
      opts.modules = ALL_MODULES.filter((m) => merged.has(m))
      explicitModules = true
    } else if (arg === '--web-origin' || arg.startsWith('--web-origin=')) {
      const val = arg.includes('=')
        ? arg.slice(arg.indexOf('=') + 1)
        : requireValue(i, '--web-origin')
      if (!arg.includes('=')) i += 1
      opts.webOrigin = val
    } else if (arg === '--auth-origin' || arg.startsWith('--auth-origin=')) {
      const val = arg.includes('=')
        ? arg.slice(arg.indexOf('=') + 1)
        : requireValue(i, '--auth-origin')
      if (!arg.includes('=')) i += 1
      opts.authOrigin = val
    } else if (arg === '--api-origin' || arg.startsWith('--api-origin=')) {
      const val = arg.includes('=')
        ? arg.slice(arg.indexOf('=') + 1)
        : requireValue(i, '--api-origin')
      if (!arg.includes('=')) i += 1
      opts.apiOrigin = val
    } else if (arg === '--database-url' || arg.startsWith('--database-url=')) {
      const val = arg.includes('=')
        ? arg.slice(arg.indexOf('=') + 1)
        : requireValue(i, '--database-url')
      if (!arg.includes('=')) i += 1
      opts.databaseUrl = val
    } else if (arg === '--password' || arg.startsWith('--password=')) {
      const val = arg.includes('=')
        ? arg.slice(arg.indexOf('=') + 1)
        : requireValue(i, '--password', { allowLeadingDash: true })
      if (!arg.includes('=')) i += 1
      opts.password = val
    } else {
      throw new Error(`Unknown flag "${arg}". Run with --help for usage.`)
    }
  }

  if (explicitRedactSecrets) {
    opts.showSecrets = false
  } else if (explicitShowSecrets) {
    opts.showSecrets = true
  } else {
    // Human local terminal gets full clickable URLs/credentials by default;
    // machine `--json` output stays redacted by default unless `--show-secrets` is passed.
    opts.showSecrets = !opts.json
  }

  if (!opts.help && opts.password.length < 12) {
    throw new Error(
      'Dev password (--password or DANTE_SEED_PASSWORD) must be at least 12 characters to satisfy Better Auth policy.',
    )
  }

  return opts
}

export function formatHelpText() {
  return `
Dante Cloud — Unified Local Dev Control Center (@dante/dev-seed-cli)

Single Command Quickstart:
  npm run dev                              # Interactive Clack Control Center (1-click Express Start & all tools)
  npm run dev -- --yes --action express    # 1-command non-interactive: start Docker + Vite + seed Full Studio
  npm run dev -- --yes --action doctor     # Check Node, Docker, Go, ports, dependencies & /readyz
  npm -s run dev -- --json --action status # Pure machine-readable JSON output (no npm banner)

Options:
  --action <name>           One of: ${VALID_ACTIONS.join(', ')} (interactive menu when omitted)
  --open                    Open Studio Console in default browser after starting/seeding
  --build                   Rebuild Docker images when starting/resetting stack
  --confirm-reset           Required for non-interactive \`--action reset\` (wipes Docker volumes)
  --service <name>          Service for \`--action logs\`: dante-auth, dante-api, postgres, redis, vite, all
  --suite <name>            Suite for \`--action test\`: seed-cli, web-unit, go-backend, guardrails-fast
  -y, --yes                 Run non-interactively using defaults or provided flags
  --preset <name>           Seed profile: full (default), agency, or solo
  --modules <csv>           Comma-separated modules: ${ALL_MODULES.join(',')}
  --web-origin <url>        Local Vite app origin (default: ${DEFAULT_WEB_ORIGIN})
  --auth-origin <url>       Local dante-auth origin (default: ${DEFAULT_AUTH_ORIGIN})
  --api-origin <url>        Local Go dante-api origin (default: ${DEFAULT_API_ORIGIN})
  --database-url <url>      Optional loopback Postgres URL for @studio.local email verification
  --password <str>          Local dev password (min 12 chars; prefer DANTE_SEED_PASSWORD env var)
  --fresh-reviews           Mint fresh clickable /review/<token> links even if reviews already exist
  --dry-run                 Validate safety + show planned seed actions without writing
  --json                    Output machine-readable JSON report (implies --yes; redacts secrets unless --show-secrets)
  --show-secrets            Print full dev password, API key, room PIN & capability URLs (default in terminal)
  --redact-secrets          Mask dev password, API key, room PIN & capability tokens in output
  -h, --help                Show this help message

Environment Variables:
  DANTE_SEED_PASSWORD       Preferred way to override the local dev user password
  DANTE_SEED_WEB_ORIGIN     Default --web-origin
  DANTE_SEED_AUTH_ORIGIN    Default --auth-origin
  DANTE_SEED_API_ORIGIN     Default --api-origin
  DANTE_SEED_DATABASE_URL   Optional loopback Postgres URL

Safety:
  Refuses to execute against any non-loopback host or DNS target (never touches *.usedante.app).
`.trim()
}
