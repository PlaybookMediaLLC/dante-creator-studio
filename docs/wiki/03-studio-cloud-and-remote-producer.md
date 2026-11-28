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

---

## 7. Deep Feature Catalog — 30 Features for Dante Studio Cloud & Remote Producer

### 1. Multi-Seat Studio Workspaces (`Writer`, `Talent`, `Approver`, `Editor`)
- **Description:** Dedicated team workspaces with role-based permissions separating script authoring, legal/brand approval, live filming, and post-production asset access.
- **User Journey:** Agency admin creates a workspace for a SaaS client → invites 1 scriptwriter, 1 CEO (Talent), 1 CMO (Approver), and 1 video editor → each member sees only the tools relevant to their role.

### 2. Web-Based Collaborative Script Editor (`studio.dante.app`)
- **Description:** Browser-native script editor with real-time CRDT multi-cursor collaboration, Speakability Linter, `[B-ROLL]` chips, and runtime estimator syncing instantaneously to Dante macOS and iOS apps.
- **User Journey:** Scriptwriter polishes a keynote script in Chrome on Windows → clicks Save → executive opens Dante on their MacBook Pro 5 seconds later and sees the exact updated script ready to film.

### 3. Global Remote Internet Producer Mode (WebRTC Live Directing)
- **Description:** Upgrades local Wi-Fi Director Mode to encrypted internet WebRTC so a producer anywhere in the world can direct talent live—editing upcoming lines, controlling pace, and starting/stopping takes in real time.
- **User Journey:** Producer in New York sends a secure session link to a founder in London → founder opens Dante macOS → producer guides the founder through 4 takes live with `< 120ms` script sync.

### 4. Low-Latency Return Camera & Audio Confidence Monitor
- **Description:** Streams a zero-retention, low-latency (`< 200ms`) WebRTC preview of talent's camera and microphone back to the Remote Producer's browser so they can judge framing, eye contact, and vocal energy live.
- **User Journey:** Producer watches the founder's framing in Chrome → notices harsh window glare on their glasses → asks them to angle the laptop 10 degrees before rolling Take 1.

### 5. Private On-Screen Producer Whisper Cues
- **Description:** Lets the Remote Producer send discreet 4-second cobalt cue pills (`"Slow down slightly"`, `"Bigger smile on the next line"`, `"One more take for safety"`) directly into talent's teleprompter without modifying the script or transcript.
- **User Journey:** Talent rushes through a key product metric → producer types `"Breathe + repeat that stat slower"` → pill glides gently across the notch ear → talent nails the pickup naturally on camera.

### 6. Read-Locked Live Script Rewriting Mid-Take
- **Description:** Preserves Dante's read-boundary lock so a remote producer can fix awkward wording in paragraph 4 while talent is actively speaking paragraph 2, without jumping the scroll position.
- **User Journey:** Producer hears an outdated quarter number coming up two lines ahead → edits `"Q3"` to `"Q4"` live in the browser → talent reads `"Q4"` effortlessly without ever realizing a last-second fix happened.

### 7. Zero-Login Shareable Client / Brand Approval Links
- **Description:** Generates clean, branded, expiring review URLs where sponsors or legal teams can read scripts, leave line-level comments, and click **Approve & Lock** without creating a Dante account.
- **User Journey:** Sponsored YouTuber clicks **Share for Brand Review** → sends link to brand manager → brand manager leaves one note on the CTA, approves the revised version, and receives a timestamped confirmation receipt.

### 8. Cryptographic Approved-Copy Revision Lock & Audit Trail
- **Description:** Stamps approved scripts with a SHA-256 content hash, approver identity, and UTC timestamp; any post-approval edit clearly flags `Modified After Approval` before filming begins.
- **User Journey:** Financial-services compliance officer approves a CEO video script → talent opens Dante to film → green `✓ Compliance Approved (v3)` badge confirms zero unauthorized edits occurred.

### 9. Inline Threaded Comments & `@Mentions` on Script Lines
- **Description:** Google-Docs-style inline comments anchored to specific sentences or `[B-ROLL]` cues with `@mention` notifications and one-click Resolve.
- **User Journey:** Editor highlights `[B-ROLL: warehouse tour]` and comments `@writer Do we have vertical footage for this?` → writer replies with Drive link and resolves the thread before shoot day.

