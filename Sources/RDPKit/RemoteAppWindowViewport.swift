import CoreGraphics
import Foundation

/// Where a view shows one RemoteApp window, all of it, aspect-fit and centred, and which pixels of
/// the server's desktop the view's points are, as mouse input goes in the desktop's coordinates.
/// Make a new one with each ``RDPRemoteAppEvent/windowUpdated(_:)``.
///
/// It serves both ways a server sends a window's pixels:
/// - With ``RDPRemoteAppSession/isEnhanced`` each window has pictures of its own
///   (``RDPGraphicsFrameSnapshot/windowMapping``), which fill ``contentRect``.
/// - Otherwise the window is a part of the desktop's picture: drawn in ``desktopContentRect``, the
///   picture has the window in ``contentRect``, and only ``visibleContentRects`` of it are the
///   window's own pixels, so clip it to them.
public struct RDPRemoteAppWindowViewport: Equatable, Sendable {
    public var windowID: UInt32
    /// The window's top-left corner, in pixels from the desktop's, which can lie outside it.
    public var windowOrigin: RDPRemoteAppPoint
    public var windowSize: RDPRemoteAppSize
    /// ``RDPRemoteAppWindow/visibleRegion``, in pixels from ``windowOrigin``.
    public var visibleRegion: [RDPRemoteAppRect]
    /// The size of the server's desktop, all its monitors together.
    public var desktopSize: CGSize
    public var bounds: CGRect
    public var coordinateOrigin: RDPLocalCoordinateOrigin
    /// The screen's pixels per point of ``bounds``, as in
    /// ``RDPRemoteDisplayViewport/backingScaleFactor``.
    public var backingScaleFactor: CGFloat?

    /// `desktopSize` is that of ``RDPGraphicsFrameSnapshot/graphicsOutputRect``, or of a desktop
    /// picture. `monitors` are the ones the server laid out (``RDPGraphicsFrameSnapshot/monitors``):
    /// a window's place counts from the primary one, which others can lie left of or above.
    public init(
        window: RDPRemoteAppWindow,
        desktopSize: CGSize,
        monitors: [RDPRemoteMonitor] = [],
        bounds: CGRect,
        coordinateOrigin: RDPLocalCoordinateOrigin,
        backingScaleFactor: CGFloat? = nil
    ) {
        windowID = window.id
        let primary = monitors.first(where: \.isPrimary)?.rect
        windowOrigin = RDPRemoteAppPoint(
            x: Int32(clamping: Int64(window.origin.x) + Int64(primary?.left ?? 0)),
            y: Int32(clamping: Int64(window.origin.y) + Int64(primary?.top ?? 0))
        )
        windowSize = window.size
        visibleRegion = window.visibleRegion
        self.desktopSize = desktopSize
        self.bounds = bounds
        self.coordinateOrigin = coordinateOrigin
        self.backingScaleFactor = backingScaleFactor
    }

    /// Where the view draws the window: aspect-fit and centred in ``bounds``, on a whole screen
    /// pixel when ``backingScaleFactor`` is set.
    public var contentRect: CGRect {
        windowViewport.contentRect
    }

    /// Where the desktop's whole picture goes for the window's part of it to lie in
    /// ``contentRect``. Empty when there is no desktop or no window to show.
    public var desktopContentRect: CGRect {
        guard let desktopRect, !contentRect.isEmpty else {
            return .zero
        }
        return contentRect(ofDesktopRect: desktopRect)
    }

    /// The part of the desktop's picture the window is in, for a view that crops the picture to it;
    /// nil when no pixel of the window lies on the desktop.
    public var sourceRect: RDPFrameRect? {
        shownDesktopRect.map {
            RDPFrameRect(left: UInt16($0.minX), top: UInt16($0.minY), right: UInt16($0.maxX), bottom: UInt16($0.maxY))
        }
    }

    /// Where the view draws ``sourceRect``: ``contentRect``, or less of it for a window partly off
    /// the desktop. Empty when the window lies off it.
    public var sourceContentRect: CGRect {
        shownDesktopRect.map(contentRect(ofDesktopRect:)) ?? .zero
    }

