# [1.12.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.11.0...v1.12.0) (2026-11-30)


### Features

* global macOS hotkeys/clickers/foot-pedals & 3-2-1 pre-roll countdown ([#23](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/23)) ([#107](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/107)) ([e4691c3](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/e4691c35ba05eceeb4c64a0bc20577511f1c522b)), closes [#111](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/111)

# [1.11.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.10.0...v1.11.0) (2026-11-30)


### Features

* iOS Studio Remote script browser & session launcher + real-time CloudKit/Bonjour sync ([#24](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/24)) ([#111](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/111)) ([24f7258](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/24f72584128a72d1a4e85cff710f6d735d38381b))

# [1.10.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.9.4...v1.10.0) (2026-11-30)


### Bug Fixes

* **tooling:** match /docs eyebrow selector in docs_site_verification.json ([719b0d8](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/719b0d826645f4e58e4aa453ced3d3e30f462601))
* **web,app:** polish download modal, redirect legacy docs, fix in-app links ([07c0fd9](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/07c0fd962d12558f1575486947640f2091d7f162))
* **web,tooling:** address PR2 independent review findings ([766ca7f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/766ca7fdd66bbd880bdb707a86f787a9d9030b30))
* **web:** address independent review findings ([3fe2f58](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/3fe2f584772fd1eed669b4741a099ad1aec53c0e))
* **web:** address PR3 independent review findings ([966ce4e](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/966ce4e86a08c9c59b438eb5c5804157991bcd32))
* **web:** address PR4 dark-mode contrast and ThemeToggle review findings ([246576c](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/246576c2993800baba694b7153559503b57563d2))
* **web:** make public site content match the shipping apps ([4a904f5](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/4a904f57ef3cbe48180d02daa9c1947a6dec3f7f))


### Features

* **web:** design tokens, dark mode, and System/Light/Dark theme toggle ([3146684](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/3146684c2313cba2f571fed60c6fe23c8fe68796))
* **web:** real macOS hero screenshots, a11y fixes, and SEO metadata ([75946ee](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/75946ee9e771d5c1414ae1bcddbc87946aca1508)), closes [#all-features-list](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/all-features-list)


### Performance Improvements

* **web:** preload Inter Latin, drop italic font, split demos.css, resize icons, add route/guard tests ([ae558fc](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/ae558fc888f366282d42471d42077b87cbc7516e))

## [1.9.4](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.9.3...v1.9.4) (2026-11-28)


### Bug Fixes

* **web:** restore appcast proxy after repository rename ([cd61c0f](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/cd61c0f0f6740c28106e059687d4be5c4228c4ae))

## [1.9.3](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.9.2...v1.9.3) (2026-11-28)


### Bug Fixes

* **dictation:** preserve speech, corrections, and document ownership ([#90](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/90)) ([887ad84](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/887ad848ddb810259877422ec44bc365299fa6ca))
* **release:** accept renamed repository in appcast URLs ([#91](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/91)) ([5e4e265](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/5e4e265df9b6d12c4a98c4c15a77fdc9e64f5832))

## [1.9.2](https://github.com/PlaybookMediaLLC/textream/compare/v1.9.1...v1.9.2) (2026-11-28)


### Bug Fixes

* **settings:** make Live Preview opt-in and add teleprompter & editor text size controls ([#74](https://github.com/PlaybookMediaLLC/textream/issues/74)) ([11a3ca3](https://github.com/PlaybookMediaLLC/textream/commit/11a3ca32592cc421ab010e3a785e8142a6ae22a4))

## [1.9.1](https://github.com/PlaybookMediaLLC/textream/compare/v1.9.0...v1.9.1) (2026-11-28)


### Bug Fixes

* **updates:** align public key with provisioned signing key ([1ba3eff](https://github.com/PlaybookMediaLLC/textream/commit/1ba3eff2f0393e26cafb75808c24586e5a87432f))
* **updates:** provision Sparkle Ed25519 public key in Info.plist ([#73](https://github.com/PlaybookMediaLLC/textream/issues/73)) ([e48e85b](https://github.com/PlaybookMediaLLC/textream/commit/e48e85bd80209920de9359df5ee9fb1a0d2b3357))

# [1.9.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.8.0...v1.9.0) (2026-11-28)


### Features

* **updates:** add EdDSA-signed Sparkle 2 auto-downloading updates for Direct macOS builds ([#72](https://github.com/PlaybookMediaLLC/textream/issues/72)) ([c5a1583](https://github.com/PlaybookMediaLLC/textream/commit/c5a1583d1c7b7cf64beba65f60da67d100fef68f))

# [1.8.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.7.0...v1.8.0) (2026-11-28)


### Features

* **web:** build TanStack Start + Vite + Cloudflare Workers public site (creators.usedante.app) ([#71](https://github.com/PlaybookMediaLLC/textream/issues/71)) ([aa9abb1](https://github.com/PlaybookMediaLLC/textream/commit/aa9abb13ad1e44c434811b8fc4291a7f52349692))

# [1.7.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.6.1...v1.7.0) (2026-11-28)


### Features

* **macos:** modernize Settings into full-workspace studio layout ([#21](https://github.com/PlaybookMediaLLC/textream/issues/21)) ([6aabc55](https://github.com/PlaybookMediaLLC/textream/commit/6aabc551b983d19461bad7a4326fe8faf083ca1d))

## [1.6.1](https://github.com/PlaybookMediaLLC/textream/compare/v1.6.0...v1.6.1) (2026-11-27)


### Bug Fixes

* **release:** deep-sign universal frameworks and add Developer ID notarization pipeline ([#18](https://github.com/PlaybookMediaLLC/textream/issues/18)) ([a383bbb](https://github.com/PlaybookMediaLLC/textream/commit/a383bbba2ae7b213d1377520d9e26cec85222134))
* **release:** require notarized macOS downloads ([ddbf8e4](https://github.com/PlaybookMediaLLC/textream/commit/ddbf8e46f6eae497a97c71eb876ad96c9f05dc41))

# [1.6.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.5.0...v1.6.0) (2026-11-27)


### Bug Fixes

* **ios:** use DantePalette.statusDanger token in StudioRemoteView ([#16](https://github.com/PlaybookMediaLLC/textream/issues/16)) ([b780d58](https://github.com/PlaybookMediaLLC/textream/commit/b780d58461a9dce57eecf8792648824270962d01))


### Features

* **studio:** add hands-free hardware controls, OBS WebSocket v5 sync, and native iOS Studio Remote ([#15](https://github.com/PlaybookMediaLLC/textream/issues/15)) ([120dc72](https://github.com/PlaybookMediaLLC/textream/commit/120dc721f8bad3ae9fdfef1e0c954942d6be13bc))

# [1.5.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.4.0...v1.5.0) (2026-11-27)


### Features

* **sync:** add iCloud CloudKit script synchronization across macOS and iOS ([#14](https://github.com/PlaybookMediaLLC/textream/issues/14)) ([68b00ec](https://github.com/PlaybookMediaLLC/textream/commit/68b00ec6c13966b977c3e8b6245407a23b112754))

# [1.4.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.3.0...v1.4.0) (2026-11-27)


### Features

* **export:** add instant SRT/VTT captions and Final Cut/Resolve/Premiere NLE marker export ([#13](https://github.com/PlaybookMediaLLC/textream/issues/13)) ([120e988](https://github.com/PlaybookMediaLLC/textream/commit/120e988f88026dd77c1eb9115c0367ca3b2fa99f))
* **pacing:** add live pacing coach WPM gauge and post-take summary analytics ([#12](https://github.com/PlaybookMediaLLC/textream/issues/12)) ([2b10644](https://github.com/PlaybookMediaLLC/textream/commit/2b10644dc82cb93c3080ad514795089a6b7243c0))

# [1.3.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.2.0...v1.3.0) (2026-11-27)


### Features

* **retake:** add smart retake recovery and sentence rewind ([#11](https://github.com/PlaybookMediaLLC/textream/issues/11)) ([bdd59da](https://github.com/PlaybookMediaLLC/textream/commit/bdd59da7f3b9ef95929787a27aaf438371061178))

# [1.2.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.1.0...v1.2.0) (2026-11-27)


### Features

* **ui:** studio redesign for snapped-to-notch and floating teleprompter overlays ([#10](https://github.com/PlaybookMediaLLC/textream/issues/10)) ([c655151](https://github.com/PlaybookMediaLLC/textream/commit/c655151754fe4da4a4ebd5f811ba7faf387ea748))

# [1.1.0](https://github.com/PlaybookMediaLLC/textream/compare/v1.0.0...v1.1.0) (2026-11-27)


### Bug Fixes

* **ui:** simplify ContentView body for Xcode 16 type-checker and deflake iOS classic timer test ([ec985fa](https://github.com/PlaybookMediaLLC/textream/commit/ec985fa121c22e602548a05bcadd6734b5dc6da2))


### Features

* **ui:** minimalist studio workspace with Dark & Light mode across macOS and iOS ([c41234b](https://github.com/PlaybookMediaLLC/textream/commit/c41234b7424f50e9b69507124eb23b6703ba0f9b)), closes [#3B5FEF](https://github.com/PlaybookMediaLLC/textream/issues/3B5FEF) [#456AF6](https://github.com/PlaybookMediaLLC/textream/issues/456AF6)

# 1.0.0 (2026-11-27)


### Bug Fixes

* add session token auth and connection limit to DirectorServer ([3b8eabc](https://github.com/PlaybookMediaLLC/textream/commit/3b8eabcc89d93e55f17b5898830a8ad290c17795))
* always show page sidebar and read current page on play ([248f232](https://github.com/PlaybookMediaLLC/textream/commit/248f23236ba33f997835a222d7ed7d6cfc15833b))
* broadcast only to authenticated connections after merge conflict resolution ([53bc99b](https://github.com/PlaybookMediaLLC/textream/commit/53bc99b6c6a89070777fff26e3b3eff936564ddb))
* **ci:** update git push command in release workflow ([4ad542b](https://github.com/PlaybookMediaLLC/textream/commit/4ad542bcfffe502524b162645d2d9d70960931d9))
* downmix multi-channel audio to mono for SFSpeechRecognizer ([fcaa54c](https://github.com/PlaybookMediaLLC/textream/commit/fcaa54c4cbff9f7940dcec7c83c1f116e55c590f))
* enforce connection limit, offload broadcast to background queue, add state-change debounce to prevent DoS (CWE-400) ([a1551f7](https://github.com/PlaybookMediaLLC/textream/commit/a1551f7a89920f3babe2bf83d88f6dc6c42efb41))
* generate auditable Homebrew cask URLs ([1ec7a78](https://github.com/PlaybookMediaLLC/textream/commit/1ec7a78efbb1baade9815fabb0e6fc3cb51aaa20))
* harden jump anchor and retry paths against lifecycle races ([de4e891](https://github.com/PlaybookMediaLLC/textream/commit/de4e891bedf15246cd8dc17a39ff16be145933ef))
* **ios:** keep speech progress out of unread cue-adjacent text ([3ffebf2](https://github.com/PlaybookMediaLLC/textream/commit/3ffebf2feae162de90d43ef0d52c8aa817b0a0ec))
* **ios:** preserve Hangul prompt reading units ([bfc3f55](https://github.com/PlaybookMediaLLC/textream/commit/bfc3f550548750ea991f76e08dd0882cafbc73ff))
* keep mouse-follow overlays within screen bounds ([75822e2](https://github.com/PlaybookMediaLLC/textream/commit/75822e239d31558aa7a43e26503988c0720feb00))
* keep recognition alive across jumps so tracking resumes instantly ([79bbc47](https://github.com/PlaybookMediaLLC/textream/commit/79bbc47d6d92b55241686744b1a338c590120800))
* **macos:** preserve Korean prompt spacing and cue boundaries ([59dba31](https://github.com/PlaybookMediaLLC/textream/commit/59dba3113f96e6c983c1d73400638a25e153d5ab))
* make PPTX import sandbox-safe ([befbdbb](https://github.com/PlaybookMediaLLC/textream/commit/befbdbbf710ceb889aa0d52261b9a4c92aadd64d))
* **notchoverlaycontroller:** fix cursor tracking and status bar item handling ([360fc09](https://github.com/PlaybookMediaLLC/textream/commit/360fc096dbe4931ea6d537e34adf2bb788af8573))
* responsive word highlighting and microphone-only voice-activated mode ([b83e18e](https://github.com/PlaybookMediaLLC/textream/commit/b83e18e0a941fdf09e4d6ca6e3533f649b8a079c))
* retry when the speech recognizer is transiently unavailable ([5f4f94f](https://github.com/PlaybookMediaLLC/textream/commit/5f4f94f2a48878899213aa33a03ce8719bc2e560))
* RTL text rendering for Arabic, Hebrew, and other right-to-left scripts ([#63](https://github.com/PlaybookMediaLLC/textream/issues/63)) ([ce11831](https://github.com/PlaybookMediaLLC/textream/commit/ce1183100f78926fd611a0d10af92e3fc256c9c4))
* start playback from selected page and install key monitor in pinned mode ([a399fc3](https://github.com/PlaybookMediaLLC/textream/commit/a399fc33298d367428491647b2159a9c7e243aa6))
* support macOS 15.0 ([#78](https://github.com/PlaybookMediaLLC/textream/issues/78)) ([37d323a](https://github.com/PlaybookMediaLLC/textream/commit/37d323abc350a9faa35f54b2e4e69e3037008ac2))
* **Textream:** Fix speech recognition state reset logic in MarqueeTextView and NotchOverlayController ([f6e14b9](https://github.com/PlaybookMediaLLC/textream/commit/f6e14b9801adaf112ffad1224fd295f2d7c29f61))
* **ui:** Fix conditional rendering issue for pill component ([83cc159](https://github.com/PlaybookMediaLLC/textream/commit/83cc159c8c12ce053d011bfc71485953f02e1e6c))
* voice tracking highlight and mic stall bugs in word tracking mode ([29b203e](https://github.com/PlaybookMediaLLC/textream/commit/29b203e941acc65a872b18d6ca760a3bb4fc340f))


### Features

* add cue color and brightness settings for annotation text ([6f481f9](https://github.com/PlaybookMediaLLC/textream/commit/6f481f953e2323227650ac37d259037af0999358))
* add language detection and resilient microphone handling ([5c9331b](https://github.com/PlaybookMediaLLC/textream/commit/5c9331b983ebd268e17dcf920fc4596966ed300e))
* **api:** Add Director Mode API documentation ([96f14e4](https://github.com/PlaybookMediaLLC/textream/commit/96f14e4b4693d816e6d05da5ce45f2aef2b0cca7))
* **browser:** add BrowserServer.swift for handling browser state and server functionality ([d9215ab](https://github.com/PlaybookMediaLLC/textream/commit/d9215aba55ab0481601fe9b8bfe3e5125a41b9b8))
* **contentview:** add dictation functionality and recording controls ([902ede9](https://github.com/PlaybookMediaLLC/textream/commit/902ede97c64640085ab33bc93513d7d4c0105ee3))
* **ContentView:** Add tracking of caret position for dictation and text editor ([97f7464](https://github.com/PlaybookMediaLLC/textream/commit/97f7464bc0ac7d2b9bcb70acdaa0b0e77505caa8))
* **director:** add remote director mode functionality ([50cd3d7](https://github.com/PlaybookMediaLLC/textream/commit/50cd3d78e44e43b64a3ca9f3971db020f029f4ac))
* **docs:** add new features to index.html ([03ea871](https://github.com/PlaybookMediaLLC/textream/commit/03ea8714b2ea8c401eba90378024ce936a4e5d51))
* **docs:** add video preview to README ([d6b5f5a](https://github.com/PlaybookMediaLLC/textream/commit/d6b5f5aaacddef29baa89f9a4c1bce5669cb2b51))
* **external display:** add ExternalDisplayController for managing external display functionality ([444a9e1](https://github.com/PlaybookMediaLLC/textream/commit/444a9e17cd4080436130330d0cc243a5ce7441a2))
* **NotchOverlayController:** add sharingType property to panel ([af5a88a](https://github.com/PlaybookMediaLLC/textream/commit/af5a88a7ded600bce6e136aca536fccbc32cd279))
* **notchsettings:** add showElapsedTime setting to NotchSettings class ([098a903](https://github.com/PlaybookMediaLLC/textream/commit/098a90356cfe012977c824fd92cd9f62d4a343e0))
* **overlay:** make floating window resizable ([9ad2ada](https://github.com/PlaybookMediaLLC/textream/commit/9ad2ada794413ec7e0e987e695514515fe882bc4))
* prepare Dante for Creators v1.0 for Universal App Store release ([9f71054](https://github.com/PlaybookMediaLLC/textream/commit/9f710543512bc1e79132267ce4d19774a66d64ba))
* **release:** add semantic-release and downloadable macOS/iOS CI build artifacts ([6225093](https://github.com/PlaybookMediaLLC/textream/commit/6225093edfa5fd510964c0a9472de9bea3396f28))
* **settings:** add option to hide overlay from screen shares ([5e23f45](https://github.com/PlaybookMediaLLC/textream/commit/5e23f457043298c2c345a98df6d54cb0db03f6ff))
* **Textream:** Add auto update checker feature for version tracking ([08868cf](https://github.com/PlaybookMediaLLC/textream/commit/08868cfd38055204bef338994bd72502bfb0229b))
* **Textream:** Add DirectorServer for managing director-client communication ([d4f4e03](https://github.com/PlaybookMediaLLC/textream/commit/d4f4e0349812880b6d1b22108526e38478ac9d71))
* **Textream:** Add remote connection feature for viewing teleprompter on any device ([259a741](https://github.com/PlaybookMediaLLC/textream/commit/259a74197960940ff9ac290160c96d4290c88cd0))
* **Textream:** Add support for PowerPoint notes import and .textream file saving ([479dab6](https://github.com/PlaybookMediaLLC/textream/commit/479dab6880c60875c9f55c3f518fbd22a560eb72))
