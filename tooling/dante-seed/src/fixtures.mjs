// SPDX-License-Identifier: Apache-2.0
// Realistic Dante for Creators development seed fixtures (scripts, brand kits,
// reviews, rational 23.976fps NLE handoff pack, teams, and Remote Director room).

/**
 * @param {'full' | 'agency' | 'solo'} preset
 */
export function buildSeedFixtures(preset) {
  const nowIso = new Date().toISOString()

  const allUsers = [
    {
      key: 'owner',
      name: 'Alex Mercer',
      email: 'alex.owner@studio.local',
      role: 'owner',
      title: 'Studio Owner & Host',
    },
    {
      key: 'producer',
      name: 'Maya Chen',
      email: 'maya.producer@studio.local',
      role: 'admin',
      title: 'Executive Producer',
    },
    {
      key: 'editor',
      name: 'Sam Rivera',
      email: 'sam.editor@studio.local',
      role: 'editor',
      title: 'Lead Video Editor',
    },
  ]

  const users = preset === 'solo' ? [allUsers[0]] : allUsers

  const allOrgs = [
    {
      key: 'flagship',
      name: 'Playbook Flagship Studio',
      slug: 'playbook-flagship',
      teams: [
        { name: 'Production Crew', memberKeys: ['owner', 'producer'] },
        { name: 'Editing Desk', memberKeys: ['owner', 'editor'] },
      ],
      brandKits: [
        {
          name: 'YouTube Flagship 4K',
          channel_handle: '@PlaybookStudio',
          primary_color_hex: '#0F172A',
          accent_color_hex: '#F97316',
          font_family: 'Inter',
          voice_notes: 'Direct, evidence-led, punchy transitions, 145 WPM target cadence.',
          reference_assets: [],
        },
        {
          name: 'Shorts Vertical Lab',
          channel_handle: '@PlaybookShorts',
          primary_color_hex: '#111827',
          accent_color_hex: '#10B981',
          font_family: 'Space Grotesk',
          voice_notes: 'Hook inside first 1.8s, zero throat-clearing, high-contrast captions.',
          reference_assets: [],
        },
      ],
    },
    {
      key: 'agency',
      name: 'Acme Agency Sandbox',
      slug: 'acme-agency',
      teams: [{ name: 'Client Review Pod', memberKeys: ['owner', 'producer'] }],
      brandKits: [
        {
          name: 'Enterprise Keynote Desk',
          channel_handle: '@AcmeKeynote',
          primary_color_hex: '#1E293B',
          accent_color_hex: '#38BDF8',
          font_family: 'IBM Plex Sans',
          voice_notes: 'Executive clarity, verified claims only, strict legal sign-off lock.',
          reference_assets: [],
        },
      ],
    },
  ]

  const orgs = preset === 'solo' ? [allOrgs[0]] : allOrgs

  const scripts = [
    {
      id: 'seed-script-flagship-launch',
      title: 'Zero-Drift NLE Pipeline: From Prompter to DaVinci in 90 Seconds',
      project: 'YouTube Main',
      targetWpm: 148,
      body: [
        '[SMILE] Every creator has lost an evening chasing 29.97 drop-frame drift across a forty-minute shoot.',
        '',
        'Today we are running Dante Studio end-to-end: rational 23.976 timecodes, offline Smart Follow on Elgato Prompter, and one-click Editor Handoff Packs. [PAUSE 2s]',
        '',
        '[B-ROLL] Watch the Good Take markers drop straight onto the DaVinci Resolve timeline with zero frame slip.',
        '',
        '[SLOW DOWN] And before cameras roll, the client signs the SHA-256 Revision Lock so post-shoot scope creep never forces an unpaid reshoot.',
      ].join('\n'),
      hooks: [
        {
          id: 'hook-a-direct',
          label: 'Hook A (Direct Result)',
          text: 'We cut four hours of rough-cut assembly down to ninety seconds with zero frame drift.',
        },
        {
          id: 'hook-b-pain',
          label: 'Hook B (Editor Pain)',
          text: 'If your teleprompter takes and DaVinci Resolve timelines slip out of sync, check your timebase.',
        },
      ],
      titleVariants: [
        {
          id: 'title-yt-main',
          platform: 'YouTube',
          title: 'How We Eliminated 23.976 Timeline Drift Between Prompter & DaVinci Resolve',
          supportingClaimExcerpt:
            'rational 23.976 timecodes, offline Smart Follow on Elgato Prompter, and one-click Editor Handoff Packs',
        },
      ],
      updatedAt: nowIso,
    },
    {
      id: 'seed-script-elgato-setup',
      title: 'Elgato Prompter Software Brain: Offline ASR Without Voice Sync Stutter',
      project: 'Hardware Reviews',
      targetWpm: 155,
      body: [
        '[SMILE] Hardware glass is only half of a prompter rig. The real bottleneck is laggy cloud voice sync.',
        '',
        '[CUT TO CAMERA B] By pairing Elgato Prompter mirror output with Dante local Smith-Waterman Smart Follow, latency stays flat even when you improvise off-script. [PAUSE 2s]',
        '',
        'Let us test a thirty-second unscripted tangent and watch the prompter snap right back on the very next sentence.',
      ].join('\n'),
      hooks: [
        {
          id: 'hook-elgato-a',
          label: 'Hook A (Demo First)',
          text: 'Watch what happens when I go completely off-script on an Elgato Prompter for thirty seconds.',
        },
      ],
      titleVariants: [
        {
          id: 'title-elgato-yt',
          platform: 'YouTube',
          title: 'Fixing Elgato Prompter Voice Sync Stutter With Local Smart Follow',
          supportingClaimExcerpt:
            'pairing Elgato Prompter mirror output with Dante local Smith-Waterman Smart Follow',
        },
      ],
      updatedAt: nowIso,
    },
    {
      id: 'seed-script-sponsor-read',
      title: 'Q4 Sponsor Spot — Legal-Locked 60s Integration',
      project: 'Sponsor Reads',
      targetWpm: 140,
      body: [
        '[SMILE] This episode is supported by Meridian Audio Labs.',
        '',
        'Every microphone comparison in today’s studio test was recorded dry at 48 kilohertz with zero post-EQ. [PAUSE 2s]',
        '',
        '[B-ROLL] Check the link in the description for our exact gain-staging preset pack.',
      ].join('\n'),
      hooks: [
        {
          id: 'hook-sponsor-a',
          label: 'Hook A (Seamless Segue)',
          text: 'Before we compare the raw 48kHz vocal stems, here is the rig capturing today’s room.',
        },
      ],
      titleVariants: [
        {
          id: 'title-sponsor-brief',
          platform: 'Sponsor Read',
          title: 'Meridian Audio Labs 60s Studio Integration (Rev 3)',
          supportingClaimExcerpt:
            'recorded dry at 48 kilohertz with zero post-EQ',
        },
      ],
      updatedAt: nowIso,
    },
  ]

  const reviews = [
    {
      key: 'pending',
      shouldLock: false,
      revision: {
        scriptId: scripts[0].id,
        title: scripts[0].title,
        body: scripts[0].body,
        paragraphs: scripts[0].body.split('\n\n'),
        version: 2,
        metadata: {
          project: scripts[0].project,
          brandKitName: 'YouTube Flagship 4K',
          targetWpm: String(scripts[0].targetWpm),
        },
      },
      initialComment: {
        authorName: 'Jordan Blake (Brand Lead)',
        paragraphIndex: 1,
        body: 'Love the rational 23.976 callout — can we also show the DaVinci marker import screen for 3 seconds?',
      },
    },
    {
      key: 'locked',
      shouldLock: true,
      revision: {
        scriptId: scripts[2].id,
        title: scripts[2].title,
        body: scripts[2].body,
        paragraphs: scripts[2].body.split('\n\n'),
        version: 3,
        metadata: {
          project: scripts[2].project,
          brandKitName: 'YouTube Flagship 4K',
          targetWpm: String(scripts[2].targetWpm),
        },
      },
      initialComment: {
        authorName: 'Taylor Brooks (Meridian Legal)',
        paragraphIndex: 1,
        body: 'Approved as written. 48kHz claim verified against test stems — locking SHA-256 revision for shoot.',
      },
      approver: {
        authorName: 'Taylor Brooks',
        authorEmail: 'taylor.legal@meridian.example',
      },
    },
  ]

  const handoffPack = {
    scriptId: scripts[0].id,
    scriptTitle: scripts[0].title,
    takeId: 'take-2026-flagship-01',
    inlineFiles: [
      {
        filename: 'flagship-launch-23976.fcpxml',
        content: [
          '<?xml version="1.0" encoding="UTF-8"?>',
          '<!DOCTYPE fcpxml>',
          '<fcpxml version="1.11">',
          '  <resources>',
          '    <format id="r1" name="FFVideoFormat1080p2398" frameDuration="1001/24000s" width="1920" height="1080"/>',
          '  </resources>',
          '  <library>',
          '    <event name="Dante Studio Seeded Take">',
          '      <project name="Zero-Drift NLE Pipeline">',
          '        <sequence format="r1" tcStart="86400/24s" tcFormat="NDF" duration="240240/24000s">',
          '          <spine>',
          '            <gap name="Good Take 01" offset="86400/24s" duration="240240/24000s" start="86400/24s">',
          '              <marker start="86400/24s" duration="1001/24000s" value="Good Take — Hook A"/>',
          '            </gap>',
          '          </spine>',
          '        </sequence>',
          '      </project>',
          '    </event>',
          '  </library>',
          '</fcpxml>',
          '',
        ].join('\n'),
      },
      {
        filename: 'flagship-launch-markers.edl',
        content: [
          'TITLE: ZERO_DRIFT_NLE_PIPELINE',
          'FCM: NON-DROP FRAME',
          '',
          '001  AX       V     C        01:00:00:00 01:00:10:00 01:00:00:00 01:00:10:00',
          '* FROM CLIP NAME: TAKE_01_GOOD.MOV',
          '* LOC: 01:00:02:12 GREEN  GOOD TAKE — HOOK A',
          '',
        ].join('\n'),
      },
      {
        filename: 'flagship-launch-captions.srt',
        content: [
          '1',
          '00:00:00,000 --> 00:00:04,500',
          'Every creator has lost an evening chasing 29.97 drop-frame drift.',
          '',
          '2',
          '00:00:04,500 --> 00:00:09,800',
          'Watch the Good Take markers drop straight onto DaVinci Resolve with zero frame slip.',
          '',
        ].join('\n'),
      },
      {
        filename: 'flagship-launch-captions.vtt',
        content: [
          'WEBVTT',
          '',
          '00:00:00.000 --> 00:00:04.500',
          'Every creator has lost an evening chasing 29.97 drop-frame drift.',
          '',
          '00:00:04.500 --> 00:00:09.800',
          'Watch the Good Take markers drop straight onto DaVinci Resolve with zero frame slip.',
          '',
        ].join('\n'),
      },
      {
        filename: 'flagship-launch-premiere-markers.csv',
        content: [
          'Marker Name,Description,In,Out,Duration,Marker Type',
          'Good Take 01,Hook A clean read,01:00:00:00,01:00:04:12,00:00:04:12,Comment',
          'B-Roll Cue,Show DaVinci timeline markers,01:00:04:12,01:00:09:18,00:00:05:06,Comment',
          '',
        ].join('\n'),
      },
    ],
  }

  const directorRoom = {
    scriptId: scripts[0].id,
    scriptTitle: scripts[0].title,
    initialText: scripts[0].body,
  }

  return {
    users,
    orgs,
    scripts,
    reviews,
    handoffPack,
    directorRoom,
  }
}
