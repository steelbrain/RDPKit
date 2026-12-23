#if os(macOS)
import AppKit
import RDPKit
@testable import RDPKitAppKit
import Testing

/// The server's end, which records what the windows ask of it. A window comes onto the screen only
/// once the main queue has run after its first picture, which no test waits for.
private final class RemoteAppServerStandIn: RDPRemoteAppWindowServer {
    let isEnhanced = true
    let roundsCorners = true
    private(set) var asked: [String] = []

    func setActive(_ isActive: Bool, window id: UInt32) -> Bool {
        asked.append("\(isActive ? "activate" : "deactivate") \(id)")
        return true
    }

    func perform(_ command: RDPRemoteAppSession.WindowCommand, onWindow id: UInt32) -> Bool {
        asked.append("\(command) \(id)")
        return true
    }

    func moveWindow(
        _ window: RDPRemoteAppWindow,
        to origin: RDPRemoteAppPoint,
        size: RDPRemoteAppSize,
        isSnapped _: Bool
    ) -> Bool {
        asked.append("move \(window.id) to \(origin.x),\(origin.y) \(size.width)x\(size.height)")
        return true
    }
}

private func window(_ id: UInt32, _ title: String) -> RDPRemoteAppWindow {
    var window = RDPRemoteAppWindow(id: id)
    window.title = title
    window.style = 0x000F_0000
    window.showState = .normal
    window.origin = RDPRemoteAppPoint(x: 100, y: 50)
    window.size = RDPRemoteAppSize(width: 800, height: 600)
    return window
}

@MainActor
private func nsWindow(_ title: String) throws -> RDPRemoteAppNSWindow {
    try #require(NSApp.windows.lazy.compactMap { $0 as? RDPRemoteAppNSWindow }.first { $0.title == title })
}

@MainActor
private func inputView(_ title: String) throws -> RDPRemoteInputView {
    try #require(nsWindow(title).contentView?.subviews.lazy.compactMap { $0 as? RDPRemoteInputView }.first)
}

private final class InputStandIn: RDPInputEventSending {
    let supportsUnicodeInput = true
    func send(_: [RDPSlowPathInputEvent]) {}
}

/// A picture of the desktop, or of one window.
private func picture(width: UInt16 = 16, height: UInt16 = 16, windowID: UInt64? = nil) throws -> RDPDecodedFramePresentation {
    var imageBuffer: CVPixelBuffer?
    #expect(CVPixelBufferCreate(kCFAllocatorDefault, Int(width), Int(height), kCVPixelFormatType_32BGRA, nil, &imageBuffer) == kCVReturnSuccess)
    var frame = RDPGraphicsFrameSnapshot(
        frameID: nil,
        surfaceID: 0,
        codecID: 0,
        codecName: "test",
        pixelFormat: 0,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: width, bottom: height),
        regionRects: [],
        encodedVideoData: Data()
    )
    frame.windowMapping = windowID.map { RDPGraphicsWindowMapping(windowID: $0, width: width, height: height) }
    return try RDPDecodedFramePresentation(frame: frame, imageBuffer: #require(imageBuffer))
}

/// What the File and Window menus ask of the key window. AppKit has a borderless window refuse all
/// of it, and its keys.
@MainActor
@Test func theMenusCommandsForARemoteWindowGoToTheServer() throws {
    _ = NSApplication.shared
    let title = "Commands \(UUID())"
    let server = RemoteAppServerStandIn()
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    windows.attach(server)
    var remoteWindow = window(1, title)
    windows.handle(.windowCreated(remoteWindow))

    let shown = try nsWindow(title)
    #expect(shown.canBecomeKey)
    #expect(shown.canBecomeMain)
    for command in [
        #selector(NSWindow.performClose(_:)),
        #selector(NSWindow.performMiniaturize(_:)),
        #selector(NSWindow.performZoom(_:)),
    ] {
        #expect(shown.validateUserInterfaceItem(NSMenuItem(title: "", action: command, keyEquivalent: "")))
        shown.perform(command, with: nil)
    }
    remoteWindow.showState = .maximized
    windows.handle(.windowUpdated(remoteWindow))
    shown.performZoom(nil)
    #expect(server.asked == ["close 1", "minimize 1", "maximize 1", "restore 1"])
    // It closes, minimizes and zooms once the server says so.
    #expect(try nsWindow(title) === shown)
    #expect(shown.isMiniaturized == false)
}

