# Pillar 05 — Distribution, Hardware Partnerships, Cross-Platform Expansion & Monetization

[← Pillar 04: Audience Retention Feedback Loop](./04-audience-retention-feedback-loop.md) · [Deep Wiki Index](./README.md)

---

## 1. Strategic Context & Why This Matters

Great creator tools don't win on features alone—they win by combining **an irresistible free wedge**, **viral workflow touchpoints**, **hardware ecosystem distribution**, **cross-platform reach**, and a **pricing ladder aligned with creator revenue**.

Once Dante ships its `v2.0` workflow suite and `v3.0` studio pillars, this document defines how Dante scales adoption, expands beyond Apple-only users, and builds durable recurring revenue.

---

## 2. Product-Led Growth (PLG) & Built-In Viral Loops

Every creator sits inside a network of **fellow creators, freelance editors, agencies, and brand sponsors**. Dante's workflow naturally creates 4 organic distribution loops without annoying watermarks:

| Viral Loop | Trigger | Who Discovers Dante | Conversion Path |
| :--- | :--- | :--- | :--- |
| **1. The "2-Second Rough Cut" Demo** | Creator posts a 30s Reel/X clip showing raw footage + Dante `.FCPXML` cutting out 10 minutes of stumbles instantly. | Other YouTubers & solo creators. | Downloads Free macOS/iOS app → upgrades to Pro for Auto-Rough-Cut. |
| **2. Editor Handoff Pack (`#36`)** | Creator sends `Shoot-Pack.zip` or Studio Cloud link to their freelance editor. | Freelance editors who work with **5–15 other creators**! | Editor saves 2 hours → recommends Dante to every other client they edit for. |
| **3. Client / Sponsor Approval Link (`#47`)** | Agency sends clean script approval page to a brand marketing lead. | Marketing teams & video agencies. | Brand asks their internal exec-comms team to adopt Dante Studio Cloud. |
| **4. "My Desk Setup" Free Wedge** | Core snapped-to-notch teleprompter looks unmistakably sharp in creator desk-tour videos. | Aspiring creators watching YouTube gear tours. | Searches "Dante teleprompter" → zero-friction free download. |

### Signature `v2.0` Launch Playbook (Product Hunt / X / YouTube)
- **Hero 45-Second Video:** Split-screen recording—left side shows a creator intentionally stumbling twice while reading from Dante's snapped-to-notch overlay (`Smart Retake` rewinds automatically); right side shows dropping the resulting `.FCPXML` into DaVinci Resolve / Final Cut Pro and watching both stumbles vanish in 1 second.
- **Creator Seeding:** Gift lifetime Pro licenses to 25–50 mid-sized tech/filmmaking YouTubers (`20k–250k` subs—higher engagement and authenticity than mega-channels) who actively review Elgato Prompter, OBS, and Mac desk setups.

---

## 3. Hardware & Creator Gear Ecosystem Strategy

Hardware manufacturers sell glass, mics, and decks—they actively seek standout software that makes their hardware effortless to use.

| Hardware Partner | Technical Integration in Dante | Co-Marketing Opportunity |
| :--- | :--- | :--- |
| **Elgato Prompter** | One-click **"Elgato Prompter (9-inch)"** display profile in External Display Settings (auto-sets horizontal mirror, optimal `28pt` column width, safe eye-line focal zone, and brightness preset). | Featured software recommendation in Elgato creator guides & YouTube reviews. |
| **Elgato Stream Deck** | Official **Dante Studio** Stream Deck Marketplace plugin (`#48`) with live WPM, Page, and Rec status LCD icons. | Direct discovery inside Elgato Marketplace (millions of streamers & YouTubers). |
| **DJI Mic / RØDE Wireless** | Auto-detected external mic profiles on macOS & iOS (`#26`) with tailored VAD speech threshold & clipping guardrail. | Featured in mobile filmmaking creator kits. |
| **Glide Gear / Padcaster / Desview** | Built-in **Beam-Splitter Glass** iPad/iPhone presets (instant horizontal mirror + high-contrast obsidian theme + Bluetooth foot-pedal pairing). | Affiliate/bundle partnerships with teleprompter rig makers. |
| **USB/Bluetooth Foot Pedals (Elgato Pedal, iRig BlueTurn, AirTurn)** | Zero-config out-of-the-box bindings (already shipped via `StudioControlBindings` in `v1.6.0`!) + visual key-capture remapper in Settings. | Hands-free creator tutorials & reviews. |

---

## 4. Cross-Platform Expansion Roadmap