### 10. Visual Side-by-Side Script Version History & Rollback
- **Description:** Captures automatic immutable snapshots at every major milestone (`Draft`, `Submitted`, `Approved`, `Filmed`) with color-coded red/green diffs and 1-click restore.
- **User Journey:** Executive prefers yesterday's sharper opening hook → opens **Version History** → compares `v4` vs `v2` side by side → restores only the opening paragraph in two clicks.

### 11. Episode Production Kanban Board (`Idea → Script → Approval → Film → Edit → Published`)
- **Description:** Visual pipeline board inside Studio Cloud organizing scripts across stages with assignees, shoot dates, target runtimes, and completion status.
- **User Journey:** YouTube channel producer opens Monday's Kanban board → sees 3 scripts in `Approved (Ready to Film)` and 2 takes in `Ready for Edit` → assigns Thursday's shoot queue in 30 seconds.

### 12. Shared Team Studio Snippets & Brand Compliance Blocks
- **Description:** Workspace-wide `/cta`, `/legal`, and `/sponsor` snippet library managed centrally by admins so updating a disclaimer updates every upcoming script across the team.
- **User Journey:** Legal updates a standard medical disclaimer once in Workspace Snippets → every writer inserting `/disclaimer` immediately gets the new locked copy.

### 13. Automatic Cloud Editor Handoff Portal
- **Description:** Uploads lightweight `TakeTranscriptRecord.json`, Auto-Rough-Cut `.FCPXML`/`.EDL`, `.SRT`/`.VTT`, B-Roll Shot List, and optional 720p proxy automatically to an episode's **Edit Ready** page the moment talent stops filming.
- **User Journey:** Founder finishes filming a 5-minute product announcement → closes their MacBook → editor immediately receives a link containing rough cut, captions, proxy, and shot list—no manual zipping or uploading.

### 14. Slack, Discord & Microsoft Teams Live Production Webhooks
- **Description:** Sends rich interactive notifications to team channels when scripts are approved, remote sessions go live, or new takes finish filming (with WPM, duration, retake count, and direct Handoff links).
- **User Journey:** Talent wraps Take 2 → `#video-production` in Slack instantly posts: *"🎬 Q4 Launch Script — Take 2 filmed (4:12 · 151 WPM · 1 retake) · [Open Handoff Pack]"*.

### 15. Native Frame.io, Notion & Linear Workflow Sync
- **Description:** Two-way status connectors syncing episode cards with Notion databases, Linear tickets, and Frame.io review folders automatically.
- **User Journey:** Team tracks content calendar in Notion → approving a script in Dante flips Notion status to `Ready to Shoot` → finishing the take flips it to `In Edit` and links the Handoff Pack automatically.

### 16. Scheduled "Shoot Day" Booking Links for Executive Talent
- **Description:** Lets producers send a single calendar-ready link (`Launch Dante Session`) that automatically opens Dante on the executive's Mac/iPad pre-loaded with the exact approved script and remote producer room.
- **User Journey:** Busy CEO clicks the 2:00 PM calendar link → Dante opens straight into the approved script with camera framing ready and the producer already waiting live—zero setup confusion.

### 17. Multi-Talent Studio Room (Co-Host Remote Sync)
- **Description:** Synchronizes teleprompters across two remote co-hosts in different cities simultaneously, highlighting `HOST A:` and `HOST B:` lines in lockstep over WebRTC DataChannels.
- **User Journey:** Two co-founders in Austin and Berlin film a joint launch video → both Mac teleprompters scroll together in real time as each speaker delivers their color-coded lines.

### 18. End-to-End Encrypted ("Zero-Knowledge") Workspace Vault
- **Description:** Optional client-side AES-256-GCM encryption for enterprise workspaces where script text is encrypted before leaving macOS/iOS/browser so even Dante servers cannot read confidential earnings or M&A copy.
- **User Journey:** Public-company IR team enables **E2E Vault** → prepares quarterly earnings remarks → enjoys cloud team sync with strict cryptographic confidentiality.

### 19. Shared Agency Client Portals (White-Label Subdomains)
- **Description:** Allows video agencies to present review links and Handoff portals under custom branding (`scripts.youragency.com`, agency logo & accent palette).
- **User Journey:** Boutique agency invites a Fortune 500 client to `scripts.brightframe.tv` → client experiences a seamless bespoke agency portal powered by Dante Studio Cloud.

### 20. Remote Producer "Mark Best Take" & Live Take Tagging
- **Description:** Lets the Remote Producer rate takes (`★ Keeper`, `Good Hook`, `Outtake`) and drop timestamped editor notes (`"Cut smile at 1:12"`, `"Use audio from Take 2"`) live while watching talent film.
- **User Journey:** Producer watches 3 takes live → stars Take 2 and drops 4 timestamped notes → those exact notes appear automatically as yellow markers inside the editor's Resolve/Premiere timeline.

