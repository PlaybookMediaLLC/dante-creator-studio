import {
  ArrowLeft,
  Building2,
  Check,
  ChevronDown,
  ChevronRight,
  ChevronsUpDown,
  CircleDashed,
  Clock,
  Copy,
  CreditCard,
  Download,
  ExternalLink,
  FileText,
  KeyRound,
  LayoutGrid,
  LogOut,
  Menu,
  Monitor,
  MoreHorizontal,
  Package,
  PanelLeft,
  Plus,
  Search,
  Settings,
  ShieldCheck,
  SlidersHorizontal,
  Sparkles,
  SquarePen,
  Trash2,
  UserCheck,
  Users,
  Video,
  X,
} from 'lucide-react'
import type { SVGProps } from 'react'

export { AppleIcon, DanteMark } from '../icons/Icons'

type P = SVGProps<SVGSVGElement>
type LucideComp = typeof Plus

const wrap =
  (Icon: LucideComp) =>
  ({ className, ...props }: P) => (
    <Icon size={16} strokeWidth={1.75} aria-hidden="true" className={className} {...props} />
  )

export const OverviewIcon = wrap(LayoutGrid)
export const ScriptsIcon = wrap(FileText)
export const OrgIcon = wrap(Building2)
export const ShieldLockIcon = wrap(ShieldCheck)
export const BillingIcon = wrap(CreditCard)
export const SettingsIcon = wrap(Settings)
export const SidebarToggleIcon = wrap(PanelLeft)
export const PanelLeftIcon = SidebarToggleIcon
export const MenuIcon = wrap(Menu)
export const CloseIcon = wrap(X)
export const PlusIcon = wrap(Plus)
export const ExternalIcon = wrap(ExternalLink)
export const ExternalLinkIcon = ExternalIcon
export const SignOutIcon = wrap(LogOut)
export const CheckIcon = wrap(Check)
export const CopyIcon = wrap(Copy)
export const KeyIcon = wrap(KeyRound)
export const DeviceIcon = wrap(Monitor)
export const UsersIcon = wrap(Users)
export const DirectorIcon = wrap(Video)
export const PackageIcon = wrap(Package)
export const PasskeyIcon = wrap(UserCheck)
export const ChevronRightIcon = wrap(ChevronRight)
export const ChevronDownIcon = wrap(ChevronDown)
export const ArrowLeftIcon = wrap(ArrowLeft)
export const ChevronsUpDownIcon = wrap(ChevronsUpDown)
export const ComposeIcon = wrap(SquarePen)
export const DashedCircleIcon = wrap(CircleDashed)
export const SearchIcon = wrap(Search)
export const TrashIcon = wrap(Trash2)
export const DownloadIcon = wrap(Download)
export const ClockIcon = wrap(Clock)
export const SlidersIcon = wrap(SlidersHorizontal)
export const SparklesIcon = wrap(Sparkles)
export const MoreHorizontalIcon = wrap(MoreHorizontal)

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
