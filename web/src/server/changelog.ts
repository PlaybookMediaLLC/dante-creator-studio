import { createServerFn } from '@tanstack/react-start'
import {
  CHANGELOG_RELEASES,
  type ChangelogSection,
  formatReleaseDate,
  releaseAnchor,
} from '../data/changelog'

export interface RenderedChangelogRelease {
  version: string
  isoDate: string
  formattedDate: string
  anchor: string
  sections: ChangelogSection[]
}

export const getChangelogReleases = createServerFn({ method: 'GET' }).handler(
  async (): Promise<RenderedChangelogRelease[]> =>
    CHANGELOG_RELEASES.map((rel) => ({
      version: rel.version,
      isoDate: rel.isoDate,
      formattedDate: formatReleaseDate(rel.isoDate),
      anchor: releaseAnchor(rel.version),
      sections: rel.sections,
    })),
)
