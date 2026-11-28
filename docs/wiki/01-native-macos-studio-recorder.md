# Pillar 01 — Native macOS Studio Recorder ("Own the Capture Layer")

[← Back to Deep Wiki Index](./README.md) · [Next: Pillar 02 — Native NLE Extensions →](./02-native-nle-extensions.md)

---

## 1. Strategic Context & Why This Matters

Today on iOS/iPadOS, Dante already owns the camera via [`CaptureController.swift`](../../Textream/TextreamiOS/Capture/CaptureController.swift) and saves synchronized take sidecars directly beside each recording. On **macOS**, however, Dante relies on third-party recorders (**OBS Studio, QuickTime, ScreenFlow, Loom, Ecamm Live**).

That external dependency creates three structural problems for creators:
1. **Clock-drift & sync friction:** Unless the creator configures OBS WebSocket v5 (`OBSWebSocketClient`), Dante's `TakeTimelineRecorder` timestamps don't share frame-zero with the recorded video file.
2. **Two-app cognitive load:** Solo creators juggle window management, mic routing, camera framing, and recording state across two apps before every take.
3. **Missed post-production magic:** Because Dante doesn't hold the media asset on macOS, it can only export a *unlinked* `.FCPXML` / `.EDL` file—not a **ready-to-upload, silence-trimmed, retake-excised, kinetic-captioned 4K MP4**.

**Owning native macOS capture transforms Dante from a teleprompter utility into a unified Creator Studio**—competing directly with Loom, Screen Studio, Descript Recorder, and Elgato Camera Hub while keeping Dante's unfair Smart Follow + Smart Retake advantage.

---

## 2. Target Creator Workflows

| Persona | Today's Pain | With Dante macOS Studio Recorder |
| :--- | :--- | :--- |
| **YouTube Talking-Head Creator** | Opens OBS + Dante + Camera preview; trims 15 min of stumbles manually. | Hits `Record` in Dante → `3-2-1` → reads with Smart Retake → gets **both** raw 4K `.mov` and an auto-rough-cut MP4 + linked `.FCPXML` instantly. |
| **Product / SaaS Educator** | Records screen in Screen Studio, reads notes on phone, spends 1 hr syncing. | Records 4K Mac screen + PiP webcam/Continuity Camera + isolated mic in one click while reading from the invisible snapped-to-notch prompter. |
| **Founder / Exec Comms** | Needs a crisp 2-minute investor/team update in 5 minutes flat. | Films once in Dante, clicks **Export Clean Take (MP4)** with burned-in minimal subtitles and zero bad takes. |

---

## 3. Deep Technical Architecture

### 3.1 Synchronized Multi-Track Capture Pipeline

All video and audio inputs must share a single monotonic master clock (`CMClockGetHostTimeClock()` / `CMSampleBufferGetPresentationTimeStamp`) so `TakeTimelineRecorder` timestamps align to the **exact video frame (`±16ms` at 60fps)**.

```mermaid
flowchart TD
    subgraph Sources["Synchronized Capture Sources (Single CMClock)"]
        CAM["AVCaptureSession\n(Built-in / USB / iPhone Continuity Camera\nUp to 4K 60fps)"]
        SCR["ScreenCaptureKit (SCStream)\n(Full Display / Single Window\nExcludes Dante Overlay Panel!)"]
        MIC["AVAudioEngine / AVCaptureAudioDataOutput\n(Isolated Creator Mic 48kHz PCM\n+ Live Feed to SpeechRecognizer)"]
        SYS["ScreenCaptureKit System Audio\n(Isolated Desktop Audio Track)"]
    end

    SYNC["StudioCaptureCoordinator\nUnified PTS Origin (t0 = first written video frame)\nFeeds exact t0 to TakeTimelineRecorder"]

    subgraph Storage["Crash-Safe Fragmented Writer"]
        WR["AVAssetWriter (.mov / Fragmented .mp4)\n• Track 1: Camera Video (HEVC / ProRes 422 LT)\n• Track 2: Screen Video (Optional Separate File)\n• Track 3: Clean Mic Audio (48kHz AAC/PCM)\n• Track 4: System Audio (Optional)"]
        SIDECAR["TakeTranscriptRecord.json\n• Word-level clean-pass timings\n• Smart Retake & Manual Markers\n• Exact media file URI + frame rate"]
    end

    subgraph Export["Instant Post-Take Outputs"]
        MP4["Auto-Rough-Cut MP4\n(AVMutableComposition + CoreAnimation Kinetic Captions)"]
        FCP["Fully Linked Multi-Track .FCPXML\n(Zero Relinking Needed in FCP / Resolve)"]
    end

    CAM --> SYNC
    SCR --> SYNC
    MIC --> SYNC
    SYS --> SYNC
    SYNC --> WR
    SYNC --> SIDECAR
    WR --> MP4
    WR --> FCP
    SIDECAR --> MP4
    SIDECAR --> FCP
```

### 3.2 Critical Engineering Design Decisions

1. **Zero-Contention Shared Audio Bus:**
   - Today `SpeechRecognizer` opens its own `AVAudioEngine` tap. When recording natively on macOS, opening a *second* hardware audio input session can trigger sample-rate switching or Bluetooth HFP profile degradation.
   - **Solution:** Route the single `AVCaptureAudioDataOutput` (or `AVAudioEngine` input node) buffer into a lightweight lock-free ring buffer that feeds **both** `AVAssetWriterInput` (48 kHz studio quality) **and** a downsampled 16 kHz mono buffer for `SpeechRecognizer` / `LocalSpeechEngine`.
