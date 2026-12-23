#if os(macOS)
import AppKit
import RDPKit
@testable import RDPKitAppKit
import Testing

@MainActor
private func nsWindow(_ title: String) throws -> RDPRemoteAppNSWindow {
    try #require(NSApp.windows.lazy.compactMap { $0 as? RDPRemoteAppNSWindow }.first { $0.title == title })
}

@MainActor
private func inputView(_ title: String) throws -> RDPRemoteInputView {
    try #require(nsWindow(title).contentView?.subviews.lazy.compactMap { $0 as? RDPRemoteInputView }.first)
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
    var maximized = remoteWindow(1, title)
    windows.handle(.windowCreated(maximized))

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
    maximized.showState = .maximized
    windows.handle(.windowUpdated(maximized))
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
    windows.handle(.windowCreated(remoteWindow(1, title)))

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
        windows.handle(.windowCreated(remoteWindow(id, title)))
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
    windows.handle(.windowCreated(remoteWindow(1, title)))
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
    let mac = RemoteAppMacStandIn()
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad", on: mac)
    defer { windows.reset() }
    for id in [nil, 1, 2, 3] as [UInt64?] {
        windows.present(try picture(windowID: id))
    }
    windows.handle(.windowCreated(remoteWindow(1, "Kept \(UUID())")))
    windows.handle(.windowCreated(remoteWindow(3, "Closed \(UUID())")))
    // One can come before its window does.
    #expect(windows.latestFrames.keys.contains(2))
    windows.handle(.synchronizationCompleted)
    #expect(Set(windows.latestFrames.keys) == [nil, 1, 3])
    windows.handle(.windowDeleted(id: 3))
    #expect(Set(windows.latestFrames.keys) == [nil, 1])

    // Later ones: of a window about to come, of one that never does, and of one that has just gone.
    for id in [4, 5, 3] as [UInt64] {
        windows.present(try picture(windowID: id))
    }
    mac.pass(.seconds(1))
    windows.present(try picture(windowID: 5))
    windows.handle(.windowCreated(remoteWindow(4, "New \(UUID())")))
    #expect(Set(windows.latestFrames.keys) == [nil, 1, 3, 4, 5])
    mac.pass(.seconds(1))
    #expect(Set(windows.latestFrames.keys) == [nil, 1, 4])
    windows.present(try picture(windowID: 5))
    mac.pass(.seconds(2))
    #expect(Set(windows.latestFrames.keys) == [nil, 1, 4])
}

/// Until the server has listed its windows any picture can be of one to come, which is no reason to
/// run out of memory for a server that never does.
@MainActor
@Test func picturesOfUnlistedWindowsTakeLimitedMemory() throws {
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad", on: RemoteAppMacStandIn())
    defer { windows.reset() }
    windows.handle(.synchronizationBegan)
    windows.handle(.windowCreated(remoteWindow(1, "Listed \(UUID())")))
    // A little more than a fifth of the limit each, though all are the same one.
    var picture = try picture(width: 8_192, height: 6_600)
    // The listed window's, and those of five others; a new one makes window 2 the last but one.
    let ids: [UInt64] = [1, 2, 3, 4, 5, 2, 6]
    for id in ids {
        picture.frame.windowMapping = RDPGraphicsWindowMapping(windowID: id, width: 8_192, height: 6_600)
        windows.present(picture)
    }
    #expect(Set(windows.latestFrames.keys) == [1, 2, 4, 5, 6])

    // Small ones are limited in number.
    picture = try RDPKitAppKitTests.picture()
    for id in 7 ... 1_100 as ClosedRange<UInt64> {
        picture.frame.windowMapping = RDPGraphicsWindowMapping(windowID: id, width: 16, height: 16)
        windows.present(picture)
    }
    #expect(windows.latestFrames.count == RDPRemoteAppWindowsController.unlistedPictureLimit + 1)
    #expect(windows.latestFrames.keys.contains(1_100))
}

/// The time a picture is kept for its window is over with the session.
@MainActor
@Test func aSessionKeepsPicturesThatTheOneBeforeItWouldDrop() throws {
    let mac = RemoteAppMacStandIn()
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad", on: mac)
    defer { windows.reset() }
    windows.handle(.synchronizationCompleted)
    windows.present(try picture(windowID: 7))
    mac.pass(.seconds(1))
    windows.reset()

    windows.handle(.synchronizationBegan)
    windows.present(try picture(windowID: 7))
    mac.pass(.seconds(1))
    #expect(windows.latestFrames.keys.contains(7))
}

/// Before `attach(_:)` nothing says that the windows have pictures of their own.
@MainActor
@Test func aPictureThatCameBeforeTheSessionShowsWithIt() throws {
    let mac = RemoteAppMacStandIn()
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad", on: mac)
    defer { windows.reset() }
    windows.updateLayout(RDPServerLayout(
        monitors: [],
        graphicsResetCount: 1,
        graphicsOutputRect: RDPFrameRect(left: 0, top: 0, right: 1_024, bottom: 768)
    ))
    windows.handle(.windowCreated(remoteWindow(1, "Early \(UUID())")))
    windows.presenters[1]?.window.alphaValue = 0
    windows.present(try picture(windowID: 1))
    #expect(windows.presenters[1]?.hasPicture == false)
    windows.attach(RemoteAppServerStandIn())
    #expect(windows.presenters[1]?.hasPicture == true)
}