### 4.1 Dante for Windows (`v4.0` Market Doubler)
Over **60% of OBS, Twitch, gaming, tech-review, and corporate-comms creators** run Windows.
- **Architectural Strategy — Shared Portable Core:**
  - Keep all pure algorithms (`PromptTextProcessor`, `PromptMatcher`, `PacingCoachEngine`, `TakeTimelineRecorder`, `RoughCutBuilder`, `TakeExporters`, `StudioRemoteProtocol`, `OBSWebSocketProtocol`) cleanly isolated from UIKit/AppKit—either compiling our pure-Swift shared package via **Swift for Windows** (`swiftc` + C-ABI / Swift-WinRT bindings) or mirroring the clean core in **Rust** with a crisp **WinUI 3 / Tauri** native desktop shell!
  - Reuses the exact same `StudioRemoteProtocol` (so existing **iPhone/iPad Studio Remote** controls Windows PCs seamlessly over mDNS/Bonjour!), exact same **OBS WebSocket v5** sync, exact same **Whisper.cpp / TranscribeCpp** offline speech tracking, and exact same **Dante Studio Cloud** sync.

### 4.2 Dante for Apple Vision Pro (`visionOS`)
- **High-Value Niche:** Keynote speakers, executive coaches, and studio creators wearing Vision Pro during rehearsal—or mounting a floating spatial teleprompter directly around a physical cinema camera rig in passthrough mode (zero hardware beam-splitter glass required, invisible on external cameras!).
- **Low Marginal Cost:** Because Dante is already SwiftUI + `@Observable` + Swift 6 strict-concurrency clean (`Textream/Shared/`), bringing the core prompter + Smart Follow + Pacing Coach to `visionOS` requires minimal platform glue.

---

## 5. Monetization & Packaging Architecture

### 5.1 Pricing Ladder

| Tier | Price | Target User | Included Capabilities |
| :--- | :--- | :--- | :--- |
| **Free** | `$0` forever | Solo / New Creators (Viral Wedge) | Snapped-to-notch, Floating & iOS Teleprompter · Smart Follow (Apple Speech & Offline Local Models) · Smart Retake · Live Pacing Coach · Up to 5 active scripts · Basic `.SRT` export |
| **Pro Creator** | `$14/mo` or `$119/yr` *(or Lifetime launch deal)* | Active YouTubers, Short-Form Creators, Educators | **Unlimited scripts & Folders** · **Auto-Rough-Cut `.FCPXML`/`.EDL` export** · **Native FCP / Resolve / Premiere plugins** · **Native Kinetic Captions renderer** · **Batch Queue & A/B Hooks** · **Two-Way OBS & Stream Deck** · **Mac Studio Recorder** · **iCloud + Bonjour Sync** · **Editor Handoff Pack** · **Multi-Language Subtitles** |
| **Studio / Team** | `$49/mo` (includes 3 seats, `+$15/seat`) | YouTube Channels, Agencies, Exec Comms | Everything in Pro + **Dante Studio Cloud** multi-seat workspaces (Writer / Talent / Editor roles) · **Remote Internet Producer Mode (WebRTC)** · **Client Approval Links & Revision Locks** · **Frame.io / Notion / Slack automation** · **YouTube Retention Overlay & Delivery Profile** |

### 5.2 Dual-Channel Billing Parity (Mac/iOS App Store + Direct DMG)
Because Dante ships on **both** the Apple App Store (macOS + iOS/iPadOS Universal Purchase) and **Direct Notarized DMG** (GitHub Releases / website):
- **App Store Builds (`#if APP_STORE`):** Native **StoreKit 2** subscriptions (`Universal Purchase` across macOS, iOS, and iPadOS—subscribe once on iPhone, unlocked automatically on Mac!).
- **Direct DMG & Web Studio Builds:** **Stripe / Paddle** (Merchant of Record handling global VAT/sales tax) with a lightweight license key / Dante Account login synced cleanly via **RevenueCat** (or unified entitlement endpoint) so a creator who buys on the web unlocks the App Store iOS app and vice versa!

---

## 6. North Star Metrics & Operating Cadence

| Funnel Stage | Metric | Healthy Target |
| :--- | :--- | :--- |
| **Activation** | % of new installs that complete 1 full take (`>= 30s`) within 48 hours | `> 45%` |
| **Core Habit** | Weekly Active Filming Creators (≥ 2 takes/week) | Track WAU/MAU `> 35%` |
| **Value Proof** | % of completed takes exporting `.SRT`, `.FCPXML`, Rough-Cut MP4, or NLE Plugin import | `> 50%` |
| **Monetization** | Free → Pro Creator conversion within 30 days | `5% – 9%` |
| **Retention** | Pro annual plan mix & 12-month logo retention | `> 60%` annual mix · `> 75%` 12-mo retention |
| **Up-Market** | Studio Team Net Dollar Retention (NDR) | `> 115%` |
