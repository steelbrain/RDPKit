# RDPKit

Pure Swift RDP library for Apple platforms, built around Apple media, security,
and networking primitives instead of FreeRDP.

- RDPGFX rendering with AVC420/H.264, AVC444/AVC444v2, RemoteFX Progressive,
  classic RemoteFX, ClearCodec, planar, and alpha codecs
- Surface command and bitmap update rendering with RemoteFX, NSCodec, planar,
  and Interleaved RLE
- Persistent mapped-surface composition, VideoToolbox decode, Metal AVC444
  reconstruction, and zero-copy CoreVideo presentation where available
- HEVC/H.265 Annex B parsing and VideoToolbox decode helpers
- SwiftNIO and SwiftNIO SSL transport, including TLS upgrade on an existing RDP
  socket and tunnels through a WebSocket gateway
- Keyboard, pointer, display control, clipboard, remote file transfer, drive
  redirection, audio, certificate trust, and live render metrics
- RemoteApp sessions: a published program's windows in place of a desktop
- Pure Swift protocol implementation with no FreeRDP, no C/C++/Rust RDP core,
  and no non-Apple package dependencies
- Swift 6 package for macOS, iOS, tvOS, Mac Catalyst, and visionOS clients

## Requirements

- macOS 13.0+, iOS 17.0+, tvOS 17.0+, Mac Catalyst 17.0+, or visionOS 1.0+
- Swift 6.2+
- macOS 14.0+ for the SwiftPM example app and diagnostic tools

## Installation

Add RDPKit as a dependency in your `Package.swift`.

Use `main` for current development builds:

```swift
dependencies: [
    .package(url: "https://github.com/steelbrain/RDPKit.git", branch: "main"),
]
```

Or use the latest release tag for a pinned build:

```swift
dependencies: [
    .package(url: "https://github.com/steelbrain/RDPKit.git", from: "0.10.0"),
]
```

Then add it to your target:

```swift
.target(
    name: "YourTarget",
    dependencies: ["RDPKit"]
)
```

A macOS client can add `RDPKitAppKit`, whose `RDPRemoteInputView` sends the
Mac's keyboard, mouse and scroll input to the server, with the keyboard mapping
behind it (`RDPMacKeyboardLayout.current()` picks the Windows keyboard to
announce):

```swift
.target(
    name: "YourMacApp",
    dependencies: ["RDPKit", .product(name: "RDPKitAppKit", package: "RDPKit")]
)
```

`RDPKitAVD` connects to Azure Virtual Desktop from a `.rdp` file, through the
AVD broker and its WebSocket gateway (`RDPAVDConnection.prepare`):

```swift
.target(
    name: "YourTarget",
    dependencies: ["RDPKit", .product(name: "RDPKitAVD", package: "RDPKit")]
)
```

`RDPKitTesting` holds in-memory stand-ins for a server, for your own tests:

```swift
.testTarget(
    name: "YourTargetTests",
    dependencies: ["YourTarget", .product(name: "RDPKitTesting", package: "RDPKit")]
)
```

## Usage

```swift
import Foundation
import RDPKit

let credentials = try RDPCredentials.validated(
    username: "rdp-user",
    domain: nil,
    password: ProcessInfo.processInfo.environment["RDP_PASSWORD"] ?? ""
)

let configuration = RDPConnectionConfiguration(
    host: "rdp.example.com",
    credentials: credentials,
    graphicsFrameCaptureLimit: nil,
    desktopWidth: 1920,
    desktopHeight: 1080,
    clipboardEnabled: true,
    audioPlaybackEnabled: true
)

let client = RDPSessionClient()
let metricsStore = RDPRenderMetricsStore()

let report = client.run(
    configuration: configuration,
    onGraphicsFrame: { frame in
        let metadata = RDPFrameMetadata(frame)
        print("\(metadata.codecName) \(metadata.width)x\(metadata.height)")
    },
    onRemotePointer: { update in
        print("remote pointer: \(update)")
    },
    onCertificate: { certificate in
        print("certificate trusted: \(certificate.trusted)")
        print("certificate sha256: \(certificate.sha256 ?? "unavailable")")
    },
    onWireReceive: { sample in
        metricsStore.recordWireReceive(sample)
        if let mbps = metricsStore.metrics.rollingWireMegabitsPerSecond(at: sample.receivedAt) {
            print("rx \(mbps) Mbps")
        }
    }
)

print(report.status)
```

When a run fails, `report.failure` says why without matching text, for example
`.credSSP(status: .logonFailure)`, `.connect(error:)` with the errno and its
category, `.tlsKeyUsageIncorrect` (`legacyRSAKeyExchange: .fallback` retries
within the run), or
`.legacyCredSSPVersion(version:)`: the server answered Network Level
Authentication with a CredSSP version from before the CVE-2018-0886 fix, and
no credential was sent. Ask the user, and retry with `legacyCredSSP` only if
they agree; `RDPLegacyCredSSPConsent` keeps that agreement to the server and
the one connection it was given for, never a redirection's target.
`report.error` describes the failure in words.
`report.remoteTermination?.category` says how the server ended a session:
logoff, an administrator, an idle limit, another connection, and so on.
`connect` throws `RDPConnectionError` with the same `failure`, and its `report`
is the one `run` would have returned. After a Server Redirection,
`redirectionDepth` above 0, on the report and on the error, together with
`target`, says the failure belongs to the redirection target, not to the
configured server.

