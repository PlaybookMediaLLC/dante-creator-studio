import type { SVGProps } from 'react'

export { AppleIcon, DanteMark } from '../icons/Icons'

type P = SVGProps<SVGSVGElement>

const mkIcon =
  (d: string, dash?: string) =>
  (p: P) => (
    <svg
      width={16}
      height={16}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth={1.5}
      strokeLinecap="round"
      strokeLinejoin="round"
      strokeDasharray={dash}
      aria-hidden="true"
      {...p}
    >
      <path d={d} />
    </svg>
  )

export const OverviewIcon = mkIcon('M3.2 2h2.6A1.2 1.2 0 0 1 7 3.2v2.6A1.2 1.2 0 0 1 5.8 7H3.2A1.2 1.2 0 0 1 2 5.8V3.2A1.2 1.2 0 0 1 3.2 2Zm7 0h2.6A1.2 1.2 0 0 1 14 3.2v2.6A1.2 1.2 0 0 1 12.8 7h-2.6A1.2 1.2 0 0 1 9 5.8V3.2A1.2 1.2 0 0 1 10.2 2Zm-7 7h2.6A1.2 1.2 0 0 1 7 10.2v2.6A1.2 1.2 0 0 1 5.8 14H3.2A1.2 1.2 0 0 1 2 12.8v-2.6A1.2 1.2 0 0 1 3.2 9Zm7 0h2.6A1.2 1.2 0 0 1 14 10.2v2.6A1.2 1.2 0 0 1 12.8 14h-2.6A1.2 1.2 0 0 1 9 12.8v-2.6A1.2 1.2 0 0 1 10.2 9Z')
export const ScriptsIcon = mkIcon('M4 2.25h5.5L13 5.75v8a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-10.5a1 1 0 0 1 1-1Zm5.25.25V6h3.5M5.5 8.75h5M5.5 11.25h3.5')
export const OrgIcon = mkIcon('M2.5 13.75v-10a1 1 0 0 1 1-1h5a1 1 0 0 1 1 1v10m0-7h3a1 1 0 0 1 1 1v6m-12 0h13M5 5.25h1.5M5 7.75h1.5M5 10.25h1.5')
export const ShieldLockIcon = mkIcon('M8 1.75 13.25 3.8v3.7c0 3.2-2.2 5.45-5.25 6.45-3.05-1-5.25-3.25-5.25-6.45V3.8L8 1.75ZM5.8 8.1l1.5 1.5 3-3.1')
export const BillingIcon = mkIcon('M3.25 3.25h9.5a1.5 1.5 0 0 1 1.5 1.5v6.5a1.5 1.5 0 0 1-1.5 1.5h-9.5a1.5 1.5 0 0 1-1.5-1.5v-6.5a1.5 1.5 0 0 1 1.5-1.5Zm-1.5 3.25h12.5M4.5 9.75h2.5')
export const SettingsIcon = mkIcon('M6.8 2H9.2L9.5 3.8L10.8 4.6L12.6 4L13.8 6L12.4 7.2V8.8L13.8 10L12.6 12L10.8 11.4L9.5 12.2L9.2 14H6.8L6.5 12.2L5.2 11.4L3.4 12L2.2 10L3.6 8.8V7.2L2.2 6L3.4 4L5.2 4.6L6.5 3.8ZM10 8a2 2 0 1 1-4 0 2 2 0 0 1 4 0Z')
export const SidebarToggleIcon = mkIcon('M3.8 2.5h8.4A1.8 1.8 0 0 1 14 4.3v7.4a1.8 1.8 0 0 1-1.8 1.8H3.8A1.8 1.8 0 0 1 2 11.7V4.3a1.8 1.8 0 0 1 1.8-1.8ZM6 2.5v11')
export const PanelLeftIcon = SidebarToggleIcon
export const MenuIcon = mkIcon('M2.5 4.5h11M2.5 8h11M2.5 11.5h11')
export const CloseIcon = mkIcon('m4 4 8 8M12 4l-8 8')
export const PlusIcon = mkIcon('M8 3.25v9.5M3.25 8h9.5')
export const ExternalIcon = mkIcon('M6.5 3.5h-3a1 1 0 0 0-1 1v8a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1v-3m-3-7h4v4m0-4L7 9')
export const ExternalLinkIcon = ExternalIcon
export const SignOutIcon = mkIcon('M6 2.5H3.5a1 1 0 0 0-1 1v9a1 1 0 0 0 1 1H6M10.5 11 13.5 8l-3-3M6 8h7.25')
export const CheckIcon = mkIcon('m3.5 8.5 3 3 6-6.5')
export const CopyIcon = mkIcon('M6.7 5.5h5.6a1.2 1.2 0 0 1 1.2 1.2v5.6a1.2 1.2 0 0 1-1.2 1.2H6.7a1.2 1.2 0 0 1-1.2-1.2V6.7a1.2 1.2 0 0 1 1.2-1.2Zm3.8 0V3.75a1.25 1.25 0 0 0-1.25-1.25h-5.5A1.25 1.25 0 0 0 2.5 3.75v5.5a1.25 1.25 0 0 0 1.25 1.25H5.5')
export const KeyIcon = mkIcon('M8.75 8a3 3 0 1 1-6 0 3 3 0 0 1 6 0Zm0 0h5.5M12 8v2.25M14 8v1.75')
export const DeviceIcon = mkIcon('M3.2 3h9.6A1.2 1.2 0 0 1 14 4.2v5.6a1.2 1.2 0 0 1-1.2 1.2H3.2A1.2 1.2 0 0 1 2 9.8V4.2A1.2 1.2 0 0 1 3.2 3Zm2.3 10.25h5M8 11v2.25')
export const UsersIcon = mkIcon('M8.25 5.5a2.25 2.25 0 1 1-4.5 0 2.25 2.25 0 0 1 4.5 0ZM2 13a4 4 0 0 1 8 0m3-6.75a1.75 1.75 0 1 1-3.5 0 1.75 1.75 0 0 1 3.5 0ZM11 9.75a3 3 0 0 1 3 3.25')
export const DirectorIcon = mkIcon('M3.15 4h5.95a1.4 1.4 0 0 1 1.4 1.4v5.2a1.4 1.4 0 0 1-1.4 1.4H3.15a1.4 1.4 0 0 1-1.4-1.4V5.4A1.4 1.4 0 0 1 3.15 4Zm7.35 2.8 3.75-2v6.4l-3.75-2')
export const PackageIcon = mkIcon('M8 1.75 13.5 4.8v6.4L8 14.25 2.5 11.2V4.8L8 1.75ZM2.5 4.8 8 7.85l5.5-3.05M8 7.85v6.4')
export const PasskeyIcon = mkIcon('M8.25 5a2.25 2.25 0 1 1-4.5 0 2.25 2.25 0 0 1 4.5 0Zm-6 7.75A3.75 3.75 0 0 1 9 10.5m4.25-1a1.75 1.75 0 1 1-3.5 0 1.75 1.75 0 0 1 3.5 0Zm-1.75 1.75v3m0-1H13')
export const ChevronRightIcon = mkIcon('m6 4 4 4-4 4')
export const ChevronDownIcon = mkIcon('m4 6 4 4 4-4')
export const ArrowLeftIcon = mkIcon('M12.5 8h-9M7.5 3.5 3 8l4.5 4.5')
export const ChevronsUpDownIcon = mkIcon('m5.25 6.25 2.75-2.75 2.75 2.75M5.25 9.75 8 12.5l2.75-2.75')
export const ComposeIcon = mkIcon('M9.5 2.5H4A1.5 1.5 0 0 0 2.5 4v8A1.5 1.5 0 0 0 4 13.5h8a1.5 1.5 0 0 0 1.5-1.5V6.5m-1.75-4.25a1.25 1.25 0 0 1 1.77 1.77L8 9.54 5.75 10l.46-2.25 5.54-5.5Z')
export const DashedCircleIcon = mkIcon('M13.75 8a5.75 5.75 0 1 1-11.5 0 5.75 5.75 0 0 1 11.5 0Z', '2.3 2.3')
export const SearchIcon = mkIcon('M11.25 7.25a4 4 0 1 1-8 0 4 4 0 0 1 8 0Zm-.8 3.2L13.75 13.75')
export const TrashIcon = mkIcon('M3 4.5h10M6 4.5V3.25A.75.75 0 0 1 6.75 2.5h2.5a.75.75 0 0 1 .75.75V4.5m1.75 0-.55 8a1 1 0 0 1-1 .95H5.8a1 1 0 0 1-1-.95l-.55-8M6.75 7.25v3.5M9.25 7.25v3.5')
export const DownloadIcon = mkIcon('M8 2.5v7.5M5.25 7.25 8 10l2.75-2.75M3 13h10')
export const ClockIcon = mkIcon('M13.75 8a5.75 5.75 0 1 1-11.5 0 5.75 5.75 0 0 1 11.5 0ZM8 5v3.25l2.25 1.25')
export const SlidersIcon = mkIcon('M2.5 4.5h3m3 0h5m-11 3.5h7m3 0h1m-11 3.5h2m3 0h6M7 3v3m4.5 0.5v3M6 10v3')
export const SparklesIcon = mkIcon('M8 2 9.4 6.6 14 8l-4.6 1.4L8 14l-1.4-4.6L2 8l4.6-1.4L8 2Z')