    /// The parts of ``contentRect`` where the desktop's picture shows the window. In the rest it
    /// shows what covers the window on the server, or the window lies off the desktop.
    public var visibleContentRects: [CGRect] {
        guard let shownDesktopRect else {
            return []
        }
        return visibleRegion.compactMap { rect in
            let left = CGFloat(windowOrigin.x) + CGFloat(rect.left)
            let top = CGFloat(windowOrigin.y) + CGFloat(rect.top)
            let visibleRect = CGRect(
                x: left,
                y: top,
                width: max(0, CGFloat(rect.right) - CGFloat(rect.left)),
                height: max(0, CGFloat(rect.bottom) - CGFloat(rect.top))
            ).intersection(shownDesktopRect)
            guard visibleRect.width > 0, visibleRect.height > 0 else {
                return nil
            }
            return contentRect(ofDesktopRect: visibleRect)
        }
    }

    /// The desktop's pixel under a point of the window, or nil outside the window and where it
    /// lies off the desktop. ``contentRect``'s edges count as those of
    /// ``RDPRemoteDisplayViewport/remotePoint(from:contentRect:)`` do.
    public func remotePoint(from localPoint: CGPoint) -> RDPRemotePoint? {
        guard let pixel = windowViewport.remotePoint(from: localPoint) else {
            return nil
        }
        let point = CGPoint(
            x: CGFloat(windowOrigin.x) + CGFloat(pixel.x),
            y: CGFloat(windowOrigin.y) + CGFloat(pixel.y)
        )
        guard let desktopRect, desktopRect.contains(point) else {
            return nil
        }
        return RDPRemotePoint(x: UInt16(point.x), y: UInt16(point.y))
    }

    /// The desktop's pixel at a point in or out of the window, for a drag, or a button released,
    /// past the window's edge: it goes on across the desktop at the window's scale, as when the
    /// server moves the window by its title bar, and stops on the desktop's edge.
    public func nearestRemotePoint(from localPoint: CGPoint) -> RDPRemotePoint? {
        guard let desktopRect, !contentRect.isEmpty else {
            return nil
        }
        return remotePoint(from: localPoint) ?? RDPRemoteDisplayViewport(
            remotePixelSize: desktopRect.size,
            bounds: bounds,
            coordinateOrigin: coordinateOrigin
        ).nearestRemotePoint(from: localPoint, contentRect: contentRect(ofDesktopRect: desktopRect))
    }

    /// The window alone, as if it were the whole desktop.
    private var windowViewport: RDPRemoteDisplayViewport {
        RDPRemoteDisplayViewport(
            remotePixelSize: CGSize(width: Int(windowSize.width), height: Int(windowSize.height)),
            bounds: bounds,
            coordinateOrigin: coordinateOrigin,
            backingScaleFactor: backingScaleFactor
        )
    }

    /// The desktop, whose pixels input names in 16 bits; nil when its size is not one.
    private var desktopRect: CGRect? {
        guard desktopSize.width >= 1, desktopSize.height >= 1 else {
            return nil
        }
        return CGRect(
            x: 0,
            y: 0,
            width: min(CGFloat(UInt16.max), desktopSize.width.rounded(.down)),
            height: min(CGFloat(UInt16.max), desktopSize.height.rounded(.down))
        )
    }

    /// The part of the desktop the window covers.
    private var shownDesktopRect: CGRect? {
        guard let desktopRect, !contentRect.isEmpty else {
            return nil
        }
        let shownRect = CGRect(
            x: Int(windowOrigin.x),
            y: Int(windowOrigin.y),
            width: Int(windowSize.width),
            height: Int(windowSize.height)
        ).intersection(desktopRect)
        return shownRect.width > 0 && shownRect.height > 0 ? shownRect : nil
    }

    /// Where a rectangle of the desktop lies at the window's place and scale in the view.
    private func contentRect(ofDesktopRect rect: CGRect) -> CGRect {
        let contentRect = contentRect
        let scale = CGSize(
            width: contentRect.width / CGFloat(windowSize.width),
            height: contentRect.height / CGFloat(windowSize.height)
        )
        let top = (rect.minY - CGFloat(windowOrigin.y)) * scale.height
        let height = rect.height * scale.height
        let y = switch coordinateOrigin {
        case .topLeft: contentRect.minY + top
        case .bottomLeft: contentRect.maxY - top - height
        }
        return CGRect(
            x: contentRect.minX + (rect.minX - CGFloat(windowOrigin.x)) * scale.width,
            y: y,
            width: rect.width * scale.width,
            height: height
        )
    }
}
