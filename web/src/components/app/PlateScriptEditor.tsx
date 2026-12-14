import {
  BlockquotePlugin,
  BoldPlugin,
  CodePlugin,
  H1Plugin,
  H2Plugin,
  H3Plugin,
  HighlightPlugin,
  HorizontalRulePlugin,
  ItalicPlugin,
  StrikethroughPlugin,
} from '@platejs/basic-nodes/react'
import { CalloutPlugin } from '@platejs/callout/react'
import { useComboboxInput, useHTMLInputCursorState } from '@platejs/combobox/react'
import { SlashInputPlugin, SlashPlugin } from '@platejs/slash-command/react'
import type { TElement, TText, Value } from 'platejs'
import {
  createPlatePlugin,
  ParagraphPlugin,
  Plate,
  PlateContent,
  PlateElement,
  type PlateElementProps,
  PlateLeaf,
  type PlateLeafProps,
  useEditorRef,
  useEditorSelector,
  usePlateEditor,
} from 'platejs/react'
import {
  createContext,
  type KeyboardEvent as ReactKeyboardEvent,
  type RefObject,
  type SyntheticEvent,
  useContext,
  useEffect,
  useId,
  useImperativeHandle,
  useMemo,
  useRef,
  useState,
} from 'react'
import { createPortal } from 'react-dom'
import { PlusIcon, SparklesIcon, TrashIcon } from './AppIcons'
import { StatusPill } from './AppPrimitives'

export interface ScriptHookVariant {
  id: string
  label: string
  text: string
}

export interface ScriptTitleVariant {
  id: string
  platform: string
  title: string
  supportingClaimExcerpt: string
}

export interface ScriptDocSnapshot {
  body: string
  hooks: ScriptHookVariant[]
  titleVariants: ScriptTitleVariant[]
}

export interface PlateScriptEditorHandle {
  focusStart: () => void
  insertHooksBlock: () => void
  insertTitlesDb: () => void
}

export interface PlateScriptEditorProps {
  scriptId: string
  initialBody: string
  initialHooks: ScriptHookVariant[]
  initialTitles: ScriptTitleVariant[]
  targetWpm: number
  bodyText: string
  syncKey?: number
  placeholder?: string
  onDocumentChange: (scriptId: string, doc: ScriptDocSnapshot) => void
  editorRef?: RefObject<PlateScriptEditorHandle | null>
}

interface StudioDocCtxValue {
  targetWpm: number
  bodyText: string
  focusIdRef: RefObject<string | null>
}

const StudioDocCtx = createContext<StudioDocCtxValue>({
  targetWpm: 145,
  bodyText: '',
  focusIdRef: { current: null },
})

interface TextLeaf extends TText {
  bold?: boolean
  italic?: boolean
  strikethrough?: boolean
  code?: boolean
  highlight?: boolean
}

type LeafMarks = Omit<TextLeaf, 'text'>

interface BlockNode extends TElement {
  type: string
  icon?: string
  autoPad?: boolean
  hooks?: ScriptHookVariant[]
  titles?: ScriptTitleVariant[]
  children: Array<TextLeaf | BlockNode>
}

const PLATFORMS = ['YouTube', 'Shorts', 'LinkedIn', 'Podcast'] as const
const STANDALONE_CUE_RE = /^\[[A-Z][A-Za-z0-9 _.:-]{1,47}\]$/
const INLINE_TOKEN_RE =
  /`([^`]+)`|\*\*\*((?:(?!\*\*\*).)+)\*\*\*|\*\*((?:(?!\*\*).)+)\*\*|==((?:(?!==).)+)==|~~((?:(?!~~).)+)~~|\*([^*]+)\*/g
const HEADING_RE = /^(#{1,3}) (.*)$/
const CALLOUT_PREFIX_RE = /^> (?:\[!NOTE\]|💡) ?(.*)$/

const uid = (p: string) => `${p}-${crypto.randomUUID()}`
const wordsOf = (t: string) =>
  t.replace(/\[[^\]]+\]/g, ' ').replace(/[#>*_`~=-]+/g, ' ').trim().split(/\s+/).filter(Boolean).length

function parseInlineMarks(text: string, inherited: LeafMarks = {}): TextLeaf[] {
  if (!text) return [{ text: '', ...inherited }]
  const leaves: TextLeaf[] = []
  let last = 0
  const re = new RegExp(INLINE_TOKEN_RE.source, 'g')
  let m = re.exec(text)
  while (m !== null) {
    if (m.index > last) leaves.push({ text: text.slice(last, m.index), ...inherited })
    if (m[1] !== undefined) {
      leaves.push({ text: m[1], ...inherited, code: true })
    } else if (m[2] !== undefined) {
      leaves.push(...parseInlineMarks(m[2], { ...inherited, bold: true, italic: true }))
    } else if (m[3] !== undefined) {
      leaves.push(...parseInlineMarks(m[3], { ...inherited, bold: true }))
    } else if (m[4] !== undefined) {
      leaves.push(...parseInlineMarks(m[4], { ...inherited, highlight: true }))
    } else if (m[5] !== undefined) {
      leaves.push(...parseInlineMarks(m[5], { ...inherited, strikethrough: true }))
    } else if (m[6] !== undefined) {
      leaves.push(...parseInlineMarks(m[6], { ...inherited, italic: true }))
    }
    last = m.index + m[0].length
    m = re.exec(text)
  }
  if (last < text.length) leaves.push({ text: text.slice(last), ...inherited })
  return leaves.length ? leaves : [{ text: '', ...inherited }]
}

function isBlockSyntaxLine(line: string): boolean {
  const trimmed = line.trim()
  return (
    HEADING_RE.test(line) ||
    /^---+$/.test(trimmed) ||
    /^> ?/.test(line) ||
    STANDALONE_CUE_RE.test(trimmed)
  )
}

function parseSingleLineBlock(line: string): BlockNode {
  const heading = HEADING_RE.exec(line)
  if (heading) {
    const level = heading[1]?.length ?? 1
    const content = heading[2] ?? ''
    return { type: `h${level}`, children: parseInlineMarks(content) }
  }
  const trimmed = line.trim()
  if (/^---+$/.test(trimmed)) {
    return { type: 'hr', children: [{ text: '' }] }
  }
  const callout = CALLOUT_PREFIX_RE.exec(line)
  if (callout) {
    return { type: 'callout', icon: '💡', children: parseInlineMarks(callout[1] ?? '') }
  }
  if (/^> ?/.test(line)) {
    return { type: 'blockquote', children: parseInlineMarks(line.replace(/^> ?/, '')) }
  }
  if (STANDALONE_CUE_RE.test(trimmed)) {
    return { type: 'cue', children: [{ text: trimmed }] }
  }
  return { type: 'p', children: parseInlineMarks(line) }
}

function parseChunk(chunk: string): BlockNode[] {
  if (chunk === '') return [{ type: 'p', children: [{ text: '' }] }]
  const lines = chunk.split('\n')
  if (lines.length === 1) return [parseSingleLineBlock(lines[0] ?? '')]

  const allQuoted = lines.every((l) => /^> ?/.test(l))
  if (allQuoted) {
    const first = lines[0] ?? ''
    const callout = CALLOUT_PREFIX_RE.exec(first)
    if (callout) {
      const rest = lines.slice(1).map((l) => l.replace(/^> ?/, ''))
      return [
        {
          type: 'callout',
          icon: '💡',
          children: parseInlineMarks([callout[1] ?? '', ...rest].join('\n')),
        },
      ]
    }
    const stripped = lines.map((l) => l.replace(/^> ?/, '')).join('\n')
    return [{ type: 'blockquote', children: parseInlineMarks(stripped) }]
  }

  if (lines.some(isBlockSyntaxLine)) {
    return lines.map((l) => (l === '' ? { type: 'p', children: [{ text: '' }] } : parseSingleLineBlock(l)))
  }

  return [{ type: 'p', children: parseInlineMarks(chunk) }]
}

