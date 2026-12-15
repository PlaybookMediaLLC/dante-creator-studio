import type { Value } from 'platejs'
import { describe, expect, it } from 'vitest'
import {
  composeScriptDocument,
  extractScriptDocument,
  plateValueToScriptBody,
  type ScriptHookVariant,
  type ScriptTitleVariant,
  scriptBodyToPlateValue,
} from '../src/components/app/PlateScriptEditor'

describe('PlateScriptEditor serializer round-trip', () => {
  it('round-trips headings including empty headings, dividers, and stage cues', () => {
    const body = [
      '# Opening Title',
      '## Scene 2',
      '### Beat 1',
      '# ',
      '[PAUSE 2s]',
      '[PAUSE 1.5s]',
      '[B-ROLL]',
      '[B-ROLL: Demo]',
      '[note] stays regular paragraph',
      '---',
    ].join('\n\n')

    const value = scriptBodyToPlateValue(body)
    expect(value.map((n) => (n as { type: string }).type)).toEqual([
      'h1',
      'h2',
      'h3',
      'h1',
      'cue',
      'cue',
      'cue',
      'cue',
      'p',
      'hr',
    ])

    const once = plateValueToScriptBody(value)
    const twice = plateValueToScriptBody(scriptBodyToPlateValue(once))
    expect(once).toBe(body)
    expect(twice).toBe(body)
  })

  it('distinguishes callout vs blockquote including multi-line blocks', () => {
    const body = [
      '> 💡 Director tip line 1\n> Director tip line 2',
      '> Spoken quote line 1\n> Spoken quote line 2',
    ].join('\n\n')

    const value = scriptBodyToPlateValue(body)
    expect(value.map((n) => (n as { type: string }).type)).toEqual(['callout', 'blockquote'])

    const once = plateValueToScriptBody(value)
    const twice = plateValueToScriptBody(scriptBodyToPlateValue(once))
    expect(once).toBe(body)
    expect(twice).toBe(body)

    const noteCallout = scriptBodyToPlateValue('> [!NOTE] Check audio levels')
    expect((noteCallout[0] as { type: string }).type).toBe('callout')
  })

  it('is 100% idempotent on multiple blank lines and trailing empty paragraphs', () => {
    const cases = [
      '',
      'First\n\n\n\nSecond',
      'First\n\n\n\n\n\nSecond',
      'First\n\n\n\n\n\n\n\nSecond',
      'Trailing empty\n\n',
      '\n\n',
    ]

    for (const input of cases) {
      const v1 = scriptBodyToPlateValue(input)
      const s1 = plateValueToScriptBody(v1)
      const v2 = scriptBodyToPlateValue(s1)
      const s2 = plateValueToScriptBody(v2)
      expect(s1).toBe(input)
      expect(s2).toBe(input)
      expect(v2).toEqual(v1)
    }
  })

  it('round-trips single and nested inline marks cleanly', () => {
    const body =
      'Plain **bold** *italic* ***both*** `code` ==highlight== ~~strike~~ **==bold highlight==** **`bold code`**'

    const v1 = scriptBodyToPlateValue(body)
    const s1 = plateValueToScriptBody(v1)
    const v2 = scriptBodyToPlateValue(s1)
    const s2 = plateValueToScriptBody(v2)
    expect(s1).toBe(body)
    expect(s2).toBe(body)
    expect(v2).toEqual(v1)
  })

  it('composeScriptDocument and extractScriptDocument round-trip identically with and without embeds', () => {
    const hooks: ScriptHookVariant[] = [
      { id: 'h1', label: 'Hook A', text: 'Four hours of assembly down to twelve minutes.' },
    ]
    const titles: ScriptTitleVariant[] = [
      {
        id: 't1',
        platform: 'YouTube',
        title: 'Zero-Drift Rough Cuts',
        supportingClaimExcerpt: 'rough-cut editing in half',
      },
    ]

    const docWithEmbeds = composeScriptDocument('Intro\n\nCut rough-cut editing in half.', hooks, titles)
    expect(docWithEmbeds.map((n) => (n as { type: string }).type)).toEqual([
      'p',
      'p',
      'hooks_block',
      'titles_db',
      'p',
    ])
    expect(extractScriptDocument(docWithEmbeds)).toEqual({
      body: 'Intro\n\nCut rough-cut editing in half.',
      hooks,
      titleVariants: titles,
    })

    // Empty body with embeds still round-trips to empty body
    const emptyBodyWithEmbeds = composeScriptDocument('', hooks, [])
    expect(extractScriptDocument(emptyBodyWithEmbeds)).toEqual({
      body: '',
      hooks,
      titleVariants: [],
    })

    // Without embeds, no autoPad node is appended
    const proseOnly = composeScriptDocument('Just prose.', [], [])
    expect(proseOnly).toHaveLength(1)
    expect(extractScriptDocument(proseOnly)).toEqual({
      body: 'Just prose.',
      hooks: [],
      titleVariants: [],
    })
  })

  it('handles mid-document embeds, typing into autoPad, and plateValueToScriptBody skipping embeds', () => {
    const hooks: ScriptHookVariant[] = [{ id: 'h1', label: 'Hook A', text: 'Fast hook.' }]
    const titles: ScriptTitleVariant[] = [
      { id: 't1', platform: 'Shorts', title: 'Fast Title', supportingClaimExcerpt: 'Outro' },
    ]

    const midDoc = [
      { type: 'p', children: [{ text: 'Intro' }] },
      { type: 'hooks_block', hooks, children: [{ text: '' }] },
      { type: 'p', children: [{ text: 'Middle' }] },
      { type: 'titles_db', titles, children: [{ text: '' }] },
      { type: 'p', autoPad: true, children: [{ text: 'Outro' }] },
    ] as unknown as Value

    expect(plateValueToScriptBody(midDoc)).toBe('Intro\n\nMiddle\n\nOutro')
    expect(extractScriptDocument(midDoc)).toEqual({
      body: 'Intro\n\nMiddle\n\nOutro',
      hooks,
      titleVariants: titles,
    })
  })
})
