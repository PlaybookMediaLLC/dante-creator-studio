import { createFileRoute, Link } from '@tanstack/react-router'
import { useEffect, useState } from 'react'
import { appUi } from '../components/studioAppContext'

const MIN_RESET_PASSWORD_LENGTH = 12

function extractErrorMessage(payload: unknown, fallback: string): string {
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
    return fallback
  }
  const rec = payload as Record<string, unknown>
  if (typeof rec.message === 'string' && rec.message.trim()) return rec.message
  if (rec.error && typeof rec.error === 'object' && !Array.isArray(rec.error)) {
    const errRec = rec.error as Record<string, unknown>
    if (typeof errRec.message === 'string' && errRec.message.trim()) return errRec.message
  }
  if (typeof rec.error === 'string' && rec.error.trim()) return rec.error
  return fallback
}

export const Route = createFileRoute('/app/reset-password')({
  head: () => ({
    meta: [
      { title: 'Reset Password — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
      { name: 'referrer', content: 'no-referrer' },
    ],
  }),
  component: ResetPasswordPage,
})

function ResetPasswordPage() {
  const [token, setToken] = useState('')
  const [newPassword, setNewPassword] = useState('')
  const [confirmPassword, setConfirmPassword] = useState('')
  const [busy, setBusy] = useState(false)
  const [completed, setCompleted] = useState(false)
  const [statusMessage, setStatusMessage] = useState<string | null>(null)
  const [errorMessage, setErrorMessage] = useState<string | null>(null)

  useEffect(() => {
    if (typeof window === 'undefined') return
    const params = new URLSearchParams(window.location.search)
    const queryToken = params.get('token')?.trim() ?? ''
    const queryError = params.get('error')?.trim() ?? ''

    if (queryToken) {
      setToken(queryToken)
    }
    if (queryError) {
      setErrorMessage('This password reset link is invalid or has expired. Request a new link to continue.')
    }
    if (window.location.search) {
      window.history.replaceState({}, '', '/app/reset-password')
    }
  }, [])

  const handleSubmit = async (event: React.FormEvent) => {
    event.preventDefault()
    setErrorMessage(null)
    setStatusMessage(null)

    if (!token) {
      setErrorMessage('Missing reset token. Open the link from your password reset email or request a new one.')
      return
    }
    if (newPassword.length < MIN_RESET_PASSWORD_LENGTH) {
      setErrorMessage(`New password must be at least ${MIN_RESET_PASSWORD_LENGTH} characters long.`)
      return
    }
    if (newPassword !== confirmPassword) {
      setErrorMessage('Passwords do not match.')
      return
    }

    setBusy(true)
    try {
      const res = await fetch('/api/auth/reset-password', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token, newPassword }),
      })
      const payload: unknown = await res.json().catch(() => null)
      if (!res.ok) {
        setErrorMessage(
          extractErrorMessage(
            payload,
            'Could not reset password. The reset link may have expired.',
          ),
        )
        return
      }
      setCompleted(true)
      setNewPassword('')
      setConfirmPassword('')
      setToken('')
      setStatusMessage('Password updated. You can now sign in to Dante Studio with your new password.')
    } catch {
      setErrorMessage('Network error while resetting password. Please try again.')
    } finally {
      setBusy(false)
    }
  }

  return (
    <section style={{ maxWidth: 480, margin: '48px auto 72px', padding: '0 20px' }}>
      <div style={appUi.card}>
        <header style={{ display: 'grid', gap: 6 }}>
          <p className="eyebrow" style={{ margin: 0 }}>
            Dante for Creators · Account Recovery
          </p>
          <h1 style={{ fontSize: 'var(--text-xl)' }}>Choose a New Password</h1>
          <p className="text-secondary">
            Enter a strong password of at least {MIN_RESET_PASSWORD_LENGTH} characters to regain access to your Dante Studio workspace.
          </p>
        </header>

        {!completed ? (
          <form onSubmit={handleSubmit} style={{ display: 'grid', gap: 12 }}>
            <div style={appUi.field}>
              <label htmlFor="reset-new-password" style={appUi.label}>
                New password (minimum {MIN_RESET_PASSWORD_LENGTH} characters)
              </label>
              <input
                id="reset-new-password"
                type="password"
                required
                minLength={MIN_RESET_PASSWORD_LENGTH}
                autoComplete="new-password"
                placeholder="••••••••••••"
                style={appUi.input}
                value={newPassword}
                onChange={(e) => setNewPassword(e.target.value)}
              />
            </div>

            <div style={appUi.field}>
              <label htmlFor="reset-confirm-password" style={appUi.label}>
                Confirm new password
              </label>
              <input
                id="reset-confirm-password"
                type="password"
                required
                minLength={MIN_RESET_PASSWORD_LENGTH}
                autoComplete="new-password"
                placeholder="••••••••••••"
                style={appUi.input}
                value={confirmPassword}
                onChange={(e) => setConfirmPassword(e.target.value)}
              />
            </div>

            <button
              type="submit"
              className="btn btn-ink btn-block"
              style={{ height: 38 }}
              disabled={busy || !token}
            >
              {busy ? 'Updating Password…' : 'Update Password'}
            </button>
          </form>
        ) : null}

        {statusMessage && (
          <p role="status" style={appUi.statusBanner}>
            {statusMessage}
          </p>
        )}
        {errorMessage && (
          <p role="alert" style={appUi.errorBanner}>
            {errorMessage}
          </p>
        )}

        <div style={appUi.rowBetween}>
          <Link to="/app" className="btn btn-raised btn-block" style={{ textAlign: 'center' }}>
            Back to Sign In
          </Link>
        </div>
      </div>
    </section>
  )
}
