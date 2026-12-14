//
//  SettingsCatalog.swift
//  Dante for Creators
//
//  Navigation structure and live search index for the modernized Settings workspace.
//

import Darwin
import Foundation

// MARK: - Settings Tabs

enum SettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    // Core
    case general
    case appearance
    case teleprompter
    case reading
    // Voice & AI
    case guidance
    case models
    case speechSynthesis
    // Studio
    case external
    case browser
    case director
    // Integrations
    case obs
    case geminiAI
    case danteCloud
    case shortcuts
    // System
    case about

    var id: String { rawValue }

    var label: String {
        switch self {
        case .general:         return "General"
        case .appearance:      return "Appearance"
        case .teleprompter:    return "Teleprompter"
        case .reading:         return "Reading"
        case .guidance:        return "Guidance"
        case .models:          return "Speech Models"
        case .speechSynthesis: return "Speech Synthesis"
        case .external:        return "External Display"
        case .browser:         return "Browser Monitor"
        case .director:        return "Director Console"
        case .obs:             return "OBS Studio"
        case .geminiAI:        return "Gemini AI"
        case .danteCloud:      return "Dante Cloud"
        case .shortcuts:       return "Shortcuts & Hardware"
        case .about:           return "About & Reset"
        }
    }

    var subtitle: String {
        switch self {
        case .general:
            return "Workspace defaults, creator presets, cloud sync, and live take preferences."
        case .appearance:
            return "Workspace theme mode, teleprompter typography, and highlight color styling."
        case .teleprompter:
            return "Overlay presentation, display placement, dimensions, translucency, and pagination."
        case .reading:
            return "Eye-contact alignment, visual reading aids, and smart pacing tools."
        case .guidance:
            return "Voice tracking modes, speech recognition engine, microphone input, and scroll speed."
        case .models:
            return "Download and manage 100% on-device speech models for private offline tracking."
        case .speechSynthesis:
            return "On-device Kokoro neural voices, offline model packs, Apple fallback, and private live cue isolation."
        case .external:
            return "Drive a dedicated teleprompter or beamsplitter-mirrored feed on an external display."
        case .browser:
            return "Mirror and control your live prompt from any phone, tablet, or TV browser on Wi-Fi."
        case .director:
            return "Let a producer or iOS Studio Remote control scripts and live takes over your network."
        case .obs:
            return "Sync teleprompter start and stop automatically with OBS Studio WebSocket v5."
        case .geminiAI:
            return "Optional opt-in Google Gemini API (BYOK Keychain or Hosted Proxy) for studio script, thumbnail, and publish workflows."
        case .danteCloud:
            return "Optional opt-in Dante Cloud sign-in with 6-character device code, Cloud Script Sync, and Enterprise NDA local-only media protection."
        case .shortcuts:
            return "Hands-free clickers, foot pedals, game controllers, and studio keyboard shortcuts."
        case .about:
            return "App version, creator setup resources, open-source licenses, and factory reset."
        }
    }

    var icon: String {
        switch self {
        case .general:         return "gearshape"
        case .appearance:      return "circle.lefthalf.filled"
        case .teleprompter:    return "macwindow"
        case .reading:         return "book"
        case .guidance:        return "waveform"
        case .models:          return "cpu"
        case .speechSynthesis: return "waveform.and.person.filled"
        case .external:        return "rectangle.on.rectangle"
        case .browser:         return "antenna.radiowaves.left.and.right"
        case .director:        return "megaphone"
        case .obs:             return "record.circle"
        case .geminiAI:        return "sparkles"
        case .danteCloud:      return "icloud"
        case .shortcuts:       return "keyboard"
        case .about:           return "info.circle"
        }
    }

    var group: SettingsSidebarGroup {
        switch self {
        case .general, .appearance, .teleprompter, .reading:
            return .core
        case .guidance, .models, .speechSynthesis:
            return .voiceAndAI
        case .external, .browser, .director:
            return .studio
        case .obs, .geminiAI, .danteCloud, .shortcuts:
            return .integrations
        case .about:
            return .system
        }
    }

    /// 5-category Settings consolidation (`#146` D21 / `SIMP-6` / `API-6`): keeps all
    /// `SettingsTab` cases and `SettingsSearchIndex` items intact while presenting a 5-item
    /// sidebar + horizontal segmented sub-tabs.
    var category: SettingsCategory {
        switch self {
        case .general, .appearance, .about:
            return .general
        case .teleprompter, .reading, .external:
            return .prompter
        case .guidance, .models, .speechSynthesis:
            return .voice
        case .browser, .director, .obs, .geminiAI, .danteCloud:
            return .connections
        case .shortcuts:
            return .shortcutsAndHardware
        }
    }

    /// Canonical segmented sub-tab title aligned with the `#146` product glossary.
    var segmentedLabel: String {
        switch self {
        case .general:         return "General"
        case .appearance:      return "Appearance"
        case .about:           return "About & Reset"
        case .teleprompter:    return "Overlay"
        case .reading:         return "Reading"
        case .external:        return "External Display"
        case .guidance:        return "Smart Follow"
        case .models:          return "Speech Models"
        case .speechSynthesis: return "Speech Synthesis"
        case .browser:         return "Browser Monitor"
        case .director:        return "Director Console"
        case .obs:             return "OBS Studio"
        case .geminiAI:        return "Gemini AI"
        case .danteCloud:      return "Dante Cloud"
        case .shortcuts:       return "Shortcuts & Hardware"
        }
    }
}

