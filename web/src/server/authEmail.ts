import type {
  DanteAuthEmailTransport,
  DeleteAccountDeliveryPayload,
  EmailOTPDeliveryPayload,
  MagicLinkDeliveryPayload,
  OrganizationInvitationEmailPayload,
  PasswordResetEmailPayload,
  VerificationEmailPayload,
} from './auth'

export const DEFAULT_DANTE_EMAIL_FROM = 'Dante for Creators <auth@usedante.app>'
export const RESEND_API_URL = 'https://api.resend.com/emails'
const DEFAULT_EMAIL_TIMEOUT_MS = 8_000

export interface ResendEmailTransportOptions {
  apiKey: string
  from?: string
  apiUrl?: string
  fetchImpl?: typeof fetch
  timeoutMs?: number
}

const HTML_ESCAPE_MAP: Readonly<Record<string, string>> = {
  '&': '&amp;',
  '<': '&lt;',
  '>': '&gt;',
  '"': '&quot;',
  "'": '&#39;',
}

export function escapeHtml(raw: string): string {
  return raw.replace(/[&<>"']/g, (ch) => HTML_ESCAPE_MAP[ch] ?? ch)
}

function sanitizeSubject(raw: string): string {
  return raw.replace(/[\r\n]+/g, ' ').trim()
}

function renderEmailLayout(title: string, bodyHtml: string): string {
  return [
    '<!doctype html>',
    '<html lang="en">',
    '<body style="margin:0;padding:24px;background:#f7f7f8;color:#111827;font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;">',
    '<div style="max-width:540px;margin:0 auto;background:#ffffff;border:1px solid #e5e7eb;border-radius:10px;padding:24px;">',
    `<h1 style="margin:0 0 12px;font-size:20px;line-height:1.3;">${escapeHtml(title)}</h1>`,
    bodyHtml,
    '<hr style="margin:24px 0 12px;border:none;border-top:1px solid #e5e7eb;" />',
    '<p style="margin:0;font-size:12px;color:#6b7280;">Dante for Creators · If you did not request this email, you can safely ignore it.</p>',
    '</div>',
    '</body>',
    '</html>',
  ].join('')
}

const EMAIL_URL_CTRL_RE = /[\u0000-\u001f\u007f]/
const BASIC_EMAIL_ADDR_RE = /^[^\s@<>]+@[^\s@<>]+\.[^\s@<>]+$/
const DISPLAY_NAME_EMAIL_RE = /^[^<>]+<([^<>]+)>$/
const MAX_EMAIL_HEADER_LENGTH = 320

function validateRecipientEmailAddress(raw: string): string {
  if (EMAIL_URL_CTRL_RE.test(raw)) {
    throw new Error('Email recipient address must not contain control characters or newlines.')
  }
  const trimmed = raw.trim()
  if (
    !trimmed ||
    trimmed.length > MAX_EMAIL_HEADER_LENGTH ||
    !BASIC_EMAIL_ADDR_RE.test(trimmed)
  ) {
    throw new Error('Email recipient address must be a valid email address.')
  }
  return trimmed
}

function validateFromEmailAddress(raw: string): string {
  if (EMAIL_URL_CTRL_RE.test(raw)) {
    throw new Error('Email sender address must not contain control characters or newlines.')
  }
  const trimmed = raw.trim()
  if (!trimmed || trimmed.length > MAX_EMAIL_HEADER_LENGTH) {
    throw new Error('Email sender address must be a valid email address.')
  }
  const angleMatch = DISPLAY_NAME_EMAIL_RE.exec(trimmed)
  const addressPart = angleMatch?.[1]?.trim() ?? trimmed
  if (!BASIC_EMAIL_ADDR_RE.test(addressPart)) {
    throw new Error('Email sender address must be a valid email address.')
  }
  return trimmed
}

function validateEmailActionUrl(raw: string): string {
  const trimmed = raw.trim()
  if (!trimmed || EMAIL_URL_CTRL_RE.test(trimmed)) {
    throw new Error('Email action URL must be a valid absolute URL without control characters.')
  }
  let parsed: URL
  try {
    parsed = new URL(trimmed)
  } catch {
    throw new Error('Email action URL must be a valid absolute URL.')
  }
  if (parsed.username || parsed.password) {
    throw new Error('Email action URL must not contain embedded credentials.')
  }
  if (parsed.protocol === 'https:') {
    return trimmed
  }
  const host = parsed.hostname.toLowerCase().replace(/^\[|\]$/g, '')
  const isLoopback = host === 'localhost' || host === '127.0.0.1' || host === '::1'
  if (parsed.protocol === 'http:' && isLoopback) {
    return trimmed
  }
  throw new Error('Email action URL must use https: (or loopback http: for local development).')
}

function renderActionButton(label: string, url: string): string {
  const safeUrl = escapeHtml(validateEmailActionUrl(url))
  const safeLabel = escapeHtml(label)
  return [
    `<p style="margin:20px 0;"><a href="${safeUrl}" style="display:inline-block;padding:10px 18px;border-radius:6px;background:#111827;color:#ffffff;text-decoration:none;font-weight:600;">${safeLabel}</a></p>`,
    `<p style="margin:0;font-size:12px;color:#4b5563;word-break:break-all;">Or open this link directly: <a href="${safeUrl}">${safeUrl}</a></p>`,
  ].join('')
}

/**
 * Pure Web Fetch Resend transactional email transport implementing all 6
 * `DanteAuthEmailTransport` delivery hooks with strict HTML escaping,
 * manual redirect handling, and bounded 8s timeouts.
 */
export function createResendEmailTransport(
  options: ResendEmailTransportOptions,
): Required<DanteAuthEmailTransport> {
  const apiKey = options.apiKey.trim()
  if (!apiKey) {
    throw new Error('RESEND_API_KEY must be a non-empty string.')
  }

  const from = validateFromEmailAddress(options.from ?? DEFAULT_DANTE_EMAIL_FROM)
  const apiUrl = options.apiUrl?.trim() || RESEND_API_URL
  const fetchImpl = options.fetchImpl ?? fetch
  const timeoutMs = options.timeoutMs ?? DEFAULT_EMAIL_TIMEOUT_MS

  async function dispatchEmail(
    to: string,
    subject: string,
    html: string,
    text: string,
  ): Promise<void> {
    const validatedFrom = validateFromEmailAddress(from)
    const recipient = validateRecipientEmailAddress(to)

    const response = await fetchImpl(apiUrl, {
      method: 'POST',
      redirect: 'manual',
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        Authorization: `Bearer ${apiKey}`,
        'Content-Type': 'application/json',
        Accept: 'application/json',
      },
      body: JSON.stringify({
        from: validatedFrom,
        to: [recipient],
        subject: sanitizeSubject(subject),
        html,
        text,
      }),
    })

    try {
      if (!response.ok) {
        throw new Error(`Resend email delivery failed with HTTP ${response.status}.`)
      }
    } finally {
      await response.body?.cancel().catch(() => {})
    }
  }

  return {
    async sendMagicLink(payload: MagicLinkDeliveryPayload): Promise<void> {
      const subject = 'Sign in to Dante for Creators'
      const html = renderEmailLayout(
        subject,
        `<p style="margin:0 0 12px;font-size:14px;line-height:1.5;">Use the single-use sign-in link below to open your Dante Studio workspace. It expires in 10 minutes.</p>${renderActionButton('Sign in to Dante Studio', payload.url)}`,
      )
      const text = `Sign in to Dante for Creators:\n\n${payload.url}\n\nThis link expires in 10 minutes.`
      await dispatchEmail(payload.email, subject, html, text)
    },

    async sendVerificationOTP(payload: EmailOTPDeliveryPayload): Promise<void> {
      const purposeLabel =
        payload.type === 'sign-in'
          ? 'sign in to your account'
          : payload.type === 'forget-password'
            ? 'reset your password'
            : payload.type === 'change-email'
              ? 'confirm your email change'
              : 'verify your email address'
      const subject = 'Your Dante for Creators verification code'
      const safeOtp = escapeHtml(payload.otp)
      const html = renderEmailLayout(
        subject,
        `<p style="margin:0 0 14px;font-size:14px;line-height:1.5;">Enter this 6-digit code to ${escapeHtml(purposeLabel)}. The code expires in 5 minutes.</p><p style="margin:16px 0;padding:12px 16px;background:#f3f4f6;border-radius:6px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:26px;font-weight:700;letter-spacing:0.2em;text-align:center;">${safeOtp}</p>`,
      )
      const text = `Your Dante for Creators verification code is: ${payload.otp}\n\nUse it to ${purposeLabel}. It expires in 5 minutes.`
      await dispatchEmail(payload.email, subject, html, text)
    },

    async sendVerificationEmail(payload: VerificationEmailPayload): Promise<void> {
      const subject = 'Verify your email for Dante for Creators'
      const html = renderEmailLayout(
        subject,
        `<p style="margin:0 0 12px;font-size:14px;line-height:1.5;">Confirm your email address to unlock full Dante Studio sync and workspace security controls.</p>${renderActionButton('Verify Email Address', payload.url)}`,
      )
      const text = `Verify your email for Dante for Creators:\n\n${payload.url}`
      await dispatchEmail(payload.email, subject, html, text)
    },

    async sendPasswordReset(payload: PasswordResetEmailPayload): Promise<void> {
      const subject = 'Reset your Dante for Creators password'
      const html = renderEmailLayout(
        subject,
        `<p style="margin:0 0 12px;font-size:14px;line-height:1.5;">We received a request to reset the password for ${escapeHtml(payload.email)}. Click below to choose a new password.</p>${renderActionButton('Reset Password', payload.url)}`,
      )
      const text = `Reset your Dante for Creators password:\n\n${payload.url}`
      await dispatchEmail(payload.email, subject, html, text)
    },

    async sendOrganizationInvitation(
      payload: OrganizationInvitationEmailPayload,
    ): Promise<void> {
      const subject = `You're invited to join ${sanitizeSubject(payload.organizationName)} on Dante for Creators`
      const safeOrg = escapeHtml(payload.organizationName)
      const safeInviter = escapeHtml(payload.inviterEmail)
      const safeRole = escapeHtml(payload.role)
      const safeInviteId = escapeHtml(payload.id)
      const html = renderEmailLayout(
        `Join ${payload.organizationName} on Dante for Creators`,
        `<p style="margin:0 0 12px;font-size:14px;line-height:1.5;"><strong>${safeInviter}</strong> invited you to join <strong>${safeOrg}</strong> with the <code>${safeRole}</code> role.</p><p style="margin:0 0 12px;font-size:13px;color:#4b5563;">Invitation ID: <code>${safeInviteId}</code></p><p style="margin:0;font-size:14px;line-height:1.5;">Sign in at <a href="https://creators.usedante.app/app">https://creators.usedante.app/app</a> to accept your invitation.</p>`,
      )
      const text = `${payload.inviterEmail} invited you to join ${payload.organizationName} on Dante for Creators as ${payload.role} (invitation ID: ${payload.id}).\n\nSign in at https://creators.usedante.app/app to accept.`
      await dispatchEmail(payload.email, subject, html, text)
    },

    async sendDeleteAccountVerification(
      payload: DeleteAccountDeliveryPayload,
    ): Promise<void> {
      const subject = 'Confirm account deletion for Dante for Creators'
      const html = renderEmailLayout(
        subject,
        `<p style="margin:0 0 12px;font-size:14px;line-height:1.5;">We received a request to permanently delete the Dante for Creators account for <strong>${escapeHtml(payload.email)}</strong>. This action cannot be undone.</p>${renderActionButton('Confirm Account Deletion', payload.url)}`,
      )
      const text = `Confirm permanent deletion of your Dante for Creators account (${payload.email}):\n\n${payload.url}`
      await dispatchEmail(payload.email, subject, html, text)
    },
  }
}