export function scriptBodyToPlateValue(body: string): Value {
  const norm = body.replace(/\r\n?/g, '\n')
  if (!norm) return [{ type: 'p', children: [{ text: '' }] }]
  const nodes: BlockNode[] = []
  for (const chunk of norm.split('\n\n')) {
    nodes.push(...parseChunk(chunk))
  }
  return (nodes.length ? nodes : [{ type: 'p', children: [{ text: '' }] }]) as Value
}

function serializeLeaf(leaf: TextLeaf): string {
  const raw = leaf.text ?? ''
  if (!raw) return ''
  let out = raw
  if (leaf.code) out = `\`${out}\``
  if (leaf.highlight) out = `==${out}==`
  if (leaf.strikethrough) out = `~~${out}~~`
  if (leaf.italic) out = `*${out}*`
  if (leaf.bold) out = `**${out}**`
  return out
}

function serializeChildren(children: unknown[]): string {
  let out = ''
  for (const child of children) {
    if (!child || typeof child !== 'object') continue
    const rec = child as Record<string, unknown>
    if (rec.type === 'slash_input') continue
    if (typeof rec.text === 'string') {
      out += serializeLeaf(rec as unknown as TextLeaf)
    } else if (Array.isArray(rec.children)) {
      out += serializeChildren(rec.children)
    }
  }
  return out
}

export function plateValueToScriptBody(value: Value): string {
  if (!Array.isArray(value) || value.length === 0) return ''
  const blocks: string[] = []
  for (const node of value) {
    const rec = node as unknown as Record<string, unknown>
    const type = typeof rec.type === 'string' ? rec.type : 'p'
    if (type === 'hooks_block' || type === 'titles_db') continue
    const text = Array.isArray(rec.children) ? serializeChildren(rec.children) : ''
    if (type === 'hr') {
      blocks.push('---')
    } else if (type === 'h1') {
      blocks.push(`# ${text}`)
    } else if (type === 'h2') {
      blocks.push(`## ${text}`)
    } else if (type === 'h3') {
      blocks.push(`### ${text}`)
    } else if (type === 'callout') {
      const lines = text.split('\n')
      blocks.push([`> 💡 ${lines[0] ?? ''}`, ...lines.slice(1).map((l) => `> ${l}`)].join('\n'))
    } else if (type === 'blockquote') {
      blocks.push(
        text
          .split('\n')
          .map((l) => `> ${l}`)
          .join('\n'),
      )
    } else {
      blocks.push(text)
    }
  }
  if (blocks.length === 0 || (blocks.length === 1 && blocks[0] === '')) return ''
  return blocks.join('\n\n')
}

export function composeScriptDocument(
  body: string,
  hooks: ScriptHookVariant[],
  titleVariants: ScriptTitleVariant[],
): Value {
  const nodes = [...(scriptBodyToPlateValue(body) as unknown as BlockNode[])]
  let appended = false
  if (hooks.length > 0) {
    nodes.push({
      type: 'hooks_block',
      hooks: hooks.map((h) => ({ ...h })),
      children: [{ text: '' }],
    })
    appended = true
  }
  if (titleVariants.length > 0) {
    nodes.push({
      type: 'titles_db',
      titles: titleVariants.map((t) => ({ ...t })),
      children: [{ text: '' }],
    })
    appended = true
  }
  if (appended) {
    nodes.push({ type: 'p', autoPad: true, children: [{ text: '' }] })
  }
  return nodes as Value
}

function readHooksArray(raw: unknown): ScriptHookVariant[] {
  if (!Array.isArray(raw)) return []
  const out: ScriptHookVariant[] = []
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue
    const rec = item as Record<string, unknown>
    if (typeof rec.id !== 'string') continue
    out.push({
      id: rec.id,
      label: typeof rec.label === 'string' ? rec.label : '',
      text: typeof rec.text === 'string' ? rec.text : '',
    })
  }
  return out
}

function readTitlesArray(raw: unknown): ScriptTitleVariant[] {
  if (!Array.isArray(raw)) return []
  const out: ScriptTitleVariant[] = []
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue
    const rec = item as Record<string, unknown>
    if (typeof rec.id !== 'string') continue
    out.push({
      id: rec.id,
      platform: typeof rec.platform === 'string' ? rec.platform : PLATFORMS[0],
      title: typeof rec.title === 'string' ? rec.title : '',
      supportingClaimExcerpt:
        typeof rec.supportingClaimExcerpt === 'string' ? rec.supportingClaimExcerpt : '',
    })
  }
  return out
}

export function extractScriptDocument(value: Value): ScriptDocSnapshot {
  const hooks: ScriptHookVariant[] = []
  const titleVariants: ScriptTitleVariant[] = []
  const prose: BlockNode[] = []

  if (Array.isArray(value)) {
    for (const node of value) {
      const rec = node as unknown as BlockNode
      if (rec.type === 'hooks_block') {
        hooks.push(...readHooksArray(rec.hooks))
      } else if (rec.type === 'titles_db') {
        titleVariants.push(...readTitlesArray(rec.titles))
      } else {
        prose.push(rec)
      }
    }
  }

  if (prose.length > 1) {
    const last = prose[prose.length - 1]
    if (
      last &&
      last.type === 'p' &&
      last.autoPad === true &&
      serializeChildren(last.children as unknown[]) === ''
    ) {
      prose.pop()
    }
  }

  return {
    body: plateValueToScriptBody(prose as unknown as Value),
    hooks,
    titleVariants,
  }
}

function cueMeta(text: string): { tone: string; icon: string } {
  if (/PAUSE/i.test(text)) return { tone: 'is-pause', icon: '⏸' }
  if (/B-?ROLL/i.test(text)) return { tone: 'is-broll', icon: '🎞' }
  if (/SLOW/i.test(text)) return { tone: 'is-slow', icon: '🐢' }
  if (/SMILE/i.test(text)) return { tone: 'is-smile', icon: '😊' }
  if (/CAM|CUT/i.test(text)) return { tone: 'is-cam', icon: '🎥' }
  return { tone: '', icon: '🎬' }
}

function removeBlockAt(editor: ReturnType<typeof useEditorRef>, idx: number) {
  if (editor.children.length <= 1) {
    editor.tf.removeNodes({ at: [idx] })
    editor.tf.insertNodes({ type: 'p', children: [{ text: '' }] }, { at: [0] })
    editor.tf.select([0, 0])
  } else {
    editor.tf.removeNodes({ at: [idx] })
  }
}