enum SettingsCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general
    case prompter
    case voice
    case connections
    case shortcutsAndHardware

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general:              return "General"
        case .prompter:             return "Prompter"
        case .voice:                return "Voice"
        case .connections:          return "Connections"
        case .shortcutsAndHardware: return "Shortcuts & Hardware"
        }
    }

    var icon: String {
        switch self {
        case .general:              return "gearshape"
        case .prompter:             return "macwindow"
        case .voice:                return "waveform"
        case .connections:          return "antenna.radiowaves.left.and.right"
        case .shortcutsAndHardware: return "keyboard"
        }
    }

    var tabs: [SettingsTab] {
        switch self {
        case .general:              return [.general, .appearance, .about]
        case .prompter:             return [.teleprompter, .reading, .external]
        case .voice:                return [.guidance, .models, .speechSynthesis]
        case .connections:          return [.browser, .director, .obs, .geminiAI, .danteCloud]
        case .shortcutsAndHardware: return [.shortcuts]
        }
    }

    var defaultTab: SettingsTab {
        tabs.first ?? .general
    }
}

extension Notification.Name {
    static let navigateSettingsTab = Notification.Name("dante.mac.navigateSettingsTab")
}

// MARK: - Sidebar Groups

enum SettingsSidebarGroup: String, CaseIterable, Identifiable, Sendable {
    case core
    case voiceAndAI
    case studio
    case integrations
    case system

    var id: String { rawValue }

    /// `nil` for the top core group so General & Appearance sit directly under search.
    var title: String? {
        switch self {
        case .core:         return nil
        case .voiceAndAI:   return "Voice & AI"
        case .studio:       return "Studio"
        case .integrations: return "Integrations"
        case .system:       return "System"
        }
    }

    var tabs: [SettingsTab] {
        SettingsTab.allCases.filter { $0.group == self }
    }
}

// MARK: - Live Settings Search Index

struct SettingsSearchItem: Identifiable, Hashable, Sendable {
    let id: String
    let tab: SettingsTab
    let section: String
    let title: String
    let subtitle: String
    let keywords: [String]
    let icon: String
    private let searchableText: String

    init(
        id: String,
        tab: SettingsTab,
        section: String,
        title: String,
        subtitle: String,
        keywords: [String],
        icon: String
    ) {
        self.id = id
        self.tab = tab
        self.section = section
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.icon = icon
        self.searchableText = [
            title,
            subtitle,
            section,
            tab.label,
            tab.segmentedLabel,
            tab.category.title,
            keywords.joined(separator: " ")
        ]
        .joined(separator: " ")
        .lowercased()
    }

    func matches(tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { searchableText.contains($0) }
    }
}

