# Dante for Creators — Strategic Deep Wiki (`v2.0` → `v3.0+`)

> **Core Thesis:** A teleprompter sits at the single highest-leverage point in video creation—**it knows both the *intended script* and the *live spoken performance* at the exact millisecond the camera rolls.** Once Dante ships its `v2.0` workflow backlog (Issues `#22`–`#67`), the leap from *"best teleprompter"* to **category-defining Creator Production OS** is powered by six compounding pillars.

---

## Wiki Directory (6 Pillars · 180 Detailed Features & User Journeys)

| # | Pillar | Primary Objective | Feature Catalog | Document |
| :---: | :--- | :--- | :---: | :--- |
| **01** | **Native macOS Studio Recorder** | Own capture on macOS (`AVCaptureSession` + `ScreenCaptureKit` + Continuity Camera) to output zero-sync rough-cut MP4s & linked `.FCPXML`. | 30 features | [`01-native-macos-studio-recorder.md`](./01-native-macos-studio-recorder.md) |
| **02** | **Native NLE Extensions** | Eliminate file export/import via native plugins for Final Cut Pro, DaVinci Resolve, and Adobe Premiere Pro. | 30 features | [`02-native-nle-extensions.md`](./02-native-nle-extensions.md) |
| **03** | **Dante Studio Cloud & Remote Producer** | Move up-market to YouTube teams, video agencies, and executive comms with role workflows and Internet WebRTC live directing. | 30 features | [`03-studio-cloud-and-remote-producer.md`](./03-studio-cloud-and-remote-producer.md) |
| **04** | **Audience Retention Feedback Loop** | Overlay YouTube/social retention graphs directly onto scripts & pacing curves to build a personalized delivery moat. | 30 features | [`04-audience-retention-feedback-loop.md`](./04-audience-retention-feedback-loop.md) |
| **05** | **Distribution, Platform Expansion & Monetization** | Compound PLG loops, hardware partnerships, Windows/visionOS expansion, and a clean `Free → Pro → Studio` pricing ladder. | 30 features | [`05-distribution-platform-expansion-monetization.md`](./05-distribution-platform-expansion-monetization.md) |
| **06** | **On-Device Speech Synthesis, Rehearsal Studio & Delivery Intelligence** | Close the Plan → Hear → Rehearse → Shoot → Master → Hand Off loop 100% on-device via pinned FluidAudio Kokoro v3 + Apple Speech fallback, BS.1770-4 Voiceover Studio, and Personal Delivery Profiles. | 30 capabilities | [`06-speech-synthesis-and-delivery-intelligence.md`](./06-speech-synthesis-and-delivery-intelligence.md) |

---

## System Evolution Architecture

Dante's shared Swift core and `DanteSynthesisKit` package provide the deterministic, 100% local-first foundations that all six `v3.0` pillars build on:

```mermaid
flowchart LR
    subgraph Existing["Shared Core + DanteSynthesisKit (Local-First Swift)"]
        PM["PromptMatcher + Smart Retake"]
        PC["PacingCoachEngine + DeliveryProfile"]
        TR["TakeTimelineRecorder"]
        TE["TakeExporters (.SRT/.VTT/.FCPXML v1.10/.EDL)"]
        SS["ScriptSyncEngine (CloudKit/Protocol)"]
        DS["DirectorServer + StudioRemoteProtocol"]
        OBS["OBSWebSocketClient v5"]
        TTS["DanteSynthesisKit (Kokoro v3 + Apple Speech + BS.1770-4 DSP)"]
    end

    subgraph V3["v3.0 Strategic Pillars"]
        P1["01 · Native macOS Studio Recorder\n(AVCapture + ScreenCaptureKit + Auto-Rough-Cut MP4)"]
        P2["02 · Native NLE Extensions\n(FCP Workflow Ext · Resolve API · Premiere UXP)"]
        P3["03 · Dante Studio Cloud\n(Team Roles · WebRTC Remote Producer · Approvals)"]
        P4["04 · Retention Intelligence\n(YouTube Retention Overlay → Personalized Linter)"]
        P5["05 · Ecosystem & Growth\n(Hardware Presets · Windows · visionOS · PLG)"]
        P6["06 · Speech Synthesis & Delivery Intelligence\n(Table Read · Rehearsal Studio · Voiceover Studio · Batch ZIP64)"]
    end

    TR --> P1
    TE --> P1
    TR --> P2
    TE --> P2
    SS --> P3
    DS --> P3
    PC --> P4
    TR --> P4
    OBS --> P5
    TTS --> P6
    PC --> P6
    TE --> P6
    P6 --> P1
    P6 --> P2
    P6 --> P4
    P1 --> P2
    P3 --> P4
    P2 --> P5
```

---

## Recommended Sequencing & Milestones

| Phase | Horizon | Focus | Unlock / Inflection Point |
| :--- | :--- | :--- | :--- |
| **v2.0 Launch** | Now → Month 2 | Ship core backlog (`#22`–`#37`) + **Pillar 06 Phases A–D (`#93`–`#106`)**: Table Read, Pronunciations, Rehearsal Studio, Audio-Informed Runtime Budgeting, Voiceover Studio (`-16 LUFS` WAV/M4A + FCPXML v1.10), Multi-Speaker Q&A, Batch ZIP64, and ADR-001/ADR-002. | Viral demo: *"Hear & rehearse your script offline, shoot with Smart Retake, drop raw footage + mastered `.FCPXML` → 90% rough cut in 2 seconds."* |
| **v2.5 Bridge** | Month 3–4 | **Pillar 2** (Native Resolve / Premiere / FCP plugins) + **Pillar 5** (Elgato/DJI/Stream Deck co-marketing + StoreKit 2 Pro tier) | Daily workflow lock-in for high-output YouTubers and freelance editors. |
| **v3.0 Capture** | Month 5–7 | **Pillar 1** (Native macOS Studio Recorder with synced 4K camera + screen + instant rough-cut MP4 export) | Replaces Loom + Screen Studio + standalone teleprompter in one native Mac app. |
| **v3.5 Teams** | Month 8–10 | **Pillar 3** (Dante Studio Cloud workspaces, Client Approvals, Internet WebRTC Remote Producer) | High-LTV B2B/Agency MRR (`$49–$199/mo` team plans, low churn). |
| **v4.0 Moat** | Month 11–14 | **Pillar 4** (YouTube Retention Overlay & Personalized Linter) + **Pillar 5** (Windows & visionOS expansion) + **Pillar 06** graduated hardware/Wave 2–3 locales | Self-improving local-first data moat + full cross-platform market capture. |

---

## Cross-Reference to Open Engineering Backlog & ADRs

- **Foundation P1–P3 Gaps:** Issues [`#22`–`#27`](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues)
- **High-Leverage Creator Speedups:** Issues [`#28`–`#37`](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues)
- **Extended Pre-Production / On-Set / Post-Production Backlog:** Issues [`#38`–`#67`](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues)
- **Pillar 06 — On-Device Speech Synthesis, Rehearsal & Delivery Intelligence:** Epic [`#93`](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/93) & Child Issues `#94`–`#106`
- **Architecture Decision Records:** [`ADR-014` (Pinned FluidAudio Kokoro v3 TTS)](../adr/ADR-014-fluidaudio-kokoro-tts.md) · [`ADR-015` (Broader FluidAudio 5-Domain Evaluation)](../adr/ADR-015-broader-fluidaudio-evaluation.md)