function BlockGutter({ element }: { element: TElement }) {
  const editor = useEditorRef()
  const path = editor.api.findPath(element)
  const handleRef = useRef<HTMLButtonElement | null>(null)
  const menuRef = useRef<HTMLDivElement | null>(null)
  const [menuPos, setMenuPos] = useState<{ top: number; left: number } | null>(null)

  useEffect(() => {
    if (!menuPos) return
    const onDown = (e: PointerEvent) => {
      const target = e.target as Node | null
      if (!target || menuRef.current?.contains(target) || handleRef.current?.contains(target)) return
      setMenuPos(null)
    }
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setMenuPos(null)
    }
    document.addEventListener('pointerdown', onDown)
    window.addEventListener('keydown', onKey)
    return () => {
      document.removeEventListener('pointerdown', onDown)
      window.removeEventListener('keydown', onKey)
    }
  }, [menuPos])

  if (path?.length !== 1) return null
  const idx = path[0] ?? 0
  const total = editor.children.length

  const handleAdd = () => {
    const curPath = editor.api.findPath(element)
    if (curPath?.length !== 1) return
    const nextIdx = (curPath[0] ?? 0) + 1
    editor.tf.insertNodes({ type: 'p', children: [{ text: '' }] }, { at: [nextIdx] })
    editor.tf.select([nextIdx, 0])
    editor.tf.focus()
    editor.tf.insertText('/')
  }

  const toggleMenu = () => {
    if (menuPos) {
      setMenuPos(null)
      return
    }
    const rect = handleRef.current?.getBoundingClientRect()
    if (!rect) return
    setMenuPos({
      top: Math.min(window.innerHeight - 128, rect.bottom + 4),
      left: Math.max(8, Math.min(window.innerWidth - 160, rect.left)),
    })
  }

  const moveBlock = (delta: -1 | 1) => {
    const curPath = editor.api.findPath(element)
    if (curPath?.length !== 1) return
    const from = curPath[0] ?? 0
    const to = from + delta
    if (to < 0 || to >= editor.children.length) return
    editor.tf.moveNodes({ at: [from], to: [to] })
    setMenuPos(null)
  }

  const deleteBlock = () => {
    const curPath = editor.api.findPath(element)
    if (curPath?.length !== 1) return
    removeBlockAt(editor, curPath[0] ?? 0)
    setMenuPos(null)
  }

  const menu =
    menuPos && typeof document !== 'undefined'
      ? createPortal(
          <div
            ref={menuRef}
            className="pl-blk-menu"
            role="menu"
            aria-label="Block actions"
            style={{ position: 'fixed', top: menuPos.top, left: menuPos.left }}
            onMouseDown={(e) => e.preventDefault()}
          >
            <button
              type="button"
              role="menuitem"
              className="pl-slash-item"
              disabled={idx <= 0}
              onClick={() => moveBlock(-1)}
            >
              Move up
            </button>
            <button
              type="button"
              role="menuitem"
              className="pl-slash-item"
              disabled={idx >= total - 1}
              onClick={() => moveBlock(1)}
            >
              Move down
            </button>
            <button
              type="button"
              role="menuitem"
              className="pl-slash-item"
              onClick={deleteBlock}
            >
              Delete
            </button>
          </div>,
          document.body,
        )
      : null

  return (
    <span className="pl-gutter" contentEditable={false}>
      <button
        type="button"
        tabIndex={-1}
        className="pl-tb-btn"
        aria-label="Add block below"
        title="Add block (/)"
        onMouseDown={(e) => e.preventDefault()}
        onClick={handleAdd}
      >
        +
      </button>
      <button
        ref={handleRef}
        type="button"
        tabIndex={-1}
        className="pl-tb-btn"
        aria-label="Block actions"
        aria-haspopup="menu"
        aria-expanded={menuPos !== null}
        title="Move or delete block"
        onMouseDown={(e) => e.preventDefault()}
        onClick={toggleMenu}
      >
        ⋮⋮
      </button>
      {menu}
    </span>
  )
}

function stopEmbedEvent(e: SyntheticEvent) {
  e.stopPropagation()
}

function handleEmbedKeyDown(e: ReactKeyboardEvent) {
  if ((e.metaKey || e.ctrlKey) && (e.key.toLowerCase() === 's' || e.key.toLowerCase() === 'k')) {
    return
  }
  e.stopPropagation()
}

const EMBED_EVENT_HANDLERS = {
  onMouseDown: stopEmbedEvent,
  onBeforeInput: stopEmbedEvent,
  onCopy: stopEmbedEvent,
  onCut: stopEmbedEvent,
  onPaste: stopEmbedEvent,
  onKeyDown: handleEmbedKeyDown,
}

function HookBody({
  inputRef,
  label,
  value,
  onVal,
}: {
  inputRef: (el: HTMLTextAreaElement | null) => void
  label: string
  value: string
  onVal: (v: string) => void
}) {
  const localRef = useRef<HTMLTextAreaElement | null>(null)
  useEffect(() => {
    const el = localRef.current
    if (!el || value.length < 0) return
    el.style.height = 'auto'
    el.style.height = `${el.scrollHeight}px`
  }, [value])
  return (
    <textarea
      ref={(el) => {
        localRef.current = el
        inputRef(el)
      }}
      rows={2}
      aria-label={`${label || 'Hook'} text`}
      placeholder="Write opening 5-second spoken hook…"
      className="pl-hk-body"
      value={value}
      onChange={(e) => onVal(e.target.value)}
    />
  )
}

