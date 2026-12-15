import { cva, type VariantProps } from 'class-variance-authority'
import type * as React from 'react'
import { cn } from '@/lib/utils'

const alertVariants = cva(
  'relative w-full rounded-2xl border px-4 py-3 text-sm flex flex-wrap items-center justify-between gap-3',
  {
    variants: {
      variant: {
        default: 'bg-secondary text-foreground border-border',
        info: 'bg-secondary text-foreground border-border',
        success: 'bg-[var(--gb)] text-[var(--g)] border-[color-mix(in_srgb,var(--g)_24%,transparent)]',
        warning: 'bg-[var(--ab)] text-[var(--am)] border-[color-mix(in_srgb,var(--am)_24%,transparent)]',
        destructive: 'bg-[var(--rb)] text-[var(--r)] border-[color-mix(in_srgb,var(--r)_24%,transparent)]',
      },
    },
    defaultVariants: {
      variant: 'default',
    },
  },
)

function Alert({
  className,
  variant = 'default',
  ...props
}: React.ComponentProps<'div'> & VariantProps<typeof alertVariants>) {
  return (
    <div
      data-slot="alert"
      role="alert"
      className={cn(alertVariants({ variant }), className)}
      {...props}
    />
  )
}

function AlertTitle({ className, ...props }: React.ComponentProps<'div'>) {
  return <div data-slot="alert-title" className={cn('font-medium leading-snug', className)} {...props} />
}

function AlertDescription({ className, ...props }: React.ComponentProps<'div'>) {
  return <div data-slot="alert-description" className={cn('text-[13.5px] leading-relaxed', className)} {...props} />
}

export { Alert, AlertTitle, AlertDescription }
