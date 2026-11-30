import { fileURLToPath } from 'node:url'
import { defineConfig } from 'vitest/config'
import { searchForWorkspaceRoot } from 'vite'
import react from '@vitejs/plugin-react'

// src/data/changelog.ts imports ../CHANGELOG.md?raw and a drift test reads
// Textream/Shared/*.swift, both outside web/. Vitest's module runner rejects
// single-file allow entries for ?raw ids, so allow the repository root here
// (tests only — no network-facing server uses this config).
const repoRoot = fileURLToPath(new URL('..', import.meta.url))

export default defineConfig({
  plugins: [react()],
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