@MainActor
@Test func inputSettingsReachTheWindowsBeforeAndAfterThem() throws {
    _ = NSApplication.shared
    let titles = ["First \(UUID())", "Second \(UUID())"]
    let session = InputStandIn()
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    windows.handle(.windowCreated(remoteWindow(1, titles[0])))
    let first = try inputView(titles[0])
    windows.inputSession = session
    windows.usesMacLayoutForText = true
    windows.claimsCommandShortcuts = true
    windows.keyboard = .japanese106
    windows.handle(.windowCreated(remoteWindow(2, titles[1])))

    for view in [first, try inputView(titles[1])] {
        #expect(view.inputSession === session)
        #expect(view.usesMacLayoutForText)
        #expect(view.claimsCommandShortcuts)
        #expect(view.keyboard == .japanese106)
    }
    windows.reset()
    #expect(first.inputSession == nil)
}

/// AppKit's own, which the tests with real windows stand in for.
@MainActor
@Test func aTimerGoesOffUnlessCancelled() async {
    let mac = RDPRemoteAppAppKit()
    var went: [String] = []
    let cancelled = mac.after(.milliseconds(1)) { went.append("cancelled") }
    cancelled.cancel()
    mac.after(.zero) { went.append("first") }
    #expect(went.isEmpty)
    await withCheckedContinuation { done in
        mac.after(.milliseconds(5)) {
            went.append("last")
            done.resume()
        }
    }
    #expect(went == ["first", "last"])
}

/// An app can let go of a session without `reset()`: AppKit would keep its windows on the screen.
@MainActor
@Test func theWindowsGoWithTheirController() async throws {
    _ = NSApplication.shared
    let title = "Dropped \(UUID())"
    var windows: RDPRemoteAppWindowsController? = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    windows?.handle(.windowCreated(remoteWindow(1, title)))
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
@Test(.enabled(if: hasScreen)) func theDesktopHasTheScreensSizeAtEitherScale() throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first)
    let title = "Scales \(UUID())"
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    let size = screen.visibleFrame.size
    let scale = screen.backingScaleFactor
    #expect(windows.desktop == nil)
    #expect(windows.show(on: screen) == RDPDisplayRequest(pointSize: size, backingScaleFactor: scale))
    #expect(windows.desktop == RDPDisplayRequest(pointSize: size, backingScaleFactor: scale))
    windows.handle(.windowCreated(remoteWindow(1, title)))
    #expect(try nsWindow(title).frame.size == CGSize(width: 800 / scale, height: 600 / scale))

    #expect(windows.show(on: screen, isAtScreenScale: false) == RDPDisplayRequest(pointSize: size, backingScaleFactor: 1))
    #expect(try nsWindow(title).frame.size == CGSize(width: 800, height: 600))
    #expect(windows.desktop == RDPDisplayRequest(pointSize: size, backingScaleFactor: 1))
}

/// Clicks reach the server's window under them only where the Mac has it in the same place. Without a
/// screen, as on a machine nobody is logged in to, there is no place.
@MainActor
@Test(.enabled(if: hasScreen)) func aWindowMovedOnTheMacIsMovedOnTheServer() throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first)
    let title = "Moves \(UUID())"
    let server = RemoteAppServerStandIn()
    let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Notepad")
    defer { windows.reset() }
    windows.show(on: screen)
    windows.attach(server)
    windows.handle(.windowCreated(remoteWindow(1, title)))

    let shown = try nsWindow(title)
    let scale = screen.backingScaleFactor
    #expect(shown.frame.origin == CGPoint(
        x: screen.visibleFrame.minX + 100 / scale,
        y: screen.visibleFrame.maxY - 650 / scale
    ))
    // The server's own places are no news to it.
    var moved = remoteWindow(1, title)
    moved.origin = RDPRemoteAppPoint(x: 300, y: 50)
    windows.handle(.windowUpdated(moved))
    #expect(server.asked.isEmpty)

    shown.setFrameOrigin(CGPoint(x: shown.frame.minX + 10, y: shown.frame.minY - 20))
    #expect(server.asked == ["move 1 to \(300 + Int(10 * scale)),\(50 + Int(20 * scale)) 800x600"])
    // Its menu goes along with it.
    let menuTitle = "title \(UUID())"
    windows.handle(.windowCreated(remoteWindow(2, menuTitle, owner: 1, style: 0x8000_0000, extendedStyle: 0x88)))
    let menu = try nsWindow(menuTitle)
    menu.setFrameOrigin(CGPoint(x: menu.frame.minX + 10, y: menu.frame.minY - 20))
    #expect(server.asked.count == 1)
}
#endif
