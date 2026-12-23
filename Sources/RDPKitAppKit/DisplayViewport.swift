#if os(macOS)
import AppKit
import RDPKit

/// Maps a point of a view, in its coordinates, onto the remote desktop: what
/// `RDPRemoteInputView.pointMapping` takes, for a view that shows part of the desktop, such as an
/// `RDPRemoteAppWindowViewport` for one window of a RemoteApp session.
public protocol RDPRemotePointMapping {
    /// The remote pixel under `localPoint`, or nil where the view shows no desktop, such as the
    /// letterbox or a monitor left out.
    func remotePoint(at localPoint: CGPoint) -> RDPRemotePoint?
    /// The remote pixel for a drag, or a button released, outside the shown area: the shown one
    /// nearest `localPoint`, where a drag that leaves the area stops, or for a RemoteApp window the
    /// desktop's pixel there; nil when nothing is shown.
    func nearestRemotePoint(to localPoint: CGPoint) -> RDPRemotePoint?
}

extension RDPRemoteDisplayViewport: RDPRemotePointMapping {
    public func remotePoint(at localPoint: CGPoint) -> RDPRemotePoint? {
        remotePoint(from: localPoint)
    }

    public func nearestRemotePoint(to localPoint: CGPoint) -> RDPRemotePoint? {
        nearestRemotePoint(from: localPoint)
    }
}

extension RDPRemoteAppWindowViewport: RDPRemotePointMapping {
    public func remotePoint(at localPoint: CGPoint) -> RDPRemotePoint? {
        remotePoint(from: localPoint)
    }

    public func nearestRemotePoint(to localPoint: CGPoint) -> RDPRemotePoint? {
        nearestRemotePoint(from: localPoint)
    }
}

extension RDPRemoteAppWindowViewport {
    /// Where `view`, which fills its window, shows `window` of the desktop `layout` describes; nil
    /// for a layout with no `graphicsOutputRect`, as from a server without the graphics channel,
    /// where the desktop is the size of its picture.
    ///
    /// With `screen`, the app's `NSWindow` is at `screen.frame(of: window)`. The view shows the
    /// window at the screen's scale, each remote pixel on the screen's own where they are the same
    /// size, and has room for the window's `resizeMargins`, where it takes the mouse for dragging
    /// the window's edges. Nothing is drawn in them, and macOS gives a click on a clear pixel to the
    /// window behind unless the app has set its `NSWindow`'s `ignoresMouseEvents` to false.
    ///
    /// Without `screen`, the window alone is fitted into the view, whatever the view's size.
    @MainActor
    public init?(
        window: RDPRemoteAppWindow,
        layout: RDPServerLayout,
        view: NSView,
        screen: RDPRemoteAppScreen? = nil
    ) {
        guard let desktop = layout.graphicsOutputRect else {
            return nil
        }
        self.init(
            window: window,
            desktopSize: CGSize(width: Int(desktop.width), height: Int(desktop.height)),
            monitors: layout.monitors,
            bounds: screen?.bounds(of: window, in: view.bounds) ?? view.bounds,
            coordinateOrigin: .bottomLeft,
            backingScaleFactor: view.window?.backingScaleFactor,
            includesResizeMargins: screen != nil
        )
    }
}

extension RDPRemoteDisplayViewport {
    /// Where `view`, which fills its window, shows `frame`: on whole screen pixels, as Display
    /// Control makes desktop widths even and a desktop sized to a view of odd width would
    /// otherwise sit half a pixel off and blur. A view that draws the desktop and the
    /// `RDPRemoteInputView` over it map with the same viewport, so the pointer lands where the
    /// desktop is drawn.
    @MainActor
    public init(frame: RDPFrameMetadata, view: NSView) {
        self.init(
            frame: frame,
            bounds: view.bounds,
            coordinateOrigin: .bottomLeft,
            backingScaleFactor: view.window?.backingScaleFactor
        )
    }
}
#endif
