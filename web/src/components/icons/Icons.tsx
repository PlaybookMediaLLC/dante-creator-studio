import type { SVGProps } from 'react'

type IconProps = SVGProps<SVGSVGElement>

export function DanteMark(props: IconProps) {
  return (
    <svg viewBox="100 100 440 440" fill="none" aria-hidden="true" {...props}>
      <g fill="currentColor">
        <path d="M266 140H440V312H266A86 86 0 0 1 266 140Z" />
        <path d="M200 328H374A86 86 0 0 1 374 500H200Z" />
      </g>
    </svg>
  )
}

export function ArrowRightIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="M3.5 8h9M8.5 3.5 13 8l-4.5 4.5" />
    </svg>
  )
}

export function CheckCircleIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <circle cx="10" cy="10" r="8" />
      <path d="m6.8 10.2 2.1 2.1 4.4-4.6" />
    </svg>
  )
}

export function AppleIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true" {...props}>
      <path d="M11.18 8.39c-.02-1.74 1.42-2.58 1.48-2.62-.81-1.18-2.06-1.34-2.51-1.36-1.07-.11-2.08.63-2.62.63-.54 0-1.38-.61-2.27-.6-1.17.02-2.25.68-2.85 1.73-1.22 2.11-.31 5.24.87 6.95.58.84 1.27 1.78 2.18 1.75.87-.03 1.2-.56 2.26-.56 1.05 0 1.35.56 2.27.55.94-.02 1.54-.85 2.11-1.69.67-.97.94-1.91.96-1.96-.02-.01-1.86-.71-1.88-2.82ZM9.46 3.28c.48-.58.81-1.39.72-2.2-.7.03-1.54.46-2.04 1.04-.44.51-.83 1.34-.73 2.13.78.06 1.57-.39 2.05-.97Z" />
    </svg>
  )
}

export function DownloadIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="M8 2.5v7.5M5 7.5 8 10.5l3-3M3 13h10" />
    </svg>
  )
}

export function ShieldIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="M10 2.5 16.5 5v4.6c0 4-2.7 6.8-6.5 7.9-3.8-1.1-6.5-3.9-6.5-7.9V5L10 2.5Z" />
      <path d="m7.3 10.1 1.9 1.9 3.7-3.9" />
    </svg>
  )
}

export function CpuIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <rect x="5" y="5" width="10" height="10" rx="2" />
      <path d="M8 2v3M12 2v3M8 15v3M12 15v3M2 8h3M2 12h3M15 8h3M15 12h3" />
    </svg>
  )
}

export function NotchIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <rect x="2.5" y="3.5" width="15" height="12" rx="2.5" />
      <path d="M7.5 3.5v2a1.5 1.5 0 0 0 1.5 1.5h2a1.5 1.5 0 0 0 1.5-1.5v-2" />
    </svg>
  )
}

export function ExportIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="M4 5h12M4 10h8M4 15h6M14 11l3 3-3 3M11 14h6" />
    </svg>
  )
}

export function WifiIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="M3 8a10 10 0 0 1 14 0M5.8 11a6 6 0 0 1 8.4 0M8.7 14a2 2 0 0 1 2.6 0" />
      <circle cx="10" cy="16.2" r="0.8" fill="currentColor" />
    </svg>
  )
}

export function BoltIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="M11 2.5 4.5 11H10l-1 6.5 6.5-8.5H10l1-6.5Z" />
    </svg>
  )
}

export function EyeOffIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="M3 3l14 14M8.6 8.6a2 2 0 0 0 2.8 2.8" />
      <path d="M5.7 5.8C3.9 7 2.7 8.6 2.2 10c1.3 3.1 4.3 5.2 7.8 5.2 1.4 0 2.7-.3 3.9-.9M9.3 4.8c.2 0 .5 0 .7 0 3.5 0 6.5 2.1 7.8 5.2-.4 1-1.1 1.9-1.9 2.7" />
    </svg>
  )
}

export function WreathSvg({ flip = false }: { flip?: boolean }) {
  return (
    <svg
      viewBox="0 0 28 52"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.4"
      strokeLinecap="round"
      aria-hidden="true"
      style={flip ? { transform: 'scaleX(-1)' } : undefined}
    >
      <path d="M20 48C10 41 6 31 6 21C6 13 10 6 17 2" />
      <path d="M12 40c-4-1-6-4-7-7M9 31c-4-1-6-4-6-7M9 22c-3-2-5-5-4-8M11 13c-2-3-2-6 0-9" />
      <path d="M14 40c3-2 5-5 5-8M11 30c3-2 5-5 5-8M11 21c3-1 5-4 6-7M13 12c3-1 5-3 6-6" />
    </svg>
  )
}

export function ChevronDownIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="m4 6 4 4 4-4" />
    </svg>
  )
}

export function ExternalLinkIcon(props: IconProps) {
  return (
    <svg className="i" viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" {...props}>
      <path d="M6.5 3.5H3.5a1 1 0 0 0-1 1v8a1 1 0 0 0 1 1h8a1 1 0 0 0 1-1v-3" />
      <path d="M9.5 2.5h4v4" />
      <path d="M13.5 2.5 7 9" />
    </svg>
  )
}