function HooksBlockElement(props: PlateElementProps) {
  const editor = useEditorRef()
  const { targetWpm, focusIdRef } = useContext(StudioDocCtx)
  const hooks = readHooksArray((props.element as unknown as BlockNode).hooks)
  const bodyRefs = useRef<Map<string, HTMLTextAreaElement>>(new Map())

  useEffect(() => {
    const targetId = focusIdRef.current
    if (!targetId || !hooks.some((h) => h.id === targetId)) return
    let raf2 = 0
    const raf1 = window.requestAnimationFrame(() => {
      raf2 = window.requestAnimationFrame(() => {
        const el = bodyRefs.current.get(targetId)
        if (!el) return
        el.focus()
        el.scrollIntoView({ block: 'nearest' })
        focusIdRef.current = null
      })
    })
    return () => {
      window.cancelAnimationFrame(raf1)
      window.cancelAnimationFrame(raf2)
    }
  }, [hooks, focusIdRef])

  const setHooks = (next: ScriptHookVariant[]) => {
    const path = editor.api.findPath(props.element)
    if (!path) return
    if (next.length === 0) {
      removeBlockAt(editor, path[0] ?? 0)
      return
    }
    editor.tf.setNodes({ hooks: next } as Partial<TElement>, { at: path })
  }

  const patchHook = (id: string, patch: Partial<ScriptHookVariant>) =>
    setHooks(hooks.map((h) => (h.id === id ? { ...h, ...patch } : h)))

  const addHook = () => {
    const id = uid('hook')
    focusIdRef.current = id
    setHooks([
      ...hooks,
      { id, label: `Hook ${String.fromCharCode(65 + (hooks.length % 26))}`, text: '' },
    ])
  }

  const promoteHook = (h: ScriptHookVariant) => {
    const intro = h.text.trim()
    if (!intro) return
    editor.tf.insertNodes({ type: 'p', children: [{ text: intro }] }, { at: [0] })
    editor.tf.select([0, 0])
    editor.tf.focus()
  }

  const removeBlock = () => {
    const path = editor.api.findPath(props.element)
    if (!path) return
    removeBlockAt(editor, path[0] ?? 0)
  }

  return (
    <PlateElement {...props} className="pl-block pl-embed">
      <BlockGutter element={props.element} />
      <div contentEditable={false} className="pl-embed-box" {...EMBED_EVENT_HANDLERS}>
        <div className="pl-embed-hd">
          <span aria-hidden="true">🪝</span>
          <span className="dapp-grow">
            A/B Hook Variants <span className="dapp-muted tabular">{hooks.length}</span>
          </span>
          <span className="dapp-muted tabular">Target ≤ 5.0s @ {targetWpm} WPM</span>
          <button
            type="button"
            className="pl-embed-rm dapp-btn dapp-btn-ghost dapp-btn-sm"
            aria-label="Remove A/B Hook Variants block"
            title="Remove block"
            onClick={removeBlock}
          >
            <TrashIcon />
          </button>
        </div>

        <div className="pl-hk-grid">
          {hooks.map((h) => {
            const hw = wordsOf(h.text)
            const sec = hw ? Math.round((hw / targetWpm) * 600) / 10 : 0
            const tone = !hw ? '' : sec <= 5 ? ' g' : sec > 5.5 ? ' a' : ' b'
            return (
              <div key={h.id} className={`pl-hk${tone}`}>
                <div className="pl-hk-hd">
                  <input
                    aria-label="Hook label"
                    className="pl-inline-inp pl-hk-lbl"
                    value={h.label}
                    onChange={(e) => patchHook(h.id, { label: e.target.value })}
                  />
                  <span className="dapp-muted tabular">
                    {hw ? `~${sec.toFixed(1)}s` : '0.0s'} · {targetWpm} WPM
                  </span>
                  <span className="pl-hk-act">
                    <button
                      type="button"
                      className="dapp-btn dapp-btn-ghost dapp-btn-sm"
                      disabled={!h.text.trim()}
                      title="Promote to Script intro"
                      onClick={() => promoteHook(h)}
                    >
                      <SparklesIcon />
                      Promote
                    </button>
                    <button
                      type="button"
                      className="dapp-btn dapp-btn-ghost dapp-btn-sm"
                      aria-label={`Delete ${h.label || 'hook'}`}
                      title="Delete hook"
                      onClick={() => setHooks(hooks.filter((x) => x.id !== h.id))}
                    >
                      <TrashIcon />
                    </button>
                  </span>
                </div>
                <HookBody
                  inputRef={(el) => {
                    if (el) bodyRefs.current.set(h.id, el)
                    else bodyRefs.current.delete(h.id)
                  }}
                  label={h.label}
                  value={h.text}
                  onVal={(text) => patchHook(h.id, { text })}
                />
              </div>
            )
          })}
        </div>

        <button type="button" className="pl-add-row" onClick={addHook}>
          <PlusIcon />
          Add hook variant
        </button>
      </div>
      <span className="pl-void-ch" aria-hidden="true">
        {props.children}
      </span>
    </PlateElement>
  )
}

function TitlesDbElement(props: PlateElementProps) {
  const editor = useEditorRef()
  const { bodyText, focusIdRef } = useContext(StudioDocCtx)
  const titles = readTitlesArray((props.element as unknown as BlockNode).titles)
  const titleRefs = useRef<Map<string, HTMLInputElement>>(new Map())

  useEffect(() => {
    const targetId = focusIdRef.current
    if (!targetId || !titles.some((t) => t.id === targetId)) return
    let raf2 = 0
    const raf1 = window.requestAnimationFrame(() => {
      raf2 = window.requestAnimationFrame(() => {
        const el = titleRefs.current.get(targetId)
        if (!el) return
        el.focus()
        el.scrollIntoView({ block: 'nearest' })
        focusIdRef.current = null
      })
    })
    return () => {
      window.cancelAnimationFrame(raf1)
      window.cancelAnimationFrame(raf2)
    }
  }, [titles, focusIdRef])

  const setTitles = (next: ScriptTitleVariant[]) => {
    const path = editor.api.findPath(props.element)
    if (!path) return
    if (next.length === 0) {
      removeBlockAt(editor, path[0] ?? 0)
      return
    }
    editor.tf.setNodes({ titles: next } as Partial<TElement>, { at: path })
  }

  const patchTitle = (id: string, patch: Partial<ScriptTitleVariant>) =>
    setTitles(titles.map((t) => (t.id === id ? { ...t, ...patch } : t)))

  const addTitle = () => {
    const id = uid('title')
    focusIdRef.current = id
    setTitles([
      ...titles,
      { id, platform: PLATFORMS[0], title: '', supportingClaimExcerpt: '' },
    ])
  }

  const removeBlock = () => {
    const path = editor.api.findPath(props.element)
    if (!path) return
    removeBlockAt(editor, path[0] ?? 0)
  }

  const bodyLower = bodyText.toLowerCase()
  const verifiedCount = titles.filter((v) => {
    const ex = v.supportingClaimExcerpt.trim()
    return Boolean(ex) && bodyLower.includes(ex.toLowerCase())
  }).length

  return (
    <PlateElement {...props} className="pl-block pl-embed">
      <BlockGutter element={props.element} />
      <div contentEditable={false} className="pl-embed-box pl-embed-db" {...EMBED_EVENT_HANDLERS}>
        <div className="pl-embed-hd">
          <span aria-hidden="true">🏷</span>
          <span className="dapp-grow">Anti-Clickbait Titles</span>
          <span className="dapp-muted tabular">
            {verifiedCount}/{titles.length} verified
          </span>
          <button
            type="button"
            className="pl-embed-rm dapp-btn dapp-btn-ghost dapp-btn-sm"
            aria-label="Remove Anti-Clickbait Titles block"
            title="Remove block"
            onClick={removeBlock}
          >
            <TrashIcon />
          </button>
        </div>

        <div className="pl-db">
          <div className="pl-db-hd">
            <span>Platform</span>
            <span>Working Title</span>
            <span>Supporting Claim in Script</span>
            <span>Click Promise</span>
            <span />
          </div>
          {titles.map((v) => {
            const ex = v.supportingClaimExcerpt.trim()
            const ok = Boolean(ex) && bodyLower.includes(ex.toLowerCase())
            return (
              <div key={v.id} className="pl-db-row">
                <select
                  aria-label="Platform"
                  className="pl-db-sel"
                  value={v.platform}
                  onChange={(e) => patchTitle(v.id, { platform: e.target.value })}
                >
                  {PLATFORMS.map((p) => (
                    <option key={p} value={p}>
                      {p}
                    </option>
                  ))}
                </select>
                <input
                  ref={(el) => {
                    if (el) titleRefs.current.set(v.id, el)
                    else titleRefs.current.delete(v.id)
                  }}
                  className="pl-inline-inp pl-db-ti"
                  placeholder="Working title…"
                  aria-label="Working title"
                  value={v.title}
                  onChange={(e) => patchTitle(v.id, { title: e.target.value })}
                />
                <input
                  className="pl-inline-inp pl-db-ex"
                  placeholder="Exact phrase from Script…"
                  aria-label="Supporting Script excerpt"
                  value={v.supportingClaimExcerpt}
                  onChange={(e) => patchTitle(v.id, { supportingClaimExcerpt: e.target.value })}
                />
                <StatusPill tone={ok ? 'green' : 'amber'} dot>
                  {ok ? 'Verified' : 'Add excerpt'}
                </StatusPill>
                <button
                  type="button"
                  className="pl-row-del dapp-btn dapp-btn-ghost dapp-btn-sm"
                  aria-label={`Delete ${v.title || 'title'}`}
                  title="Delete title"
                  onClick={() => setTitles(titles.filter((x) => x.id !== v.id))}
                >
                  <TrashIcon />
                </button>
              </div>
            )
          })}
        </div>

        <button type="button" className="pl-add-row" onClick={addTitle}>
          <PlusIcon />
          New title
        </button>
      </div>
      <span className="pl-void-ch" aria-hidden="true">
        {props.children}
      </span>
    </PlateElement>
  )
}

