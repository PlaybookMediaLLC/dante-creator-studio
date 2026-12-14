import { existsSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { defineConfig } from 'vitest/config'
import { searchForWorkspaceRoot } from 'vite'
import react from '@vitejs/plugin-react'

// src/data/changelog.ts imports ../../../CHANGELOG.md?raw from outside web/.
// Walk up from this config so both direct runs and StrykerJS sandboxes (.stryker-tmp/sandbox-*/)
// resolve the repository root CHANGELOG.md cleanly.
function findRepoRoot(startDir: string): string {
  let current = startDir
  for (let i = 0; i < 6; i += 1) {
    if (existsSync(resolve(current, 'CHANGELOG.md'))) {
      return current
    }
    const parent = dirname(current)
    if (parent === current) break
    current = parent
  }
  return resolve(startDir, '..')
}

const webDir = dirname(fileURLToPath(import.meta.url))
const repoRoot = findRepoRoot(webDir)

export default defineConfig({
  plugins: [react()],
  resolve: {
    alias: {
      '@': resolve(webDir, 'src'),
      '../../../CHANGELOG.md?raw': `${resolve(repoRoot, 'CHANGELOG.md')}?raw`,
    },
  },
  server: {
    fs: {
      allow: [searchForWorkspaceRoot(process.cwd()), repoRoot],
    },
  },
  test: {
    environment: 'jsdom',
    globals: true,
    include: ['tests/**/*.test.{ts,tsx}'],
  },
})
