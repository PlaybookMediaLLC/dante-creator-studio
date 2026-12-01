# Pillar 05 — Distribution, Hardware Partnerships, Cross-Platform Expansion & Monetization

[← Pillar 04: Audience Retention Feedback Loop](./04-audience-retention-feedback-loop.md) · [Deep Wiki Index](./README.md) · [Next: Pillar 06 — Speech Synthesis & Delivery Intelligence →](./06-speech-synthesis-and-delivery-intelligence.md)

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

---

## 7. Deep Feature Catalog — 30 Features for Distribution, Hardware, Platforms & Monetization

### 1. Zero-Friction Free Core Teleprompter ("Viral Desk-Setup Wedge")
- **Description:** Keeps the core snapped-to-notch, floating, and iOS teleprompter + Smart Follow + Smart Retake genuinely free forever (no watermarks, no time-limited crippleware) so creators enthusiastically recommend Dante in gear videos.
- **User Journey:** Viewer watches a *"My 2026 Desk Setup"* YouTube video featuring Dante's notch overlay → downloads Dante free in 15 seconds → falls in love on their first take → upgrades to Pro when they want Auto-Rough-Cut `.FCPXML`.

### 2. One-Click "Elgato Prompter (9-inch)" Calibrated Display Preset
- **Description:** Built-in external display profile tuned specifically for the Elgato Prompter's 9-inch `1024×600` DisplayLink screen (auto-configuring horizontal mirror, optimal narrow column width, readable type scale, and eye-line focal zone).
- **User Journey:** Creator plugs in an Elgato Prompter → picks **Elgato Prompter** in Dante External Display Settings → text appears perfectly mirrored and centered directly over the lens in 3 seconds with zero manual tweaking.

### 3. Official Elgato Stream Deck Marketplace Plugin
- **Description:** Publishes a signed, verified **Dante Studio** plugin on the Elgato Marketplace with dynamic LCD keys showing live WPM, active Page (`2/5`), and color-coded Live/Paused status.
- **User Journey:** Stream Deck user searches `"teleprompter"` in Elgato Marketplace → installs Dante Studio → drags Play/Pause, Rewind Sentence, and Drop Marker onto their Stream Deck grid.

### 4. Beam-Splitter Glass Rig Presets (Glide Gear, Padcaster, Desview)
- **Description:** Pre-calibrated iPad and iPhone mirror profiles tailored to popular physical beam-splitter glass hoods, locking orientation, disabling idle sleep, maximizing obsidian contrast, and inverting controls cleanly.
- **User Journey:** Creator slides their iPad into a Glide Gear TMP 100 hood → taps **Beam-Splitter Rig** preset → text mirrors cleanly for the glass while touch/remote controls stay intuitive.

### 5. Auto-Detected Wireless Mic Profiles (DJI Mic 2, RØDE Wireless PRO, Shure MV7)
- **Description:** Detects popular creator microphones by USB/Bluetooth device name and automatically tunes Voice Activity Detection sensitivity, noise-floor gating, and audio clipping warnings.
- **User Journey:** Creator plugs a DJI Mic 2 USB-C receiver into their iPhone → Dante displays `🎙️ DJI Mic 2 Active` and auto-optimizes speech tracking thresholds for crisp lavalier audio.

### 6. Visual Foot-Pedal & Presenter Clicker Key-Capture Remapper
- **Description:** Interactive Settings wizard ("Press any pedal or clicker button to bind…") supporting Elgato Stream Deck Pedal, iRig BlueTurn, AirTurn, Logitech Spotlight, and generic USB HID pedals.
- **User Journey:** Creator steps on their middle foot pedal in Dante Settings → binds it to **Rewind Sentence (Smart Retake)** → tests it live with immediate visual confirmation.

