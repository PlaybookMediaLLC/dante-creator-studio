# Dante for Creators — Strategic Deep Wiki (`v2.0` → `v3.0+`)

> **Core Thesis:** A teleprompter sits at the single highest-leverage point in video creation—**it knows both the *intended script* and the *live spoken performance* at the exact millisecond the camera rolls.** Once Dante ships its `v2.0` workflow backlog (Issues `#22`–`#67`), the leap from *"best teleprompter"* to **category-defining Creator Production OS** is powered by five compounding pillars.

---

## Wiki Directory (5 Pillars · 150 Detailed Features & User Journeys)

| # | Pillar | Primary Objective | Feature Catalog | Document |
| :---: | :--- | :--- | :---: | :--- |
| **01** | **Native macOS Studio Recorder** | Own capture on macOS (`AVCaptureSession` + `ScreenCaptureKit` + Continuity Camera) to output zero-sync rough-cut MP4s & linked `.FCPXML`. | 30 features | [`01-native-macos-studio-recorder.md`](./01-native-macos-studio-recorder.md) |
| **02** | **Native NLE Extensions** | Eliminate file export/import via native plugins for Final Cut Pro, DaVinci Resolve, and Adobe Premiere Pro. | 30 features | [`02-native-nle-extensions.md`](./02-native-nle-extensions.md) |
| **03** | **Dante Studio Cloud & Remote Producer** | Move up-market to YouTube teams, video agencies, and executive comms with role workflows and Internet WebRTC live directing. | 30 features | [`03-studio-cloud-and-remote-producer.md`](./03-studio-cloud-and-remote-producer.md) |
| **04** | **Audience Retention Feedback Loop** | Overlay YouTube/social retention graphs directly onto scripts & pacing curves to build a personalized delivery moat. | 30 features | [`04-audience-retention-feedback-loop.md`](./04-audience-retention-feedback-loop.md) |
| **05** | **Distribution, Platform Expansion & Monetization** | Compound PLG loops, hardware partnerships, Windows/visionOS expansion, and a clean `Free → Pro → Studio` pricing ladder. | 30 features | [`05-distribution-platform-expansion-monetization.md`](./05-distribution-platform-expansion-monetization.md) |

---

## System Evolution Architecture

Dante's existing `v1.6.1` shared Swift core already provides the deterministic foundations that all five `v3.0` pillars build on:

```mermaid
flowchart LR
    subgraph Existing["Existing Core (v1.6.1 Shared Swift)"]
        PM["PromptMatcher + Smart Retake"]
        PC["PacingCoachEngine"]
        TR["TakeTimelineRecorder"]
        TE["TakeExporters (.SRT/.VTT/.FCPXML/.EDL)"]
        SS["ScriptSyncEngine (CloudKit/Protocol)"]
        DS["DirectorServer + StudioRemoteProtocol"]
        OBS["OBSWebSocketClient v5"]
    end

    subgraph V3["v3.0 Strategic Pillars"]
        P1["01 · Native macOS Studio Recorder\n(AVCapture + ScreenCaptureKit + Auto-Rough-Cut MP4)"]
        P2["02 · Native NLE Extensions\n(FCP Workflow Ext · Resolve API · Premiere UXP)"]
        P3["03 · Dante Studio Cloud\n(Team Roles · WebRTC Remote Producer · Approvals)"]
        P4["04 · Retention Intelligence\n(YouTube Retention Overlay → Personalized Linter)"]
        P5["05 · Ecosystem & Growth\n(Hardware Presets · Windows · visionOS · PLG)"]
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
    P1 --> P2
    P3 --> P4
    P2 --> P5
```

---

## Recommended Sequencing & Milestones

| Phase | Horizon | Focus | Unlock / Inflection Point |
| :--- | :--- | :--- | :--- |
| **v2.0 Launch** | Now → Month 2 | Ship core backlog (`#22`–`#37`: Global Hotkeys, `3-2-1` Countdown, Persistent Take History, Two-Way OBS, **Auto-Rough-Cut `.FCPXML`/`.EDL`**, Batch Queue, Editor Handoff Pack) | Viral demo: *"Drop raw footage + Dante `.FCPXML` → 90% rough cut in 2 seconds."* |
| **v2.5 Bridge** | Month 3–4 | **Pillar 2** (Native Resolve / Premiere / FCP plugins) + **Pillar 5** (Elgato/DJI/Stream Deck co-marketing + StoreKit 2 Pro tier) | Daily workflow lock-in for high-output YouTubers and freelance editors. |
| **v3.0 Capture** | Month 5–7 | **Pillar 1** (Native macOS Studio Recorder with synced 4K camera + screen + instant rough-cut MP4 export) | Replaces Loom + Screen Studio + standalone teleprompter in one native Mac app. |
| **v3.5 Teams** | Month 8–10 | **Pillar 3** (Dante Studio Cloud workspaces, Client Approvals, Internet WebRTC Remote Producer) | High-LTV B2B/Agency MRR (`$49–$199/mo` team plans, low churn). |
| **v4.0 Moat** | Month 11–14 | **Pillar 4** (YouTube Retention Overlay & Personalized Linter) + **Pillar 5** (Windows & visionOS expansion) | Self-improving data moat + full cross-platform market capture. |

---

## Cross-Reference to Open Engineering Backlog

- **Foundation P1–P3 Gaps:** Issues [`#22`–`#27`](https://github.com/PlaybookMediaLLC/textream/issues)
- **High-Leverage Creator Speedups:** Issues [`#28`–`#37`](https://github.com/PlaybookMediaLLC/textream/issues)
- **Extended Pre-Production / On-Set / Post-Production Backlog:** Issues [`#38`–`#67`](https://github.com/PlaybookMediaLLC/textream/issues)
