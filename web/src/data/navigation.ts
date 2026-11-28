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
  { label: 'Compare', to: '/', hash: 'compare' },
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
      { label: 'Free Editions', to: '/', hash: 'pricing' },
      { label: 'iPhone & iPad', to: '/ios' },
      { label: 'Release Notes', to: '/changelog' },
      { label: 'FAQ', to: '/', hash: 'faq' },
    ],
  },
  {
    heading: 'Compare',
    links: [
      { label: 'Dante vs Elgato Camera Hub', to: '/compare/elgato' },
      { label: 'Dante vs Teleprompter.com', to: '/compare/teleprompter-com' },
      { label: 'Dante vs PromptSmart Pro', to: '/compare/promptsmart' },
    ],
  },
  {
    heading: 'Works with',
    links: [
      { label: 'MacBook Notch & Floating', to: '/', hash: 'features' },
      { label: 'Final Cut Pro (.FCPXML)', to: '/docs', hash: 'exports' },
      { label: 'DaVinci Resolve (.EDL)', to: '/docs', hash: 'exports' },
      { label: 'OBS Studio WebSocket v5', to: '/docs', hash: 'lan-remote' },
      { label: 'Elgato Prompter & Glass Rigs', to: '/compare/elgato' },
    ],
  },
  {
    heading: 'Setup Guides',
    links: [
      { label: 'Creator Guide', to: '/docs' },
      { label: 'Offline Local AI Models', to: '/docs', hash: 'local-ai' },
      { label: 'LAN Remote & Director Mode', to: '/docs', hash: 'lan-remote' },
      { label: 'Troubleshooting', to: '/support' },
    ],
  },
  {
    heading: 'Resources',
    links: [
      {
        label: 'GitHub Releases',
        to: 'https://github.com/PlaybookMediaLLC/textream/releases',
        external: true,
      },
      {
        label: 'Strategic Deep Wiki',
        to: 'https://github.com/PlaybookMediaLLC/textream/wiki',
        external: true,
      },
      {
        label: 'Source Repository',
        to: 'https://github.com/PlaybookMediaLLC/textream',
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
        to: 'https://github.com/PlaybookMediaLLC/textream/blob/master/SECURITY.md',
        external: true,
      },
      {
        label: 'MIT License',
        to: 'https://github.com/PlaybookMediaLLC/textream/blob/master/LICENSE',
        external: true,
      },
    ],
  },
]