### 7. Universal Apple Purchase (StoreKit 2 Across macOS, iOS & iPadOS)
- **Description:** Implements Apple StoreKit 2 Universal Purchase so a single Pro Creator subscription unlocks all Pro features seamlessly across Mac, iPhone, and iPad App Store builds.
- **User Journey:** Creator subscribes to **Dante Pro** via Face ID on their iPhone → opens Dante on their MacBook Pro from the Mac App Store → Pro unlocks automatically with zero second login.

### 8. Unified Direct DMG + App Store Billing Parity (Stripe/Paddle + Account Sync)
- **Description:** Bridges web/Direct-DMG subscriptions (Stripe or Paddle Merchant of Record handling global VAT/GST) with App Store entitlements via a unified account/license sync layer, following Apple App Store Guideline 3.1.3(b) (Multiplatform Services — no external purchase steering inside App Store builds outside approved regional entitlements).
- **User Journey:** Creator downloads the notarized `.dmg` directly from `studio.dante.app`, buys **Pro Annual** via Apple Pay on the web, and signs into their iPhone App Store app—Pro activates everywhere seamlessly.

### 9. Interactive "2-Second Rough Cut" In-App Demo Sandbox
- **Description:** Includes a built-in 25-second sample take (with an intentional stumble + silence) inside the app so first-time users can experience Auto-Rough-Cut `.FCPXML` & `.SRT` export *before* even filming their own script.
- **User Journey:** New user downloads Free Dante → clicks **Try 2-Second Rough Cut Demo** → watches Dante strip the stumble and generate a clean `.FCPXML` → immediately understands why Pro is worth `$14/mo`.

### 10. Context-Aware, Non-Intrusive Pro Upgrade Moments
- **Description:** Surfaces Pro capabilities naturally at high-value moments (e.g., `"Your take has 3 retakes & 48s of silence — Unlock Auto-Rough-Cut to cut them in 1 click"`) with a 14-day full-feature trial, never blocking an active recording!
- **User Journey:** Creator finishes a messy 12-minute shoot → summary card calculates `2m 14s removable with Auto-Rough-Cut` → clicks **Start 14-Day Free Pro Trial** → exports the rough cut immediately.

### 11. Dante for Windows — Native Desktop App (Shared Portable Core)
- **Description:** Ships a fast native Windows 11 app sharing Dante's exact matching, pacing, rough-cut, OBS WebSocket v5, and `StudioRemoteProtocol` engines—unlocking 60%+ of OBS/Twitch/corporate creators.
- **User Journey:** Windows tech YouTuber installs Dante for Windows → connects OBS WebSocket on port `4455` → pairs their iPhone via `StudioRemoteView` over local Wi-Fi → enjoys the exact same Pro workflow on PC.

### 12. Cross-Platform Windows PC ↔ iPhone/iPad Studio Remote & Script Sync
- **Description:** Ensures existing iOS/iPadOS Dante apps discover and control Windows Dante instances via mDNS (`_dante-director._tcp`) and sync scripts seamlessly via Dante Studio Cloud.
- **User Journey:** Creator writes a script on their iPhone on the subway → sits down at their Windows editing rig → script is already loaded and controllable from their iPhone.

### 13. Dante for Apple Vision Pro (`visionOS` Spatial Prompter)
- **Description:** Native `visionOS` app floating a razor-sharp, translucent spatial teleprompter directly around a physical cinema lens or podium in passthrough—completely invisible to external cameras with zero glass hood.
- **User Journey:** Keynote speaker puts on Vision Pro to rehearse a 20-minute talk (or films a rehearsal take) → pins the spatial script at natural eye height → hands stay 100% free while Smart Follow tracks every word.

### 14. Creator Referral Program ("Give 1 Month Pro, Get 1 Month Pro")
- **Description:** Built-in referral link generator inside Dante Settings tracking creator-to-creator and editor-to-creator referrals automatically with stacked free Pro credits.
- **User Journey:** Freelance editor refers 6 YouTube clients using their referral link → every client gets 30 days of Pro free and the editor earns 6 months of Pro automatically.