enum SettingsSearchIndex {
    static let allItems: [SettingsSearchItem] = [
        // General
        SettingsSearchItem(
            id: "general.preset",
            tab: .general,
            section: "Studio workflow",
            title: "Creator format preset",
            subtitle: "Apply recommended teleprompter settings for YouTube, Shorts, Podcasts, or Keynotes.",
            keywords: ["preset", "format", "youtube", "shorts", "reels", "tiktok", "podcast", "keynote", "template"],
            icon: "sparkles"
        ),
        SettingsSearchItem(
            id: "general.icloud",
            tab: .general,
            section: "Studio workflow",
            title: "iCloud Script Sync",
            subtitle: "Automatically sync scripts and pages across Mac, iPhone, and iPad via iCloud.",
            keywords: ["icloud", "cloud", "sync", "iphone", "ipad", "cross-device"],
            icon: "icloud"
        ),
        SettingsSearchItem(
            id: "general.lanSync",
            tab: .general,
            section: "Studio workflow",
            title: "Local Wi-Fi Script Sync",
            subtitle: "Sync scripts directly with Dante on iPhone & iPad over local Wi-Fi (Bonjour) without iCloud.",
            keywords: ["bonjour", "wifi", "wi-fi", "lan", "sync", "dmg", "direct", "iphone", "ipad", "studio remote", "pin"],
            icon: "wifi"
        ),
        SettingsSearchItem(
            id: "general.awake",
            tab: .general,
            section: "Studio workflow",
            title: "Keep Screen Awake",
            subtitle: "Prevent display and system sleep while the teleprompter is active.",
            keywords: ["sleep", "awake", "display", "dim", "energy"],
            icon: "sun.max"
        ),
        SettingsSearchItem(
            id: "general.checklist",
            tab: .general,
            section: "Studio workflow",
            title: "Show Setup Checklist",
            subtitle: "Display onboarding progress steps in the main workspace sidebar.",
            keywords: ["onboarding", "checklist", "setup", "sidebar", "getting started"],
            icon: "checklist"
        ),
        SettingsSearchItem(
            id: "general.retake",
            tab: .general,
            section: "Live session",
            title: "Smart Retake Recovery",
            subtitle: "Automatically rewind when you restart a sentence mid-take, or press ← manually.",
            keywords: ["retake", "rewind", "recovery", "restart", "sentence"],
            icon: "arrow.counterclockwise"
        ),
        SettingsSearchItem(
            id: "general.pacing",
            tab: .general,
            section: "Live session",
            title: "Live Pacing Coach",
            subtitle: "Show real-time WPM and schedule delta against your script's target pace.",
            keywords: ["pacing", "wpm", "coach", "tempo", "speed", "cadence"],
            icon: "gauge.with.needle"
        ),
        SettingsSearchItem(
            id: "general.calibratePace",
            tab: .general,
            section: "Live session",
            title: "Calibrate My Pace (30-Second WPM Test)",
            subtitle: "Measure your natural speaking speed with a guided 30-second read-aloud to calibrate script duration estimates and Pacing Coach targets.",
            keywords: ["calibrate", "calibration", "pace", "wpm", "30-second", "30", "seconds", "baseline", "speaking speed", "natural", "pacing coach", "duration"],
            icon: "gauge.with.needle"
        ),
        SettingsSearchItem(
            id: "general.markdownImport",
            tab: .general,
            section: "Script import",
            title: "Split Markdown # Headings",
            subtitle: "Split imported .md and .docx headings into pages and NLE chapter markers.",
            keywords: ["import", "markdown", "docx", "keynote", "pptx", "rtf", "heading", "chapters", "fcpxml", "edl", "split"],
            icon: "doc.badge.arrow.up"
        ),
        SettingsSearchItem(
            id: "general.roughCutSilence",
            tab: .general,
            section: "Auto-Rough-Cut Export",
            title: "Rough Cut Silence Threshold",
            subtitle: "Configure the minimum dead-air pause duration automatically cut in .FCPXML and .EDL rough-cut timelines.",
            keywords: ["rough cut", "silence", "dead air", "threshold", "fcpxml", "edl", "nle", "export", "retake", "cut"],
            icon: "scissors"
        ),
        SettingsSearchItem(
            id: "general.roughCutPadding",
            tab: .general,
            section: "Auto-Rough-Cut Export",
            title: "Rough Cut Breath Padding",
            subtitle: "Tune pre-word and post-word breath padding preserved around kept clips in Auto-Rough-Cut exports.",
            keywords: ["rough cut", "breath pad", "padding", "pre-pad", "post-pad", "room tone", "fcpxml", "edl", "export"],
            icon: "waveform.path"
        ),

        // Appearance
        SettingsSearchItem(
            id: "appearance.mode",
            tab: .appearance,
            section: "Mode",
            title: "App Theme Mode",
            subtitle: "Switch between System, Light, and Dark studio appearances.",
            keywords: ["theme", "dark", "light", "system", "mode", "color scheme"],
            icon: "circle.lefthalf.filled"
        ),
        SettingsSearchItem(
            id: "appearance.preview",
            tab: .appearance,
            section: "Mode",
            title: "Live Overlay Preview",
            subtitle: "Opt-in live teleprompter preview while adjusting appearance and layout (off by default).",
            keywords: ["preview", "notch", "live", "overlay", "auto start", "off"],
            icon: "eye"
        ),
        SettingsSearchItem(
            id: "appearance.font",
            tab: .appearance,
            section: "Typography",
            title: "Teleprompter Font Family",
            subtitle: "Choose Sans, Serif, Mono, or OpenDyslexic typography for live scripts.",
            keywords: ["font", "typeface", "sans", "serif", "mono", "dyslexia", "opendyslexic"],
            icon: "textformat"
        ),
        SettingsSearchItem(
            id: "appearance.size",
            tab: .appearance,
            section: "Typography",
            title: "Teleprompter Text Size",
            subtitle: "Adjust teleprompter text size from 12pt to 48pt using quick presets, stepper, or slider.",
            keywords: ["size", "text size", "font size", "slider", "pt", "point", "xs", "sm", "lg", "xl", "large", "small", "bigger", "smaller"],
            icon: "textformat.size"
        ),
        SettingsSearchItem(
            id: "appearance.editorSize",
            tab: .appearance,
            section: "Typography",
            title: "Script Editor Text Size",
            subtitle: "Adjust script writing text size from 12pt to 28pt in the main studio editor.",
            keywords: ["editor", "script", "writing", "text size", "font size", "size", "pt", "bigger", "smaller"],
            icon: "doc.text"
        ),
        SettingsSearchItem(
            id: "appearance.highlightColor",
            tab: .appearance,
            section: "Colors",
            title: "Highlight Color",
            subtitle: "Choose the active spoken text color (White, Yellow, Green, Blue, Pink, Orange).",
            keywords: ["color", "highlight", "accent", "white", "yellow", "green", "blue", "pink", "orange", "hex"],
            icon: "paintpalette"
        ),
        SettingsSearchItem(
            id: "appearance.cueColor",
            tab: .appearance,
            section: "Colors",
            title: "Stage Cue Color",
            subtitle: "Set the color for [bracketed] stage directions and delivery cues.",
            keywords: ["cue", "stage", "brackets", "annotation", "direction", "color"],
            icon: "quote.bubble"
        ),
        SettingsSearchItem(
            id: "appearance.cueBrightness",
            tab: .appearance,
            section: "Colors",
            title: "Cue Brightness",
            subtitle: "Adjust stage cue visibility from Dim to Bright.",
            keywords: ["cue", "brightness", "dim", "opacity", "contrast"],
            icon: "sun.min"
        ),

        // Teleprompter
        SettingsSearchItem(
            id: "teleprompter.displayMode",
            tab: .teleprompter,
            section: "Display mode",
            title: "Teleprompter & Talking Points Mode",
            subtitle: "Switch between continuous Teleprompter scrolling and structured Talking Points cue cards with per-card timers.",
            keywords: ["talking points", "bullets", "cue cards", "outline", "markdown", "display mode", "section timer", "cards"],
            icon: "rectangle.stack"
        ),
        SettingsSearchItem(
            id: "teleprompter.talkingPoints",
            tab: .teleprompter,
            section: "Display mode",
            title: "Talking Points Timers & Auto-Advance",
            subtitle: "Configure default card timer duration, upcoming card preview, and Smart Follow voice advance.",
            keywords: ["talking points", "card timer", "default duration", "up next", "voice advance", "bullets", "cue"],
            icon: "timer"
        ),
        SettingsSearchItem(
            id: "teleprompter.mode",
            tab: .teleprompter,
            section: "Overlay mode",
            title: "Overlay Presentation Mode",
            subtitle: "Switch between Pinned to Notch, Floating Window, and Fullscreen teleprompter.",
            keywords: ["overlay", "notch", "pinned", "floating", "fullscreen", "window"],
            icon: "macwindow"
        ),
        SettingsSearchItem(
            id: "teleprompter.display",
            tab: .teleprompter,
            section: "Overlay mode",
            title: "Notch Display Placement",
            subtitle: "Follow your mouse across monitors or lock the notch to a fixed display.",
            keywords: ["display", "monitor", "screen", "follow mouse", "fixed"],
            icon: "display"
        ),
        SettingsSearchItem(
            id: "teleprompter.transparency",
            tab: .teleprompter,
            section: "Overlay mode",
            title: "Transparency & Glass Effect",
            subtitle: "Make the notch or floating window translucent so desktop content shows through.",
            keywords: ["transparency", "opacity", "glass", "blur", "see-through"],
            icon: "square.on.square.intersection.dashed"
        ),
        SettingsSearchItem(
            id: "teleprompter.cursor",
            tab: .teleprompter,
            section: "Overlay mode",
            title: "Follow Cursor",
            subtitle: "Keep the floating teleprompter attached near your cursor.",
            keywords: ["cursor", "mouse", "follow", "undocked", "floating"],
            icon: "cursorarrow.motionlines"
        ),
        SettingsSearchItem(
            id: "teleprompter.dimensions",
            tab: .teleprompter,
            section: "Dimensions",
            title: "Notch Width, Height & Text Size",
            subtitle: "Resize the teleprompter viewport (310–500px wide, 100–400px tall) and text size (12–48pt).",
            keywords: ["width", "height", "size", "text size", "font size", "dimensions", "resize", "viewport"],
            icon: "arrow.up.left.and.arrow.down.right"
        ),
        SettingsSearchItem(
            id: "teleprompter.screenshare",
            tab: .teleprompter,
            section: "Privacy & pagination",
            title: "Hide from Screen Sharing",
            subtitle: "Keep the teleprompter invisible during Zoom, Meet, OBS, and screen recordings.",
            keywords: ["screen share", "privacy", "zoom", "meet", "hide", "recording", "invisible"],
            icon: "eye.slash"
        ),
        SettingsSearchItem(
            id: "teleprompter.elapsed",
            tab: .teleprompter,
            section: "Privacy & pagination",
            title: "Elapsed Time",
            subtitle: "Display a running session timer inside the teleprompter header.",
            keywords: ["timer", "elapsed", "clock", "duration"],
            icon: "timer"
        ),
        SettingsSearchItem(
            id: "teleprompter.preroll",
            tab: .teleprompter,
            section: "Privacy & pagination",
            title: "Pre-Roll Countdown & Audio Cue",
            subtitle: "Run a 3-2-1 or 5-second countdown with an optional subtle studio pip before tracking starts.",
            keywords: ["pre-roll", "preroll", "countdown", "3-2-1", "delay", "timer", "audio cue", "beep", "start", "take"],
            icon: "timer"
        ),
        SettingsSearchItem(
            id: "teleprompter.autonext",
            tab: .teleprompter,
            section: "Privacy & pagination",
            title: "Auto Next Page & Countdown",
            subtitle: "Automatically advance to the next script page after an optional countdown.",
            keywords: ["pagination", "next page", "auto", "countdown", "slides", "delay"],
            icon: "doc.on.doc"
        ),
        SettingsSearchItem(
            id: "teleprompter.framingPreview",
            tab: .teleprompter,
            section: "Framing preview",
            title: "Framing Preview & Camera Guides",
            subtitle: "Choose a Mac camera, USB webcam, or iPhone Continuity Camera with Center Crosshair, Rule of Thirds, mirror, and dock side.",
            keywords: ["camera", "webcam", "continuity", "iphone", "framing", "crosshair", "rule of thirds", "eye-line", "preview", "mirror", "dock"],
            icon: "video"
        ),
        SettingsSearchItem(
            id: "teleprompter.framingPreRoll",
            tab: .teleprompter,
            section: "Framing preview",
            title: "Pre-Roll Framing Check & Auto-Release",
            subtitle: "Open framing preview automatically during pre-roll countdown and release immediately when the take starts.",
            keywords: ["pre-roll", "framing", "camera", "notch", "obs", "zoom", "release", "auto-hide", "contention"],
            icon: "video.badge.checkmark"
        ),

        // Reading
        SettingsSearchItem(
            id: "reading.position",
            tab: .reading,
            section: "Layout & alignment",
            title: "Reading Position",
            subtitle: "Position the active line Centered or Near Top for natural camera eye contact.",
            keywords: ["reading position", "centered", "near top", "camera", "eye contact"],
            icon: "text.alignleft"
        ),
        SettingsSearchItem(
            id: "reading.smartTextFit",
            tab: .reading,
            section: "Smart Text Fit",
            title: "Smart Text Fit (Compress & Expand)",
            subtitle: "Adaptively compress or expand script layout inside the camera viewing area.",
            keywords: ["smart text fit", "fit text", "compress", "expand", "line spacing", "margins", "auto fit", "readability"],
            icon: "arrow.up.and.down.and.arrow.left.and.right"
        ),
        SettingsSearchItem(
            id: "reading.cameraSafeZone",
            tab: .reading,
            section: "Smart Text Fit",
            title: "Camera & Lens Viewing-Area Guide",
            subtitle: "Select smartphone, tablet, laptop, monitor, or DSLR lens presets and adjust horizontal/vertical safe zones.",
            keywords: ["camera", "lens", "safe zone", "viewing area", "guide", "dslr", "mirrorless", "smartphone", "tablet", "eye contact"],
            icon: "viewfinder"
        ),
        SettingsSearchItem(
            id: "reading.dividers",
            tab: .reading,
            section: "Layout & alignment",
            title: "Show Paragraph Dividers",
            subtitle: "Separate source line breaks with extra breathing room and centered dots.",
            keywords: ["paragraph", "divider", "breaks", "spacing", "dots"],
            icon: "line.3.horizontal"
        ),
        SettingsSearchItem(
            id: "reading.lastSpoken",
            tab: .reading,
            section: "Layout & alignment",
            title: "Show Last Spoken Words",
            subtitle: "Display recently recognized words while Smart Follow is active.",
            keywords: ["spoken", "transcript", "caption", "recognized", "feedback", "word tracking", "smart follow"],
            icon: "captions.bubble"
        ),
        SettingsSearchItem(
            id: "reading.showPhoneticHints",
            tab: .reading,
            section: "Layout & alignment",
            title: "Show Phonetic Guides on Teleprompter",
            subtitle: "Display subtle phonetic pronunciation guides above matched custom dictionary terms.",
            keywords: ["phonetic", "dictionary", "ruby", "pronunciation", "guides", "aliases", "brand", "names"],
            icon: "character.book.closed"
        ),
        SettingsSearchItem(
            id: "reading.speakability",
            tab: .reading,
            section: "Pre-production linter",
            title: "Live Speakability Linter",
            subtitle: "Highlight breath traps, tongue-twisters, and dense walls of text in the script editor.",
            keywords: ["speakability", "linter", "breath", "breath trap", "tongue-twister", "wall of text", "read aloud", "score", "underline", "pre-production"],
            icon: "waveform.and.magnifyingglass"
        ),
        SettingsSearchItem(
            id: "reading.breathThreshold",
            tab: .reading,
            section: "Pre-production linter",
            title: "Breath Trap Word Threshold",
            subtitle: "Flag uninterrupted sentences longer than 12–40 spoken words (default 22).",
            keywords: ["breath", "threshold", "sentence length", "words", "speakability", "linter", "22"],
            icon: "lungs"
        ),
        SettingsSearchItem(
            id: "reading.pronunciationHints",
            tab: .reading,
            section: "Pre-production linter",
            title: "Pronunciation Hints on Format",
            subtitle: "Optionally add bracketed spoken hints like [one thousand two hundred dollars] when formatting for teleprompter.",
            keywords: ["pronunciation", "hints", "numbers", "currency", "format", "teleprompter", "speakability", "brackets"],
            icon: "wand.and.stars"
        ),
        SettingsSearchItem(
            id: "reading.margins",
            tab: .reading,
            section: "Reading ergonomics",
            title: "Horizontal Text Margins",
            subtitle: "Narrow the teleprompter column width to reduce horizontal eye sweep.",
            keywords: ["margin", "margins", "padding", "width", "column", "eye sweep", "ergonomics"],
            icon: "arrow.left.and.right.text.vertical"
        ),
        SettingsSearchItem(
            id: "reading.lineSpacing",
            tab: .reading,
            section: "Reading ergonomics",
            title: "Line Spacing",
            subtitle: "Adjust vertical breathing room between teleprompter lines from 1.0x to 2.2x.",
            keywords: ["line spacing", "leading", "spacing", "line height", "ergonomics", "readability"],
            icon: "text.line.first.and.arrowtriangle.forward"
        ),
        SettingsSearchItem(
            id: "reading.eyeLine",
            tab: .reading,
            section: "Reading ergonomics",
            title: "Eye-Line Focal Guide",
            subtitle: "Show side arrows or a subtle focus band anchored to the active reading line.",
            keywords: ["eye line", "eyeline", "guide", "arrows", "focus band", "camera", "lens", "indicator"],
            icon: "scope"
        ),
        SettingsSearchItem(
            id: "reading.emphasisColor",
            tab: .reading,
            section: "Reading ergonomics",
            title: "Vocal Emphasis (**bold**) Color",
            subtitle: "Choose the accent color for **bold** vocal emphasis cues in Dark & Light modes.",
            keywords: ["bold", "vocal", "emphasis", "accent", "color", "highlight", "asterisk"],
            icon: "bold"
        ),

        // Guidance
        SettingsSearchItem(
            id: "guidance.mode",
            tab: .guidance,
            section: "Tracking mode",
            title: "Listening Mode",
            subtitle: "Choose Smart Follow (voice-synced scrolling), Voice-Activated, or Classic Auto-Scroll.",
            keywords: ["listening", "word tracking", "smart follow", "classic", "voice", "scroll"],
            icon: "waveform"
        ),
        SettingsSearchItem(
            id: "guidance.engine",
            tab: .guidance,
            section: "Tracking mode",
            title: "Speech Recognition Engine",
            subtitle: "Use built-in Apple Speech or a private on-device Local Model.",
            keywords: ["engine", "apple speech", "local", "offline", "ai", "asr"],
            icon: "waveform.path.ecg"
        ),
        SettingsSearchItem(
            id: "guidance.language",
            tab: .guidance,
            section: "Tracking mode",
            title: "Speech Language",
            subtitle: "Select the spoken language locale for Smart Follow recognition.",
            keywords: ["language", "locale", "english", "spanish", "french", "multilingual", "word tracking"],
            icon: "globe"
        ),
        SettingsSearchItem(
            id: "guidance.test",
            tab: .guidance,
            section: "Tracking mode",
            title: "Test Guidance",
            subtitle: "Run a live transcription check with your selected engine and microphone.",
            keywords: ["test", "diagnostics", "microphone test", "transcribe"],
            icon: "play.circle"
        ),
        SettingsSearchItem(
            id: "guidance.microphone",
            tab: .guidance,
            section: "Audio & pacing",
            title: "Microphone Input",
            subtitle: "Choose System Default or a dedicated studio USB/XLR audio input.",
            keywords: ["mic", "microphone", "audio", "input", "usb", "xlr"],
            icon: "mic"
        ),
        SettingsSearchItem(
            id: "guidance.speed",
            tab: .guidance,
            section: "Audio & pacing",
            title: "Scroll Speed",
            subtitle: "Configure words-per-second pacing for Classic Auto-Scroll and Voice-Activated modes.",
            keywords: ["speed", "scroll", "wps", "words per second", "tempo", "classic"],
            icon: "speedometer"
        ),

        // Speech Models
        SettingsSearchItem(
            id: "models.manager",
            tab: .models,
            section: "On-device models",
            title: "Manage Local Speech Models",
            subtitle: "Download, import, switch, or delete local GGUF speech models from Hugging Face.",
            keywords: ["models", "gguf", "hugging face", "download", "whisper", "nemotron", "canary", "parakeet", "qwen", "apple silicon", "ram"],
            icon: "cpu"
        ),
        SettingsSearchItem(
            id: "models.rambleLocalLLM",
            tab: .models,
            section: "Ramble script refinement",
            title: "Optional Local LLM Server",
            subtitle: "Connect a loopback Ollama or OpenAI-compatible local LLM to tighten voice rambles.",
            keywords: ["ramble", "llm", "ollama", "lm studio", "local ai", "tighten", "script", "filler", "loopback"],
            icon: "sparkles"
        ),

        // Speech Synthesis
        SettingsSearchItem(
            id: "synthesis.voices",
            tab: .speechSynthesis,
            section: "On-device speech synthesis",
            title: "Kokoro Neural Voices & Offline Packs",
            subtitle: "Choose on-device Kokoro stock voices, manage verified offline packs, or use Apple System Speech fallback.",
            keywords: ["tts", "synthesis", "kokoro", "fluidaudio", "voice", "table read", "rehearsal", "voiceover", "offline", "cache"],
            icon: "waveform.and.person.filled"
        ),
        SettingsSearchItem(
            id: "synthesis.isolation",
            tab: .speechSynthesis,
            section: "Live recording audio isolation",
            title: "Private Live Cues & Director Audio Isolation",
            subtitle: "Opt in to PIN-authenticated Director spoken cues on isolated wired headphone outputs.",
            keywords: ["isolation", "director", "cue", "earpiece", "headphones", "obs", "screencapturekit", "private"],
            icon: "shield.lefthalf.filled"
        ),

        // External Display
        SettingsSearchItem(
            id: "external.mode",
            tab: .external,
            section: "External output",
            title: "External Display Mode",
            subtitle: "Output a fullscreen teleprompter or mirrored view to an external monitor or Sidecar iPad.",
            keywords: ["external", "sidecar", "ipad", "monitor", "mirror", "beamsplitter", "rig"],
            icon: "rectangle.on.rectangle"
        ),
        SettingsSearchItem(
            id: "external.mirrorAxis",
            tab: .external,
            section: "External output",
            title: "Mirror Axis",
            subtitle: "Flip external display output Horizontally, Vertically, or on Both axes.",
            keywords: ["mirror", "flip", "horizontal", "vertical", "axis", "glass"],
            icon: "arrow.left.and.right.righttriangle.left.righttriangle.right"
        ),

        // Remote
        SettingsSearchItem(
            id: "remote.server",
            tab: .browser,
            section: "LAN browser server",
            title: "Enable Browser Monitor",
            subtitle: "Serve a live web teleprompter with QR code and local Wi-Fi URL.",
            keywords: ["remote", "remote connection", "browser", "browser monitor", "wifi", "lan", "qr", "phone", "tablet", "tv", "http", "port"],
            icon: "antenna.radiowaves.left.and.right"
        ),

        // Director
        SettingsSearchItem(
            id: "director.mode",
            tab: .director,
            section: "Director server",
            title: "Enable Director Console & iOS Studio Remote",
            subtitle: "Allow a remote producer or iOS Studio Remote (with Bonjour PIN) to drive live scripts.",
            keywords: ["director", "director mode", "director console", "producer", "pin", "pairing", "bonjour", "ios remote", "qr", "port"],
            icon: "megaphone"
        ),

        // OBS Studio
        SettingsSearchItem(
            id: "obs.connection",
            tab: .obs,
            section: "WebSocket connection",
            title: "OBS Studio WebSocket v5",
            subtitle: "Connect to OBS WebSocket host, port, and optional authentication password.",
            keywords: ["obs", "websocket", "stream", "record", "4455", "host", "password"],
            icon: "record.circle"
        ),
        SettingsSearchItem(
            id: "obs.automation",
            tab: .obs,
            section: "Recording automation",
            title: "Auto-Start & Auto-Stop with OBS",
            subtitle: "Automatically start and stop the teleprompter when OBS starts or stops recording.",
            keywords: ["obs", "auto-start", "auto-stop", "record", "automation", "sync"],
            icon: "bolt.horizontal"
        ),
        SettingsSearchItem(
            id: "obs.twoWaySync",
            tab: .obs,
            section: "Recording automation",
            title: "Two-Way OBS Recording Control",
            subtitle: "Start and stop OBS recording from the teleprompter and anchor captions to 00:00:00:00.",
            keywords: ["obs", "two-way", "startrecord", "stoprecord", "trigger", "frame-aligned", "timecode", "captions", "markers", "sync"],
            icon: "arrow.left.arrow.right.circle"
        ),

        // Gemini AI
        SettingsSearchItem(
            id: "connections.geminiAI",
            tab: .geminiAI,
            section: "Cloud AI (Opt-In)",
            title: "Gemini AI Studio Integration",
            subtitle: "Enable optional Google Gemini API (BYOK Keychain or Hosted Backend Proxy) for script, thumbnail, and publish automation.",
            keywords: ["gemini", "ai", "google", "api key", "byok", "keychain", "proxy", "hosted", "backend", "thumbnail", "nano banana", "chapters", "titles", "descriptions"],
            icon: "sparkles"
        ),
        SettingsSearchItem(
            id: "connections.geminiModels",
            tab: .geminiAI,
            section: "Model routing",
            title: "Gemini Model Tier & Privacy",
            subtitle: "Choose Economy, Balanced, or Studio Pro routing across Gemini 4 Hydrogen, Gemini 4 Neon, and Nano Banana 2.1.",
            keywords: ["gemini", "model", "hydrogen", "neon", "carbon", "nano banana", "search grounding", "privacy", "usage"],
            icon: "cpu"
        ),

        // Dante Cloud
        SettingsSearchItem(
            id: "connections.danteCloud",
            tab: .danteCloud,
            section: "Dante Cloud",
            title: "Dante Cloud Sign-In, Script Sync & NDA Shield",
            subtitle: "Sign in with a 6-character device code, enable opt-in Cloud Script Sync, and view Enterprise NDA local-only media protection.",
            keywords: ["dante cloud", "cloud", "device code", "sign in", "sign out", "better auth", "keychain", "script sync", "enterprise", "nda", "local-only", "shield"],
            icon: "icloud"
        ),

        // Shortcuts & Hardware
        SettingsSearchItem(
            id: "shortcuts.globalHotkeys",
            tab: .shortcuts,
            section: "Global hotkeys & background hardware",
            title: "Global Hotkeys & Background Permission",
            subtitle: "Keep clickers, USB/Bluetooth foot pedals (F13–F19), Spacebar, ←, and M working while OBS, Keynote, or Zoom is focused.",
            keywords: ["global", "accessibility", "input monitoring", "background", "obs", "keynote", "zoom", "loom", "hotkey", "clicker", "foot pedal", "f13", "f14", "f15", "f16", "f17", "f18", "f19", "permission"],
            icon: "keyboard"
        ),
        SettingsSearchItem(
            id: "shortcuts.hardware",
            tab: .shortcuts,
            section: "Live session controls",
            title: "Clickers, Foot Pedals & Controllers",
            subtitle: "View key and button bindings for presenter clickers, foot pedals, and gamepads.",
            keywords: ["clicker", "pedal", "foot pedal", "controller", "gamepad", "bluetooth", "marker", "f13", "f14", "shortcuts", "keyboard", "takes", "history", "export"],
            icon: "gamecontroller"
        ),
        SettingsSearchItem(
            id: "shortcuts.formatTeleprompter",
            tab: .shortcuts,
            section: "Studio workspace shortcuts",
            title: "Format for Teleprompter (⇧⌘F)",
            subtitle: "One-click spoken-line formatter that breaks long breath traps while preserving [stage cues] and Undo.",
            keywords: ["format", "teleprompter", "spoken", "shortcut", "cmd+shift+f", "speakability", "breath", "undo"],
            icon: "wand.and.stars"
        ),
        SettingsSearchItem(
            id: "shortcuts.editInline",
            tab: .shortcuts,
            section: "Live session controls",
            title: "Mid-Take Quick Edit Shortcut",
            subtitle: "Press E or ⌘E while running to pause, fix wording inline, and resume from the exact current offset.",
            keywords: ["inline edit", "quick edit", "mid-take", "edit current line", "fix wording", "pause", "e", "shortcut"],
            icon: "pencil.line"
        ),

        // About & Reset
        SettingsSearchItem(
            id: "about.licenses",
            tab: .about,
            section: "Application",
            title: "Open Source Acknowledgements",
            subtitle: "View open-source licenses and attributions for Dante for Creators.",
            keywords: ["acknowledgements", "licenses", "open source", "credits", "version", "support", "privacy"],
            icon: "doc.text"
        ),
        SettingsSearchItem(
            id: "about.reset",
            tab: .about,
            section: "Danger zone",
            title: "Reset All Settings",
            subtitle: "Restore every preference, overlay dimension, and integration option to factory defaults.",
            keywords: ["reset", "factory", "defaults", "restore", "danger", "clear"],
            icon: "arrow.uturn.backward.circle"
        )
    ] + directUpdateItems

