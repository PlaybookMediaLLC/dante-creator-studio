import { useEffect, useRef, useState } from 'react'

export type ThemePreference = 'system' | 'light' | 'dark'

export const THEME_STORAGE_KEY = 'dante-theme'

const OPTIONS: { id: ThemePreference; label: string }[] = [
  { id: 'system', label: 'System' },
  { id: 'light', label: 'Light' },
  { id: 'dark', label: 'Dark' },
]

export function applyThemePreference(pref: ThemePreference) {
  if (typeof document === 'undefined') return
  const root = document.documentElement
  if (pref === 'light' || pref === 'dark') {
    root.dataset.theme = pref
  } else {
    delete root.dataset.theme
  }
}

export function readStoredTheme(): ThemePreference {
  try {
    const raw = window.localStorage.getItem(THEME_STORAGE_KEY)
    if (raw === 'light' || raw === 'dark' || raw === 'system') return raw
  } catch {
    // Ignore storage errors in private browsing or restricted contexts.
  }
  return 'system'
}

export function ThemeToggle({ className = '' }: { className?: string }) {
  const [pref, setPref] = useState<ThemePreference>('system')
  const btnRefs = useRef<Record<ThemePreference, HTMLButtonElement | null>>({
    system: null,
    light: null,
    dark: null,
  })

  useEffect(() => {
    const initial = readStoredTheme()
    setPref(initial)
    applyThemePreference(initial)

    const onThemeChange = (e: Event) => {
      const next = (e as CustomEvent<ThemePreference>).detail
      if (next === 'system' || next === 'light' || next === 'dark') {
        setPref(next)
        applyThemePreference(next)
      }
    }
    const onStorage = (e: StorageEvent) => {
      if (e.key !== null && e.key !== THEME_STORAGE_KEY) return
      const stored = readStoredTheme()
      setPref(stored)
      applyThemePreference(stored)
    }

    window.addEventListener('dante-theme-change', onThemeChange)
    window.addEventListener('storage', onStorage)
    return () => {
      window.removeEventListener('dante-theme-change', onThemeChange)
      window.removeEventListener('storage', onStorage)
    }
  }, [])

  const selectTheme = (next: ThemePreference) => {
    setPref(next)
    applyThemePreference(next)
    try {
      window.localStorage.setItem(THEME_STORAGE_KEY, next)
    } catch {
      // Ignore storage errors.
    }
    window.dispatchEvent(new CustomEvent<ThemePreference>('dante-theme-change', { detail: next }))
  }

  const onKeyDown = (e: React.KeyboardEvent<HTMLButtonElement>, idx: number) => {
    let nextIdx = idx
    if (e.key === 'ArrowRight' || e.key === 'ArrowDown') {
      nextIdx = (idx + 1) % OPTIONS.length
    } else if (e.key === 'ArrowLeft' || e.key === 'ArrowUp') {
      nextIdx = (idx - 1 + OPTIONS.length) % OPTIONS.length
    } else if (e.key === 'Home') {
      nextIdx = 0
    } else if (e.key === 'End') {
      nextIdx = OPTIONS.length - 1
    } else {
      return
    }
    e.preventDefault()
    const target = OPTIONS[nextIdx]!
    selectTheme(target.id)
    btnRefs.current[target.id]?.focus()
  }

  return (
    <div
      className={`theme-toggle segmented${className ? ` ${className}` : ''}`}
      role="radiogroup"
      aria-label="Color theme"
    >
      {OPTIONS.map((opt, idx) => {
        const checked = pref === opt.id
        return (
          <button
            key={opt.id}
            ref={(el) => {
              btnRefs.current[opt.id] = el
            }}
            type="button"
            role="radio"
            aria-checked={checked}
            tabIndex={checked ? 0 : -1}
            className={checked ? 'on' : ''}
            onClick={() => selectTheme(opt.id)}
            onKeyDown={(e) => onKeyDown(e, idx)}
          >
            {opt.label}
          </button>
        )
      })}
    </div>
  )
}
