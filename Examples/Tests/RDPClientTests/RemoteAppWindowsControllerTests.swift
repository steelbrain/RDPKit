import AppKit
@testable import RDPClient
import RDPKit
import Testing

/// The server's end, which records what the windows ask of it. The tests hand out no pictures, so no
/// window comes onto the screen.
private final class RemoteAppServerStandIn: RemoteAppWindowServer {
    let isEnhanced = true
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
private func nsWindow(_ title: String) throws -> RemoteAppNSWindow {
    try #require(NSApp.windows.lazy.compactMap { $0 as? RemoteAppNSWindow }.first { $0.title == title })
}

/// What the File and Window menus ask of the key window. AppKit has a borderless window refuse all
/// of it, and its keys.
@MainActor
@Test func theMenusCommandsForARemoteWindowGoToTheServer() throws {
    _ = NSApplication.shared
    let title = "Commands \(UUID())"
    let server = RemoteAppServerStandIn()
    let windows = RemoteAppWindowsController(programName: "Notepad")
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
    let windows = RemoteAppWindowsController(programName: "Notepad")
    defer { windows.reset() }
    #expect(windows.isStarting)
    windows.attach(RemoteAppServerStandIn())
    windows.handle(.windowCreated(window(1, title)))

    #expect(try nsWindow(title).isVisible == false)
    #expect(windows.hasWindows == false)
    #expect(windows.isStarting == false)
    #expect(NSApp.windowsMenu?.items.contains { $0.title == title } != true)
}

/// Clicks reach the server's window under them only where the Mac has it in the same place. Without a
/// screen, as on a machine nobody is logged in to, there is no place.
@MainActor
@Test(.enabled(if: CGMainDisplayID() != kCGNullDirectDisplay)) func aWindowMovedOnTheMacIsMovedOnTheServer() throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first)
    let title = "Moves \(UUID())"
    let server = RemoteAppServerStandIn()
    let windows = RemoteAppWindowsController(programName: "Notepad")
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
