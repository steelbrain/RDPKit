#if os(macOS)
import AppKit

/// What the windows of a RemoteApp session need of the app they are in, and of time: AppKit's, or a
/// test's stand-in, as no window has the keyboard in an app that is not active, such as a test
/// runner.
@MainActor
protocol RDPRemoteAppMac: AnyObject {
    /// `NSApplication.isActive`.
    var isActive: Bool { get }
    var isHidden: Bool { get }
    var keyWindow: NSWindow? { get }
    /// `NSScreen.screens`, the main one first.
    var screens: [NSScreen] { get }
    /// The event AppKit is at, such as the click that gives a window the keyboard.
    var currentEvent: NSEvent? { get }
    func makeKey(_ window: NSWindow)
    func makeKeyAndOrderFront(_ window: NSWindow)
    /// Puts the window into the Dock. AppKit tells the window's delegate when it is there.
    func minimize(_ window: NSWindow)
    func restore(_ window: NSWindow)
    /// With no time, once AppKit is done with what it is at.
    @discardableResult
    func after(_ time: Duration, _ action: @escaping @MainActor () -> Void) -> RDPRemoteAppTimer
}

/// Goes on without its owner, unless cancelled.
struct RDPRemoteAppTimer {
    let cancel: @MainActor () -> Void
}

/// AppKit's.
final class RDPRemoteAppAppKit: RDPRemoteAppMac {
    var isActive: Bool {
        NSApplication.shared.isActive
    }

    var isHidden: Bool {
        NSApplication.shared.isHidden
    }

    var keyWindow: NSWindow? {
        NSApplication.shared.keyWindow
    }

    var screens: [NSScreen] {
        NSScreen.screens
    }

    var currentEvent: NSEvent? {
        NSApplication.shared.currentEvent
    }

    func makeKey(_ window: NSWindow) {
        window.makeKey()
    }

    func makeKeyAndOrderFront(_ window: NSWindow) {
        window.makeKeyAndOrderFront(nil)
    }

    func minimize(_ window: NSWindow) {
        window.miniaturize(nil)
    }

    func restore(_ window: NSWindow) {
        window.deminiaturize(nil)
    }

    @discardableResult
    func after(_ time: Duration, _ action: @escaping @MainActor () -> Void) -> RDPRemoteAppTimer {
        let task = Task { @MainActor in
            if time > .zero {
                try? await Task.sleep(for: time)
            }
            if !Task.isCancelled {
                action()
            }
        }
        return RDPRemoteAppTimer(cancel: task.cancel)
    }
}
#endif
