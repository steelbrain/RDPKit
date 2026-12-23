#if os(macOS)
import AppKit
import RDPKit
@testable import RDPKitAppKit
import Testing

private func remoteWindow(
    x: Int32,
    y: Int32,
    width: UInt32,
    height: UInt32,
    margins: RDPRemoteAppWindow.ResizeMargins = .init()
) -> RDPRemoteAppWindow {
    var window = RDPRemoteAppWindow(id: 7)
    window.origin = RDPRemoteAppPoint(x: x, y: y)
    window.size = RDPRemoteAppSize(width: width, height: height)
    window.resizeMargins = margins
    window.visibleRegion = [RDPRemoteAppRect(left: 0, top: 0, right: Int32(width), bottom: Int32(height))]
    return window
}

/// What Windows leaves around a window at 200 %.
private let windowsMargins = RDPRemoteAppWindow.ResizeMargins(left: 11, top: 0, right: 11, bottom: 11)

/// A screen beside the main one, a remote window with a negative origin and a monitor that is not
/// the primary one, at 1x and 2x: down from the monitor's top-left in pixels is down from the top of
/// the screen in points.
@Test func aRemoteAppWindowsFrameCountsFromItsScreensTopLeft() {
    let main = RDPRemoteAppScreen(frame: CGRect(x: 0, y: 124, width: 1_728, height: 960), pixelsPerPoint: 2)
    #expect(main.frame(of: remoteWindow(x: 0, y: 0, width: 800, height: 600)) == CGRect(x: 0, y: 784, width: 400, height: 300))
    #expect(main.frame(of: remoteWindow(x: 200, y: 100, width: 800, height: 600)) == CGRect(x: 100, y: 734, width: 400, height: 300))
    #expect(main.frame(of: remoteWindow(x: -40, y: -20, width: 800, height: 600)) == CGRect(x: -20, y: 794, width: 400, height: 300))

    let leftAndBelow = RDPRemoteAppScreen(
        frame: CGRect(x: -1_920, y: -300, width: 1_920, height: 1_080),
        pixelsPerPoint: 1,
        monitorOrigin: RDPRemoteAppPoint(x: -1_920, y: 400)
    )
    #expect(leftAndBelow.frame(of: remoteWindow(x: -1_920, y: 400, width: 300, height: 200))
        == CGRect(x: -1_920, y: 580, width: 300, height: 200))
    #expect(leftAndBelow.frame(of: remoteWindow(x: -1_000, y: 500, width: 301, height: 201, margins: .init(left: 7, top: 0, right: 7, bottom: 7)))
        == CGRect(x: -1_007, y: 472, width: 315, height: 208))

    let above = RDPRemoteAppScreen(
        frame: CGRect(x: 100, y: 1_117, width: 1_440, height: 900),
        pixelsPerPoint: 2,
        monitorOrigin: RDPRemoteAppPoint(x: 200, y: -1_800)
    )
    #expect(above.frame(of: remoteWindow(x: 300, y: -1_700, width: 400, height: 200)) == CGRect(x: 150, y: 1_867, width: 200, height: 100))
}

/// AppKit keeps windows on whole points, so at 2x a window of an odd place or size gets an
/// `NSWindow` a pixel larger, and the view puts the picture on its own pixels in it: not stretched
/// to fill, not half a pixel off, and with the mouse on the pixel it is over.
@MainActor
@Test(arguments: [
    remoteWindow(x: 200, y: 100, width: 800, height: 600, margins: windowsMargins),
    remoteWindow(x: 201, y: 101, width: 801, height: 601, margins: windowsMargins),
    remoteWindow(x: 200, y: 101, width: 803, height: 600),
    remoteWindow(x: 199, y: 100, width: 800, height: 601),
    remoteWindow(x: -3, y: -5, width: 641, height: 401, margins: windowsMargins),
])
func aRemoteAppWindowIsOnTheScreensPixelsAt200Percent(window: RDPRemoteAppWindow) throws {
    let area = CGRect(x: 0, y: 124, width: 1_728, height: 960)
    let screen = RDPRemoteAppScreen(frame: area, pixelsPerPoint: 2)
    let frame = screen.frame(of: window)
    let nsWindow = RetinaWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: true)
    nsWindow.isReleasedWhenClosed = false
    nsWindow.setFrame(frame, display: false)
    #expect(nsWindow.frame == frame)
    let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
    nsWindow.contentView = view
    defer { nsWindow.contentView = nil }
    let layout = RDPServerLayout(
        monitors: [],
        graphicsResetCount: 0,
        graphicsOutputRect: RDPFrameRect(left: 0, top: 0, right: 3_456, bottom: 1_920)
    )

    let viewport = try #require(RDPRemoteAppWindowViewport(window: window, layout: layout, view: view, screen: screen))

    let content = viewport.contentRect
    #expect(content.size == CGSize(width: CGFloat(window.size.width) / 2, height: CGFloat(window.size.height) / 2))
    #expect(frame.minX + content.minX == CGFloat(window.origin.x) / 2)
    #expect(frame.minY + content.maxY == area.maxY - CGFloat(window.origin.y) / 2)
    #expect(viewport.desktopContentRect.size == CGSize(width: 1_728, height: 960))
    // The middle of the pixel 30 right of and 40 below the window's corner.
    let point = CGPoint(x: content.minX + 15.25, y: content.maxY - 20.25)
    #expect(viewport.remotePoint(from: point) == RDPRemotePoint(x: UInt16(window.origin.x + 30), y: UInt16(window.origin.y + 40)))
    let corner = CGPoint(x: content.maxX - 0.25, y: content.minY + 0.25)
    #expect(viewport.remotePoint(from: corner) == RDPRemotePoint(
        x: UInt16(window.origin.x + Int32(window.size.width) - 1),
        y: UInt16(window.origin.y + Int32(window.size.height) - 1)
    ))
}