/// A window without a picture yet would be a clear one: the session window stays until there is one.
@MainActor
@Test func aWindowComesInWithItsFirstPicture() throws {
    _ = NSApplication.shared
    let title = "Pictures \(UUID())"
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    windows.attach(RemoteAppServerStandIn())
    windows.handle(.windowCreated(window(1, title)))

    #expect(try nsWindow(title).isVisible == false)
    #expect(windows.phase == .starting)
    #expect(NSApp.windowsMenu?.items.contains { $0.title == title } != true)
}

/// Neither Windows nor xrdp sends a window's shadow, so the Mac's is on. Weston's pictures have one in
/// their transparency, which would get a second one around it.
@MainActor
@Test func theMacShadowsWindowsWhosePicturesHaveNoTransparency() throws {
    _ = NSApplication.shared
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    windows.updateLayout(RDPServerLayout(
        monitors: [],
        graphicsResetCount: 1,
        graphicsOutputRect: RDPFrameRect(left: 0, top: 0, right: 1_024, bottom: 768)
    ))
    windows.attach(RemoteAppServerStandIn())
    for (id, hasAlpha) in [(1, false), (2, true)] as [(UInt32, Bool)] {
        let title = "Shadow \(UUID())"
        windows.handle(.windowCreated(window(id, title)))
        var picture = try picture(width: 800, height: 600, windowID: UInt64(id))
        picture.frame.windowMapping?.hasAlpha = hasAlpha
        windows.present(picture)
        #expect(try nsWindow(title).hasShadow == !hasAlpha)
    }
}

/// Without the graphics channel the server's layout does not say how large its desktop is; each
/// picture of the desktop is all of it.
@MainActor
@Test func withoutTheGraphicsChannelTheDesktopsPictureSaysItsSize() throws {
    _ = NSApplication.shared
    let title = "Bitmaps \(UUID())"
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    windows.updateLayout(RDPServerLayout(monitors: [], graphicsResetCount: 0))
    windows.handle(.windowCreated(window(1, title)))
    let input = try inputView(title)
    #expect(input.pointMapping == nil)

    windows.present(try picture(width: 1_024, height: 768))
    #expect((input.pointMapping as? RDPRemoteAppWindowViewport)?.desktopSize == CGSize(width: 1_024, height: 768))
    windows.present(try picture(width: 1_728, height: 960))
    #expect((input.pointMapping as? RDPRemoteAppWindowViewport)?.desktopSize == CGSize(width: 1_728, height: 960))
}

/// Windows sends a picture as large as the desktop of a window it never lists, in every connection.
@MainActor
@Test func picturesOfWindowsTheServerDoesNotListAreDropped() throws {
    _ = NSApplication.shared
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    for id in [nil, 1, 2, 3] as [UInt64?] {
        windows.present(try picture(windowID: id))
    }
    windows.handle(.windowCreated(window(1, "Kept \(UUID())")))
    windows.handle(.windowCreated(window(3, "Closed \(UUID())")))
    // One can come before its window does.
    #expect(windows.latestFrames.keys.contains(2))
    windows.handle(.synchronizationCompleted)
    #expect(Set(windows.latestFrames.keys) == [nil, 1, 3])
    windows.handle(.windowDeleted(id: 3))
    #expect(Set(windows.latestFrames.keys) == [nil, 1])
}

@MainActor
@Test func inputSettingsReachTheWindowsBeforeAndAfterThem() throws {
    _ = NSApplication.shared
    let titles = ["First \(UUID())", "Second \(UUID())"]
    let session = InputStandIn()
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    windows.handle(.windowCreated(window(1, titles[0])))
    let first = try inputView(titles[0])
    windows.inputSession = session
    windows.usesMacLayoutForText = true
    windows.claimsCommandShortcuts = true
    windows.keyboard = .japanese106
    windows.handle(.windowCreated(window(2, titles[1])))

    for view in [first, try inputView(titles[1])] {
        #expect(view.inputSession === session)
        #expect(view.usesMacLayoutForText)
        #expect(view.claimsCommandShortcuts)
        #expect(view.keyboard == .japanese106)
    }
    windows.reset()
    #expect(first.inputSession == nil)
}