function ParagraphElement(props: PlateElementProps) {
  return (
    <PlateElement {...props} as="div" className="pl-block slate-p">
      <BlockGutter element={props.element} />
      {props.children}
    </PlateElement>
  )
}

function H1Element(props: PlateElementProps) {
  return (
    <PlateElement {...props} as="h1" className="pl-block slate-h1">
      <BlockGutter element={props.element} />
      {props.children}
    </PlateElement>
  )
}

function H2Element(props: PlateElementProps) {
  return (
    <PlateElement {...props} as="h2" className="pl-block slate-h2">
      <BlockGutter element={props.element} />
      {props.children}
    </PlateElement>
  )
}

function H3Element(props: PlateElementProps) {
  return (
    <PlateElement {...props} as="h3" className="pl-block slate-h3">
      <BlockGutter element={props.element} />
      {props.children}
    </PlateElement>
  )
}

function BlockquoteElement(props: PlateElementProps) {
  return (
    <PlateElement {...props} as="blockquote" className="pl-block slate-blockquote">
      <BlockGutter element={props.element} />
      {props.children}
    </PlateElement>
  )
}

function CalloutElement(props: PlateElementProps) {
  const icon = typeof props.element.icon === 'string' ? props.element.icon : '💡'
  return (
    <PlateElement {...props} className="pl-block slate-callout">
      <BlockGutter element={props.element} />
      <span contentEditable={false} aria-hidden="true">
        {icon}
      </span>
      <div className="dapp-grow">{props.children}</div>
    </PlateElement>
  )
}

function HrElement(props: PlateElementProps) {
  return (
    <PlateElement {...props} className="pl-block">
      <BlockGutter element={props.element} />
      <div contentEditable={false}>
        <hr className="slate-hr" />
      </div>
      {props.children}
    </PlateElement>
  )
}

function StageCueElement(props: PlateElementProps) {
  const raw = serializeChildren(props.element.children as unknown[])
  const { tone, icon } = cueMeta(raw)
  return (
    <PlateElement {...props} className={`pl-block slate-cue${tone ? ` ${tone}` : ''}`}>
      <BlockGutter element={props.element} />
      <span contentEditable={false} aria-hidden="true">
        {icon}
      </span>
      <span>{props.children}</span>
    </PlateElement>
  )
}

function CodeLeaf(props: PlateLeafProps) {
  return (
    <PlateLeaf {...props} as="code" className="slate-code">
      {props.children}
    </PlateLeaf>
  )
}

function HighlightLeaf(props: PlateLeafProps) {
  return (
    <PlateLeaf {...props} as="mark" className="slate-highlight">
      {props.children}
    </PlateLeaf>
  )
}

const StageCuePlugin = createPlatePlugin({
  key: 'cue',
  node: { isElement: true },
}).withComponent(StageCueElement)

const HooksBlockPlugin = createPlatePlugin({
  key: 'hooks_block',
  node: { isElement: true, isVoid: true },
}).withComponent(HooksBlockElement)

const TitlesDbPlugin = createPlatePlugin({
  key: 'titles_db',
  node: { isElement: true, isVoid: true },
}).withComponent(TitlesDbElement)

type SlashGroup = 'Stage Cues' | 'Basic Blocks' | 'Packaging'

interface SlashItem {
  id: string
  group: SlashGroup
  icon: string
  label: string
  detail: string
  keywords: string
  focusAfter?: boolean
  run: (editor: ReturnType<typeof useEditorRef>, focusIdRef: RefObject<string | null>) => void
}

function insertBlockAndFocusNext(
  editor: ReturnType<typeof useEditorRef>,
  node: Record<string, unknown>,
  focusNext = true,
) {
  const entry = editor.api.block()
  if (!entry) {
    editor.tf.insertNodes([
      node as TElement,
      { type: 'p', autoPad: true, children: [{ text: '' }] } as TElement,
    ])
    return
  }
  const [, path] = entry
  const idx = path[0] ?? 0
  const isTopLevelEmpty = path.length === 1 && editor.api.string(path).trim() === ''
  const needsTrailing = idx >= editor.children.length - 1
  if (isTopLevelEmpty) {
    editor.tf.removeNodes({ at: [idx] })
    const toInsert: TElement[] = needsTrailing
      ? [node as TElement, { type: 'p', autoPad: !focusNext, children: [{ text: '' }] } as TElement]
      : [node as TElement]
    editor.tf.insertNodes(toInsert, { at: [idx] })
    if (focusNext) {
      editor.tf.select([idx + 1, 0])
      editor.tf.focus()
    }
  } else {
    const toInsert: TElement[] = needsTrailing
      ? [node as TElement, { type: 'p', autoPad: !focusNext, children: [{ text: '' }] } as TElement]
      : [node as TElement]
    editor.tf.insertNodes(toInsert, { at: [idx + 1] })
    if (focusNext) {
      editor.tf.select([idx + 2, 0])
      editor.tf.focus()
    }
  }
}

