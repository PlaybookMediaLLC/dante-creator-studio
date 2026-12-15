import type * as React from 'react'
import { cn } from '@/lib/utils'

function Textarea({ className, ...props }: React.ComponentProps<'textarea'>) {
  return (
    <textarea
      data-slot="textarea"
      className={cn(
        'flex min-h-24 w-full rounded-xl border border-border bg-secondary px-3.5 py-2.5 text-sm leading-relaxed text-foreground placeholder:text-muted-foreground/70 transition-colors outline-none focus-visible:border-foreground focus-visible:bg-background disabled:cursor-not-allowed disabled:opacity-50',
        className,
      )}
      {...props}
    />
  )
}

export { Textarea }
