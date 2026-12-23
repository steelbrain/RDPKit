import CoreGraphics
import Foundation
@testable import RDPKit
import Testing

private func window(x: Int32, y: Int32, width: UInt32, height: UInt32) -> RDPRemoteAppWindow {
    var window = RDPRemoteAppWindow(id: 7)
    window.origin = RDPRemoteAppPoint(x: x, y: y)
    window.size = RDPRemoteAppSize(width: width, height: height)
    window.visibleRegion = [RDPRemoteAppRect(left: 0, top: 0, right: Int32(clamping: width), bottom: Int32(clamping: height))]
    return window
}

private func viewport(
    _ window: RDPRemoteAppWindow,
    desktop: CGSize = CGSize(width: 1280, height: 720),
    monitors: [RDPRemoteMonitor] = [],
    bounds: CGRect,
    origin: RDPLocalCoordinateOrigin = .bottomLeft,
    scale: CGFloat? = nil
) -> RDPRemoteAppWindowViewport {
    RDPRemoteAppWindowViewport(
        window: window,
        desktopSize: desktop,
        monitors: monitors,
        bounds: bounds,
        coordinateOrigin: origin,
        backingScaleFactor: scale
    )
}

/// A window shown one to one on a 2x screen: every point is that of the window's pixel, from the
/// desktop's corner, and points outside the window are none.
@Test(arguments: [RDPLocalCoordinateOrigin.topLeft, .bottomLeft])
func remoteAppWindowViewportMapsPointsToTheDesktop(origin: RDPLocalCoordinateOrigin) {
    let viewport = viewport(
        window(x: 409, y: 218, width: 532, height: 409),
        bounds: CGRect(x: 0, y: 0, width: 266, height: 204.5),
        origin: origin,
        scale: 2
    )
    func point(_ x: CGFloat, fromTop y: CGFloat) -> CGPoint {
        CGPoint(x: x, y: origin == .topLeft ? y : 204.5 - y)
    }

    #expect(viewport.contentRect == viewport.bounds)
    #expect(viewport.remotePoint(from: point(0, fromTop: 0)) == RDPRemotePoint(x: 409, y: 218))
    #expect(viewport.remotePoint(from: point(6.5, fromTop: 13)) == RDPRemotePoint(x: 422, y: 244))
    #expect(viewport.remotePoint(from: point(265.5, fromTop: 204)) == RDPRemotePoint(x: 940, y: 626))
    #expect(viewport.remotePoint(from: point(266, fromTop: 10)) == nil)
    #expect(viewport.remotePoint(from: point(10, fromTop: 205)) == nil)
    #expect(viewport.remotePoint(from: point(-1, fromTop: 10)) == nil)
}

/// A drag past the window goes on across the desktop, as moving the window by its title bar needs,
/// up to the desktop's edge.
@Test func remoteAppWindowViewportFollowsADragPastTheWindow() {
    let viewport = viewport(
        window(x: 400, y: 200, width: 200, height: 100),
        bounds: CGRect(x: 0, y: 0, width: 200, height: 100)
    )

    #expect(viewport.nearestRemotePoint(from: CGPoint(x: 10, y: 90)) == RDPRemotePoint(x: 410, y: 210))
    #expect(viewport.nearestRemotePoint(from: CGPoint(x: -50, y: 130)) == RDPRemotePoint(x: 350, y: 170))
    #expect(viewport.nearestRemotePoint(from: CGPoint(x: 260, y: -40)) == RDPRemotePoint(x: 660, y: 340))
    #expect(viewport.nearestRemotePoint(from: CGPoint(x: -4_000, y: 4_000)) == RDPRemotePoint(x: 0, y: 0))
    #expect(viewport.nearestRemotePoint(from: CGPoint(x: 4_000, y: -4_000)) == RDPRemotePoint(x: 1_279, y: 719))
    #expect(viewport.nearestRemotePoint(from: CGPoint(x: CGFloat.nan, y: 0)) == nil)
}

