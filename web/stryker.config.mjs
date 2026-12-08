/** @type {import('@stryker-mutator/api/core').PartialStrykerOptions} */
export default {
  packageManager: 'npm',
  testRunner: 'vitest',
  checkers: [],
  mutate: [
    'src/server/urlPolicy.ts',
    'src/server/appcast.ts',
    'src/server/releases.ts',
    'src/data/changelog.ts',
  ],
  reporters: ['progress', 'clear-text', 'json'],
  jsonReporter: {
    fileName: 'reports/mutation/stryker-report.json',
  },
  thresholds: {
    high: 85,
    low: 75,
    break: 70,
  },
  concurrency: 4,
  incremental: true,
  incrementalFile: '.stryker-tmp/incremental.json',
}
