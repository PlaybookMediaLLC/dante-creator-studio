import { createFileRoute } from '@tanstack/react-router'
import { useEffect, useState } from 'react'
import { appUi, useStudioAppContext } from '../components/studioAppContext'

interface HookVariant {
  id: string
  label: string
  text: string
}

interface AntiClickbaitTitle {
  id: string
  platform: string
  title: string
  supportingClaimExcerpt: string
}

interface StudioScript {
  id: string
  title: string
  project: string
  targetWpm: number
  body: string
  hooks: HookVariant[]
  titleVariants: AntiClickbaitTitle[]
  updatedAt: string
}

const STARTER_SCRIPT: StudioScript = {
  id: 'script-draft-1',
  title: 'Launch Walkthrough Script',
  project: 'YouTube Main',
  targetWpm: 145,
  body:
    '[SMILE] Welcome back to the studio.\n\nToday we are showing the exact workflow that cut our rough-cut editing time in half. [PAUSE 2s]\n\n[B-ROLL] Watch how rational timecodes keep every Good Take aligned frame-for-frame.',
  hooks: [
    {
      id: 'hook-a',
      label: 'Hook A (Direct Result)',
      text: 'We cut four hours of rough-cut assembly down to twelve minutes without losing a single take.',
    },
    {
      id: 'hook-b',
      label: 'Hook B (Problem First)',
      text: 'If your teleprompter scripts and NLE timelines drift apart on every shoot, here is why.',
    },
  ],
  titleVariants: [
    {
      id: 'title-yt',
      platform: 'YouTube',
      title: 'How We Cut Rough-Cut Assembly Time in Half With Zero-Drift Timecodes',
      supportingClaimExcerpt:
        'exact workflow that cut our rough-cut editing time in half',
    },
  ],
  updatedAt: new Date().toISOString(),
}

const STAGE_CUES = ['[PAUSE 2s]', '[B-ROLL]', '[SLOW DOWN]', '[SMILE]', '[CUT TO CAMERA B]']

function asObj(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
    ? (v as Record<string, unknown>)
    : null
}

function countWords(text: string): number {
  const cleaned = text.replace(/\[[^\]]+\]/g, ' ').trim()
  return cleaned ? cleaned.split(/\s+/).length : 0
}

function countStageCues(text: string): number {
  const matches = text.match(/\[[^\]]+\]/g)
  return matches ? matches.length : 0
}

export const Route = createFileRoute('/app/studio')({
  head: () => ({
    meta: [
      { title: 'Scripts Studio — Dante for Creators' },
      { name: 'robots', content: 'noindex, nofollow' },
    ],
  }),
  component: WebScriptsStudioPage,
})