const SLASH_ITEMS: SlashItem[] = [
  {
    id: 'cue-pause',
    group: 'Stage Cues',
    icon: '⏸',
    label: 'Pause 2s',
    detail: '[PAUSE 2s]',
    keywords: 'pause beat breath cue',
    run: (ed) => insertBlockAndFocusNext(ed, { type: 'cue', children: [{ text: '[PAUSE 2s]' }] }),
  },
  {
    id: 'cue-broll',
    group: 'Stage Cues',
    icon: '🎞',
    label: 'B-Roll',
    detail: '[B-ROLL]',
    keywords: 'broll cutaway footage cue',
    run: (ed) => insertBlockAndFocusNext(ed, { type: 'cue', children: [{ text: '[B-ROLL]' }] }),
  },
  {
    id: 'cue-slow',
    group: 'Stage Cues',
    icon: '🐢',
    label: 'Slow Down',
    detail: '[SLOW DOWN]',
    keywords: 'slow pace emphasis cue',
    run: (ed) => insertBlockAndFocusNext(ed, { type: 'cue', children: [{ text: '[SLOW DOWN]' }] }),
  },
  {
    id: 'cue-smile',
    group: 'Stage Cues',
    icon: '😊',
    label: 'Smile',
    detail: '[SMILE]',
    keywords: 'smile energy delivery cue',
    run: (ed) => insertBlockAndFocusNext(ed, { type: 'cue', children: [{ text: '[SMILE]' }] }),
  },
  {
    id: 'cue-cam',
    group: 'Stage Cues',
    icon: '🎥',
    label: 'Cut to Camera B',
    detail: '[CUT TO CAMERA B]',
    keywords: 'camera angle cut b-cam cue',
    run: (ed) =>
      insertBlockAndFocusNext(ed, { type: 'cue', children: [{ text: '[CUT TO CAMERA B]' }] }),
  },
  {
    id: 'blk-h1',
    group: 'Basic Blocks',
    icon: 'H1',
    label: 'Heading 1',
    detail: 'Section title',
    keywords: 'h1 title heading large',
    run: (ed) => {
      ed.tf.setNodes({ type: 'h1' })
      ed.tf.focus()
    },
  },
  {
    id: 'blk-h2',
    group: 'Basic Blocks',
    icon: 'H2',
    label: 'Heading 2',
    detail: 'Scene heading',
    keywords: 'h2 subtitle heading medium',
    run: (ed) => {
      ed.tf.setNodes({ type: 'h2' })
      ed.tf.focus()
    },
  },
  {
    id: 'blk-h3',
    group: 'Basic Blocks',
    icon: 'H3',
    label: 'Heading 3',
    detail: 'Beat heading',
    keywords: 'h3 subheading small',
    run: (ed) => {
      ed.tf.setNodes({ type: 'h3' })
      ed.tf.focus()
    },
  },
  {
    id: 'blk-callout',
    group: 'Basic Blocks',
    icon: '💡',
    label: 'Director Callout',
    detail: 'Highlighted production note',
    keywords: 'callout note director tip box',
    run: (ed) => {
      ed.tf.setNodes({ type: 'callout', icon: '💡' })
      ed.tf.focus()
    },
  },
  {
    id: 'blk-quote',
    group: 'Basic Blocks',
    icon: '❝',
    label: 'Quote',
    detail: 'Spoken pull quote',
    keywords: 'blockquote quote citation',
    run: (ed) => {
      ed.tf.setNodes({ type: 'blockquote' })
      ed.tf.focus()
    },
  },
  {
    id: 'blk-hr',
    group: 'Basic Blocks',
    icon: '—',
    label: 'Scene Divider',
    detail: 'Horizontal rule',
    keywords: 'hr divider line break scene',
    run: (ed) => insertBlockAndFocusNext(ed, { type: 'hr', children: [{ text: '' }] }),
  },
  {
    id: 'pkg-hook',
    group: 'Packaging',
    icon: '🪝',
    label: 'A/B Hook Variants',
    detail: 'Inline hook block',
    keywords: 'hook ab intro opening 5s packaging',
    focusAfter: false,
    run: (ed, focusIdRef) => {
      const id = uid('hook')
      focusIdRef.current = id
      insertBlockAndFocusNext(
        ed,
        {
          type: 'hooks_block',
          hooks: [{ id, label: 'Hook A', text: '' }],
          children: [{ text: '' }],
        },
        false,
      )
    },
  },
  {
    id: 'pkg-title',
    group: 'Packaging',
    icon: '🏷',
    label: 'Anti-Clickbait Titles',
    detail: 'Inline database',
    keywords: 'title clickbait promise youtube database packaging',
    focusAfter: false,
    run: (ed, focusIdRef) => {
      const id = uid('title')
      focusIdRef.current = id
      insertBlockAndFocusNext(
        ed,
        {
          type: 'titles_db',
          titles: [{ id, platform: PLATFORMS[0], title: '', supportingClaimExcerpt: '' }],
          children: [{ text: '' }],
        },
        false,
      )
    },
  },
]

function SlashInputElement(props: PlateElementProps) {
  const editor = useEditorRef()
  const { focusIdRef } = useContext(StudioDocCtx)
  const listId = useId()
  const inputRef = useRef<HTMLInputElement | null>(null)
  const [search, setSearch] = useState('')
  const [activeIdx, setActiveIdx] = useState(0)
  const [menuPos, setMenuPos] = useState<{ top: number; left: number } | null>(null)
  const searchRef = useRef('')
  searchRef.current = search

  const cursorState = useHTMLInputCursorState(inputRef)
  const { props: comboboxProps, removeInput } = useComboboxInput({
    ref: inputRef,
    cursorState,
    autoFocus: true,
    cancelInputOnEscape: true,
    cancelInputOnBackspace: true,
    cancelInputOnBlur: true,
    onCancelInput: (cause) => {
      if (cause === 'escape' || cause === 'backspace' || cause === 'manual') return
      if (cause === 'blur' && !searchRef.current) return
      editor.tf.insertNodes({ text: `/${searchRef.current}` })
    },
  })

  useEffect(() => {
    const place = () => {
      const el = inputRef.current
      if (!el) return
      const rect = el.getBoundingClientRect()
      const menuW = 304
      const menuH = 340
      const top =
        rect.bottom + 6 + menuH > window.innerHeight
          ? Math.max(8, rect.top - menuH - 6)
          : rect.bottom + 6
      const left = Math.max(8, Math.min(window.innerWidth - menuW - 8, rect.left))
      setMenuPos({ top, left })
    }
    place()
    window.addEventListener('scroll', place, true)
    window.addEventListener('resize', place)
    return () => {
      window.removeEventListener('scroll', place, true)
      window.removeEventListener('resize', place)
    }
  }, [])

  const q = search.trim().toLowerCase()
  const matches = q
    ? SLASH_ITEMS.filter((item) =>
        `${item.label} ${item.detail} ${item.keywords}`.toLowerCase().includes(q),
      )
    : SLASH_ITEMS

  const safeIdx = matches.length ? Math.min(activeIdx, matches.length - 1) : 0
  const activeOptionId = matches[safeIdx] ? `${listId}-${matches[safeIdx].id}` : undefined

  const selectItem = (item: SlashItem) => {
    removeInput(item.focusAfter !== false)
    item.run(editor, focusIdRef)
  }

  const handleKeyDown = (e: ReactKeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'Escape') {
      e.stopPropagation()
      comboboxProps.onKeyDown(e)
      return
    }
    if (e.key === 'ArrowDown' && matches.length) {
      e.preventDefault()
      setActiveIdx((i) => (i + 1) % matches.length)
      return
    }
    if (e.key === 'ArrowUp' && matches.length) {
      e.preventDefault()
      setActiveIdx((i) => (i - 1 + matches.length) % matches.length)
      return
    }
    if (e.key === 'Enter' && matches[safeIdx]) {
      e.preventDefault()
      selectItem(matches[safeIdx])
      return
    }
    comboboxProps.onKeyDown(e)
  }

  const groups: SlashGroup[] = ['Stage Cues', 'Basic Blocks', 'Packaging']

  const menu =
    menuPos && typeof document !== 'undefined'
      ? createPortal(
          <div
            id={listId}
            className="pl-slash"
            role="listbox"
            aria-label="Insert block or stage cue"
            style={{ position: 'fixed', top: menuPos.top, left: menuPos.left }}
            onMouseDown={(e) => e.preventDefault()}
          >
            {matches.length === 0 ? (
              <div className="dapp-muted">No matching blocks or stage cues</div>
            ) : (
              groups.map((group) => {
                const items = matches.filter((m) => m.group === group)
                if (!items.length) return null
                return (
                  <div key={group}>
                    <div className="pl-slash-grp">{group}</div>
                    {items.map((item) => {
                      const idx = matches.indexOf(item)
                      return (
                        <button
                          key={item.id}
                          id={`${listId}-${item.id}`}
                          type="button"
                          tabIndex={-1}
                          role="option"
                          aria-selected={idx === safeIdx}
                          className={`pl-slash-item${idx === safeIdx ? ' is-on' : ''}`}
                          onMouseEnter={() => setActiveIdx(idx)}
                          onClick={() => selectItem(item)}
                        >
                          <span aria-hidden="true">{item.icon}</span>
                          <span className="dapp-grow">{item.label}</span>
                          <span className="dapp-mono-sm">{item.detail}</span>
                        </button>
                      )
                    })}
                  </div>
                )
              })
            )}
          </div>,
          document.body,
        )
      : null

  return (
    <PlateElement {...props} as="span" className="pl-block">
      <span contentEditable={false} className="dapp-mono-pill">
        /
        <input
          ref={inputRef}
          type="text"
          role="combobox"
          aria-expanded="true"
          aria-controls={listId}
          aria-autocomplete="list"
          aria-activedescendant={activeOptionId}
          aria-label="Filter slash commands"
          placeholder="Filter blocks & cues…"
          className="pl-inline-inp"
          value={search}
          onChange={(e) => {
            setSearch(e.target.value)
            setActiveIdx(0)
          }}
          onBlur={comboboxProps.onBlur}
          onKeyDown={handleKeyDown}
        />
      </span>
      {menu}
      {props.children}
    </PlateElement>
  )
}

