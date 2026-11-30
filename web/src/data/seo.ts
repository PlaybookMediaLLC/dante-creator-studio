import { SITE } from './site'

export interface BreadcrumbItem {
  name: string
  path: string
}

export function safeJsonLd(schema: unknown): string {
  return JSON.stringify(schema)
    .replace(/</g, '\\u003c')
    .replace(/>/g, '\\u003e')
    .replace(/&/g, '\\u0026')
}

export function buildBreadcrumbSchema(items: BreadcrumbItem[]) {
  return {
    '@context': 'https://schema.org',
    '@type': 'BreadcrumbList',
    itemListElement: items.map((item, idx) => ({
      '@type': 'ListItem',
      position: idx + 1,
      name: item.name,
      item: item.path === '/' ? `${SITE.origin}/` : `${SITE.origin}${item.path}`,
    })),
  }
}

export function breadcrumbScript(items: BreadcrumbItem[]) {
  return {
    type: 'application/ld+json',
    children: safeJsonLd(buildBreadcrumbSchema(items)),
  }
}
