import { describe, expect, it, vi } from 'vitest'
import { Route as GenerateRoute } from '../src/routes/api.v1.ai.generate'
import { Route as ImageRoute } from '../src/routes/api.v1.ai.image'
import { Route as StatusRoute } from '../src/routes/api.v1.ai.status'
import {
  constantTimeEqual,
  handleGeminiProxyForward,
  handleGeminiProxyStatus,
  redactSecrets,
} from '../src/server/geminiProxy'

const VALID_ENV = {
  GEMINI_API_KEY: 'AIzaSyTestFakeKey1234567890abcdef',
  DANTE_PROXY_AUTH_TOKEN: 'dante-proxy-token-secret-9999',
  DANTE_PROXY_PLAN_NAME: 'Dante Studio Hosted',
}

describe('geminiProxy hosted backend handler', () => {
  it('fails closed with 503 when proxy auth token or upstream Gemini key is missing', async () => {
    const req = new Request('https://creators.usedante.app/api/v1/ai/status', {
      headers: { Authorization: 'Bearer anything' },
    })
    const resMissingAuth = await handleGeminiProxyStatus(req, {
      GEMINI_API_KEY: VALID_ENV.GEMINI_API_KEY,
    })
    expect(resMissingAuth.status).toBe(503)
    expect(resMissingAuth.headers.get('cache-control')).toBe('no-store')

    const reqValidAuth = new Request('https://creators.usedante.app/api/v1/ai/status', {
      headers: { Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}` },
    })
    const resMissingGemini = await handleGeminiProxyStatus(reqValidAuth, {
      DANTE_PROXY_AUTH_TOKEN: VALID_ENV.DANTE_PROXY_AUTH_TOKEN,
    })
    expect(resMissingGemini.status).toBe(503)

    const genReq = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const genMissingGemini = await handleGeminiProxyForward(genReq, 'generate', {
      env: { DANTE_PROXY_AUTH_TOKEN: VALID_ENV.DANTE_PROXY_AUTH_TOKEN },
    })
    expect(genMissingGemini.status).toBe(503)
  })

  it('rejects missing or invalid Bearer tokens with 401', async () => {
    const missing = new Request('https://creators.usedante.app/api/v1/ai/status')
    expect((await handleGeminiProxyStatus(missing, VALID_ENV)).status).toBe(401)

    const wrong = new Request('https://creators.usedante.app/api/v1/ai/status', {
      headers: { Authorization: 'Bearer wrong-token' },
    })
    expect((await handleGeminiProxyStatus(wrong, VALID_ENV)).status).toBe(401)
  })

  it('returns 200 ready status with valid Bearer token', async () => {
    const req = new Request('https://creators.usedante.app/api/v1/ai/status', {
      headers: { Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}` },
    })
    const res = await handleGeminiProxyStatus(req, VALID_ENV)
    expect(res.status).toBe(200)
    const body = (await res.json()) as { ok: boolean; status: string; planName: string }
    expect(body.ok).toBe(true)
    expect(body.status).toBe('ready')
    expect(body.planName).toBe('Dante Studio Hosted')
  })

  it('rejects disallowed models, invalid JSON, and unknown top-level request keys with 400 without echoing model', async () => {
    const badModel = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ model: '../evil-model', request: { contents: [] } }),
    })
    const badModelRes = await handleGeminiProxyForward(badModel, 'generate', { env: VALID_ENV })
    expect(badModelRes.status).toBe(400)
    expect(await badModelRes.text()).not.toContain('../evil-model')

    const malformed = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: '{not-json',
    })
    expect((await handleGeminiProxyForward(malformed, 'generate', { env: VALID_ENV })).status).toBe(400)

    const unknownField = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        model: 'gemini-4-hydrogen',
        request: { contents: [], unexpectedField: true },
      }),
    })
    expect((await handleGeminiProxyForward(unknownField, 'generate', { env: VALID_ENV })).status).toBe(400)
  })

  it('enforces 413 payload limits on both Content-Length and chunked streams without Content-Length', async () => {
    const oversizedHeaderReq = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
        'Content-Length': '99999999',
      },
      body: '{}',
    })
    expect((await handleGeminiProxyForward(oversizedHeaderReq, 'generate', { env: VALID_ENV })).status).toBe(413)

    // Streaming body exceeding maxRequestBytesOverride without Content-Length header
    const chunkedStream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('{"model":"gemini-4-hydrogen","request":{"contents":[{"text":"'))
        controller.enqueue(new Uint8Array(512).fill(0x61))
        controller.close()
      },
    })
    const chunkedReq = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: chunkedStream,
      // @ts-expect-error Node fetch Request duplex option for streaming bodies
      duplex: 'half',
    })
    const chunkedRes = await handleGeminiProxyForward(chunkedReq, 'generate', {
      env: VALID_ENV,
      maxRequestBytesOverride: 128,
    })
    expect(chunkedRes.status).toBe(413)
  })

  it('forwards valid generate request with AbortSignal timeout and x-goog-api-key header', async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = String(input)
      expect(url).toBe('https://generativelanguage.googleapis.com/v1beta/models/gemini-4-hydrogen:generateContent')
      expect(init?.redirect).toBe('error')
      expect(init?.signal).toBeDefined()
      const headers = init?.headers as Record<string, string>
      expect(headers['x-goog-api-key']).toBe(VALID_ENV.GEMINI_API_KEY)
      return new Response(
        JSON.stringify({
          candidates: [{ content: { role: 'model', parts: [{ text: 'Tightened script.' }] } }],
          usageMetadata: { promptTokenCount: 12, candidatesTokenCount: 4 },
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      )
    })

    const req = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        model: 'gemini-4-hydrogen',
        task: 'fastStructured',
        request: { contents: [{ role: 'user', parts: [{ text: 'Hello' }] }] },
      }),
    })

    const res = await handleGeminiProxyForward(req, 'generate', {
      env: VALID_ENV,
      fetchImpl: fetchMock as unknown as typeof fetch,
    })
    expect(res.status).toBe(200)
    expect(fetchMock).toHaveBeenCalledOnce()
    const payload = (await res.json()) as { candidates: Array<{ content: { parts: Array<{ text: string }> } }> }
    expect(payload.candidates[0]?.content.parts[0]?.text).toBe('Tightened script.')
  })

  it('allows Nano Banana 2.1 on /image without corrupting AIza-like base64 substrings in 200 responses', async () => {
    const badReq = new Request('https://creators.usedante.app/api/v1/ai/image', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    expect((await handleGeminiProxyForward(badReq, 'image', { env: VALID_ENV })).status).toBe(400)

    const base64WithAccidentalAIza = 'AAAAAIza0123456789ABCDEFGH1234567890ZZZZ=='
    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      expect(String(input)).toBe(
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-2.1:generateContent',
      )
      return new Response(
        JSON.stringify({
          candidates: [
            {
              content: {
                role: 'model',
                parts: [{ inlineData: { mimeType: 'image/png', data: base64WithAccidentalAIza } }],
              },
            },
          ],
        }),
        { status: 200, headers: { 'Content-Type': 'application/json' } },
      )
    })
    const goodReq = new Request('https://creators.usedante.app/api/v1/ai/image', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        model: 'gemini-nano-banana-2.1',
        task: 'thumbnailGeneration',
        request: { contents: [{ role: 'user', parts: [{ text: 'Studio thumbnail' }] }] },
      }),
    })
    const res = await handleGeminiProxyForward(goodReq, 'image', {
      env: VALID_ENV,
      fetchImpl: fetchMock as unknown as typeof fetch,
    })
    expect(res.status).toBe(200)
    const parsed = (await res.json()) as {
      candidates: Array<{ content: { parts: Array<{ inlineData: { data: string } }> } }>
    }
    expect(parsed.candidates[0]?.content.parts[0]?.inlineData.data).toBe(base64WithAccidentalAIza)
  })

  it('preserves Retry-After on upstream 429, redacts upstream error bodies, and caps oversized upstream responses', async () => {
    const rateLimitMock = vi.fn(async () => {
      return new Response(
        JSON.stringify({
          error: {
            code: 429,
            message: `Quota hit for ${VALID_ENV.GEMINI_API_KEY} at https://api.test?key=leaked123`,
          },
        }),
        {
          status: 429,
          headers: { 'Content-Type': 'application/json', 'Retry-After': '7' },
        },
      )
    })
    const rlReq = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const rlRes = await handleGeminiProxyForward(rlReq, 'generate', {
      env: VALID_ENV,
      fetchImpl: rateLimitMock as unknown as typeof fetch,
    })
    expect(rlRes.status).toBe(429)
    expect(rlRes.headers.get('retry-after')).toBe('7')
    const rlBody = await rlRes.text()
    expect(rlBody).not.toContain(VALID_ENV.GEMINI_API_KEY)
    expect(rlBody).not.toContain('leaked123')

    const hugeUpstreamMock = vi.fn(async () => new Response('x'.repeat(512), { status: 200 }))
    const hugeReq = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const hugeRes = await handleGeminiProxyForward(hugeReq, 'generate', {
      env: VALID_ENV,
      fetchImpl: hugeUpstreamMock as unknown as typeof fetch,
      maxResponseBytesOverride: 64,
    })
    expect(hugeRes.status).toBe(502)
  })

  it('redacts API keys, bearer tokens, and query keys from thrown upstream errors and checks constantTimeEqual', async () => {
    const fetchMock = vi.fn(async () => {
      throw new Error(
        `Upstream failed with ${VALID_ENV.GEMINI_API_KEY}, Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}, and ?key=secret999`,
      )
    })
    const req = new Request('https://creators.usedante.app/api/v1/ai/generate', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${VALID_ENV.DANTE_PROXY_AUTH_TOKEN}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ model: 'gemini-4-hydrogen', request: { contents: [] } }),
    })
    const res = await handleGeminiProxyForward(req, 'generate', {
      env: VALID_ENV,
      fetchImpl: fetchMock as unknown as typeof fetch,
    })
    expect(res.status).toBe(502)
    const text = await res.text()
    expect(text).not.toContain(VALID_ENV.GEMINI_API_KEY)
    expect(text).not.toContain(VALID_ENV.DANTE_PROXY_AUTH_TOKEN)
    expect(text).not.toContain('secret999')
    expect(await constantTimeEqual('abc', 'abc')).toBe(true)
    expect(await constantTimeEqual('abc', 'abd')).toBe(false)
    expect(await constantTimeEqual('short', 'much-longer-token')).toBe(false)
    expect(redactSecrets('AIzaSy0123456789abcdefghijk')).toBe('[REDACTED_API_KEY]')
    expect(redactSecrets('https://x.test?key=abc123&foo=1')).toBe('https://x.test?key=[REDACTED]&foo=1')
  })

  it('wires TanStack Start server route handlers for status, generate, and image', () => {
    expect(StatusRoute.options.server?.handlers).toHaveProperty('GET')
    expect(GenerateRoute.options.server?.handlers).toHaveProperty('POST')
    expect(ImageRoute.options.server?.handlers).toHaveProperty('POST')
  })
})