`RDPSessionClient` exposes callbacks for graphics frames, remote pointer
updates, input readiness, display control, clipboard messages, audio
samples, TLS certificate inspection, wire bandwidth samples, and cancellation.
It also accepts an `RDPWireTranscript` for recording the connection flow, and
an `RDPLiveConnectionReport` whose `snapshot` any thread can read for
diagnostics while the session runs. The macOS example app builds a full viewer
on top of these APIs.

`run` and `connect` block the calling thread until the session ends, so call
them from a dedicated thread, never from a SwiftNIO event loop or a Swift
concurrency executor. Handlers run on that thread, except `onWireReceive`,
which runs on the SwiftNIO event loop and must not block. Cancelling from
`onCertificate` rejects the server before any credential is sent. A wire
transcript keeps server PDUs in full, so store it as you would the session
itself.

An app whose interface lives on the main thread can leave that to
`RDPLiveSession`. It calls `run` on a thread of its own, decodes each frame
off it, and hands decoded frames, decode failures and wire samples to the main
queue in order. Work handed to `deliver(_:)` keeps its place among them, and
none of it runs once `cancel()` has returned. The main queue has to run on the
main thread, as it does under an app's run loop, `RunLoop.main.run()` or an
`async` `@main`; under `dispatchMain()` it runs on another thread, and the
first delivery stops the process saying so. `recipient(_:)` hands such work to
an object, such as a view controller, that the session holds weakly:

```swift
let session = RDPLiveSession()
session.start(
    events: RDPLiveSession.Events(
        onFrameDecoded: { presentation, _, _, _ in
            // The app's own, such as RDPFramePresenter.present(_:) on macOS.
            show(presentation)
        },
        onFrameDecodeFailed: { _, error in print("not shown: \(error)") },
        onEnd: { report in
            session.deliver { print("ended: \(report.status)") }
        }
    )
) { run in
    RDPSessionClient().run(
        configuration: configuration,
        onGraphicsFrame: run.onGraphicsFrame,
        onInputReady: { input in session.deliver { inputView.inputSession = input } },
        onWireReceive: run.onWireReceive,
        liveReport: run.liveReport,
        cancellation: run.cancellation
    )
}
// Leaving the session: nothing delivered runs after this.
session.cancel()
// Before quitting: the session thread tells the server and closes the connection.
_ = await session.waitUntilEnded(timeout: 2)
```

The configuration also sets the keyboard the server assumes and the folders it
can see, and `onClipboardContent` receives every format of a remote copy, with
its number, which `hasPublished(since:)` and `downloadRemoteFiles` take:

```swift
var configuration = RDPConnectionConfiguration(host: "rdp.example.com", credentials: credentials)
// Windows keyboard layout identifier (KLID): German.
configuration.keyboardLayout = RDPKeyboardLayout(rawValue: 0x0000_0407)
// Shown on the server as \\tsclient\Shared.
configuration.sharedDrives = [
    RDPSharedDrive(name: "Shared", url: URL(fileURLWithPath: "/Users/me/Shared")),
]
// Start at a Retina Mac's scale, under a name the server's session list shows.
configuration.scaleFactors = RDPDisplayScaleFactors(backingScaleFactor: 2)
configuration.clientName = "Studio-Mac"

let report = client.run(
    configuration: configuration,
    onClipboardReady: { clipboard in
        clipboard.publishLocalContent(RDPClipboardContent(text: "Hello", html: "<b>Hello</b>"))
    },
    onClipboardContent: { content, _ in
        print(content.text ?? "", content.html ?? "", content.bitmap.flatMap(RDPClipboardBitmap.image(fromDeviceIndependentBitmap:)) as Any)
    }
)
```

### RemoteApp

With `remoteApp` set, the server starts one program and sends its windows in
place of a desktop ([MS-RDPERP]). On macOS 14 and later, `RDPKitAppKit`'s
`RDPRemoteAppWindowsController` shows each of them in an `NSWindow` of the app,
on one screen and at its scale:

```swift
var configuration = RDPConnectionConfiguration(
    host: "rdp.example.com",
    credentials: credentials,
    graphicsFrameCaptureLimit: nil
)
// The alias a program is published under, or its path on a server that allows any.
configuration.remoteApp = RDPRemoteApp(program: "||WordPad")

// The app keeps both until the session is over.
let session = RDPLiveSession()
let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "WordPad")
let desktop = windows.show(on: nsScreen)
configuration.desktopWidth = UInt16(desktop.width)
configuration.desktopHeight = UInt16(desktop.height)
configuration.scaleFactors = desktop.scaleFactors
windows.onFinish = { [weak windows] in
    // `onEnd` is not called for a session the app cancels.
    session.cancel()
    windows?.reset()
}

let recipient = session.recipient(windows)
session.start(
    events: RDPLiveSession.Events(
        onFrameDecoded: { frame, _, _, _ in windows.present(frame) },
        onFrameDecodeFailed: { _, error in print("not shown: \(error)") },
        onServerLayout: { layout in windows.updateLayout(layout) },
        onEnd: { report in
            print("ended: \(report.status)")
            recipient.deliver { $0.reset() }
        }
    )
) { [configuration] run in
    RDPSessionClient().run(
        configuration: configuration,
        onGraphicsFrame: run.onGraphicsFrame,
        onInputReady: { input in recipient.deliver { $0.inputSession = input } },
        onDisplayControlReady: { control in
            recipient.deliver { windows in
                windows.onDisplayChange = { control.send($0) }
                // The screen can have changed while the session connected.
                if let desktop = windows.desktop,
                   desktop.monitorLayout != control.lastSentLayout ?? control.connectLayout
                {
                    control.send(desktop)
                }
            }
        },
        onRemoteAppReady: { remoteApp in recipient.deliver { $0.attach(remoteApp) } },
        onRemoteAppEvent: { event in recipient.deliver { $0.handle(event) } },
        liveReport: run.liveReport,
        cancellation: run.cancellation
    )
}
```

The windows are the app's: they are under its one Dock icon, and Command-Tab,
Command-`, the Window menu and the Dock icon's menu lead to them. Dialogs and
menus stay in front of the window they belong to and are not listed. Close,
Minimize and Zoom in the app's menus go to the server, so a program can still
ask about unsaved changes, and focus, order, minimizing and moving follow
whichever side changed them. A window that hides as it is minimized, as all of
xrdp's do and those of programs that go to Windows' notification area, stays in
the Dock, as notification icons are not shown. One that hides as it is closed
goes, though its program runs on.

The app's delegate has two answers to give. The Dock icon brings back minimized
windows, and an app that quits with its last window must not while a session
runs: AppKit asks between a program's splash screen and its main window too. It
asks only as a window closes, and the last one is gone by the time a session
ends in `onFinish`, so there such an app calls `NSApp.terminate(_:)` itself.

```swift
func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
    RDPRemoteAppWindowsController.shouldHandleReopen()
}