    private static let directUpdateItems: [SettingsSearchItem] = {
        #if !APP_STORE
        return [
            SettingsSearchItem(
                id: "about.updates.check",
                tab: .about,
                section: "Software updates",
                title: "Check for Updates",
                subtitle: "Check for signed Dante for Creators releases and install staged updates.",
                keywords: ["update", "updates", "upgrade", "sparkle", "release", "latest", "version", "download"],
                icon: "arrow.down.circle"
            ),
            SettingsSearchItem(
                id: "about.updates.autoDownload",
                tab: .about,
                section: "Software updates",
                title: "Automatic Background Update Downloads",
                subtitle: "Automatically check for and download verified updates in the background without interrupting active takes.",
                keywords: ["auto update", "automatic", "download", "background", "install", "sparkle", "updates"],
                icon: "arrow.triangle.2.circlepath"
            )
        ]
        #else
        return []
        #endif
    }()

    static func search(_ query: String) -> [SettingsSearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return allItems }
        let tokens = trimmed
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        return allItems.filter { $0.matches(tokens: tokens) }
    }

    static func matchingTabs(for query: String) -> [SettingsTab] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SettingsTab.allCases }
        let matchedSet = Set(search(trimmed).map(\.tab))
        return SettingsTab.allCases.filter { matchedSet.contains($0) }
    }
}

