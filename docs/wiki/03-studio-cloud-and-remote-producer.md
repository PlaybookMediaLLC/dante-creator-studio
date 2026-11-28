# Pillar 03 — Dante Studio Cloud, Team Workflows & Remote Internet Producer Mode

[← Pillar 02: Native NLE Extensions](./02-native-nle-extensions.md) · [Deep Wiki Index](./README.md) · [Next: Pillar 04 — Audience Retention Feedback Loop →](./04-audience-retention-feedback-loop.md)

---

## 1. Strategic Context & Why This Matters

Solo creators are an incredible top-of-funnel growth engine, but individual consumer subscriptions naturally experience higher monthly churn when a creator takes a filming break.

By contrast, **video production teams** have acute operational pain, high willingness to pay (`$49–$199+/mo`), and multi-year retention:
- **YouTube Channels (100k–5M+ subscribers):** Dedicated scriptwriters, researchers, on-camera host(s), and freelance/in-house video editors.
- **B2B Video Agencies & Brand Studios:** Producers directing CEOs, founders, and spokespeople remotely across time zones with strict legal/sponsor copy approval.
- **Course Creators & EdTech Teams:** Curriculum writers, instructors, and post-production editors shipping 30–100 lessons per course.

Dante already has **two architectural primitives** ready to scale into Studio Cloud:
1. [`ScriptSyncTransport`](../../Textream/Shared/ScriptSyncEngine.swift) — a clean protocol abstraction where `StudioCloudSyncTransport` can drop right beside `CloudKitScriptSyncTransport`.
2. [`DirectorServer`](../../Textream/Textream/DirectorServer.swift) & [`StudioRemoteProtocol`](../../Textream/Shared/StudioRemoteProtocol.swift) — already implementing real-time WebSocket state broadcast, locked-read vs. live-edit boundaries, and remote transport commands!

---

## 2. Role-Based Production Pipeline

```mermaid
stateDiagram-v2
    [*] --> Draft: Scriptwriter creates script
    Draft --> InReview: Submit for Brand / Exec Review
    InReview --> Draft: Inline revision comments
    InReview --> ApprovedLocked: Approver signs off (Revision Hash Locked)
    ApprovedLocked --> Filming: Talent opens on Mac / iPad (or Remote Producer launches)
    Filming --> ReadyForEdit: Take completes (Auto-Rough-Cut + Handoff Pack uploaded)
    ReadyForEdit --> InEdit: Editor pulls into FCP / Resolve / Premiere
    InEdit --> Published: Video live (Feeds Pillar 04 Retention Loop)
    Published --> [*]
```

### Workspace Roles & Permissions

| Role | Create / Edit Scripts | Approve & Lock Copy | Live Direct / Remote Edit | Film on Mac / iOS | Download Handoff Packs & Timelines |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **Workspace Owner / Admin** | Yes | Yes | Yes | Yes | Yes |
| **Scriptwriter** | Yes | No | Optional | No | Read-Only |
| **Client / Brand Approver (Guest Link)** | Comment Only | Yes (Sign-Off) | Optional View-Only | No | No |
| **On-Camera Talent** | Optional | No | No | Yes | Optional |
| **Video Editor** | Read-Only | No | No | No | Yes (Full Access + NLE Plugin Sync) |

---

## 3. Remote Internet Producer Mode (Global Live Directing)

Today's `DirectorServer` works only on the **same local Wi-Fi network**. Upgrading it to **Remote Producer Mode** lets a producer in New York direct an executive in London live—seeing a low-latency camera preview while adjusting script wording, speed, or page order on the executive's Mac/iPad teleprompter in real time!

```mermaid
sequenceDiagram
    participant Producer as Remote Producer (Web Studio)
    participant Relay as Dante Signaling & TURN Relay
    participant Talent as Talent App (macOS / iOS)

    Talent->>Relay: Create Live Session Room (Signed JWT)
    Relay-->>Talent: Room URL + 6-digit Guest Passcode
    Producer->>Relay: Join Room (Passcode / Workspace Auth)
    Producer<<->>Talent: WebRTC ICE/SDP Handshake via Relay
    Talent-->>Producer: Low-Latency Preview Video + Mic Audio (WebRTC Media Track, < 200ms)
    Talent-->>Producer: StudioRemoteState Telemetry (WebRTC DataChannel, 10Hz)
    Producer->>Talent: Live Script Edit (updateText beyond read boundary), Pause, Rewind, Drop Marker
    Note over Talent: Read-locked text stays immutable; upcoming words update seamlessly!
```