func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
    !isSessionRunning
}
```

At a logon or lock screen and at a User Account Control prompt there are no
windows, and the user needs the desktop's picture to go on. `sessionWindow` is
the app's window with that picture, an `RDPRemoteDesktopVideoView` and an
`RDPRemoteInputView` as for any session: the controller hides it while the
program's windows show and brings it back when the server needs the user. An app
with its own idea of it follows `phase` with `onPhaseChange`.

xrdp 0.10.1 draws at 100 % whatever it is asked for, which on a Retina screen is
half the normal size: call `show(on:isAtScreenScale:)` with false for it, and the
desktop has the screen's size in points. Weston draws at whole multiples only,
150 % as 100 %. When the screen changes, `onDisplayChange` has the desktop to ask
for through Display Control: until the server has it, clicks can miss.

Windows Server 2025 ends the session about 20 seconds after the last window has
closed. With Weston and xrdp it stays open, and nothing tells that a program has
ended, so `onFinish` tells the app to disconnect after `timeWithoutWindow`, 20
seconds too. Weston reports every launch as a success and xrdp reports none:
with them, no window means the program did not start. A server keeps the session
of a user who disconnects, and `remoteAppLaunchCondition` says whether a new
connection that joins it starts the program again: `.always` does,
`.ifNoWindowIsOpen` only when there is nothing to see, and `.never` leaves it to
`RDPRemoteAppSession.launch`. Windows Server 2025 mostly starts no second copy
of the program and arguments the session was started with, though `.always`
launches them; it does for `launch`. xrdp starts its RemoteApp side only for a
launch, so it needs `.always`, and one that allows neither clipboard nor sound
never starts the program: its desktop shows, with no error.

Windows Server 2025 sends no picture of a window that was opened while no client
was connected, not to Microsoft's own client either, which shows it black. The
controller shows its title on a plain background, over `missingPictureText`,
which can say how to get one: minimize the window and bring it back.

Windows Server 2025 also sends what lies outside a window's round corners as
opaque black, and no shadow. The controller clips the corners off, with a radius
of 8 points, or 4 for tool windows and menus, and none for a maximized window. A
corner a program keeps square loses a few pixels by that. The windows have the
Mac's shadow, but for those whose pictures have transparency, as all of Weston's
do: they bring their own corners and shadow.

#### Windows Of The App's Own

An app that makes the windows itself, or on another platform, starts from the
events. `onRemoteAppEvent` tells what windows there are, with their titles,
places, sizes and icons, and `RDPRemoteAppSession` closes, moves and activates
them. `RemoteAppWindowArrangement.swift` in `RDPKitAppKit` has the rules the
controller goes by.

- **Pixels.** In Enhanced RemoteApp mode (`RDPRemoteAppSession.isEnhanced`) each
  window has pictures of its own, with their transparency: `windowMapping` on the
  frame names the window. Otherwise the windows are parts of the desktop's
  picture. `RDPRemoteDesktopVideoView.showRemoteAppWindow` shows one window either
  way, where an `RDPRemoteAppWindowViewport` places it, which is also the
  `RDPRemoteInputView`'s `pointMapping`. Without RDPGFX the server's layout has no
  `graphicsOutputRect`: the desktop is as large as its frame.
- **Latest frames.** A server sends a frame only when something changes, so keep
  the latest of the desktop and of each window for views made later. One can come
  before its window's `windowCreated`. Drop a window's with `windowDeleted`, and
  those of windows the server never lists, with `synchronizationCompleted` or
  some seconds after they came later than that: Windows sends pictures as large
  as the desktop of such windows in every connection.
- **Places.** The server counts pixels, right of and down from the primary
  monitor's top-left corner; AppKit counts points, up from the bottom of the
  screen with the menu bar. `RDPRemoteAppScreen` converts: `frame(of:)` is where a
  borderless `NSWindow` goes, with the strips around the window that take the
  mouse for its edges (`resizeMargins`), and `place(of:movedTo:)` what
  `RDPRemoteAppSession.moveWindow` takes once the user has moved it. With a
  screen's `visibleFrame` as the desktop, a maximized window stays clear of the
  menu bar and the Dock.
- **Which windows.** Make none for a window that is hidden, cloaked or without a
  width or height: Windows announces two helper windows as shown at 0x0 before any
  program runs. An `ownerID` names the window a dialog or menu belongs to, or one
  the server never sends, as xrdp's do for a program's main window.
  `hasTaskbarButton` is false for windows not to list, but Windows leaves it true
  for dialogs and menus. No style says whether a window has a caption: a dialog
  without a close box is told from a menu by its title, which can come a moment
  after the window.
- **The `NSWindow`.** A `[.borderless, .miniaturizable]` one that overrides
  `canBecomeKey` and `canBecomeMain`, with a clear background, `isOpaque` false and
  `ignoresMouseEvents` false, so that what the remote window leaves clear shows
  what is behind it and still takes the mouse. AppKit lists it only with
  `addWindowsItem(_:title:filename:)`. A menu's stays unable to become key, and its
  input view sets `tracksPointerWithoutKeyWindow`.
- **Corners and shadow.** When `RDPRemoteAppSession.roundsCorners` says so, give
  `showRemoteAppWindow` a `cornerRadius`, or each window has black corners: 8
  points, 4 with the extended style WS_EX_TOOLWINDOW, and 0 for a maximized
  window or a popup window without a frame, such as a program's own menu. It
  leaves a picture with transparency (`windowMapping.hasAlpha`) alone; turn
  `hasShadow` off for that one, as it brings its own. For the others call
  `invalidateShadow()` when the size or the corners change: AppKit keeps the
  shadow of a window that is not opaque.
- **Minimizing.** Windows puts a minimized window far off the desktop: miniaturize
  its `NSWindow` in place. Go by changes of `showState` and not by
  `isMiniaturized`, which changes only once the animation is over: Windows can say
  `.minimized` and `.normal` within 10 ms when a window is restored. The delegate
  hears of these calls too, so tell the server only what the user did
  (`perform(.restore, onWindow:)` or `.minimize`). A window that turns `.hidden`
  in answer to `.minimize` is minimized to the user, and `.restore` brings it
  back: all of xrdp's are so. On Windows so is a hidden one at the place of the
  minimized ones, -32,000, -32,000 times the desktop's scale, whoever minimized
  it. The place can come up to 80 ms after `.hidden`.
- **Focus and order.** Input goes to the server's desktop, where another window may
  lie in front. When the user turns to a window, call `setActive(true, window:)`,
  and order the app's windows as `activeWindowChanged` and `windowOrderChanged` say.
  What is typed goes to the server's active window. Windows can lose a call that
  comes while it makes another switch: once `activeWindowChanged` names the earlier
  window, call again for the later one. It can lose one, too, that comes up to
  30 ms after `setActive(false, window:)`, and then its last word is
  `activeWindowChanged(id: nil)`: call again when that still is so after a second.
  It ignores a click on a window behind its modal dialog, whose `style` has
  `WS_DISABLED` (0x0800_0000): leave the keyboard where it was. Weston names the
  active window when it next draws, which can be much later, and xrdp never does.
- **The desktop.** While `desktopMonitoringChanged(isMonitored: false)` was the last
  word, there are no windows, and the user needs the desktop's picture.

On a screen of another scale a window keeps its size, resampled by macOS. To
have it sharp there, ask the server for that scale through Display Control: with
an `RDPDisplayRequest` once all windows are on that screen, or an
`RDPMonitorLayout` that has a monitor for each screen, each at its own scale,
which a connection can also start with (`monitorLayout`). Each of these monitors
has an `RDPRemoteAppScreen`, whose `monitorOrigin` is the monitor's `left` and
`top`; ask the one most of the window is on. On a screen without a monitor a
window is off the server's desktop, where it cannot be clicked.

Going from 200 % to 100 %, Windows Server 2025 draws a program again if it
follows its monitor's scale, as Notepad does. It shrinks one that reads the
scale only as it starts, and goes on reporting the window's old place and size,
so clicks miss it until the scale is back or the program is started again.
Several monitors at different scales were not tried live.

RemoteApp was checked live against Windows Server 2025, against the version of
Weston in WSL (WSLg), which both send pictures for each window, and against
xrdp 0.10.1, which sends parts of the desktop's picture. Windows starts only
programs an administrator has allowed, in `TSAppAllowList` or all of them with
`fDisabledAllowList`.

## Features

### Graphics

- RDP Graphics Pipeline capability negotiation for RDPGFX 8.0, 8.1, and 10.0
  through 10.7, with automatic, AVC thin-client, AVC420, and legacy profiles
- Persistent mapped and scaled surface composition, including partial updates,
  multiple surfaces, caches, solid fills, alpha bitmaps, and graphics resets
- The server's monitor layout on every frame (`RDPRemoteMonitor`), from its
  ResetGraphics or, without RDPGFX, its Monitor Layout PDU, so a client can show
  a single remote monitor
- AVC420/H.264 rendering through per-surface VideoToolbox decoders, presented
  as full-range BT.709 as MS-RDPEGFX specifies, and KRdp's limited-range
  x264 video corrected
- AVC444/H.264 and AVC444v2 layout parsing, persistent luma/chroma subframes,
  reverse filtering, and CPU or Metal chroma reconstruction
- RemoteFX Progressive and classic RemoteFX decoding
- ClearCodec, NSCodec, RDP 6.0 bitmap compression, and Interleaved RLE decoding
- Zero-copy CoreVideo presentation for directly presentable decoded video frames
- H.264 and HEVC/H.265 Annex B sample preparation and NAL unit metadata
- RemoteApp windows' surfaces, scaled or not, as pictures of their own with
  premultiplied alpha
- A shared VideoToolbox decoder with hardware-acceleration reporting
- In-order background decode that lets a client acknowledge each frame only
  after it is presented
- Frame metadata, frame acknowledgements, render metrics, and wire bandwidth
  samples

### Session

- TPKT and X.224 connection negotiation
- TLS upgrade through SwiftNIO SSL, with opt-in RSA key exchange
  (`legacyRSAKeyExchange`, from the start or as a fallback) for servers whose
  certificate lacks digitalSignature
- CredSSP with NTLM Network Level Authentication and Early User Authorization;
  CredSSP versions 2 to 4 only with `legacyCredSSP`
- MCS connect, channel join, static virtual channels, and dynamic virtual
  channels, including an application's own (`customDynamicChannels`), which
  it sends on and closes through `RDPDynamicChannelSession`
- Connect-time and continuous bandwidth auto-detection, and reactivation after
  Deactivate All
- Server redirection to a routing token or target host, with RDSTLS
  authentication when the redirection's password is PK-encrypted, as GNOME
  Remote Login's handover sends it, or to the configuration an
  `onServerRedirection` handler returns, such as a broker's
- A WebSocket gateway transport (`webSocketTransport`, `ws://` or `wss://`)
  with the RDP TLS end to end inside the tunnel
