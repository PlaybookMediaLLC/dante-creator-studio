#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// Zero-dependency bootstrapper so a fresh clone can launch the full interactive
// Clack CLI with a single command (`npm run dev` or `npm run dev:seed`).

import { execFileSync } from 'node:child_process'
import { existsSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const __dirname = dirname(fileURLToPath(import.meta.url))
const pkgRoot = resolve(__dirname, '..')
const clackMarker = resolve(pkgRoot, 'node_modules', '@clack', 'prompts', 'package.json')

if (!existsSync(clackMarker)) {
  process.stderr.write('Installing @dante/dev-seed-cli dependencies (first run)...\n')
  const npmExecPath = process.env.npm_execpath
  const installArgs = ['ci', '--no-audit', '--no-fund', '--silent']
  if (npmExecPath && existsSync(npmExecPath)) {
    execFileSync(process.execPath, [npmExecPath, ...installArgs], {
      cwd: pkgRoot,
      stdio: ['ignore', process.stderr, process.stderr],
    })
  } else {
    execFileSync(process.platform === 'win32' ? 'npm.cmd' : 'npm', installArgs, {
      cwd: pkgRoot,
      stdio: ['ignore', process.stderr, process.stderr],
    })
  }
}

const entryUrl = pathToFileURL(resolve(__dirname, 'dante-seed.mjs')).href
await import(entryUrl)