@MainActor
@Test func aSessionWithoutAWindowForAWhileIsFinished() async throws {
    _ = NSApplication.shared
    let title = "Finish \(UUID())"
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    windows.timeWithoutWindow = .milliseconds(1)
    var phases: [RDPRemoteAppWindowsController.Phase] = []
    windows.onPhaseChange = { phases.append(windows.phase) }
    #expect(windows.phase == .starting)
    // A logon screen comes before the program: nothing to finish.
    windows.handle(.desktopMonitoringChanged(isMonitored: false))
    windows.handle(.desktopMonitoringChanged(isMonitored: true))
    #expect(phases == [.desktop, .starting])

    await withCheckedContinuation { finished in
        windows.onFinish = { finished.resume() }
        windows.handle(.windowCreated(window(1, title)))
        windows.handle(.windowDeleted(id: 1))
    }
    #expect(phases == [.desktop, .starting, .noWindow])
    windows.reset()
    #expect(windows.phase == .starting)
}

/// An app can let go of a session without `reset()`: AppKit would keep its windows on the screen.
@MainActor
@Test func theWindowsGoWithTheirController() async throws {
    _ = NSApplication.shared
    let title = "Dropped \(UUID())"
    var windows: RDPRemoteAppWindowsController? = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    windows?.handle(.windowCreated(window(1, title)))
    var isClosed = false
    let observation = try NotificationCenter.default
        .publisher(for: NSWindow.willCloseNotification, object: nsWindow(title))
        .sink { _ in isClosed = true }
    windows = nil
    let deadline = ContinuousClock.now + .seconds(10)
    while !isClosed, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(isClosed)
    observation.cancel()
}

/// A server that draws at 100 % whatever it is asked for, as xrdp does, gets a desktop of the screen's
/// size in points.
@MainActor
@Test(.enabled(if: CGMainDisplayID() != kCGNullDirectDisplay)) func theDesktopHasTheScreensSizeAtEitherScale() throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first)
    let title = "Scales \(UUID())"
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    let size = screen.visibleFrame.size
    let scale = screen.backingScaleFactor
    #expect(windows.show(on: screen) == RDPDisplayRequest(pointSize: size, backingScaleFactor: scale))
    windows.handle(.windowCreated(window(1, title)))
    #expect(try nsWindow(title).frame.size == CGSize(width: 800 / scale, height: 600 / scale))

    #expect(windows.show(on: screen, isAtScreenScale: false) == RDPDisplayRequest(pointSize: size, backingScaleFactor: 1))
    #expect(try nsWindow(title).frame.size == CGSize(width: 800, height: 600))
}

/// Clicks reach the server's window under them only where the Mac has it in the same place. Without a
/// screen, as on a machine nobody is logged in to, there is no place.
@MainActor
@Test(.enabled(if: CGMainDisplayID() != kCGNullDirectDisplay)) func aWindowMovedOnTheMacIsMovedOnTheServer() throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first)
    let title = "Moves \(UUID())"
    let server = RemoteAppServerStandIn()
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    windows.show(on: screen)
    windows.attach(server)
    windows.handle(.windowCreated(window(1, title)))

    let shown = try nsWindow(title)
    let scale = screen.backingScaleFactor
    #expect(shown.frame.origin == CGPoint(
        x: screen.visibleFrame.minX + 100 / scale,
        y: screen.visibleFrame.maxY - 650 / scale
    ))
    // The server's own places are no news to it.
    var moved = window(1, title)
    moved.origin = RDPRemoteAppPoint(x: 300, y: 50)
    windows.handle(.windowUpdated(moved))
    #expect(server.asked.isEmpty)

    shown.setFrameOrigin(CGPoint(x: shown.frame.minX + 10, y: shown.frame.minY - 20))
    #expect(server.asked == ["move 1 to \(300 + Int(10 * scale)),\(50 + Int(20 * scale)) 800x600"])
}
#endif