function FloatingToolbar() {
  const editor = useEditorRef()
  const sel = useEditorSelector((ed) => ed.selection, [])
  const marksSnapshot = useEditorSelector((ed) => ed.marks, [])
  const childrenSnapshot = useEditorSelector((ed) => ed.children, [])
  const barRef = useRef<HTMLDivElement | null>(null)
  const [pos, setPos] = useState<{ top: number; left: number } | null>(null)

  useEffect(() => {
    void marksSnapshot
    void childrenSnapshot
    const compute = () => {
      if (
        !sel ||
        (sel.anchor.offset === sel.focus.offset &&
          sel.anchor.path.join('.') === sel.focus.path.join('.'))
      ) {
        setPos(null)
        return
      }
      const domSel = window.getSelection()
      if (!domSel || domSel.isCollapsed || domSel.rangeCount === 0) {
        setPos(null)
        return
      }
      const range = domSel.getRangeAt(0)
      const container = range.commonAncestorContainer
      const el = container.nodeType === 1 ? (container as HTMLElement) : container.parentElement
      if (!el?.closest('[data-slate-editor="true"]') || el.closest('.pl-embed-box')) {
        setPos(null)
        return
      }
      const rect = range.getBoundingClientRect()
      if ((rect.width === 0 && rect.height === 0) || rect.bottom < 48 || rect.top > window.innerHeight) {
        setPos(null)
        return
      }
      const barW = barRef.current?.offsetWidth ?? 290
      const top = rect.top < 100 ? rect.bottom + 8 : rect.top - 44
      const left = Math.max(12, Math.min(window.innerWidth - barW - 12, rect.left + rect.width / 2 - barW / 2))
      setPos({ top, left })
    }
    compute()
    document.addEventListener('selectionchange', compute)
    window.addEventListener('scroll', compute, true)
    window.addEventListener('resize', compute)
    return () => {
      document.removeEventListener('selectionchange', compute)
      window.removeEventListener('scroll', compute, true)
      window.removeEventListener('resize', compute)
    }
  }, [sel, marksSnapshot, childrenSnapshot])

  if (!pos || typeof document === 'undefined') return null

  const toggleBlock = (type: string) => {
    if (type === 'blockquote') {
      const api = editor.tf as unknown as { blockquote?: { toggle?: () => void } }
      if (api.blockquote?.toggle) {
        api.blockquote.toggle()
        return
      }
    }
    if (editor.api.some({ match: { type: 'blockquote' } })) {
      const api = editor.tf as unknown as { blockquote?: { toggle?: () => void } }
      api.blockquote?.toggle?.()
    }
    const active = editor.api.some({ match: { type } })
    editor.tf.setNodes(active ? { type: 'p' } : type === 'callout' ? { type, icon: '💡' } : { type })
  }

  const marks: Array<[string, string, string]> = [
    ['bold', 'B', 'Bold'],
    ['italic', 'I', 'Italic'],
    ['strikethrough', 'S', 'Strikethrough'],
    ['code', '</>', 'Inline code'],
    ['highlight', 'Hi', 'Highlight'],
  ]

  const blocks: Array<[string, string, string]> = [
    ['h2', 'H2', 'Heading 2'],
    ['blockquote', '❝', 'Quote'],
    ['callout', '💡', 'Director Callout'],
  ]

  return createPortal(
    <div
      ref={barRef}
      className="pl-float"
      role="toolbar"
      aria-label="Text formatting"
      style={{ top: pos.top, left: pos.left }}
      onMouseDown={(e) => e.preventDefault()}
    >
      {marks.map(([key, label, title]) => {
        const active = editor.api.hasMark(key)
        return (
          <button
            key={key}
            type="button"
            title={title}
            aria-label={title}
            aria-pressed={active}
            className={`pl-tb-btn${active ? ' is-on' : ''}`}
            onClick={() => editor.tf.toggleMark(key)}
          >
            {label}
          </button>
        )
      })}
      {blocks.map(([type, label, title]) => {
        const active = editor.api.some({ match: { type } })
        return (
          <button
            key={type}
            type="button"
            title={title}
            aria-label={title}
            aria-pressed={active}
            className={`pl-tb-btn${active ? ' is-on' : ''}`}
            onClick={() => toggleBlock(type)}
          >
            {label}
          </button>
        )
      })}
    </div>,
    document.body,
  )
}

function appendOrInsertEmbed(
  editor: {
    children: Value
    tf: { insertNodes: (nodes: TElement | TElement[], options?: { at?: number[] }) => void }
  },
  node: Record<string, unknown>,
) {
  const len = editor.children.length
  const last = editor.children[len - 1] as unknown as BlockNode | undefined
  const lastIsEmptyPad =
    last &&
    last.type === 'p' &&
    last.autoPad === true &&
    serializeChildren(last.children as unknown[]) === ''
  if (lastIsEmptyPad) {
    editor.tf.insertNodes(node as TElement, { at: [len - 1] })
  } else {
    editor.tf.insertNodes(
      [node as TElement, { type: 'p', autoPad: true, children: [{ text: '' }] } as TElement],
      { at: [len] },
    )
  }
}

