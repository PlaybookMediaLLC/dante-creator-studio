export interface NavLinkItem {
  label: string
  to: string
  hash?: string
  external?: boolean
}

export const HEADER_LINKS: NavLinkItem[] = [
  { label: 'Features', to: '/', hash: 'features' },
  { label: 'iPhone & iPad', to: '/ios' },
  { label: 'Creator Guide', to: '/docs' },
  { label: 'Pricing', to: '/', hash: 'pricing' },
  { label: 'FAQ', to: '/', hash: 'faq' },
]

export interface FooterColumn {
  heading: string
  links: NavLinkItem[]
}

export const FOOTER_COLUMNS: FooterColumn[] = [
  {
    heading: 'Product',
    links: [
      { label: 'Features', to: '/', hash: 'features' },
      { label: 'Pricing & Availability', to: '/', hash: 'pricing' },
      { label: 'iPhone & iPad', to: '/ios' },
      { label: 'Release Notes', to: '/changelog' },
      { label: 'FAQ', to: '/', hash: 'faq' },
    ],
  },
  {
    heading: 'Works with',
    links: [
      { label: 'MacBook Notch & Floating', to: '/', hash: 'features' },
      { label: 'Final Cut Pro (.fcpxml)', to: '/docs', hash: 'exports' },
      { label: 'DaVinci Resolve (.edl)', to: '/docs', hash: 'exports' },
      { label: 'Premiere Pro (.csv)', to: '/docs', hash: 'exports' },
      { label: 'OBS Studio WebSocket v5', to: '/docs', hash: 'obs' },
      { label: 'Elgato Prompter & Glass Rigs', to: '/docs', hash: 'external-display' },
    ],
  },
  {
    heading: 'Setup Guides',
    links: [
      { label: 'Creator Guide', to: '/docs' },
      { label: 'Offline Local AI Models', to: '/docs', hash: 'local-ai' },
      { label: 'Browser Monitor & Director Console', to: '/docs', hash: 'lan-remote' },
      { label: 'Troubleshooting', to: '/support' },
    ],
  },
  {
    heading: 'Resources',
    links: [
      {
        label: 'GitHub Releases',
        to: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/releases',
        external: true,
      },
      {
        label: 'Strategic Deep Wiki',
        to: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/wiki',
        external: true,
      },
      {
        label: 'Source Repository',
        to: 'https://github.com/PlaybookMediaLLC/dante-creator-studio',
        external: true,
      },
      { label: 'LLM Summary (llms.txt)', to: '/llms.txt', external: true },
    ],
  },
  {
    heading: 'Company & Legal',
    links: [
      { label: 'Support', to: '/support' },
      { label: 'Privacy Policy', to: '/privacy' },
      {
        label: 'Security Policy',
        to: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/blob/master/SECURITY.md',
        external: true,
      },
      {
        label: 'MIT License',
        to: 'https://github.com/PlaybookMediaLLC/dante-creator-studio/blob/master/LICENSE',
        external: true,
      },
    ],
  },
]