### 15. Creator Affiliate & YouTube Gear-Link Partner Portal
- **Description:** Turnkey 25–30% recurring affiliate program (via Paddle/Rewardful/Lemon Squeezy) specifically designed for tech YouTubers, filmmaking educators, and newsletter writers featuring Dante in desk-setup videos.
- **User Journey:** Filmmaking YouTuber reviews Dante's Auto-Rough-Cut workflow → drops their affiliate link in the description → earns recurring monthly revenue on every viewer who upgrades to Pro.

### 16. Education, Student & Nonprofit Discount Tier (50% Off)
- **Description:** Instant `.edu` / SheerID-verified 50% discount for university students, professors, teachers, and nonprofits creating educational video lessons.
- **User Journey:** Professor verifies their `.edu` email in 20 seconds → unlocks Dante Pro at 50% off → records an entire semester's flipped-classroom lectures with auto-generated `.SRT` accessibility captions.

### 17. Launch-Day Lifetime Believer Tier (Early Cash-Flow Engine)
- **Description:** Time-limited early-adopter Lifetime Pro license (`$199–$249` one-time, excluding ongoing cloud video relay costs) during `v2.0` Product Hunt / indie launch to fund rapid development and build vocal evangelists.
- **User Journey:** Indie creator discovers Dante on Product Hunt launch day → grabs the Lifetime Pro Believer pass → becomes a lifelong vocal advocate on X, Reddit, and Discord.

### 18. Built-In Sparkle Auto-Updater for Direct Notarized macOS DMGs
- **Description:** Integrates EdDSA-signed **Sparkle 2** (`appcast.xml` auto-generated by `semantic-release`!) into direct Developer ID DMG builds so direct-download Mac users receive seamless 1-click background updates just like the App Store.
- **User Journey:** Dante `v2.1` ships on GitHub Releases → direct-DMG users get a clean native *"Dante 2.1 is ready — Install & Relaunch"* prompt instead of manually re-downloading DMGs.

### 19. Homebrew Cask Official Distribution (`brew install --cask dante`)
- **Description:** Automated Homebrew Cask formula updated on every `semantic-release` tag so developer-educators, tech YouTubers, and engineering teams can install and upgrade Dante from Terminal.
- **User Journey:** DevRel engineer sets up a new MacBook → runs `brew install --cask dante` → gets the latest signed, notarized universal macOS build in 5 seconds.

### 20. Shareable "Made Faster With Dante" Optional Handoff & Showcase Cards
- **Description:** Clean, zero-cringe optional footer on Client Approval links and Editor Handoff portals (`"Prepared in Dante Studio · Rough Cut & Markers Ready"`) plus shareable post-shoot savings cards.
- **User Journey:** Editor opens a client's Handoff Pack portal → sees how cleanly the rough cut & shot list were generated → clicks the subtle Dante badge and installs Dante for their own agency.

### 21. Localized App Store & Website Presence (10 Core Creator Markets)
- **Description:** Localizes app UI strings (String Catalogs `.xcstrings`), App Store screenshots, and `docs/` landing pages into English, Spanish, Portuguese, French, German, Japanese, Korean, Hindi, Arabic (RTL!), and Simplified Chinese.
- **User Journey:** Creator in Brazil or Japan searches *"teleprompter"* on the Mac/iOS App Store → finds Dante fully localized in their native language with local speech-recognition guidance ready out of the box.

### 22. Interactive Web Playground & Runtime Calculator on `docs/` (SEO Funnel)
- **Description:** Free high-intent web tools hosted on Dante's marketing site (`Teleprompter Script Timer`, `SRT to FCPXML Converter`, `Speakability Checker`) capturing organic Google search traffic from creators.
- **User Journey:** Creator Googles *"how long is a 900 word video script"* → uses Dante's free web calculator → clicks **"Open Directly in Dante (Free Mac & iOS App)"** via `dante://read?...` deep link!