/// A window can hang over the desktop's edge: its own picture still fills the view, the part of
/// the desktop's picture goes where it belongs, and only pixels on the desktop take input.
@Test func remoteAppWindowViewportCutsAWindowPartlyOffTheDesktop() {
    var partlyOff = window(x: -20, y: -10, width: 200, height: 100)
    partlyOff.visibleRegion = [
        RDPRemoteAppRect(left: 0, top: 0, right: 200, bottom: 30),
        RDPRemoteAppRect(left: 50, top: 30, right: 100, bottom: 100),
        RDPRemoteAppRect(left: 0, top: 30, right: 20, bottom: 100),
        RDPRemoteAppRect(left: 60, top: 40, right: 50, bottom: 30),
    ]
    let viewport = viewport(partlyOff, bounds: CGRect(x: 0, y: 0, width: 200, height: 100))

    #expect(viewport.contentRect == CGRect(x: 0, y: 0, width: 200, height: 100))
    #expect(viewport.desktopContentRect == CGRect(x: 20, y: 90 - 720, width: 1_280, height: 720))
    #expect(viewport.visibleContentRects == [
        CGRect(x: 20, y: 70, width: 180, height: 20),
        CGRect(x: 50, y: 0, width: 50, height: 70),
    ])
    #expect(viewport.remotePoint(from: CGPoint(x: 19, y: 50)) == nil)
    #expect(viewport.remotePoint(from: CGPoint(x: 20, y: 90)) == RDPRemotePoint(x: 0, y: 0))
    #expect(viewport.nearestRemotePoint(from: CGPoint(x: 5, y: 50)) == RDPRemotePoint(x: 0, y: 40))
}

/// The same with a top-left origin, as in a flipped view or on iOS, and at half the size.
@Test func remoteAppWindowViewportPlacesTheDesktopFromATopLeftOrigin() {
    var partlyOff = window(x: -20, y: -10, width: 200, height: 100)
    partlyOff.visibleRegion = [RDPRemoteAppRect(left: 0, top: 0, right: 200, bottom: 30)]
    let viewport = viewport(partlyOff, bounds: CGRect(x: 0, y: 0, width: 100, height: 60), origin: .topLeft)

    #expect(viewport.contentRect == CGRect(x: 0, y: 5, width: 100, height: 50))
    #expect(viewport.desktopContentRect == CGRect(x: 10, y: 10, width: 640, height: 360))
    #expect(viewport.visibleContentRects == [CGRect(x: 10, y: 10, width: 90, height: 10)])
    #expect(viewport.remotePoint(from: CGPoint(x: 10, y: 10)) == RDPRemotePoint(x: 0, y: 0))
    #expect(viewport.nearestRemotePoint(from: CGPoint(x: 110, y: 70)) == RDPRemotePoint(x: 200, y: 120))
}

/// With room for the strips around a window that take the mouse, the window lies inside them, and
/// points in them map to the desktop's pixels there.
@Test(arguments: [RDPLocalCoordinateOrigin.topLeft, .bottomLeft])
func remoteAppWindowViewportMapsTheWindowsResizeMargins(origin: RDPLocalCoordinateOrigin) {
    var resizable = window(x: 100, y: 200, width: 200, height: 100)
    resizable.resizeMargins = .init(left: 8, top: 2, right: 6, bottom: 10)
    let bounds = CGRect(x: 0, y: 0, width: 107, height: 56)
    func viewport(includesResizeMargins: Bool) -> RDPRemoteAppWindowViewport {
        RDPRemoteAppWindowViewport(
            window: resizable,
            desktopSize: CGSize(width: 1_280, height: 720),
            bounds: bounds,
            coordinateOrigin: origin,
            backingScaleFactor: 2,
            includesResizeMargins: includesResizeMargins
        )
    }
    func point(_ x: CGFloat, fromTop y: CGFloat) -> CGPoint {
        CGPoint(x: x, y: origin == .topLeft ? y : 56 - y)
    }

    #expect(resizable.frameWithResizeMargins == CGRect(x: 92, y: 198, width: 214, height: 112))
    let shown = viewport(includesResizeMargins: true)
    #expect(shown.contentRect == CGRect(x: 4, y: origin == .topLeft ? 1 : 5, width: 100, height: 50))
    #expect(shown.visibleContentRects == [shown.contentRect])
    #expect(shown.remotePoint(from: point(0, fromTop: 0)) == RDPRemotePoint(x: 92, y: 198))
    #expect(shown.remotePoint(from: point(4, fromTop: 1)) == RDPRemotePoint(x: 100, y: 200))
    #expect(shown.remotePoint(from: point(106.5, fromTop: 55.5)) == RDPRemotePoint(x: 305, y: 309))
    #expect(shown.remotePoint(from: point(107, fromTop: 20)) == nil)
    #expect(shown.nearestRemotePoint(from: point(117, fromTop: 66)) == RDPRemotePoint(x: 326, y: 330))

    // Without it the view is the window's alone.
    #expect(viewport(includesResizeMargins: false).remotePoint(from: point(4, fromTop: 28))?.x == 107)

    // A window with nothing but margins shows nothing.
    resizable.size.width = 0
    let empty = viewport(includesResizeMargins: true)
    #expect(empty.contentRect == .zero)
    #expect(empty.desktopContentRect == .zero)
    #expect(empty.remotePoint(from: point(2, fromTop: 28)) == nil)
}