/// While the user resizes the `NSWindow` ahead of the server, the picture stays at its scale in the
/// top-left corner.
@MainActor
@Test func aRemoteAppWindowKeepsItsScaleInAWindowOfAnotherSize() throws {
    let screen = RDPRemoteAppScreen(frame: CGRect(x: 0, y: 0, width: 1_000, height: 800), pixelsPerPoint: 1)
    let layout = RDPServerLayout(
        monitors: [],
        graphicsResetCount: 0,
        graphicsOutputRect: RDPFrameRect(left: 0, top: 0, right: 1_000, bottom: 800)
    )
    let view = NSView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
    let viewport = try #require(RDPRemoteAppWindowViewport(
        window: remoteWindow(x: 100, y: 100, width: 300, height: 200, margins: .init(left: 7, top: 0, right: 7, bottom: 7)),
        layout: layout,
        view: view,
        screen: screen
    ))
    #expect(viewport.contentRect == CGRect(x: 7, y: 200, width: 300, height: 200))
}

/// A window moved on this Mac goes as far on the server and keeps its size, also one an odd number
/// of pixels large, whose `NSWindow` is larger. One resized by an edge keeps the opposite one.
@Test(arguments: [CGFloat(1), 2])
func aRemoteAppWindowGoesWhereItsWindowWasMovedTo(pixelsPerPoint: CGFloat) {
    let screen = RDPRemoteAppScreen(
        frame: CGRect(x: -1_440, y: 200, width: 1_440, height: 900),
        pixelsPerPoint: pixelsPerPoint,
        monitorOrigin: RDPRemoteAppPoint(x: -2_880, y: -100)
    )
    let scale = Int32(pixelsPerPoint)
    let window = remoteWindow(x: -2_001, y: 33, width: 641, height: 401, margins: windowsMargins)
    let frame = screen.frame(of: window)

    let same = screen.place(of: window, movedTo: frame)
    #expect(same.origin == window.origin)
    #expect(same.size == window.size)

    // 30 points right and 20 up.
    let moved = screen.place(of: window, movedTo: frame.offsetBy(dx: 30, dy: 20))
    #expect(moved.origin == RDPRemoteAppPoint(x: -2_001 + 30 * scale, y: 33 - 20 * scale))
    #expect(moved.size == window.size)
    var movedWindow = window
    movedWindow.origin = moved.origin
    #expect(screen.frame(of: movedWindow) == frame.offsetBy(dx: 30, dy: 20))

    // The left edge 10 points left, the bottom one 5 down.
    let resized = screen.place(
        of: window,
        movedTo: CGRect(x: frame.minX - 10, y: frame.minY - 5, width: frame.width + 10, height: frame.height + 5)
    )
    #expect(resized.origin == RDPRemoteAppPoint(x: -2_001 - 10 * scale, y: 33))
    #expect(resized.size == RDPRemoteAppSize(width: 641 + UInt32(10 * scale), height: 401 + UInt32(5 * scale)))
}

