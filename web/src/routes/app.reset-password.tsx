import { createFileRoute, Link } from '@tanstack/react-router'
import { type FormEvent, useEffect, useState } from 'react'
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
    if (queryError) setErrorMessage('This password reset link is invalid or expired. Request a new link.')
    if (window.location.search) window.history.replaceState({}, '', '/app/reset-password')
  }, [])

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault()
    setErrorMessage(null); setStatusMessage(null)
    if (!token) return setErrorMessage('Missing reset token. Open the link from your reset email.')
    if (newPassword.length < MIN_LEN) return setErrorMessage(`New password must be at least ${MIN_LEN} characters long.`)
    if (newPassword !== confirmPassword) return setErrorMessage('Passwords do not match.')

    setBusy(true)
    const res = await postJson(
      '/api/auth/reset-password',
      { token, newPassword },
      { fallbackError: 'Could not reset password. The reset link may have expired.' },
    )
    setBusy(false)
    if (!res.ok) return setErrorMessage(res.error)
    setCompleted(true); setNewPassword(''); setConfirmPassword(''); setToken('')
    setStatusMessage('Password updated. You can now sign in with your new password.')
  }

  return (
    <AuthCardFrame
      title="Choose a New Password"
      description={`Enter a strong password of at least ${MIN_LEN} characters to regain access to your workspace.`}
      footer={<span>Remembered your password? <Link to="/app" className="dapp-link">Back to Sign In</Link></span>}
    >
      {!completed ? (
        <form onSubmit={handleSubmit} className="dapp-stack-sm">
          <div className="dapp-field">
            <label htmlFor="reset-new-password" className="dapp-label">New password (minimum {MIN_LEN} characters)</label>
            <input id="reset-new-password" type="password" required minLength={MIN_LEN} autoComplete="new-password" placeholder="••••••••••••" className="dapp-input" value={newPassword} onChange={(e) => setNewPassword(e.target.value)} />
          </div>
          <div className="dapp-field">
            <label htmlFor="reset-confirm-password" className="dapp-label">Confirm new password</label>
            <input id="reset-confirm-password" type="password" required minLength={MIN_LEN} autoComplete="new-password" placeholder="••••••••••••" className="dapp-input" value={confirmPassword} onChange={(e) => setConfirmPassword(e.target.value)} />
          </div>
          <button type="submit" className="dapp-btn-cobalt" disabled={busy || !token}>
            {busy ? 'Updating Password…' : 'Update Password'}
          </button>
        </form>
      ) : null}
      {statusMessage ? <NoticeBanner tone="success" role="status">{statusMessage}</NoticeBanner> : null}
      {errorMessage ? <NoticeBanner tone="error" role="alert">{errorMessage}</NoticeBanner> : null}
    </AuthCardFrame>
  )
}
