/** @type {import('dependency-cruiser').IConfiguration} */
module.exports = {
  forbidden: [
    {
      name: 'no-circular',
      severity: 'error',
      comment: 'Prevent circular dependencies in hand-authored web/src modules.',
      from: { pathNot: '^src/routeTree\\.gen\\.ts$' },
      to: { circular: true, pathNot: '^src/routeTree\\.gen\\.ts$' },
    },
    {
      name: 'arch-003-data-layer-pure',
      severity: 'error',
      comment: 'ADR-003: Pure data layer (src/data) must not import server, routes, or components.',
      from: { path: '^src/data/' },
      to: { path: '^src/(server|routes|components)/' },
    },
    {
      name: 'arch-003-components-no-server',
      severity: 'error',
      comment: 'ADR-003: UI components must not directly import server functions (use route loaders).',
      from: { path: '^src/components/' },
      to: { path: '^src/server/' },
    },
    {
      name: 'arch-003-server-no-ui',
      severity: 'error',
      comment: 'ADR-003: Server functions must not import React UI components or routes.',
      from: { path: '^src/server/' },
      to: { path: '^src/(components|routes)/' },
    },
  ],
  options: {
    doNotFollow: { path: 'node_modules' },
    tsPreCompilationDeps: true,
    tsConfig: { fileName: 'tsconfig.json' },
  },
}