/// Screens of two scales, each its own monitor at its own scale in one layout, for the connection or
/// Display Control. A window dragged from the 2x screen to the 1x one is asked to be as many points
/// large there, and is on that screen's pixels.
@MainActor
@Test func aRemoteAppWindowMovesBetweenScreensOfTwoScales() throws {
    let layout = try RDPMonitorLayout(monitors: [
        .singlePrimary(width: 3_456, height: 2_234, desktopScaleFactor: 200, deviceScaleFactor: 180),
        RDPDisplayControlMonitorLayout(left: 3_456, width: 1_920, height: 1_080),
    ])
    let retina = RDPRemoteAppScreen(frame: CGRect(x: 0, y: 0, width: 1_728, height: 1_117), pixelsPerPoint: 2)
    let external = RDPRemoteAppScreen(
        frame: CGRect(x: 1_728, y: 37, width: 1_920, height: 1_080),
        pixelsPerPoint: 1,
        monitorOrigin: RDPRemoteAppPoint(x: layout.monitors[1].left, y: layout.monitors[1].top)
    )
    var window = remoteWindow(x: 200, y: 100, width: 800, height: 600)
    #expect(retina.frame(of: window) == CGRect(x: 100, y: 767, width: 400, height: 300))

    let dropped = CGRect(x: 1_900, y: 600, width: 400, height: 300)
    (window.origin, window.size) = external.place(of: window, movedTo: dropped)
    #expect(window.origin == RDPRemoteAppPoint(x: 3_456 + 172, y: 217))
    #expect(window.size == RDPRemoteAppSize(width: 400, height: 300))
    #expect(external.frame(of: window) == dropped)

    let view = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    let serverLayout = RDPServerLayout(
        monitors: [
            RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 3_456, bottom: 2_234), isPrimary: true),
            RDPRemoteMonitor(rect: RDPFrameRect(left: 3_456, top: 0, right: 5_376, bottom: 1_080), isPrimary: false, index: 1),
        ],
        graphicsResetCount: 0,
        graphicsOutputRect: RDPFrameRect(left: 0, top: 0, right: 5_376, bottom: 2_234)
    )
    let viewport = try #require(RDPRemoteAppWindowViewport(window: window, layout: serverLayout, view: view, screen: external))
    #expect(viewport.contentRect == view.bounds)
    #expect(viewport.remotePoint(from: CGPoint(x: 10.5, y: 279.5)) == RDPRemotePoint(x: 3_628 + 10, y: 217 + 20))
}

/// A session left at 200 % on a 1x screen: the window is as large as on the 2x one, and each point
/// is two of its pixels.
@MainActor
@Test func aRemoteAppWindowKeepsItsSizeOnAScreenOfAnotherScale() throws {
    let external = RDPRemoteAppScreen(frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080), pixelsPerPoint: 2)
    let window = remoteWindow(x: 200, y: 100, width: 800, height: 600)
    #expect(external.frame(of: window) == CGRect(x: 100, y: 730, width: 400, height: 300))

    let view = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    let layout = RDPServerLayout(
        monitors: [],
        graphicsResetCount: 0,
        graphicsOutputRect: RDPFrameRect(left: 0, top: 0, right: 3_840, bottom: 2_160)
    )
    let viewport = try #require(RDPRemoteAppWindowViewport(window: window, layout: layout, view: view, screen: external))
    #expect(viewport.contentRect == view.bounds)
    #expect(viewport.remotePoint(from: CGPoint(x: 10, y: 290)) == RDPRemotePoint(x: 220, y: 120))
}

/// At a scale such as 150 % dividing leaves an edge a hair past the point it is on, which must not
/// make the `NSWindow` a point larger: from 28 to 134.67 points down, on 107 of them.
@Test func aRemoteAppWindowsFrameIsNoLargerForRounding() {
    let screen = RDPRemoteAppScreen(frame: CGRect(x: 0, y: 0, width: 1_000, height: 500), pixelsPerPoint: 1.5)
    #expect(screen.frame(of: remoteWindow(x: 42, y: 42, width: 160, height: 160)) == CGRect(x: 28, y: 365, width: 107, height: 107))
}

@Test func aRemoteAppScreenTakesAnyNumber() {
    let window = remoteWindow(x: 100, y: 50, width: 200, height: 100)
    for scale in [CGFloat(0), -2, .nan, .infinity] {
        let screen = RDPRemoteAppScreen(frame: CGRect(x: 0, y: 0, width: 1_000, height: 500), pixelsPerPoint: scale)
        #expect(screen.frame(of: window) == CGRect(x: 100, y: 350, width: 200, height: 100))
    }
    let screen = RDPRemoteAppScreen(frame: CGRect(x: 0, y: 0, width: 1_000, height: 500), pixelsPerPoint: 1.4)
    #expect(screen.frame(of: remoteWindow(x: 140, y: 70, width: 280, height: 140)) == CGRect(x: 100, y: 350, width: 200, height: 100))
    let far = screen.place(of: window, movedTo: CGRect(x: 1e30, y: -1e30, width: 0, height: 0))
    #expect(far.origin.x == .max && far.origin.y == .max)
    #expect(far.size == window.size)
    // Smaller than its margins.
    let small = screen.place(of: remoteWindow(x: 100, y: 50, width: 20, height: 5, margins: windowsMargins), movedTo: .zero)
    #expect(small.size == RDPRemoteAppSize(width: 0, height: 0))
    let none = screen.place(of: window, movedTo: CGRect(x: CGFloat.nan, y: 0, width: .nan, height: .nan))
    #expect(none.origin.x == window.origin.x)
}

/// A window on a 2x screen, whatever this Mac has.
private final class RetinaWindow: NSWindow {
    override var backingScaleFactor: CGFloat {
        2
    }
}
#endif
