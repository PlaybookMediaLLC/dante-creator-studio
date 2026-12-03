import type { ReactNode } from 'react'

interface BandFrameProps {
  id?: string
  variant?: 'default' | 'hero' | 'plain'
  children: ReactNode
  className?: string
  as?: 'section' | 'footer' | 'div'
}

export function BandFrame({
  id,
  variant = 'default',
  children,
  className = '',
  as = 'section',
}: BandFrameProps) {
  const Tag = as
  const variantClass = variant === 'default' ? '' : ` band-${variant}`
  const extraClass = className ? ` ${className}` : ''

  return (
    <Tag id={id} className={`band${variantClass}${extraClass}`}>
      <div className="frame">{children}</div>
    </Tag>
  )
}