- RemoteApp sessions (`remoteApp`): windows with their titles, icons, owners,
  order and visible parts, notification icons and their messages, and launch
  results; `RDPRemoteAppSession` launches programs, activates, closes and
  moves windows, opens system menus, answers notification icons, and passes on
  settings such as colors and the work area. `RDPKitAVD` reads the program a
  `.rdp` file names (`RDPFileProperties.remoteApp`).
- Azure Virtual Desktop through `RDPKitAVD`: `.rdp` file properties, the AVD
  broker with a Microsoft Entra token from the application, and an
  `onCertificate` handler (`makeCertificateHandler`) that pins the session
  host's certificate to the one the broker names
- New, upgraded, and stored RDP client license handling
- System trust evaluation of the server's certificate chain, certificate
  SHA-256 reporting, early TLS certificate callbacks, configurable
  certificate warning visibility, and `RDPTrustedServerCertificates` to trust
  a server's certificate on first use, per host and port
- A connection timeout for every milestone before the first frame, TCP
  connect retries (`connectAttempts`, `connectRetryDelay`) for the first
  connection into the local network while Apple platforms ask for access, TCP
  keepalive during live sessions (`tcpKeepalive`), and cancellation from any
  thread
- Typed failure reasons (`RDPConnectionFailure`) and named, categorized server
  termination codes (`RDPRemoteTermination`)
- A configurable client name, and the server's auto-reconnect cookie, which a
  later connection can send back to rejoin the same session

### Input And Display

- Slow-path and fast-path keyboard scancodes and Unicode input
- Configurable keyboard layout (KLID), type, subtype, and function key count,
  announced in the Client Core Data and the Input Capability Set. Windows
  applies the layout only to a session it creates; connecting to an existing
  session keeps its layout, while the type and subtype apply.
  `RDPKeyboard.character(for:shift:capsLock:)` says what Windows types for a
  scancode with each layout a Mac input source announces, so a client can send
  a character as its scancode only where the server types the same one.