/// Nothing of a window that lies off the desktop, or has no size yet, is on the desktop's picture.
@Test func remoteAppWindowViewportShowsNothingOfAWindowOffTheDesktop() {
    let bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
    let windows = [
        window(x: 1_280, y: 0, width: 200, height: 100),
        window(x: 0, y: -100, width: 200, height: 100),
        window(x: .max, y: .min, width: .max, height: 1),
        window(x: 0, y: 0, width: 0, height: 100),
    ]
    for viewport in windows.map({ viewport($0, bounds: bounds) })
        + [viewport(window(x: 0, y: 0, width: 200, height: 100), desktop: .zero, bounds: bounds)]
    {
        #expect(viewport.visibleContentRects.isEmpty)
        #expect(viewport.remotePoint(from: CGPoint(x: 100, y: 50)) == nil)
    }
}

/// A window's place counts from the primary monitor; input and the desktop's picture count from
/// the top-left corner of all monitors.
@Test func remoteAppWindowViewportCountsFromThePrimaryMonitor() {
    let monitors = [
        RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 1_280, bottom: 720), isPrimary: false),
        RDPRemoteMonitor(rect: RDPFrameRect(left: 1_280, top: 100, right: 2_560, bottom: 820), isPrimary: true, index: 1),
    ]
    let viewport = viewport(
        window(x: -100, y: 50, width: 200, height: 100),
        desktop: CGSize(width: 2_560, height: 820),
        monitors: monitors,
        bounds: CGRect(x: 0, y: 0, width: 200, height: 100),
        origin: .topLeft
    )

    #expect(viewport.windowOrigin == RDPRemoteAppPoint(x: 1_180, y: 150))
    #expect(viewport.desktopContentRect == CGRect(x: -1_180, y: -150, width: 2_560, height: 820))
    #expect(viewport.remotePoint(from: CGPoint(x: 1, y: 2)) == RDPRemotePoint(x: 1_181, y: 152))
}

/// While the view has another shape than the window, as in a live resize, the window letterboxes.
@Test func remoteAppWindowViewportLetterboxesTheWindow() {
    let viewport = viewport(
        window(x: 100, y: 100, width: 200, height: 100),
        bounds: CGRect(x: 0, y: 0, width: 400, height: 400)
    )

    #expect(viewport.contentRect == CGRect(x: 0, y: 100, width: 400, height: 200))
    #expect(viewport.visibleContentRects == [viewport.contentRect])
    #expect(viewport.desktopContentRect == CGRect(x: -200, y: 500 - 1_440, width: 2_560, height: 1_440))
    #expect(viewport.remotePoint(from: CGPoint(x: 200, y: 350)) == nil)
    #expect(viewport.remotePoint(from: CGPoint(x: 200, y: 300)) == RDPRemotePoint(x: 200, y: 100))
}