### 23. Interactive Deep-Link & Apple Shortcuts / Raycast Extension Ecosystem
- **Description:** Expands `dante://` URL schemes (`dante://new`, `dante://batch`, `dante://export-last`) plus native **Apple Shortcuts** (`AppIntents`) and a **Raycast Extension** so power creators automate their studio in one keystroke.
- **User Journey:** Creator triggers a Raycast command `"Start Shoot Mode"` → macOS turns on Elgato Key Lights via HomeKit, launches OBS, opens Dante with today's script, and starts the `3-2-1` countdown automatically.

### 24. Privacy-First Opt-In Anonymous Product Telemetry
- **Description:** Lightweight, GDPR/App Store privacy-compliant anonymous product analytics (strictly opt-in, zero script text or audio ever collected) tracking activation, feature adoption, and crash-free session rates. Enabling this feature requires updating `PrivacyInfo.xcprivacy`, App Store Privacy Nutrition Labels, and `docs/privacy.html` before shipping.
- **User Journey:** Product team sees 72% of opted-in Pro users export `.FCPXML` while only 18% use `.EDL` → prioritizes Final Cut & Resolve polish backed by real creator usage data without compromising privacy.

### 25. Team Volume Licensing & Invoice / PO Billing for Universities & Enterprises
- **Description:** Self-serve annual team checkout (`5–100+` seats) supporting corporate credit cards, downloadable VAT invoices, and purchase-order onboarding for media schools and corporate comms teams.
- **User Journey:** University media lab purchases 25 annual Dante Studio seats via invoice → receives a single workspace invite link for all 25 studio Mac workstations.

### 26. In-App Creator Academy ("5-Minute Better On-Camera Guides")
- **Description:** Short, practical built-in studio micro-guides (camera distance vs. column width to hide eye movement, lighting placement for beam-splitter glass, framing 9:16 hooks) accessible right inside onboarding.
- **User Journey:** First-time teleprompter user learns the *"arm's length + narrow 360pt column"* rule inside Dante → nails natural eye contact on their very first upload and tells friends how effortless Dante feels.

### 27. Public Creator Template Marketplace (Community Script Blueprints)
- **Description:** Curated gallery of proven creator script frameworks (*Ali-Style Explainer*, *60s Viral Hook/Story/Offer*, *SaaS Product Demo*, *Podcast Sponsor Read*, *Investor Update*) installable in 1 click.
- **User Journey:** New creator opens **Templates** → installs the **60s Viral Breakdown** blueprint → fills in the bracketed prompts and films a polished Short in 10 minutes.

### 28. Graceful Offline License Caching (30-Day Travel / Location Buffer)
- **Description:** Cryptographically caches active Pro/Studio entitlements locally for 30 days so creators filming on flights, retreats, or offline sets never hit a license nag screen.
- **User Journey:** Creator films a 10-part course in an off-grid cabin for a week → all Pro features (Auto-Rough-Cut, Kinetic Captions, Batch Queue) run 100% uninterrupted offline.

### 29. Built-In Feature Voting & In-App Changelog ("What's New in Dante")
- **Description:** Clean, lightweight release-notes modal after updates plus a direct link to GitHub Discussions/Issues so passionate creators see their requested features ship fast.
- **User Journey:** Creator updates to `v2.1` → sees a crisp 3-bullet *"What's New: Native DaVinci Resolve Plugin + Auto-Rough-Cut"* card with a 1-click **Try It Now** button.

### 30. Zero-Lock-In Data Portability Guarantee ("Export Everything Anytime")
- **Description:** One-click **Export Full Library Archive (`.zip`)** dumping every script as standard `.md` / `.json`, every snippet, and every take's `.SRT`/`.FCPXML` so creators trust Dante with years of creative work.
- **User Journey:** Skeptical pro creator checks Settings before committing their 100-video library → sees 1-click full Markdown/JSON export with zero proprietary lock-in → adopts Dante with complete peace of mind.
