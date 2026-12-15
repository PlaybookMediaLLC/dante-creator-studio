import { fileURLToPath } from 'node:url'
import { defineConfig, searchForWorkspaceRoot } from 'vite'
import tailwindcss from '@tailwindcss/vite'
import { cloudflare } from '@cloudflare/vite-plugin'
import { tanstackStart } from '@tanstack/react-start/plugin/vite'
import react from '@vitejs/plugin-react'

// The changelog page imports ../CHANGELOG.md?raw (outside web/), so the dev
// server must be allowed to read that single file.
const repoChangelog = fileURLToPath(new URL('../CHANGELOG.md', import.meta.url))
const srcDir = fileURLToPath(new URL('./src', import.meta.url))

export default defineConfig({
  resolve: {
    alias: {
      '@': srcDir,
    },
  },
  build: {
    cssTarget: ['chrome123', 'safari17.5', 'firefox120'],
  },
  environments: {
    ssr: {
      build: {
        minify: true,
        sourcemap: 'hidden',
      },
    },
  },
  server: {
    fs: {
      allow: [searchForWorkspaceRoot(process.cwd()), repoChangelog],
    },
  },
  plugins: [
    tailwindcss(),
    cloudflare({ viteEnvironment: { name: 'ssr' } }),
    tanstackStart(),
    react(),
  ],
})