export const MoreHorizontalIcon = (p: P) => (
  <svg width={16} height={16} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true" {...p}>
    <circle cx="3.5" cy="8" r="1.15" />
    <circle cx="8" cy="8" r="1.15" />
    <circle cx="12.5" cy="8" r="1.15" />
  </svg>
)

export const GoogleIcon = (p: P) => (
  <svg width={16} height={16} viewBox="0 0 18 18" aria-hidden="true" {...p}>
    <path fill="#4285F4" d="M17.64 9.2c0-.64-.06-1.25-.16-1.84H9v3.48h4.84a4.14 4.14 0 0 1-1.8 2.72v2.26h2.92c1.7-1.57 2.68-3.88 2.68-6.62Z" />
    <path fill="#34A853" d="M9 18c2.43 0 4.47-.8 5.96-2.18l-2.92-2.26c-.8.54-1.83.86-3.04.86-2.34 0-4.32-1.58-5.03-3.7H.96v2.33A9 9 0 0 0 9 18Z" />
    <path fill="#FBBC05" d="M3.97 10.72a5.4 5.4 0 0 1 0-3.44V4.95H.96a9 9 0 0 0 0 8.1l3.01-2.33Z" />
    <path fill="#EA4335" d="M9 3.58c1.32 0 2.51.45 3.44 1.35l2.58-2.58C13.46.89 11.43 0 9 0A9 9 0 0 0 .96 4.95l3.01 2.33C4.68 5.16 6.66 3.58 9 3.58Z" />
  </svg>
)

export const GitHubIcon = (p: P) => (
  <svg width={16} height={16} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true" {...p}>
    <path d="M8 1.25a6.75 6.75 0 0 0-2.13 13.15c.34.06.46-.15.46-.33v-1.17c-1.88.41-2.28-.91-2.28-.91-.31-.78-.75-.99-.75-.99-.62-.42.05-.41.05-.41.68.05 1.04.7 1.04.7.6 1.04 1.59.74 1.98.56.06-.44.24-.74.43-.91-1.5-.17-3.08-.75-3.08-3.35 0-.74.26-1.34.7-1.82-.07-.17-.3-.86.07-1.8 0 0 .57-.18 1.86.7a6.45 6.45 0 0 1 3.38 0c1.29-.88 1.86-.7 1.86-.7.37.94.14 1.63.07 1.8.44.48.7 1.08.7 1.82 0 2.6-1.58 3.18-3.09 3.34.24.21.46.62.46 1.26v1.87c0 .18.12.39.46.33A6.75 6.75 0 0 0 8 1.25Z" />
  </svg>
)