- Pointer motion, buttons, extended buttons, vertical wheel, and horizontal wheel
- `RDPKitAppKit`'s `RDPRemoteInputView` for macOS: keys go as scancodes where
  the server's layout types what the Mac's does and as Unicode otherwise, with
  dead keys, Option's characters and Japanese input; Command goes as the
  Windows key without tapping it for Mac shortcuts; modifiers, held keys and
  toggle keys stay in step with the Mac across focus changes and menus.
  `inputView.usesMacLayoutForText = true` sends text as Unicode, as the Mac's
  current layout types it, also where the announced layout would type the
  same character with the key's scancode. Turn it on when the server types
  with another layout than the one announced: a reconnected Windows session
  keeps its own, gnome-remote-desktop and KRdp keep their own keymaps, and a
  user can switch layouts on the server. Leave it off for a remote input
  method, which needs the keys as scancodes, and for applications that read
  key presses. It can change during a session, and does nothing on a server
  without Unicode input.
  `RDPMacKeyboardLayout` maps Mac input sources to Windows layouts, and
  `RDPMacKeyboardMapping`, `RDPMacModifierKey`, `RDPMacDeferredModifierKeys` and
  `RDPMacDeadKeys` are the pieces the view is built from
- Remote pointer shapes, system pointers, and pointer-cache updates, with
  `RDPRemotePointerBitmap` to turn a shape into premultiplied RGBA or a
  `CGImage` and a hot spot for a native cursor
- Display control channel support for resize and multi-monitor layouts
  (`RDPMonitorLayout`), checked against the server's capabilities
- Keyframe recovery: once the frame handler reports video it could not decode,
  the session resends the layout as it is (`recoversVideoWithLayoutResend`),
  which Windows and gnome-remote-desktop answer with a keyframe;
  `requestKeyframe()` does the same for an app that asks itself
- Connect-time multi-monitor layouts in Client Monitor Data and Client Monitor
  Extended Data, up to 32,766 x 32,766 pixels, and the server's Monitor Layout
  PDU in the report, live through `RDPLiveConnectionReport`, also without a
  layout through `receivesServerMonitorLayout`
- The server's monitors in each frame, with `monitorLayoutIssues` for a layout
  RDPKit cut to the graphics output or that overlaps, lacks one primary
  monitor, or leaves part of the output uncovered
- Connect-time desktop and device scale factors and physical size, for servers
  without display control
- HiDPI-aware display scale models for Apple clients
- `RDPKitAppKit`'s `RDPRemoteDesktopVideoView`, which shows decoded frames on
  macOS on a whole screen pixel and recovers a failed display layer, and
  `RDPFramePresenter`, which paces them to the display's refresh without
  waking an idle main thread
- `RDPKitAppKit`'s `RDPRemoteAppWindowsController`, which shows the windows of a
  RemoteApp session as windows of the app: listed, ordered, focused, minimized,
  moved and closed from either side, with or without RDPGFX and at 100 % or the
  screen's scale
- Showing and controlling one RemoteApp window: `RDPRemoteAppScreen` says where
  its `NSWindow` goes at the screen's scale, `RDPRemoteAppWindowViewport`
  maps input to the desktop's coordinates, in the strips around the window that
  resize it too, and places the desktop's picture for the window's part of it,
  `RDPRemoteDesktopVideoView.showRemoteAppWindow` shows that or the window's own
  pictures on a clear background, and `RDPRemoteInputView`
  can follow the pointer over a menu whose panel is not key
  (`tracksPointerWithoutKeyWindow`)
- Showing one monitor of a multi-monitor desktop: `RDPRemoteDisplayViewport`
  maps input within a `sourceRect` such as an `RDPRemoteMonitor`'s,
  `RDPRemoteDesktopVideoView.sourceRect` shows that part of each frame, also in
  several views at once and changed at any time.
  `RDPFrameSampleBufferFactory.sourceRect` crops the picture for a layer of the
  app's own that shows the same part for good: after a change, macOS can go on
  showing the old one

### Clipboard And Files

- Unicode text clipboard. Joining the clipboard channel announces the client's
  clipboard, empty until it publishes something, and Windows then empties the
  server's clipboard; leave `clipboardEnabled` off to keep it untouched.
  `withdrawLocalCopy()` takes the client's copy back off the server only while
  `serverHoldsLocalCopy`, leaving a copy the server's user made since alone.
  With `fetchesRemoteCopies` off, the client fetches none of the server's
  copies; turning it on again fetches one announced meanwhile, unless the
  client has published since.
- HTML (CF_HTML), RTF, and bitmap (CF_DIB) clipboard content in both
  directions through `RDPClipboardContent`, with `RDPClipboardBitmap` to
  convert a DIB to and from `CGImage`. Windows 11 passes text, RTF, and
  bitmaps but drops HTML in both directions.
- File Group Descriptor W parsing and encoding
- `onClipboardRemoteCopyUnavailable` reports a server copy nothing is fetched
  of: an emptied clipboard (an empty Format List, which Windows sends and
  gnome-remote-desktop does not) or only formats the session does not fetch.
- `deliveredRemoteCopyNumber` and `hasPublished(since:)` let a client that
  applies remote copies on another thread drop one its own publish replaced on
  the way.