2. **Guaranteed Overlay Invisibility During Screen Capture:**
   - Using `SCContentFilter(display:excludingApplications:exceptingWindows:)` in `ScreenCaptureKit`, explicitly exclude Dante's `PrompterPanel` window IDs (`panel.windowNumber`) in addition to `panel.sharingType = .none`.
3. **Crash-Safe Movie Fragmentation:**
   - Set `assetWriter.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)` so even if a Mac battery dies or the app crashes 20 minutes into a shoot, all recorded footage up to the last 5 seconds remains 100% playable and recoverable!
4. **Exact Frame-Zero Anchoring (`t0`):**
   - Call `assetWriter.startSession(atSourceTime: firstFramePTS)` and pass `hostTime` of `firstFramePTS` directly to `TakeTimelineRecorder.markStart(at:)`. Every word timestamp, retake marker, and rough-cut edit point is now **frame-accurate** without audio cross-correlation!
5. **Dual-Mode Recording Profiles:**
   - **Creator Ready (Default):** Hardware-accelerated `HEVC` (`kCMVideoCodecType_HEVC`, 10-bit capable on Apple Silicon Media Engine, tiny file sizes, ~20–35 Mbps at 4K30).
   - **Studio Master (Pro):** `Apple ProRes 422 LT` (`kCMVideoCodecType_AppleProRes422LT`) with uncompressed 48 kHz 24-bit LPCM audio for color grading in DaVinci Resolve / Final Cut Pro.

---

## 4. Instant Auto-Rough-Cut Renderer (`AVMutableComposition`)

When the creator clicks **Export Clean Video** right after stopping:
1. `RoughCutBuilder` computes kept `[CMTimeRange]` intervals from `TakeTranscriptRecord.resolvedWordTimings(cleanPassOnly: true)` (excising stumbled retake spans and silences > `1.2s`, preserving `120ms` pre-pad / `180ms` post-pad).
2. `AVMutableComposition` stitches only the kept video + audio ranges—applying a `25ms` micro-audio crossfade (`AVMutableAudioMixInputParameters`) across every cut boundary to eliminate clicks/pops!
3. If **Burned-In Captions** is toggled on, `AVVideoCompositionCoreAnimationTool` renders synchronized word-highlighted `CATextLayer` animations in GPU-accelerated pass.
4. For multi-cam/screen shoots (`Camera + Screen`), `AVMutableVideoComposition` composites either **Screen + Rounded PiP Camera**, **Auto-Split**, or exports separate synchronized tracks inside a **fully-linked `.FCPXML` bundle** (pointing `<media-rep src="file:///...">` directly to the local `.mov` files!).

---

## 5. Proposed Swift Module Layout

| File | Target | Responsibility |
| :--- | :--- | :--- |
| `Textream/Textream/Capture/MacStudioCaptureCoordinator.swift` | macOS | Orchestrates `AVCaptureSession`, `ScreenCaptureKit`, unified `CMClock`, and `TakeTimelineRecorder` anchoring. |
| `Textream/Textream/Capture/MacScreenCaptureEngine.swift` | macOS | Wraps `SCShareableContent` + `SCStream` with Dante overlay exclusion and optional cursor zoom/highlight. |
| `Textream/Textream/Capture/MacAssetWriterPipeline.swift` | macOS | Multi-track `AVAssetWriter` with 5-second fragmented crash safety and HEVC/ProRes presets. |
| `Textream/Shared/RoughCutCompositionEngine.swift` | macOS + iOS | Shared `AVMutableComposition` builder + 25ms anti-click audio crossfades + CoreAnimation kinetic captions. |
| `Textream/Textream/TakeLibraryView.swift` | macOS | Persistent local gallery of recorded takes per script with instant preview, rough-cut toggle, and 1-click MP4/FCPXML export. |

---

## 6. Entitlements, Permissions & Distribution Matrix

| Capability | Mac App Store (`Textream-AppStore.entitlements`) | Direct DMG (`Textream-DeveloperID.entitlements`) |
| :--- | :--- | :--- |
| Camera (`AVCaptureDevice`) | `com.apple.security.device.camera` + `NSCameraUsageDescription` | `com.apple.security.device.camera` + `NSCameraUsageDescription` |
| Microphone | `com.apple.security.device.audio-input` (already present) | `com.apple.security.device.audio-input` (already present) |
| Screen Recording (`ScreenCaptureKit`) | System TCC prompt (`CGPreflightScreenCaptureAccess`) — allowed on MAS! | System TCC prompt (`CGPreflightScreenCaptureAccess`) |
| Storage Folder | Sandbox container (`~/Library/Containers/.../Recordings`) + user-selected export folder | `~/Movies/Dante Recordings` (configurable) |

---

## 7. Phased Rollout & Verification

1. **Milestone 1A — Camera + Mic Synced Recording:** Native 4K/1080p webcam & Continuity Camera capture with fragmented `.mov` writing, shared audio bus, and frame-zero `TakeTimelineRecorder` sync.
2. **Milestone 1B — Instant Auto-Rough-Cut MP4 & Linked `.FCPXML`:** Stitch clean-pass segments with anti-click audio crossfades + optional kinetic captions + one-click linked `.FCPXML`.
3. **Milestone 1C — ScreenCaptureKit Integration:** Add display/window recording + live PiP layout switcher (`Camera Only`, `Screen + PiP`, `Dual Track Separate Files`).

### Key Metrics
- **Audio/Video ↔ Caption Sync Drift:** `< 1 frame (±16ms)` across a 30-minute continuous take.
- **CPU Overhead During 4K30 HEVC + On-Device Whisper:** `< 35%` on M1/M2/M3 MacBook Air (hardware Media Engine offload).
- **Time From Stop-Recording to Playable Rough-Cut MP4 (5-min take):** `< 15 seconds` on Apple Silicon.
