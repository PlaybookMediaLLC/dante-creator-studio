# Pillar 04 — Closed-Loop Audience Retention & Delivery Intelligence

[← Pillar 03: Studio Cloud](./03-studio-cloud-and-remote-producer.md) · [Deep Wiki Index](./README.md) · [Next: Pillar 05 — Distribution, Expansion & Monetization →](./05-distribution-platform-expansion-monetization.md)

---

## 1. Strategic Context & Why This Is an Uncopyable Moat

Every creator tool today is blind to outcomes:
- **Writing tools** (Notion, Docs) know the script, not how it was spoken or how viewers reacted.
- **Video editors** (Premiere, Resolve, CapCut) know the final cuts, not the original script structure or hook variants.
- **YouTube Studio** shows a retention graph (`"42% still watching at 1:15"`), but doesn't show **which exact sentence, speaking pace (WPM), pause, or B-roll gap caused viewers to leave**.

**Dante is uniquely positioned to connect all three.** Because Dante owns:
1. The **structured script** (Hook Variants `A/B/C`, `# Headings`, sentence lengths, `[B-ROLL]` cues),
2. The **live delivery telemetry** (`PacingCoachEngine` rolling WPM curve, pause hotspots, vocal energy variance, retake counts), and
3. The **clean-pass / rough-cut timeline** (`TakeTranscriptRecord` word timestamps),

overlaying a published video's actual **YouTube Audience Retention Curve** onto the script turns Dante into a **self-improving personal delivery coach** that gets smarter with every video a creator publishes.

---

## 2. Data Alignment Engine (How Retention Maps to Exact Script Words)

The hardest technical problem is aligning YouTube Analytics' 100-point normalized retention curve (`elapsedVideoTimeRatio: 0.00 → 1.00`) back to the exact words in Dante's script—even after an editor trimmed retakes or inserted B-roll!

```mermaid
flowchart LR
    YT["YouTube Analytics API\n(Read-Only OAuth)\n100-bucket audienceWatchRatio\n+ relativeRetentionPerformance"]
    RC["Dante TakeTranscriptRecord\n+ RoughCutBuilder Clean Timeline\n(Expected Final Video Duration & Word Timestamps)"]
    ALIGN["RetentionAlignmentEngine\n1. Map ratio * finalDuration -> timeline second\n2. Optional Drift Snap via YouTube Captions / Audio Sync\n3. Attribute delta-retention to exact Sentence & Paragraph"]
    PROFILE["CreatorDeliveryProfile\n(100% Local On-Device Aggregation)\n• Optimal Hook WPM Range\n• Optimal Hook Duration\n• Drop-Off Sentence Length Threshold\n• B-Roll Cadence Correlation"]
    LINTER["Personalized Speakability Linter\n(Feeds Directly Back into Pre-Production Editor!)"]

    YT --> ALIGN
    RC --> ALIGN
    ALIGN --> PROFILE --> LINTER
```

### Alignment Precision Tiers
1. **Tier 1 (Instant Zero-Effort):** Map `bucket.ratio * publishedDurationSeconds` directly onto Dante's `RoughCutBuilder` clean-pass timeline (accurate within ~1–2 seconds when exported via Dante's Auto-Rough-Cut or synced `.SRT`).
2. **Tier 2 (Word-Exact Calibration):** Optionally fetch the published video's own YouTube caption track (or match Dante's uploaded `.SRT` timestamps) via `PromptMatcher` sequence alignment to snap every retention bucket to the **exact sentence** even if the editor reordered sections!

---

## 3. Core Data Models (`Textream/Shared/RetentionIntelligence.swift`)

```swift
struct PublishedVideoLink: Codable, Equatable, Sendable {
    let platform: PublishPlatform          // .youtube, .tiktokManual, .reelsManual
    let externalVideoID: String            // e.g. YouTube 11-char ID
    let publishedAt: Date
    let publishedDurationSeconds: Double
    let hookVariantUsed: String?           // e.g. "Hook B"
    let viewsCount: Int
}

struct RetentionSample: Codable, Equatable, Sendable {
    let elapsedRatio: Double               // 0.00 ... 1.00
    let timestampSeconds: Double
    let audienceWatchRatio: Double         // % of viewers still watching
    let relativePerformance: Double?       // vs. similar-length YouTube videos
}

struct SentenceRetentionMetric: Codable, Equatable, Sendable {
    let sentenceIndex: Int
    let textPreview: String
    let spokenWPM: Int
    let wordCount: Int
    let hasBRollCue: Bool
    let retentionStart: Double
    let retentionDelta: Double             // negative = viewer drop-off
}

struct CreatorDeliveryProfile: Codable, Equatable, Sendable {
    let analyzedVideoCount: Int
    let optimalHookWPMRange: ClosedRange<Int>
    let maxLowDropSentenceWords: Int
    let averageIntroDropAtSeconds: Double
    let hookVariantWinRates: [String: Double]
}
```

