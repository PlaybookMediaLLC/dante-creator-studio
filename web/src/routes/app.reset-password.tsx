import { createFileRoute, Link } from '@tanstack/react-router'
import { type FormEvent, useEffect, useState } from 'react'
import { Button, Input, Label } from '@/components/ui'
import { AuthCardFrame, NoticeBanner, postJson } from '../components/app'

const MIN_LEN = 12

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
    if (queryToken) setToken(queryToken)
    if (queryError) {
      setErrorMessage('This password reset link is invalid or expired. Request a new link.')
    }
    if (window.location.search) window.history.replaceState({}, '', '/app/reset-password')
  }, [])

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault()
    setErrorMessage(null)
    setStatusMessage(null)
    if (!token) return setErrorMessage('Missing reset token. Open the link from your reset email.')
    if (newPassword.length < MIN_LEN) {
      return setErrorMessage(`New password must be at least ${MIN_LEN} characters long.`)
    }
    if (newPassword !== confirmPassword) return setErrorMessage('Passwords do not match.')

    setBusy(true)
    const res = await postJson(
      '/api/auth/reset-password',
      { token, newPassword },
      { fallbackError: 'Could not reset password. The reset link may have expired.' },
    )
    setBusy(false)
    if (!res.ok) return setErrorMessage(res.error)
    setCompleted(true)
    setNewPassword('')
    setConfirmPassword('')
    setToken('')
    setStatusMessage('Password updated. You can now sign in with your new password.')
  }

  return (
    <AuthCardFrame
      title="Choose a New Password"
      description={`Enter a strong password of at least ${MIN_LEN} characters to regain access to your workspace.`}
      footer={
        <span>
          Remembered your password?{' '}
          <Link to="/app" className="dapp-link">
            Back to Sign In
          </Link>
        </span>
      }
    >
      {!completed ? (
        <form onSubmit={handleSubmit} className="grid gap-3.5">
          <div className="grid gap-1.5">
            <Label htmlFor="reset-new-password">New password (minimum {MIN_LEN} characters)</Label>
            <Input
              id="reset-new-password"
              type="password"
              required
              minLength={MIN_LEN}
              autoComplete="new-password"
              placeholder="••••••••••••"
              className="h-11"
              value={newPassword}
              onChange={(e) => setNewPassword(e.target.value)}
            />
          </div>
          <div className="grid gap-1.5">
            <Label htmlFor="reset-confirm-password">Confirm new password</Label>
            <Input
              id="reset-confirm-password"
              type="password"
              required
              minLength={MIN_LEN}
              autoComplete="new-password"
              placeholder="••••••••••••"
              className="h-11"
              value={confirmPassword}
              onChange={(e) => setConfirmPassword(e.target.value)}
            />
          </div>
          <Button type="submit" size="lg" className="w-full" disabled={busy || !token}>
            {busy ? 'Updating Password…' : 'Update Password'}
          </Button>
        </form>
      ) : null}
      {statusMessage ? (
        <NoticeBanner tone="success" role="status">
          {statusMessage}
        </NoticeBanner>
      ) : null}
      {errorMessage ? (
        <NoticeBanner tone="error" role="alert">
          {errorMessage}
        </NoticeBanner>
      ) : null}
    </AuthCardFrame>
  )
}
