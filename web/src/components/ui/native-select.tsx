import type * as React from 'react'
import { cn } from '@/lib/utils'

function NativeSelect({ className, ...props }: React.ComponentProps<'select'>) {
  return (
    <select
      data-slot="native-select"
      className={cn(
        'flex h-10 w-full min-w-0 cursor-pointer rounded-xl border border-border bg-secondary px-3 py-2 text-sm text-foreground transition-colors outline-none focus-visible:border-foreground focus-visible:bg-background disabled:pointer-events-none disabled:opacity-50',
        className,
      )}
      {...props}
    />
  )
}

export { NativeSelect }