### Key Engineering Requirements
- **Zero-Disruption Live Edits:** Reuses Dante's existing read-boundary preservation (`updateTextFromDirector(_:readCharCount:)`) so a producer can rewrite paragraph 3 while talent is mid-sentence in paragraph 1 without jumping the scroll position.
- **Zero-Retention Media Relay:** WebRTC streams are DTLS-SRTP encrypted peer-to-peer (falling back to managed TURN relays only behind strict corporate firewalls) and **never recorded or stored on relay servers**—critical for executive comms and embargoed product launches.
- **Producer Cue Whisper ("Private On-Screen Note"):** Producer can send a transient 4-second cobalt cue pill (`"Smile more on this next stat"` / `"One more take with higher energy"`) that appears inside the prompter overlay without altering the script text or NLE transcript.

---

## 4. Cloud Backend & Sync Architecture

### 4.1 Hybrid Local-First Sync (`ScriptSyncTransport`)
- **Offline-First Guarantee:** Dante ALWAYS reads/writes locally first (`ScriptLibraryPersistence`). Network outages during a shoot never interrupt filming.
- **Pluggable Transport:** Implement `StudioCloudSyncTransport: ScriptSyncTransport` using HTTPS REST + WebSocket push (Postgres + Row-Level Security via Supabase / Neon + Fly.io or Cloudflare Workers + Durable Objects for live rooms).
- **Conflict Resolution:**
  - Metadata & script list: Deterministic LWW (`DanteScript.merge` + soft-delete tombstones, already implemented in `v1.5.0`).
  - Concurrent multi-writer script body editing in web workspace: Yjs / Automerge CRDT document snapshots serialized cleanly back into `DanteScript.pages: [String]`.

### 4.2 Artifact & Handoff Storage
- **Signed Object Storage (Cloudflare R2 / S3):** Stores lightweight `TakeTranscriptRecord.json`, `.FCPXML`/`.EDL`, `.SRT`, and optional low-bitrate proxy videos (zero egress fees on R2!).
- **Automatic Webhooks & Integrations:** On `take.completed`, trigger configurable webhooks to:
  - **Slack / Discord** (*"New take recorded for Q4 Keynote — 3m 42s · 154 WPM · 1 retake · Pull Rough Cut →"*)
  - **Frame.io / Notion / Linear / Asana** (automatically updates episode status from `Filming` → `Ready for Edit` and attaches the Handoff Pack link).

---

## 5. Enterprise Security & Privacy Posture

| Control | Implementation |
| :--- | :--- |
| **Encryption in Transit & at Rest** | TLS 1.3 everywhere, WebRTC DTLS-SRTP, AES-256 encrypted cloud storage. |
| **Optional End-to-End Encrypted Scripts** | Client-side workspace key wrapping for confidential M&A, earnings calls, and embargoed product launches. |
| **Guest Approval Links** | Expiring, single-script scoped tokens with optional email magic-link verification and immutable approval audit logs (`approvedBy`, `approvedAt`, `sha256(script)`). |
| **Media Privacy** | Raw 4K footage stays local on the creator's Mac/iPhone unless the team explicitly enables cloud proxy upload. |

---

## 6. Phased Rollout & Team KPIs

1. **Phase 3A — Shareable Client Approval Links & Cloud Handoff Links:** Zero-auth review page + hosted Handoff Pack download link (instant viral touchpoint with clients and editors!).
2. **Phase 3B — Multi-Seat Web Script Workspace (`studio.dante.app`):** Writer/Editor/Talent roles syncing natively with Dante macOS & iOS via `StudioCloudSyncTransport`.
3. **Phase 3C — Remote Internet Producer Mode (WebRTC):** Live global directing with low-latency camera preview, live script edits, and producer whisper cues.

### Key Metrics
- **Viral Expansion Ratio:** `% of Client Approval Links / Editor Handoff Packs that convert a guest editor/producer into a new workspace`.
- **Team Seat Expansion:** Average active seats per paid Studio workspace (target `3.5+` seats: 1 Writer + 1 Talent + 1–2 Editors).
- **Net Dollar Retention (NDR):** Target `> 115%` annually on Studio/Agency tier.