- Remote file downloads: `downloadPlan(limits:)` plans a remote copy's files
  within `RDPClipboardDownloadLimits` (any size, 1000 files, two minutes per
  request by default), and `RDPClipboardSession.downloadRemoteFiles` fetches
  them into a folder, asking again for the rest of a range the server answers
  short, and ends once a newer copy replaces the one downloading or the
  connection closes. `RDPClipboardSession.maximumFileByteCount` is the largest
  file the server's clipboard takes.
- `RDPKitAppKit`'s `RDPPasteboardClipboard` for macOS bridges the pasteboard
  and a session's clipboard: it publishes the user's text and files as they
  copy them, puts the server's text and downloaded files (quarantined) on the
  pasteboard, shares for a while with `startTemporarySharing()`, follows the
  server's pastes of the files it shared, and reports what happened as
  `Event`s for the app to word. An emptied server clipboard
  clears the copy it sent here, also while sharing is off.
- File contents requests and responses, for an app that makes its own: they
  have no timeout, so to give one up, ignore answers for its stream ID and use
  a new one, below `RDPClipboardSession.firstDownloadStreamID`, for the next
  request.
- Local file copies: `RDPClipboardLocalFile(fileURL:)` publishes a file read
  from disk as the server asks, and `RDPClipboardLocalFile.read(contentsOf:)`
  reads files within a byte limit. `beginLocalCopy()` with
  `publishLocalFiles(_:forCopy:)` replaces the server's copy at once while they
  are read, then offers them unless a newer copy came in between.
  `onClipboardLocalFilePasteProgress` reports how far a paste is.