---

## 4. Creator-Facing UX Surfaces

### 4.1 Script Retention Heatmap (Post-Publish Review)
Open any published script in Dante and toggle **Retention Overlay**:
- Every sentence is tinted subtly along a studio heat scale (emerald = high hold / replayed spike, neutral = normal decay, amber/crimson = steeper-than-baseline drop-off).
- Hovering/tapping a red sentence reveals the diagnostic breakdown:
  > **Sentence 4 · −6.8% retention dip (0:24–0:36)**
  > `34 words · 128 WPM (−22 below your target) · No [B-ROLL] cue for 28s`

### 4.2 Closed-Loop Personalized Speakability Linter
Once a creator links **≥ 5 published videos** (with statistical guardrails filtering out low-view outliers `< 200 views`):
- The Pre-Production **Speakability Linter** (`#29`) automatically personalizes its thresholds to *their* audience!
- Instead of generic advice, Dante highlights in the editor while drafting the *next* video:
  - *"Your audience drops 2.1× faster when Hook exceeds 14s — currently 21s."*
  - *"Your best-retaining intros average 168 WPM; this script target is set to 140 WPM."*
  - *"42 seconds without a `[B-ROLL]` or `[SCREEN]` cue — your retention dips after ~25s of static talking head."*

### 4.3 Hook Variant Win-Rate Tracker
When creators use **A/B Hook Variants (`#32`)** and tag which hook shipped (or ran a YouTube Title/Thumbnail/Hook test), Dante tracks **30-second intro retention** across hook styles (Question vs. Bold Claim vs. Story vs. Result-First) to surface what actually works for their channel.

---

## 5. Privacy, API Compliance & Statistical Rigor

- **Strict OAuth Scope Minimization:** Request ONLY read-only `https://www.googleapis.com/auth/yt-analytics.readonly` and `https://www.googleapis.com/auth/youtube.readonly`. Never request write/upload/delete YouTube permissions.
- **100% On-Device Personalization:** All retention alignment and `CreatorDeliveryProfile` computation runs **locally on the creator's Mac/iPhone**. Dante never pools, sells, or trains shared models on a creator's private channel analytics.
- **Google API Services User Data Policy:** Explicit opt-in consent, one-click disconnect + purge of cached analytics, and clear disclosure in `docs/privacy.html`.
- **Statistical Guardrails:**
  - Never show personalized rules until `analyzedVideoCount >= 5` and each video has `>= 200` views (prevents noisy overfitting from a single viral or low-view upload).
  - Normalize drop-offs against YouTube's natural initial 30-second decay curve (`relativeRetentionPerformance`) so the opening 10 seconds aren't falsely flagged on every video.

---

## 6. Phased Rollout & Success Metrics

1. **Phase 4A — Manual CSV / YouTube Studio Import:** Zero-OAuth MVP letting creators paste/drop a YouTube Studio retention CSV onto any completed script to preview the Script Retention Heatmap immediately.
2. **Phase 4B — One-Click YouTube Analytics OAuth Sync:** Auto-matches recent uploads by title/duration and refreshes retention graphs at `24h`, `7d`, and `28d` post-publish.
3. **Phase 4C — Personalized Speakability Linter Feedback Loop:** Feeds `CreatorDeliveryProfile` insights back into live script writing and pre-shoot pacing targets.

### Key Metrics
- **Connected Channels Retaining at 6 Months:** Target `> 85%` (personalized historical data creates strong switching cost).
- **Measurable Creator Outcome:** Track median 30-second intro retention improvement across a creator's first 10 Dante-analyzed videos (`+5–12%` improvement becomes a killer marketing case study!).
