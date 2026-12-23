#if os(macOS)
import AppKit
import RDPKit

/// The screen that shows one of the server's monitors in a RemoteApp session: where the `NSWindow`
/// for a remote window goes on it, and where a remote window goes after the user has moved or
/// resized its `NSWindow`.
///
/// It is for borderless `NSWindow`s, whose views fill them. A titled one would show the remote
/// window under its title bar, and AppKit keeps it below the menu bar, off its place.
///
/// The server counts a window's place in its desktop's pixels, from the primary monitor's top-left
/// corner and down. AppKit counts points, from the bottom-left corner of the screen with the menu
/// bar and up.
///
/// ```swift
/// let screen = RDPRemoteAppScreen(frame: nsScreen.visibleFrame, pixelsPerPoint: nsScreen.backingScaleFactor)
/// nsWindow.setFrame(screen.frame(of: window), display: true)
/// ```
///
/// This screen shows the primary monitor, a session's only one unless it asked for more. With an
/// `RDPMonitorLayout` of several, each monitor needs a screen of its own, with its
/// ``monitorOrigin``: without it, windows go as far off their places as the monitors lie apart.
public struct RDPRemoteAppScreen: Equatable, Sendable {
    /// Where the monitor's desktop shows, in AppKit's coordinates: an `NSScreen`'s `visibleFrame`,
    /// which keeps a maximized window clear of the menu bar and the Dock, or its whole `frame`.
    /// The monitor has this size times ``pixelsPerPoint``, as `RDPDisplayRequest(pointSize:
    /// backingScaleFactor:)` asks for.
    public var frame: CGRect
    /// The remote pixels in a point: the screen's `backingScaleFactor` when the server draws at
    /// that scale (`RDPConnectionConfiguration.scaleFactors`), so that one remote pixel is one of
    /// the screen's. 1 for a server that draws at 100 % whatever it is asked for, as xrdp does,
    /// with a desktop of the screen's size in points. A value that is no scale counts as 1.
    public var pixelsPerPoint: CGFloat
    /// The top-left corner of the server's monitor, in pixels from the primary monitor's: the
    /// `left` and `top` it has in the session's `RDPMonitorLayout`.
    public var monitorOrigin: RDPRemoteAppPoint

    /// Leave `monitorOrigin` out for the primary monitor only.
    public init(
        frame: CGRect,
        pixelsPerPoint: CGFloat,
        monitorOrigin: RDPRemoteAppPoint = RDPRemoteAppPoint(x: 0, y: 0)
    ) {
        self.frame = frame
        self.pixelsPerPoint = pixelsPerPoint
        self.monitorOrigin = monitorOrigin
    }

    /// The frame of the `NSWindow` for `window`: the window with its `resizeMargins`, on the whole
    /// points AppKit rounds every window's frame to. At 200 % that can be a pixel more than the
    /// window has on a side; `RDPRemoteAppWindowViewport(window:layout:view:screen:)` puts the
    /// picture on the pixels it belongs on.
    ///
    /// Not for a window whose `showState` is `.minimized`: miniaturize its `NSWindow` instead. Windows
    /// puts a minimized window far off the desktop, such as at -63986,-64000.
    public func frame(of window: RDPRemoteAppWindow) -> CGRect {
        let exact = exactFrame(of: window)
        let left = (exact.minX + tolerance).rounded(.down)
        let bottom = (exact.minY + tolerance).rounded(.down)
        return CGRect(
            x: left,
            y: bottom,
            width: (exact.maxX - tolerance).rounded(.up) - left,
            height: (exact.maxY - tolerance).rounded(.up) - bottom
        )
    }

    /// What `RDPRemoteAppSession.moveWindow(_:to:size:)` takes once the user has moved or resized
    /// the `NSWindow` from ``frame(of:)`` to `newFrame`. The window goes as far as its `NSWindow`
    /// went, and one that was only moved keeps its size to the pixel. For a window the user moved to
    /// another screen, ask that one.
    public func place(
        of window: RDPRemoteAppWindow,
        movedTo newFrame: CGRect
    ) -> (origin: RDPRemoteAppPoint, size: RDPRemoteAppSize) {
        let oldFrame = frame(of: window)
        let left = pixels(newFrame.minX - oldFrame.minX)
        let right = pixels(newFrame.maxX - oldFrame.maxX)
        let top = pixels(oldFrame.maxY - newFrame.maxY)
        let bottom = pixels(oldFrame.minY - newFrame.minY)
        return (
            RDPRemoteAppPoint(
                x: Int32(clamping: Int64(window.origin.x) + left),
                y: Int32(clamping: Int64(window.origin.y) + top)
            ),
            RDPRemoteAppSize(
                width: UInt32(clamping: Int64(window.size.width) + right - left),
                height: UInt32(clamping: Int64(window.size.height) + bottom - top)
            )
        )
    }

    /// Where the window with its margins lies in a view that fills an `NSWindow` of
    /// ``frame(of:)``, in an unflipped view's coordinates: less than a point inside `viewBounds`,
    /// and with its top-left corner in place while the `NSWindow` has another size.
    func bounds(of window: RDPRemoteAppWindow, in viewBounds: CGRect) -> CGRect {
        let exact = exactFrame(of: window)
        let covering = frame(of: window)
        return CGRect(
            x: viewBounds.minX + exact.minX - covering.minX,
            y: viewBounds.maxY - (covering.maxY - exact.maxY) - exact.height,
            width: exact.width,
            height: exact.height
        )
    }

    private var scale: CGFloat {
        pixelsPerPoint.isFinite && pixelsPerPoint > 0 ? pixelsPerPoint : 1
    }

    private func exactFrame(of window: RDPRemoteAppWindow) -> CGRect {
        let remote = window.frameWithResizeMargins
        return CGRect(
            x: frame.minX + (remote.minX - CGFloat(monitorOrigin.x)) / scale,
            y: frame.maxY - (remote.maxY - CGFloat(monitorOrigin.y)) / scale,
            width: remote.width / scale,
            height: remote.height / scale
        )
    }

    /// A length in points as whole pixels; none for one that is no number.
    private func pixels(_ points: CGFloat) -> Int64 {
        let pixels = (points * scale).rounded()
        guard pixels.isFinite else {
            return 0
        }
        return Int64(min(CGFloat(Int32.max), max(CGFloat(Int32.min), pixels)))
    }
}

// What dividing by a scale such as 1.4 can put a length off by.
private let tolerance: CGFloat = 0.000_001
#endif