// MARK: - Network Port & Host Validation

enum SettingsNetworkValidator {
    static let validLANPortRange: ClosedRange<Int> = 1024...65534
    static let validOBSPortRange: ClosedRange<Int> = 1...65535

    /// Parses a LAN server port (`1024...65534`, reserving `port + 1` for WebSocket).
    static func parseLANPort(_ text: String) -> UInt16? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), validLANPortRange.contains(value) else { return nil }
        return UInt16(value)
    }

    /// Parses an OBS WebSocket server port (`1...65535`).
    static func parseOBSPort(_ text: String) -> UInt16? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), validOBSPortRange.contains(value) else { return nil }
        return UInt16(value)
    }

    /// Each LAN server binds both `port` (HTTP) and `port + 1` (WebSocket).
    static func lanPortsCollide(_ portA: UInt16, _ portB: UInt16) -> Bool {
        abs(Int(portA) - Int(portB)) <= 1
    }

    /// Trims whitespace and rejects embedded schemes, paths, authority/query/fragment markers,
    /// percent-encoding, control characters, embedded `host:port`, or spaces for OBS host input.
    static func sanitizeOBSHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "127.0.0.1" }
        guard !trimmed.contains("://"),
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("@"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              !trimmed.contains("%"),
              !trimmed.contains(where: { $0.isWhitespace }),
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value) }) else {
            return nil
        }

        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            let inner = String(trimmed.dropFirst().dropLast())
            let colonCount = inner.filter { $0 == ":" }.count
            guard !inner.isEmpty, colonCount >= 2 else { return nil }
            var addr = in6_addr()
            guard inet_pton(AF_INET6, inner, &addr) == 1 else {
                return nil
            }
            return trimmed
        } else {
            guard !trimmed.contains("["), !trimmed.contains("]") else { return nil }
            let colonCount = trimmed.filter { $0 == ":" }.count
            guard colonCount == 0 || colonCount >= 2 else { return nil }
            if colonCount >= 2 {
                var addr = in6_addr()
                guard inet_pton(AF_INET6, trimmed, &addr) == 1 else {
                    return nil
                }
                return trimmed
            }
            var components = URLComponents()
            components.scheme = "ws"
            components.host = trimmed
            components.port = 4455
            guard components.url != nil else { return nil }
            return trimmed
        }
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        var lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("[") && lower.hasSuffix("]") {
            lower = String(lower.dropFirst().dropLast())
        }
        return lower.isEmpty || lower == "127.0.0.1" || lower == "localhost" || lower == "::1"
    }
}

// MARK: - Live Overlay Preview Policy

enum SettingsPreviewPolicy {
    /// Live overlay preview must stay off when opening Settings unless the user explicitly enables it.
    static let defaultShowLivePreview = false

    static func initialLivePreviewState(
        enableLivePreview: Bool,
        requestedInitialState: Bool = defaultShowLivePreview
    ) -> Bool {
        enableLivePreview && requestedInitialState
    }

    static func shouldRenderOverlay(
        enableLivePreview: Bool,
        showLivePreview: Bool,
        isRunningTests: Bool,
        isPrompterActive: Bool,
        hasActiveSheet: Bool,
        showResetConfirmation: Bool,
        overlayMode: OverlayMode
    ) -> Bool {
        enableLivePreview
            && showLivePreview
            && !isRunningTests
            && !isPrompterActive
            && !hasActiveSheet
            && !showResetConfirmation
            && overlayMode != .fullscreen
    }
}