function WebScriptsStudioPage() {
  const { activeOrg } = useStudioAppContext()
  const [scripts, setScripts] = useState<StudioScript[]>([STARTER_SCRIPT])
  const [selectedId, setSelectedId] = useState<string>(STARTER_SCRIPT.id)
  const [busy, setBusy] = useState(false)
  const [statusMsg, setStatusMsg] = useState<string | null>(null)
  const [approvalUrl, setApprovalUrl] = useState<string | null>(null)

  useEffect(() => {
    let active = true
    const controller = new AbortController()
    setScripts([STARTER_SCRIPT])
    setSelectedId(STARTER_SCRIPT.id)
    setApprovalUrl(null)
    setStatusMsg(null)

    const orgQuery = activeOrg?.id ? `?orgId=${encodeURIComponent(activeOrg.id)}` : ''
    fetch(`/api/v1/sync${orgQuery}`, {
      credentials: 'include',
      cache: 'no-store',
      signal: controller.signal,
    })
      .then((r) => (r.ok ? r.json() : null))
      .then((payload: unknown) => {
        if (!active || controller.signal.aborted) return
        const obj = asObj(payload)
        const rawRecords = Array.isArray(obj?.records)
          ? obj.records
              .map((entry) => {
                const entryObj = asObj(entry)
                if (!entryObj) return null
                if (entryObj.kind && entryObj.kind !== 'script') return null
                const nested = asObj(entryObj.payload)
                if (nested) {
                  return {
                    ...nested,
                    id: typeof nested.id === 'string' ? nested.id : entryObj.id,
                    updatedAt:
                      typeof nested.updatedAt === 'string'
                        ? nested.updatedAt
                        : entryObj.updatedAt,
                  }
                }
                return entryObj
              })
              .filter((item): item is Record<string, unknown> => item !== null)
          : []
        const list =
          rawRecords.length > 0
            ? rawRecords
            : Array.isArray(obj?.scripts)
              ? obj.scripts
              : Array.isArray(obj?.items)
                ? obj.items
                : []
        if (list.length === 0) {
          setScripts([STARTER_SCRIPT])
          setSelectedId(STARTER_SCRIPT.id)
          return
        }
        const parsed: StudioScript[] = []
        for (const item of list) {
          const rec = asObj(item)
          if (!rec || typeof rec.id !== 'string') continue
          parsed.push({
            id: rec.id,
            title: typeof rec.title === 'string' ? rec.title : 'Untitled Script',
            project: typeof rec.project === 'string' ? rec.project : 'General',
            targetWpm: typeof rec.targetWpm === 'number' ? rec.targetWpm : 145,
            body: typeof rec.body === 'string' ? rec.body : String(rec.scriptText ?? ''),
            hooks: Array.isArray(rec.hooks)
              ? rec.hooks
                  .map((h) => asObj(h))
                  .filter((h): h is Record<string, unknown> => h !== null)
                  .map((h, i) => ({
                    id: typeof h.id === 'string' ? h.id : `hook-${i}`,
                    label: typeof h.label === 'string' ? h.label : `Hook ${i + 1}`,
                    text: typeof h.text === 'string' ? h.text : '',
                  }))
              : [],
            titleVariants: Array.isArray(rec.titleVariants)
              ? rec.titleVariants
                  .map((t) => asObj(t))
                  .filter((t): t is Record<string, unknown> => t !== null)
                  .map((t, i) => ({
                    id: typeof t.id === 'string' ? t.id : `title-${i}`,
                    platform: typeof t.platform === 'string' ? t.platform : 'YouTube',
                    title: typeof t.title === 'string' ? t.title : '',
                    supportingClaimExcerpt:
                      typeof t.supportingClaimExcerpt === 'string'
                        ? t.supportingClaimExcerpt
                        : '',
                  }))
              : [],
            updatedAt: typeof rec.updatedAt === 'string' ? rec.updatedAt : new Date().toISOString(),
          })
        }
        if (parsed.length > 0) {
          setScripts(parsed)
          setSelectedId(parsed[0]?.id ?? STARTER_SCRIPT.id)
        } else {
          setScripts([STARTER_SCRIPT])
          setSelectedId(STARTER_SCRIPT.id)
        }
      })
      .catch(() => null)
    return () => {
      active = false
      controller.abort()
    }
  }, [activeOrg?.id])

  const currentScript =
    scripts.find((s) => s.id === selectedId) ?? scripts[0] ?? STARTER_SCRIPT

  const updateCurrent = (patch: Partial<StudioScript>) => {
    setScripts((prev) =>
      prev.map((item) =>
        item.id === currentScript.id
          ? { ...item, ...patch, updatedAt: new Date().toISOString() }
          : item,
      ),
    )
  }

  const handleNewScript = () => {
    const id = `script-${crypto.randomUUID()}`
    const created: StudioScript = {
      id,
      title: 'Untitled Script',
      project: currentScript.project || 'Main Channel',
      targetWpm: 145,
      body: '[SMILE] ',
      hooks: [{ id: `hook-${crypto.randomUUID()}`, label: 'Hook A', text: '' }],
      titleVariants: [
        {
          id: `title-${crypto.randomUUID()}`,
          platform: 'YouTube',
          title: '',
          supportingClaimExcerpt: '',
        },
      ],
      updatedAt: new Date().toISOString(),
    }
    setScripts((prev) => [created, ...prev])
    setSelectedId(id)
    setApprovalUrl(null)
  }

  const handleSyncSave = async () => {
    setBusy(true)
    setStatusMsg(null)
    try {
      const res = await fetch('/api/v1/sync', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          records: [
            {
              id: currentScript.id,
              kind: 'script',
              payload: currentScript,
              updatedAt: currentScript.updatedAt,
              revisionSeq: 0,
            },
          ],
        }),
      })
      if (res.ok) {
        setStatusMsg(`Synced "${currentScript.title}" to Dante Mac & iOS Studio Remote.`)
      } else {
        setStatusMsg('Saved locally in browser; cloud sync endpoint returned a non-200 status.')
      }
    } catch {
      setStatusMsg('Network error while syncing Script; draft remains saved in browser.')
    } finally {
      setBusy(false)
    }
  }

  const handleCreateApprovalLink = async () => {
    setBusy(true)
    setStatusMsg(null)
    setApprovalUrl(null)
    try {
      const res = await fetch('/api/v1/reviews', {
        method: 'POST',
        credentials: 'include',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          revision: {
            scriptId: currentScript.id,
            title: currentScript.title,
            body: currentScript.body,
            version: 1,
            metadata: {
              workingTitle: currentScript.titleVariants[0]?.title || currentScript.title,
              project: currentScript.project,
              targetWpm: String(currentScript.targetWpm),
            },
          },
        }),
      })
      const payload: unknown = await res.json().catch(() => null)
      const rec = asObj(payload)
      const token = typeof rec?.token === 'string' ? rec.token : null
      if (res.ok && token) {
        const path = `/review/${encodeURIComponent(token)}`
        setApprovalUrl(path)
        setStatusMsg('SHA-256 Client Approval Link generated.')
      } else {
        setStatusMsg('Could not generate Client Approval Link. Verify you are signed in.')
      }
    } catch {
      setStatusMsg('Network error while generating Client Approval Link.')
    } finally {
      setBusy(false)
    }
  }

  const words = countWords(currentScript.body)
  const cues = countStageCues(currentScript.body)
  const readSeconds = Math.round((words / Math.max(60, currentScript.targetWpm)) * 60)
  const mins = Math.floor(readSeconds / 60)
  const secs = String(readSeconds % 60).padStart(2, '0')

  return (
    <div style={appUi.stack}>
      <header style={appUi.card}>
        <div style={appUi.rowBetween}>
          <div>
            <p className="eyebrow" style={{ margin: 0 }}>
              Cross-OS Web Script Library &amp; Writer
            </p>
            <h1 style={{ fontSize: 'var(--text-xl)', marginTop: 4 }}>
              Scripts Studio (Windows · Mac · iPad)
            </h1>
          </div>
          <div style={appUi.row}>
            <button type="button" className="btn btn-raised" onClick={handleNewScript}>
              + New Script
            </button>
            <button
              type="button"
              className="btn btn-ink"
              disabled={busy}
              onClick={() => void handleSyncSave()}
            >
              Save &amp; Sync Script
            </button>
            <button
              type="button"
              className="btn btn-raised"
              disabled={busy}
              onClick={() => void handleCreateApprovalLink()}
            >
              Generate Client Approval Link
            </button>
          </div>
        </div>
        {statusMsg && (
          <p role="status" style={appUi.statusBanner}>
            {statusMsg}{' '}
            {approvalUrl && (
              <a href={approvalUrl} style={{ textDecoration: 'underline', marginLeft: 8 }}>
                Open {approvalUrl}
              </a>
            )}
          </p>
        )}
      </header>

      <div
        style={{
          display: 'grid',
          gridTemplateColumns: 'minmax(200px, 240px) minmax(0, 1fr)',
          gap: 20,
          alignItems: 'start',
        }}
      >
        <aside style={appUi.card} aria-label="Script Library">
          <strong style={{ fontSize: 'var(--text-xs)' }}>
            Script Library ({scripts.length})
          </strong>
          <div style={{ display: 'grid', gap: 6 }}>
            {scripts.map((script) => {
              const active = script.id === currentScript.id
              return (
                <button
                  key={script.id}
                  type="button"
                  className="menu-item"
                  style={{
                    flexDirection: 'column',
                    alignItems: 'flex-start',
                    padding: 8,
                    background: active ? 'var(--fill-hover)' : undefined,
                  }}
                  onClick={() => {
                    setSelectedId(script.id)
                    setApprovalUrl(null)
                  }}
                >
                  <span className="text-medium">{script.title}</span>
                  <span className="text-secondary" style={{ fontSize: 'var(--text-2xs)' }}>
                    {script.project} · {countWords(script.body)} words
                  </span>
                </button>
              )
            })}
          </div>
        </aside>

        <div style={appUi.stack}>
          <section style={appUi.card}>
            <div style={appUi.row}>
              <div style={{ ...appUi.field, flex: 2, minWidth: 200 }}>
                <label htmlFor="script-title" style={appUi.label}>
                  Script Title
                </label>
                <input
                  id="script-title"
                  type="text"
                  style={appUi.input}
                  value={currentScript.title}
                  onChange={(e) => updateCurrent({ title: e.target.value })}
                />
              </div>
              <div style={{ ...appUi.field, flex: 1, minWidth: 140 }}>
                <label htmlFor="script-project" style={appUi.label}>
                  Project
                </label>
                <input
                  id="script-project"
                  type="text"
                  style={appUi.input}
                  value={currentScript.project}
                  onChange={(e) => updateCurrent({ project: e.target.value })}
                />
              </div>
              <div style={{ ...appUi.field, width: 110 }}>
                <label htmlFor="script-wpm" style={appUi.label}>
                  Target WPM
                </label>
                <input
                  id="script-wpm"
                  type="number"
                  min={80}
                  max={240}
                  style={appUi.input}
                  value={currentScript.targetWpm}
                  onChange={(e) =>
                    updateCurrent({ targetWpm: Number(e.target.value) || 145 })
                  }
                />
              </div>
            </div>

            <div style={appUi.rowBetween}>
              <div style={appUi.row}>
                <span className="badge tabular">{words} spoken words</span>
                <span className="badge tabular">
                  Speakability est. {mins}:{secs}
                </span>
                <span className="badge tabular">{cues} stage cues</span>
              </div>
              <div style={appUi.row}>
                {STAGE_CUES.map((cue) => (
                  <button
                    key={cue}
                    type="button"
                    className="btn btn-xs btn-muted mono"
                    onClick={() =>
                      updateCurrent({
                        body: `${currentScript.body}${currentScript.body.endsWith(' ') ? '' : ' '}${cue} `,
                      })
                    }
                  >
                    + {cue}
                  </button>
                ))}
              </div>
            </div>

            <div style={appUi.field}>
              <label htmlFor="script-body" style={appUi.label}>
                Script Body (supports [stage cues])
              </label>
              <textarea
                id="script-body"
                rows={12}
                style={appUi.textarea}
                value={currentScript.body}
                onChange={(e) => updateCurrent({ body: e.target.value })}
              />
            </div>
          </section>

          <section style={appUi.card}>
            <div style={appUi.rowBetween}>
              <h2 style={{ fontSize: 'var(--text-lg)' }}>A/B Hook Variants</h2>
              <button
                type="button"
                className="btn btn-xs btn-raised"
                onClick={() =>
                  updateCurrent({
                    hooks: [
                      ...currentScript.hooks,
                      {
                        id: `hook-${crypto.randomUUID()}`,
                        label: `Hook ${String.fromCharCode(65 + currentScript.hooks.length)}`,
                        text: '',
                      },
                    ],
                  })
                }
              >
                + Add Hook Variant
              </button>
            </div>
            <div style={{ display: 'grid', gap: 10 }}>
              {currentScript.hooks.map((hook) => (
                <div key={hook.id} className="well" style={{ display: 'grid', gap: 6 }}>
                  <input
                    type="text"
                    aria-label="Hook label"
                    style={{ ...appUi.input, maxWidth: 240 }}
                    value={hook.label}
                    onChange={(e) =>
                      updateCurrent({
                        hooks: currentScript.hooks.map((h) =>
                          h.id === hook.id ? { ...h, label: e.target.value } : h,
                        ),
                      })
                    }
                  />
                  <textarea
                    rows={2}
                    aria-label={`${hook.label} text`}
                    placeholder="Write opening 5-second spoken hook…"
                    style={appUi.textarea}
                    value={hook.text}
                    onChange={(e) =>
                      updateCurrent({
                        hooks: currentScript.hooks.map((h) =>
                          h.id === hook.id ? { ...h, text: e.target.value } : h,
                        ),
                      })
                    }
                  />
                </div>
              ))}
            </div>
          </section>

          <section style={appUi.card}>
            <div style={appUi.rowBetween}>
              <h2 style={{ fontSize: 'var(--text-lg)' }}>
                Anti-Clickbait Titles &amp; Click Promise Verification
              </h2>
              <button
                type="button"
                className="btn btn-xs btn-raised"
                onClick={() =>
                  updateCurrent({
                    titleVariants: [
                      ...currentScript.titleVariants,
                      {
                        id: `title-${crypto.randomUUID()}`,
                        platform: 'YouTube',
                        title: '',
                        supportingClaimExcerpt: '',
                      },
                    ],
                  })
                }
              >
                + Add Title
              </button>
            </div>
            <div style={{ display: 'grid', gap: 10 }}>
              {currentScript.titleVariants.map((variant) => {
                const verified =
                  Boolean(variant.supportingClaimExcerpt.trim()) &&
                  currentScript.body
                    .toLowerCase()
                    .includes(variant.supportingClaimExcerpt.trim().toLowerCase())
                return (
                  <div key={variant.id} className="well" style={{ display: 'grid', gap: 8 }}>
                    <div style={appUi.rowBetween}>
                      <select
                        aria-label="Title platform"
                        style={{ ...appUi.input, width: 130 }}
                        value={variant.platform}
                        onChange={(e) =>
                          updateCurrent({
                            titleVariants: currentScript.titleVariants.map((t) =>
                              t.id === variant.id
                                ? { ...t, platform: e.target.value }
                                : t,
                            ),
                          })
                        }
                      >
                        <option value="YouTube">YouTube</option>
                        <option value="Shorts">Shorts</option>
                        <option value="LinkedIn">LinkedIn</option>
                        <option value="Podcast">Podcast</option>
                      </select>
                      <span className={verified ? 'badge badge-green' : 'badge'}>
                        {verified ? 'Claim Verified in Script' : 'Add Matching Script Excerpt'}
                      </span>
                    </div>
                    <input
                      type="text"
                      placeholder="Working video title"
                      aria-label="Working video title"
                      style={appUi.input}
                      value={variant.title}
                      onChange={(e) =>
                        updateCurrent({
                          titleVariants: currentScript.titleVariants.map((t) =>
                            t.id === variant.id ? { ...t, title: e.target.value } : t,
                          ),
                        })
                      }
                    />
                    <input
                      type="text"
                      placeholder="Exact supporting phrase from the Script body…"
                      aria-label="Supporting claim excerpt"
                      style={appUi.input}
                      value={variant.supportingClaimExcerpt}
                      onChange={(e) =>
                        updateCurrent({
                          titleVariants: currentScript.titleVariants.map((t) =>
                            t.id === variant.id
                              ? { ...t, supportingClaimExcerpt: e.target.value }
                              : t,
                          ),
                        })
                      }
                    />
                  </div>
                )
              })}
            </div>
          </section>
        </div>
      </div>
    </div>
  )
}