- Local-to-remote and remote-to-local clipboard file transfer plumbing. Local
  file names are relative paths (`\` or `/` separates folders) made valid on
  Windows before they are offered: forbidden characters, device names such as
  `CON`, trailing dots and spaces, components over 255 UTF-16 code units,
  paths over cFileName's 259, and duplicates that differ only in case. Remote
  file names are made valid for APFS: `:`, control characters, line
  separators and bidi overrides become `_`.
- Drive redirection: `sharedDrives` shows local folders on the server as
  `\\tsclient\<name>`. The server can read, write, create, rename, and delete
  inside a shared folder and nowhere else; links that point outside it are
  refused. The server hears when files are added, removed or renamed in a
  folder it watches. A file's Read-only attribute is its write permissions.

### Audio

- RDPSND over the `rdpsnd` static channel and the `AUDIO_PLAYBACK_DVC` dynamic
  channel
- PCM format negotiation
- Wave info, wave data, Wave2, training, quality mode, and wave confirm PDUs
- Wave confirms that report when each sample is heard: pass
  `audioPlaybackDelay: { player.playbackDelay }` with an `RDPAudioPlayer`, or
  your own output's delay, so the server can keep video in step with the sound
- Optional audio playback support in the macOS example

### Testing And Diagnostics

- `RDPKitTesting`'s `RDPClipboardTestServer`, the server's end of a clipboard
  channel in memory, to test an app's clipboard code against a real
  `RDPClipboardSession`. It copies text, files or other formats, empties or
  restarts its clipboard, and answers downloads in full, refused, cut short or
  late. It records the client's copies and pastes the client's text or files,
  and can hold its messages for a test to step through.
- `RDPKitTesting`'s `RDPDisplayControlTestServer`, a real
  `RDPDisplayControlSession` for an app's `onDisplayControlReady` code, whose
  server the test lays out as a ResetGraphics does and ends, and which records
  the layouts the session sent
- `RDPDiagnosticText`, which words what a diagnostics view shows: units, pixel
  formats, hex codes, and summaries of a report's channels, capabilities,
  messages, graphics failure, redirection and termination
- Mock server tests for graphics, clipboard, audio, security, Windows, and KRdp
  compatibility flows
- First-frame capture tooling with configurable geometry, settle windows, and
  optional wire-transcript recording
- Preflight tooling for connection, security, channel, graphics, display
  control, clipboard, and audio inspection plus input, clipboard, and audio
  probes
- Frame benchmark tooling for live capture measurements and pixel-buffer or
  Core Graphics decode strategies
- A RemoteApp tool that prints a program's window events and saves a picture
  of each window
- Captured negotiation fixtures and offline transcript replay tests
- Stats for Nerds window in the macOS example app

### Compatibility

Live compatibility is validated against Microsoft Windows RDP, KDE KRdp, and
GNOME Remote Desktop.
Mock-server tests cover Windows and KRdp compatibility, while captured KRdp and
GNOME Remote Desktop transcripts replay connection and graphics flows without
a live host.

## Run The Example App

Run the native macOS viewer:

```sh
cd Examples
swift run RDPClient
```

Run the diagnostic tools:

```sh
cd Examples
swift run RDPPreflight --host <host> --username <name> --password-env RDP_PASSWORD
swift run RDPFirstFrameCapture --host <host> --username <name> --password-env RDP_PASSWORD --output frame.png
swift run RDPFrameBenchmark --host <host> --username <name> --password-env RDP_PASSWORD --frames 60
swift run RDPAVDProbe <file.rdp> <windows-username> <refresh-token-file> frame.png
swift run RDPRemoteAppCapture --host <host> --username <name> --password-env RDP_PASSWORD --program '||WordPad' --output-directory windows
```

`RDPAVDProbe` connects to Azure Virtual Desktop with a `.rdp` file and a file
holding a Microsoft Entra refresh token, asks for the Windows password, and
saves a frame.

`RDPRemoteAppCapture` starts a program as a RemoteApp, prints what the server
says of its windows, saves a picture of each as a PNG, and closes them. When the
user's session was still open on the server, the windows it already has stay
open, with no picture taken.

All of these but `RDPAVDProbe` ask the server to draw at 100 %, or at a Retina
screen's scale with `--scale 200`.

The included app lets you save connections, store credentials and issued RDP
client licenses in Keychain, review certificate warnings, control a remote
desktop, toggle clipboard and audio support and typing with the Mac's layout,
and open the Stats for Nerds window while a session is running.

A connection with a program under RemoteApp shows that program's windows in
place of the desktop. They are windows of RDPClient, under its one Dock icon:
Command-Tab, Command-`, the Window menu and the Dock icon's menu lead to them,
the menus under the windows' titles, such as "Untitled - Notepad", without
dialogs and menus. Closing, minimizing and zooming go to the server, so a
program can still ask about unsaved changes. The session window has the
desktop's picture until the first window opens and at a logon screen, a lock or
an administrator prompt, and shows why a program did not start; Session > Show
Controls brings it back beside the windows. The connection ends 20 seconds after
the last window closed. Turn off "Draw at the Mac's Scale" for a server that
draws at 100 % only, as xrdp does. A window the server has sent no picture of
shows its title instead: Windows Server 2025 sends none of one opened while no
client was connected until it is minimized and brought back. The windows stay on
the screen the connection was started on, and notification icons are not shown.

### Performance Measurement

Use `RDPFrameBenchmark` to measure a specific host, desktop size, graphics
profile, frame count, and optional display resize. Pass `--json` when collecting
results for comparison so the complete configuration and measurements can be
retained together.

You can also build without launching:

```sh
swift build --package-path Examples --product RDPClient
swift build --package-path Examples --product RDPPreflight
swift build --package-path Examples --product RDPFirstFrameCapture
swift build --package-path Examples --product RDPFrameBenchmark
swift build --package-path Examples --product RDPAVDProbe
swift build --package-path Examples --product RDPRemoteAppCapture
```

The `RDPPreflight`, `RDPFirstFrameCapture`, `RDPFrameBenchmark`,
`RDPAVDProbe`, and `RDPRemoteAppCapture` products are lower-level diagnostic
tools, but the native `RDPClient` app is the recommended starting point.

## Architecture

```text
Package.swift                         SwiftPM library manifest
Sources/RDPKit/                       Reusable RDP protocol, transport, media,
                                      input, clipboard, audio, and metrics code
Sources/RDPKitAppKit/                 macOS input and video views, frame clock,
                                      keyboard mapping, and pasteboard bridge
Sources/RDPKitTesting/                In-memory server stand-ins for app tests
Sources/RDPKitAVD/                    Azure Virtual Desktop broker, .rdp files
                                      and certificate pinning
Tests/RDPKitTests/                    Unit and mock-server integration tests
Tests/RDPKitAppKitTests/              View, frame clock, keyboard and pasteboard
                                      tests
Tests/RDPKitAVDTests/                 Broker, .rdp and decoding tests
Tests/RDPKitTestMemoryLimit/          Memory limit for the test processes
Scripts/                              CI checks and keyboard table capture
Examples/Package.swift                SwiftPM example app and tool manifest
Examples/RDPClient/                   Native macOS viewer shell
Examples/RDPPreflight/                Connection and protocol inspection tool
Examples/RDPFirstFrameCapture/        Live graphics capture and decode tool
Examples/RDPFrameBenchmark/           Live capture and decode benchmark tool
Examples/RDPAVDProbe/                 Azure Virtual Desktop connection probe
Examples/RDPRemoteAppCapture/         RemoteApp window event and picture tool
Examples/RDPCommandLineSupport/       Argument parsing and PNG writing shared by
                                      the tools
```

Keep reusable behavior in `Sources/RDPKit`, and reusable AppKit views, Mac
keyboard handling and the pasteboard bridge in `Sources/RDPKitAppKit`. Keep
SwiftUI, Keychain, menus,
windows, and macOS preferences in the example app.

## Testing

Run the Swift package tests:

```sh
swift test
swift test --package-path Examples
```

Run the Swift style gate:

```sh
swiftlint lint --strict
```

The whole suite stays under 2 GiB of memory, and a test process that passes
8 GiB stops, saying why: a test that grows without bound fails instead of
running the Mac out of memory. `RDPKIT_TEST_MEMORY_LIMIT_GIB` sets another
limit, and `0` turns it off.

The mock server tests exercise the library without a live desktop. Live
compatibility should still be validated against real RDP servers when changing
negotiation, graphics, input, clipboard, display, audio, or TLS behavior.

## License

MIT. See [LICENSE](LICENSE).
