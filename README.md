# Reos iOS SDK

In-app feedback and research studies for iOS apps. Swift package `ReosSDK`,
iOS 15+, system frameworks only (UIKit, WebKit, SwiftUI for the masking
modifier, CoreMotion for shake, ReplayKit, AVFoundation, CoreMedia and
Accelerate for app recording, ImageIO for replay frames). Docs:
https://www.reos.ai/docs/in-app-sdk.

This folder is self-contained so it can be mirrored as-is to the public
package repo, with `Package.swift` at its root.

## Use

```swift
import ReosSDK

// application(_:didFinishLaunchingWithOptions:)
Reos.configure(publishableKey: "reos_pk_eu_…")

// After sign-in. userHash = HMAC-SHA256(identitySecret, userId), hex, from your backend.
Reos.identify(userId: user.id, traits: ["plan": "pro"], userHash: hashFromBackend)

Reos.track("checkout_done", properties: ["items": 3])
Reos.showFeedback()
Reos.reset()                      // on sign-out
Reos.setPromptsPaused(true)       // e.g. during checkout
Reos.setLocale(Locale(identifier: "de-DE"))
Reos.delegate = self              // ReosDelegate, held weakly, called on main
```

Options (`ReosOptions`): `environment` (`.production`, `.staging`,
`.custom(URL)` for a local server; a custom origin logs a warning on every
launch), `shakeToReport` (on by default, effective only when the channel
also turns it on), `logLevel` (`os_log` subsystem `ai.reos.sdk`),
`captureConsent` (see Session replay and heatmaps), and `wrapper`, which
only the React Native and Flutter wrappers set.

### Look

Set the look in Reos (the channel's Settings > Look), or in code when it is
the app's to decide. Only the fields you set change; `nil` goes back to the
channel's. Anything open follows at once.

```swift
var look = ReosLook()
look.brand = "#2f5d43"
look.background = "#fff8ec"
look.dark.background = "#14201a"
look.radius = 12
look.buttons = .pill
look.font = "Poppins"           // a font in UIAppFonts: the SDK finds its files
Reos.setLook(look)
```

A font registered from memory has no file to find: give it in
`look.fontFiles` (at most four files, 1 MB together). The system decides how
dark the app behind a sheet gets and the colour of the sheet's grabber.

Every call returns at once, is safe from any thread and never throws. A
malformed key, `invalid_key`, a 426 or an internal error turns the SDK off
for the process and logs once. A disabled channel makes it silent until the
server's recheck time.

Info.plist: add `NSMicrophoneUsageDescription` (and
`NSCameraUsageDescription`) only if you run AI interviews or studies that
need them (a recorded usability test with voice or face). Without the key
the SDK never asks and reports the capability as absent.

## Masking

Masked areas are painted grey in the feedback screenshot before it leaves
the main thread, and into every recorded frame before it is encoded.

```swift
cardNumberLabel.reosMasked = true        // UIKit
Text(account.email).reosMasked()         // SwiftUI
```

Secure text fields (`isSecureTextEntry`, SwiftUI `SecureField`) are masked
automatically, and while one is being edited during a recording, so is the
keyboard.

A wrapper that draws its own content into one view (Flutter) reports its
masks through `ReosExternalMasks` (`@_spi(ReosWrapper)`, for the Reos
wrappers only): while a capture is armed it sends states and coverage, and
`WrapperMaskTimeline` masks each frame with every state that may be on
screen, placed where the SDK sampled the view, or paints it over.

## Session replay and heatmaps

Off unless the channel's `init` answer carries a `capture` section (the
org turned replay or heatmaps on for the app): without it nothing below is
created, no window is drawn and no request is sent. A test key never gets
one.

```swift
// Hold capture until the user agrees (the channel can also ask for this):
Reos.configure(publishableKey: key, options: ReosOptions(captureConsent: .wait))
Reos.setConsent(capture: true)   // starts; false stops and discards what is held
Reos.screen("Checkout")          // optional: name the screen (default: the visible view controller's class)
```

A name from `Reos.screen` holds until the visible view controller changes.
The React Native and Flutter wrappers, which navigate in JS or Dart, use
`Reos.wrapperScreen` (`@_spi(ReosWrapper)`) instead: its name holds until
the next call.

`Behavior/`:

- `CaptureEngine` (main thread) draws the app's own windows with
  `drawHierarchy(in:afterScreenUpdates: false)` at 1 fps, 2 fps for 2 s
  after a touch or screen change (the channel's `frames` settings), scaled
  to a 360 px short side, masked, then JPEG-encoded off the main thread.
  No ReplayKit, no system prompt. A frame whose view tree did not change is
  skipped (one every 5 s at most is kept); a frame over 8 ms skips the next.
- Touches come from a passive gesture recogniser on each window (never
  cancels or delays a touch, no swizzling): taps, long presses, scrolls of
  the enclosing scroll view, keyboard, text input (never the text), app
  state and screen changes.
- `ReplayRecorder` keeps the last `bufferSeconds` of frames and events in
  memory (bounded by `bufferBytes`), starts a clip when a rule fires
  (screen, tracked event, rage or dead tap), and sends RBF1 chunks every 5 s
  until the rule's window ends. A rule fires once per app session. No
  offline queue: what cannot be sent is dropped.
- `HeatmapCollector` sends one view per sampled screen visit (taps with the
  target's path and offset) when the screen changes or the app goes to the
  background; the backdrop of a screen is uploaded once when the channel
  asks for it (a screen key beyond ASCII goes percent-encoded, with
  `X-Reos-Screen-Encoding: uri`).

Masking before encoding, per the channel's preset:

| Preset | Painted grey |
| --- | --- |
| every preset | secure, one-time-code and card fields, `reosMasked` views, the channel's identifiers (`accessibilityIdentifier`), the keyboard, system alerts and share sheets |
| `basic` | + editable text fields and views |
| `moderate` (default) | + web views |
| `strict` | no pixel of the app: a wireframe of boxes and text lines |

Tap labels follow the same preset (digits become `•` under `moderate`,
none under `strict`); typed text is never captured.

Main-thread cost of one masked frame (a 100-row table, iPhone 17 Pro
simulator on an M-series Mac): median 5.1 ms, worst 10.2 ms
(`BehaviorRenderTests.testMeasuresTheMainThreadCostOfAFrame`). At 1-2 fps
that is under 1-2 % of the main thread; real devices still need measuring.

## How it works

- `configure` stores the key and waits for the app to become active; 1 s
  later it sends one `init`. Nothing else runs until something is due.
- Identity changes and token refreshes run on one serial queue
  (`Core/ReosCore.swift`); `reset` acts at once and ignores every older
  response.
- `track` batches in memory (only events listed by the server), flushes
  after 5 s or at 20 events and on background.
- A WebView exists only while something is presented: created on a
  `present` instruction or `showFeedback()`, destroyed on dismiss. It runs
  in an SDK-owned `UIWindow`, never in the host's view controllers.
- Only the Reos origin loads inside; links elsewhere open in the system
  browser. The bridge (`Bridge/Bridge.swift`) checks frame and origin on
  every message.

## App recording

A Reos page (feedback "Record the issue", a usability test) calls
`startAppRecording`; nothing in the host's code starts one. `Recording/`:

- `AppRecorder` runs one recording: permissions, the ReplayKit alert
  (`RPScreenRecorder.startCapture`, this app's windows only), the recording
  pill (`RecordingHUD`, always on screen while capturing, with the page's
  task line and a stop button), the front-camera bubble (`CameraCapture`, an
  `AVCaptureSession` preview inside the app's window, so it is in the
  video), background segments and the guards (max duration, storage, heat,
  ReplayKit stopping). `PresentationCoordinator` owns it, so it outlives the
  page.
- `FramePipeline`: each frame is copied and downscaled (long edge 1280)
  into an SDK buffer, held until T + 220 ms, masked with the main thread's
  rect samples around it (`MaskSampler`, `MaskPlanner`, `PixelPaint`) or
  painted over when they cannot be trusted, then encoded
  (`FragmentEncoder`: H.264 2 Mbps, AAC mono, fragmented MP4, 1 s fragments).
- `SegmentUpload` / `RecordingUploader`: fragments go to
  `Caches/ai.reos.sdk/recordings/` at once and leave as exact 5 MiB parts
  (`PartChunker`) to `POST /api/recordings/:sessionId/uploader` with the
  join token; heartbeat every 10 s; the unsent tail checkpointed every 30 s
  when the server keeps checkpoints; never `abort`. A killed app resumes
  nothing: the server finalizes from what landed.

On the simulator ReplayKit starts but delivers no frames, so simulator
builds record snapshots of the app's windows instead (no audio, ~15 fps).
Everything after capture is the same code; capture itself, the system
alert, the microphone and the camera bubble are proven on a device.

## Size

Release archive, arm64, unsigned, `ReosExample` with the SDK against
`ReosExampleBaseline` (the same app with the SDK compiled out), Xcode 27.2,
2026-12-03:

| Build | Executable delta | Zipped .app delta |
| --- | --- | --- |
| `-O` (default Release) | +837 KB (121 KB to 958 KB) | +348 KB |
| `-Osize` | +758 KB (121 KB to 879 KB) | +340 KB |

App recording accounts for about 330 KB of the executable and 138 KB
zipped (before it: +507 KB and +210 KB).

Session replay and heatmaps (`Behavior/`), 2026-12-11, against main the
same day: `-O` +376 KB executable (+889 KB to +1,266 KB for the whole SDK),
+171 KB zipped; `-Osize` +328 KB, +155 KB zipped. The App Store download of an
encrypted binary compresses little, so expect about 1.3 MB on install and
about 0.5 to 1.3 MB of download.

## Develop

On a Mac, `bash scripts/test.sh` builds the package and runs its tests on a simulator.