### 21. Offline-First Shoot-Day Cache & Automatic Conflict-Free Re-Sync
- **Description:** Caches assigned shoot-day scripts, snippets, and presets locally on Mac/iPhone/iPad so location shoots in basements or airplanes work flawlessly and sync takes automatically once back online.
- **User Journey:** Documentary team films on location with zero Wi-Fi → records 6 takes cleanly offline → returns to the hotel → Dante uploads all 6 take timelines and analytics to Studio Cloud automatically.

### 22. Single Sign-On (SSO / SAML / Sign in with Apple & Google)
- **Description:** Enterprise authentication supporting Google Workspace, Microsoft Entra ID, Okta SAML 2.0, and Sign in with Apple with automated seat provisioning.
- **User Journey:** Corporate comms employee clicks **Continue with Okta** → instantly joins their company's Dante Studio workspace with pre-assigned `Talent` permissions.

### 23. Team Script Templates & Brand Tone Presets
- **Description:** Shared workspace templates bundling script outline, target WPM, creator preset, locked disclaimers, and caption styling so every creator on a multi-host channel sounds consistent.
- **User Journey:** Media network hires a new host → host picks the **Channel Standard 8-Min Explainer** template → target WPM, intro/outro snippets, and `[B-ROLL]` format are pre-configured automatically.

### 24. Guest Talent Mobile Web / Instant iPad Join (QR Code)
- **Description:** Lets an external podcast guest or one-time interviewee join a Remote Producer session on their iPhone/iPad or browser by scanning a QR code—no permanent seat required.
- **User Journey:** Agency films a 2-minute customer testimonial with a client → customer scans QR code on their iPad → reads producer-guided talking points smoothly while looking at the lens.

### 25. Team Shoot-Day Analytics & Production Throughput Dashboard
- **Description:** Workspace dashboard summarizing scripts approved, takes filmed, average retakes per host, rough-cut hours saved, and bottleneck stages (`Waiting on Approval` vs. `In Edit`).
- **User Journey:** Creative Director reviews Friday's Studio Dashboard → sees the team filmed 14 videos with 38% fewer retakes than last month and saved an estimated 11 hours of A-roll rough cutting.

### 26. Per-Take Proxy Video Review & Frame-Accurate Comments
- **Description:** Lets producers and clients play back uploaded 720p take proxies right inside Studio Cloud with frame-accurate timeline comments synced back to the script words.
- **User Journey:** Client watches Take 2 proxy in their browser → pauses at `0:48` and leaves a note `"Trim this clause"` → editor sees the exact comment pinned to `0:48` in their NLE plugin.

### 27. Automated Script Archive & Retention Policies
- **Description:** Configurable enterprise data retention rules (e.g., auto-purge proxies after 30 days, archive published scripts after 90 days) for compliance and storage hygiene.
- **User Journey:** Compliance admin sets **Auto-Delete Cloud Proxies After 30 Days** → workspace stays clean and compliant with zero manual housekeeping.

### 28. Real-Time Presence Indicators Across Mac, iOS & Web
- **Description:** Shows live avatars (`"Sarah is editing Page 2"`, `"Alex is filming live on MacBook Pro"`) so team members never overwrite each other right before a shoot.
- **User Journey:** Writer opens a script to tweak a sentence → sees `"🔴 Alex is currently filming this script"` → waits 2 minutes (or switches to Remote Producer mode) instead of causing mid-take churn.

### 29. Multi-Channel Brand Switcher
- **Description:** Lets media networks and agencies manage multiple distinct brands/channels (each with separate scripts, templates, snippets, webhooks, and caption branding) under one billing account.
- **User Journey:** Creator running both a Main Tech Channel and a Clips Channel switches brand space via `⌘⇧B` → library, presets, and Slack handoff targets switch cleanly.

### 30. Seamless Migration Bridge From Personal iCloud to Studio Cloud
- **Description:** One-click wizard importing existing local/CloudKit scripts, snippets, and take histories into a new Studio Cloud team workspace with zero data loss or duplicate IDs.
- **User Journey:** Solo YouTuber hires their first writer and editor → upgrades to Studio Cloud → clicks **Import My Local Library** → all 42 scripts and take archives sync to the team in 10 seconds.