function PlateEditorInner({
  scriptId,
  initialBody,
  initialHooks,
  initialTitles,
  targetWpm,
  bodyText,
  placeholder,
  onDocumentChange,
  editorRef,
}: Omit<PlateScriptEditorProps, 'syncKey'>) {
  const focusIdRef = useRef<string | null>(null)
  const docCtx = useMemo<StudioDocCtxValue>(
    () => ({ targetWpm, bodyText, focusIdRef }),
    [targetWpm, bodyText],
  )

  const editor = usePlateEditor({
    plugins: [
      ParagraphPlugin.withComponent(ParagraphElement),
      H1Plugin.withComponent(H1Element),
      H2Plugin.withComponent(H2Element),
      H3Plugin.withComponent(H3Element),
      BlockquotePlugin.withComponent(BlockquoteElement),
      HorizontalRulePlugin.withComponent(HrElement),
      CalloutPlugin.configure({ rules: { merge: { removeEmpty: false } } }).withComponent(
        CalloutElement,
      ),
      StageCuePlugin,
      HooksBlockPlugin,
      TitlesDbPlugin,
      BoldPlugin,
      ItalicPlugin,
      StrikethroughPlugin,
      CodePlugin.withComponent(CodeLeaf),
      HighlightPlugin.withComponent(HighlightLeaf),
      SlashPlugin,
      SlashInputPlugin.withComponent(SlashInputElement),
    ],
    value: () => composeScriptDocument(initialBody, initialHooks, initialTitles),
  })

  useImperativeHandle(
    editorRef,
    () => ({
      focusStart: () => {
        editor.tf.select([0, 0])
        editor.tf.focus()
      },
      insertHooksBlock: () => {
        const id = uid('hook')
        focusIdRef.current = id
        const existingIdx = editor.children.findIndex(
          (n) => (n as unknown as BlockNode).type === 'hooks_block',
        )
        if (existingIdx !== -1) {
          const curHooks = readHooksArray(
            (editor.children[existingIdx] as unknown as BlockNode).hooks,
          )
          const nextHooks: ScriptHookVariant[] = [
            ...curHooks,
            { id, label: `Hook ${String.fromCharCode(65 + (curHooks.length % 26))}`, text: '' },
          ]
          editor.tf.setNodes({ hooks: nextHooks } as Partial<TElement>, { at: [existingIdx] })
          return
        }
        appendOrInsertEmbed(editor, {
          type: 'hooks_block',
          hooks: [{ id, label: 'Hook A', text: '' }],
          children: [{ text: '' }],
        })
      },
      insertTitlesDb: () => {
        const id = uid('title')
        focusIdRef.current = id
        const existingIdx = editor.children.findIndex(
          (n) => (n as unknown as BlockNode).type === 'titles_db',
        )
        if (existingIdx !== -1) {
          const curTitles = readTitlesArray(
            (editor.children[existingIdx] as unknown as BlockNode).titles,
          )
          const nextTitles: ScriptTitleVariant[] = [
            ...curTitles,
            { id, platform: PLATFORMS[0], title: '', supportingClaimExcerpt: '' },
          ]
          editor.tf.setNodes({ titles: nextTitles } as Partial<TElement>, { at: [existingIdx] })
          return
        }
        appendOrInsertEmbed(editor, {
          type: 'titles_db',
          titles: [{ id, platform: PLATFORMS[0], title: '', supportingClaimExcerpt: '' }],
          children: [{ text: '' }],
        })
      },
    }),
    [editor],
  )

  return (
    <StudioDocCtx.Provider value={docCtx}>
      <Plate
        editor={editor}
        onValueChange={({ value }) => {
          onDocumentChange(scriptId, extractScriptDocument(value))
        }}
      >
        <FloatingToolbar />
        <PlateContent
          className="pl-editor"
          aria-label="Script Body"
          placeholder={placeholder ?? 'Write your Script, or press / for stage cues and blocks…'}
        />
      </Plate>
    </StudioDocCtx.Provider>
  )
}

function StaticScriptPreview({
  body,
  hooks,
  titles,
  targetWpm,
  bodyText,
}: {
  body: string
  hooks: ScriptHookVariant[]
  titles: ScriptTitleVariant[]
  targetWpm: number
  bodyText: string
}) {
  const nodes = scriptBodyToPlateValue(body) as unknown as BlockNode[]
  const bodyLower = bodyText.toLowerCase()
  const verifiedCount = titles.filter((v) => {
    const ex = v.supportingClaimExcerpt.trim()
    return Boolean(ex) && bodyLower.includes(ex.toLowerCase())
  }).length

  return (
    <div className="pl-editor">
      {nodes.map((node, idx) => {
        const text = serializeChildren(node.children as unknown[])
        const key = `${node.type}-${idx}`
        if (node.type === 'hr') return <hr key={key} className="slate-hr" />
        if (node.type === 'h1') return <h1 key={key} className="slate-h1">{text}</h1>
        if (node.type === 'h2') return <h2 key={key} className="slate-h2">{text}</h2>
        if (node.type === 'h3') return <h3 key={key} className="slate-h3">{text}</h3>
        if (node.type === 'blockquote') {
          return <blockquote key={key} className="slate-blockquote">{text}</blockquote>
        }
        if (node.type === 'callout') {
          return (
            <div key={key} className="slate-callout">
              <span aria-hidden="true">{node.icon ?? '💡'}</span>
              <div>{text}</div>
            </div>
          )
        }
        if (node.type === 'cue') {
          const { tone, icon } = cueMeta(text)
          return (
            <div key={key} className={`slate-cue${tone ? ` ${tone}` : ''}`}>
              <span aria-hidden="true">{icon}</span>
              <span>{text}</span>
            </div>
          )
        }
        return <div key={key} className="slate-p">{text}</div>
      })}
      {hooks.length > 0 ? (
        <div className="pl-block pl-embed">
          <div className="pl-embed-box">
            <div className="pl-embed-hd">
              <span aria-hidden="true">🪝</span>
              <span className="dapp-grow">
                A/B Hook Variants <span className="dapp-muted tabular">{hooks.length}</span>
              </span>
              <span className="dapp-muted tabular">Target ≤ 5.0s @ {targetWpm} WPM</span>
            </div>
            <div className="pl-hk-grid">
              {hooks.map((h) => {
                const hw = wordsOf(h.text)
                const sec = hw ? Math.round((hw / targetWpm) * 600) / 10 : 0
                const tone = !hw ? '' : sec <= 5 ? ' g' : sec > 5.5 ? ' a' : ' b'
                return (
                  <div key={h.id} className={`pl-hk${tone}`}>
                    <div className="pl-hk-hd">
                      <span className="pl-inline-inp pl-hk-lbl">{h.label}</span>
                      <span className="dapp-muted tabular">
                        {hw ? `~${sec.toFixed(1)}s` : '0.0s'} · {targetWpm} WPM
                      </span>
                    </div>
                    <div className="pl-hk-body">{h.text}</div>
                  </div>
                )
              })}
            </div>
          </div>
        </div>
      ) : null}
      {titles.length > 0 ? (
        <div className="pl-block pl-embed">
          <div className="pl-embed-box pl-embed-db">
            <div className="pl-embed-hd">
              <span aria-hidden="true">🏷</span>
              <span className="dapp-grow">Anti-Clickbait Titles</span>
              <span className="dapp-muted tabular">
                {verifiedCount}/{titles.length} verified
              </span>
            </div>
            <div className="pl-db">
              <div className="pl-db-hd">
                <span>Platform</span>
                <span>Working Title</span>
                <span>Supporting Claim in Script</span>
                <span>Click Promise</span>
                <span />
              </div>
              {titles.map((v) => {
                const ex = v.supportingClaimExcerpt.trim()
                const ok = Boolean(ex) && bodyLower.includes(ex.toLowerCase())
                return (
                  <div key={v.id} className="pl-db-row">
                    <span className="pl-db-sel">{v.platform}</span>
                    <span className="pl-inline-inp pl-db-ti">{v.title}</span>
                    <span className="pl-inline-inp pl-db-ex">{v.supportingClaimExcerpt}</span>
                    <StatusPill tone={ok ? 'green' : 'amber'} dot>
                      {ok ? 'Verified' : 'Add excerpt'}
                    </StatusPill>
                    <span />
                  </div>
                )
              })}
            </div>
          </div>
        </div>
      ) : null}
    </div>
  )
}

export default function PlateScriptEditor(props: PlateScriptEditorProps) {
  const [mounted, setMounted] = useState(false)
  useEffect(() => setMounted(true), [])

  if (!mounted) {
    return (
      <StaticScriptPreview
        body={props.initialBody}
        hooks={props.initialHooks}
        titles={props.initialTitles}
        targetWpm={props.targetWpm}
        bodyText={props.bodyText}
      />
    )
  }

  return (
    <PlateEditorInner
      key={`${props.scriptId}:${props.syncKey ?? 0}`}
      scriptId={props.scriptId}
      initialBody={props.initialBody}
      initialHooks={props.initialHooks}
      initialTitles={props.initialTitles}
      targetWpm={props.targetWpm}
      bodyText={props.bodyText}
      placeholder={props.placeholder}
      onDocumentChange={props.onDocumentChange}
      editorRef={props.editorRef}
    />
  )
}
