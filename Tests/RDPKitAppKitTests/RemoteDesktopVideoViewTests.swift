#if os(macOS)
import AppKit
import AVFoundation
import RDPKit
@testable import RDPKitAppKit
import Testing

/// On macOS 15 and later frames go to the display layer's `sampleBufferRenderer`, before and
/// after the display is cleared.
@MainActor
@Test func framesRenderThroughTheDisplayLayersSampleBufferRenderer() throws {
    guard #available(macOS 15, *) else {
        return
    }
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
    let renderer = view.displayLayer.sampleBufferRenderer
    var imageBuffer: CVPixelBuffer?
    #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &imageBuffer) == kCVReturnSuccess)
    let presentation = try RDPDecodedFramePresentation(
        frame: graphicsFrame(width: 16, height: 16),
        imageBuffer: #require(imageBuffer)
    )
    #expect(renderer.status == .unknown)

    view.present(presentation, id: 1)
    #expect(renderer.status == .rendering)
    view.clear()
    view.present(presentation, id: 2)
    #expect(renderer.status == .rendering)
    #expect(renderer.error == nil)
}

@Test
func unchangedHealthyDisplayEnqueuesWithoutFlushing() {
    let disposition = rdpSampleBufferDisplayDisposition(
        displayFormatWillChange: false,
        rendererFailed: false,
        requiresFlushToResume: false
    )

    #expect(disposition == .enqueue)
}

@Test(arguments: [
    (true, false, false),
    (false, true, false),
    (false, false, true),
])
func displayResetConditionsFlushBeforeEnqueue(
    displayFormatWillChange: Bool,
    rendererFailed: Bool,
    requiresFlushToResume: Bool
) {
    let disposition = rdpSampleBufferDisplayDisposition(
        displayFormatWillChange: displayFormatWillChange,
        rendererFailed: rendererFailed,
        requiresFlushToResume: requiresFlushToResume
    )

    #expect(disposition == .flushAndEnqueue)
}

@Test func aFailedLayerShowsTheLastFrameAgainOnce() {
    #expect(rdpShouldResendLastPresentation(
        hasLastPresentation: true,
        didResendLastPresentation: false,
        rendererFailed: true,
        requiresFlushToResume: false
    ))
    #expect(rdpShouldResendLastPresentation(
        hasLastPresentation: true,
        didResendLastPresentation: false,
        rendererFailed: false,
        requiresFlushToResume: true
    ))
    #expect(!rdpShouldResendLastPresentation(
        hasLastPresentation: true,
        didResendLastPresentation: true,
        rendererFailed: true,
        requiresFlushToResume: false
    ))
    #expect(!rdpShouldResendLastPresentation(
        hasLastPresentation: false,
        didResendLastPresentation: false,
        rendererFailed: true,
        requiresFlushToResume: true
    ))
    #expect(!rdpShouldResendLastPresentation(
        hasLastPresentation: true,
        didResendLastPresentation: false,
        rendererFailed: false,
        requiresFlushToResume: false
    ))
}

// An idle desktop leaves the display link paused; a frame that arrives runs it for one refresh.
@MainActor
@Test func thePresentationClockRunsOnlyWhileAFrameWaits() {
    _ = NSApplication.shared
    let window = NSWindow(
        contentRect: CGRect(x: 0, y: 0, width: 200, height: 200),
        styleMask: [.titled],
        backing: .buffered,
        defer: true
    )
    let clock = RDPFramePresentationClock()
    var refreshCount = 0
    clock.onFrame = { _ in refreshCount += 1 }
    func configure(isEnabled: Bool) {
        clock.isEnabled = isEnabled
    }
    defer {
        window.contentView = nil
    }

    configure(isEnabled: true)
    #expect(!clock.requestFrame())

    window.contentView = clock
    configure(isEnabled: false)
    #expect(!clock.requestFrame())
    #expect(!clock.isDisplayLinkRunning)

    configure(isEnabled: true)
    #expect(!clock.isDisplayLinkRunning)
    #expect(clock.requestFrame())
    #expect(clock.isDisplayLinkRunning)
    configure(isEnabled: true)
    #expect(clock.isDisplayLinkRunning)

    clock.displayLinkFired(window.displayLink(target: clock, selector: #selector(clock.displayLinkFired(_:))))
    #expect(refreshCount == 1)
    #expect(!clock.isDisplayLinkRunning)

    #expect(clock.requestFrame())
    #expect(clock.isDisplayLinkRunning)
    configure(isEnabled: false)
    #expect(!clock.isDisplayLinkRunning)
    configure(isEnabled: true)
    #expect(!clock.isDisplayLinkRunning)
}


/// Without a layout the video fills the view, letterboxed by the layer; a layout places the
/// layer and clips it, in the view's coordinates, and nil fills the view again. The display
/// layer stays in its container throughout, as moving it could drop the image it shows.
@MainActor
@Test func aVideoLayoutPlacesAndClipsTheVideo() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    view.layout()
    let displayLayer = view.displayLayer
    let container = try #require(displayLayer.superlayer)
    #expect(container.superlayer === view.layer)
    #expect(container.frame == CGRect(x: 0, y: 0, width: 200, height: 100))
    #expect(displayLayer.frame == CGRect(x: 0, y: 0, width: 200, height: 100))
    #expect(container.masksToBounds == false)

    view.videoLayout = RDPRemoteDesktopVideoLayout(
        videoFrame: CGRect(x: -100, y: 0, width: 400, height: 100),
        clipRect: CGRect(x: 20, y: 10, width: 160, height: 80)
    )
    #expect(container.frame == CGRect(x: 20, y: 10, width: 160, height: 80))
    #expect(container.masksToBounds)
    #expect(displayLayer.frame == CGRect(x: -120, y: -10, width: 400, height: 100))
    #expect(displayLayer.superlayer === container)

    view.videoLayout = RDPRemoteDesktopVideoLayout(videoFrame: CGRect(x: 10, y: 0, width: 180, height: 100))
    #expect(container.frame == CGRect(x: 0, y: 0, width: 200, height: 100))
    #expect(container.masksToBounds == false)
    #expect(displayLayer.frame == CGRect(x: 10, y: 0, width: 180, height: 100))

    view.videoLayout = nil
    #expect(displayLayer.frame == CGRect(x: 0, y: 0, width: 200, height: 100))
    #expect(displayLayer.superlayer === container)
    #expect(container.superlayer === view.layer)
}

/// Only the visible rects of a layout show: one as a scissor, several through a mask, and none
/// show nothing.
@MainActor
@Test func aVideoLayoutShowsOnlyItsVisibleRects() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let container = try #require(view.displayLayer.superlayer)
    let videoFrame = CGRect(x: 0, y: 0, width: 200, height: 100)

    view.videoLayout = RDPRemoteDesktopVideoLayout(videoFrame: videoFrame, visibleRects: [CGRect(x: 20, y: 0, width: 180, height: 90)])
    #expect(container.frame == CGRect(x: 20, y: 0, width: 180, height: 90))
    #expect(container.masksToBounds)
    #expect(container.mask == nil)
    #expect(view.displayLayer.frame == CGRect(x: -20, y: 0, width: 200, height: 100))

    view.videoLayout = RDPRemoteDesktopVideoLayout(
        videoFrame: videoFrame,
        clipRect: CGRect(x: 10, y: 10, width: 100, height: 50),
        visibleRects: [CGRect(x: 0, y: 0, width: 50, height: 100), CGRect(x: 80, y: 20, width: 100, height: 20)]
    )
    let mask = try #require(container.mask as? CAShapeLayer)
    let path = try #require(mask.path)
    #expect(container.frame == CGRect(x: 10, y: 10, width: 100, height: 50))
    func isShown(_ point: CGPoint) -> Bool {
        container.frame.contains(point) && path.contains(mask.convert(point, from: view.layer))
    }
    #expect(isShown(CGPoint(x: 20, y: 40)))
    #expect(isShown(CGPoint(x: 90, y: 30)))
    #expect(!isShown(CGPoint(x: 5, y: 40)))
    #expect(!isShown(CGPoint(x: 60, y: 30)))
    #expect(!isShown(CGPoint(x: 90, y: 50)))

    view.videoLayout = RDPRemoteDesktopVideoLayout(videoFrame: videoFrame, visibleRects: [])
    #expect(container.frame.isEmpty)
    #expect(container.masksToBounds)
    #expect(container.mask == nil)

    view.videoLayout = nil
    #expect(container.frame == videoFrame)
    #expect(container.masksToBounds == false)
}

@MainActor
private func viewport(windowX: Int32, height: UInt32, in view: NSView) -> RDPRemoteAppWindowViewport {
    var window = RDPRemoteAppWindow(id: 7)
    window.origin = RDPRemoteAppPoint(x: windowX, y: 30)
    window.size = RDPRemoteAppSize(width: 200, height: height)
    window.visibleRegion = [RDPRemoteAppRect(left: 0, top: 0, right: 200, bottom: 40)]
    return RDPRemoteAppWindowViewport(
        window: window,
        desktopSize: CGSize(width: 640, height: 480),
        bounds: view.bounds,
        coordinateOrigin: .bottomLeft,
        backingScaleFactor: 1
    )
}

/// Where a view shows the pixel at `x`, `y` of the picture it shows, in the view's coordinates, and
/// whether its clips let that show.
@MainActor
private func shownPixel(_ x: CGFloat, _ y: CGFloat, of size: CGSize, in view: RDPRemoteDesktopVideoView) throws -> (point: CGPoint, isShown: Bool) {
    let container = try #require(view.displayLayer.superlayer)
    let video = view.displayLayer.frame
    if container.frame.isEmpty, container.masksToBounds {
        return (.zero, false)
    }
    // The layer aspect-fits the picture, so the two must have one shape for this to hold.
    #expect(abs(video.width * size.height - video.height * size.width) < 0.001 * size.width * size.height)
    // The middle of the pixel, counted from the picture's top.
    let inContainer = CGPoint(
        x: video.minX + (x + 0.5) / size.width * video.width,
        y: video.maxY - (y + 0.5) / size.height * video.height
    )
    let point = CGPoint(x: container.frame.minX + inContainer.x, y: container.frame.minY + inContainer.y)
    let isInMask = try (container.mask as? CAShapeLayer).map { mask in
        try #require(mask.path).contains(mask.convert(point, from: view.layer))
    } ?? true
    return (point, isInMask && (container.masksToBounds == false || container.frame.contains(point)))
}

/// A window without pictures of its own shows as its part of the desktop's: the whole picture lies
/// where it puts that part in the window's place, and all else of it is clipped off.
@MainActor
@Test func theVideoViewCutsARemoteAppWindowOutOfTheDesktop() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    view.showRemoteAppWindow(viewport(windowX: -20, height: 100, in: view), isEnhanced: false)
    try view.present(presentation(width: 640, height: 480), id: 1)
    let desktop = CGSize(width: 640, height: 480)

    #expect(view.drawsBackground == false)
    #expect(view.remoteAppWindowID == nil)
    #expect(view.sourceRect == nil)
    // The desktop's first column is the window's 21st, and its row 30 the window's first.
    let first = try shownPixel(0, 30, of: desktop, in: view)
    #expect(first.point == CGPoint(x: 20.5, y: 99.5))
    #expect(first.isShown)
    // Only 40 rows of the window are visible.
    #expect(try shownPixel(179, 69, of: desktop, in: view).isShown)
    #expect(try shownPixel(179, 70, of: desktop, in: view).isShown == false)
    #expect(try shownPixel(180, 50, of: desktop, in: view).isShown == false)
    #expect(try shownPixel(0, 29, of: desktop, in: view).isShown == false)

    // Off the desktop, nothing of its picture shows.
    view.showRemoteAppWindow(viewport(windowX: 640, height: 100, in: view), isEnhanced: false)
    #expect(try shownPixel(639, 50, of: desktop, in: view).isShown == false)
    #expect(view.displayLayer.superlayer?.frame.isEmpty == true)
}

/// Every view of a session can be handed the same picture, whose clean aperture is one for all of
/// them: macOS keeps it with the pixels, so a view that cropped the picture there would crop the
/// others' too (seen on screen, 2026-12-22).
@MainActor
@Test func viewsShowTheirOwnPartsOfOnePicture() throws {
    let desktop = CGSize(width: 640, height: 480)
    let picture = try presentation(width: 640, height: 480)
    let left = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    let right = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
    let window = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    left.sourceRect = RDPFrameRect(left: 0, top: 0, right: 320, bottom: 480)
    right.sourceRect = RDPFrameRect(left: 320, top: 0, right: 640, bottom: 480)
    window.showRemoteAppWindow(viewport(windowX: 100, height: 100, in: window), isEnhanced: false)
    for (id, view) in [left, right, window, left].enumerated() {
        view.present(picture, id: id)
        #expect(CVBufferCopyAttachment(picture.imageBuffer, kCVImageBufferCleanApertureKey, nil) == nil)
    }

    #expect(try shownPixel(0, 0, of: desktop, in: left).point == CGPoint(x: 0.5, y: 479.5))
    #expect(try shownPixel(319, 479, of: desktop, in: left).isShown)
    #expect(try shownPixel(320, 0, of: desktop, in: left).isShown == false)
    #expect(try shownPixel(320, 0, of: desktop, in: right).point == CGPoint(x: 0.5, y: 479.5))
    #expect(try shownPixel(639, 479, of: desktop, in: right).isShown)
    #expect(try shownPixel(319, 0, of: desktop, in: right).isShown == false)
    #expect(try shownPixel(100, 30, of: desktop, in: window).point == CGPoint(x: 0.5, y: 99.5))
}

/// The desktop can grow, and a window move onto its new part, before a picture of the new desktop
/// comes: the old one keeps its scale and shows what it has of the window.
@MainActor
@Test func aPictureFromBeforeTheDesktopGrewStaysInPlace() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let old = CGSize(width: 320, height: 240)
    try view.present(presentation(width: 320, height: 240), id: 1)

    view.showRemoteAppWindow(viewport(windowX: 260, height: 100, in: view), isEnhanced: false)
    let shown = try shownPixel(260, 30, of: old, in: view)
    #expect(shown.point == CGPoint(x: 0.5, y: 99.5))
    #expect(shown.isShown)

    view.showRemoteAppWindow(viewport(windowX: 400, height: 100, in: view), isEnhanced: false)
    for (x, y) in [(0, 0), (319, 0), (160, 120), (319, 239)] {
        #expect(try shownPixel(CGFloat(x), CGFloat(y), of: old, in: view).isShown == false)
    }

    // Once it comes, the new one is in place without a new viewport.
    try view.present(presentation(width: 640, height: 480), id: 2)
    let new = try shownPixel(400, 30, of: CGSize(width: 640, height: 480), in: view)
    #expect(new.point == CGPoint(x: 0.5, y: 99.5))
    #expect(new.isShown)
}

/// A window's own picture shows whole, whatever covers the window on the server or lies off its
/// desktop. A window of an odd height leaves half a pixel at the top and the bottom of a view of
/// whole points on a 2x screen, where the picture would blur.
@MainActor
@Test func theVideoViewShowsARemoteAppWindowsOwnPictureOnWholePixels() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    view.showRemoteAppWindow(viewport(windowX: -20, height: 99, in: view), isEnhanced: true)
    try view.present(presentation(width: 200, height: 99, windowID: 7), id: 1)
    let size = CGSize(width: 200, height: 99)

    #expect(view.drawsBackground == false)
    #expect(view.remoteAppWindowID == 7)
    #expect(view.sourceRect == nil)
    #expect(try shownPixel(0, 0, of: size, in: view).point == CGPoint(x: 0.5, y: 99.5))
    #expect(try shownPixel(0, 0, of: size, in: view).isShown)
    #expect(try shownPixel(199, 98, of: size, in: view).point == CGPoint(x: 199.5, y: 1.5))
    #expect(try shownPixel(199, 98, of: size, in: view).isShown)
}

/// While a window is resized its order comes before its new picture: the old one keeps its scale
/// and top-left corner rather than stretching or moving, and nothing of it shows past the window.
@MainActor
@Test func aWindowsPictureFromBeforeAResizeStaysInPlace() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let old = CGSize(width: 160, height: 120)
    view.showRemoteAppWindow(viewport(windowX: 0, height: 100, in: view), isEnhanced: true)
    try view.present(presentation(width: 160, height: 120, windowID: 7), id: 1)

    #expect(try shownPixel(0, 0, of: old, in: view).point == CGPoint(x: 0.5, y: 99.5))
    #expect(try shownPixel(159, 99, of: old, in: view).point == CGPoint(x: 159.5, y: 0.5))
    #expect(try shownPixel(159, 99, of: old, in: view).isShown)
    #expect(try shownPixel(159, 100, of: old, in: view).isShown == false)
}

/// The surface of a window is larger than the window, and stays as the window grows in it. The view
/// clips its picture: a clean aperture would stay with a surface the decoder uses again, and show the
/// larger window's picture cut and stretched (seen on screen, 2026-12-22).
@MainActor
@Test func aWindowsPictureIsClippedFromItsSurface() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let surface = CGSize(width: 256, height: 128)
    let picture = try presentation(width: 256, height: 128, windowID: 7)
    for (id, height) in [90, 100].enumerated() {
        view.showRemoteAppWindow(viewport(windowX: 0, height: UInt32(height), in: view), isEnhanced: true)
        var shown = picture
        shown.frame = graphicsFrame(width: 200, height: UInt16(height))
        shown.frame.windowMapping = RDPGraphicsWindowMapping(windowID: 7, width: 200, height: UInt16(height), surfaceWidth: 256, surfaceHeight: 128)
        view.present(shown, id: id)

        #expect(CVBufferCopyAttachment(picture.imageBuffer, kCVImageBufferCleanApertureKey, nil) == nil)
        let top = 50 + CGFloat(height) / 2
        #expect(try shownPixel(0, 0, of: surface, in: view).point == CGPoint(x: 0.5, y: top - 0.5))
        let last = try shownPixel(199, CGFloat(height - 1), of: surface, in: view)
        #expect(last.point == CGPoint(x: 199.5, y: top - CGFloat(height) + 0.5))
        #expect(last.isShown)
        #expect(try shownPixel(200, 0, of: surface, in: view).isShown == false)
        #expect(try shownPixel(0, CGFloat(height), of: surface, in: view).isShown == false)
    }

    // The picture from before the window grew keeps its padding hidden too.
    view.showRemoteAppWindow(viewport(windowX: 0, height: 100, in: view), isEnhanced: true)
    var old = picture
    old.frame = graphicsFrame(width: 160, height: 80)
    old.frame.windowMapping = RDPGraphicsWindowMapping(windowID: 7, width: 160, height: 80, surfaceWidth: 256, surfaceHeight: 128)
    view.present(old, id: 2)
    #expect(try shownPixel(0, 0, of: surface, in: view).point == CGPoint(x: 0.5, y: 99.5))
    #expect(try shownPixel(159, 79, of: surface, in: view).isShown)
    #expect(try shownPixel(160, 0, of: surface, in: view).isShown == false)
    #expect(try shownPixel(0, 80, of: surface, in: view).isShown == false)

    // The desktop's padding is cropped off as before.
    let desktop = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    var shown = picture
    shown.frame = graphicsFrame(width: 200, height: 100)
    desktop.present(shown, id: 1)
    #expect(CVBufferCopyAttachment(picture.imageBuffer, kCVImageBufferCleanApertureKey, nil) != nil)
    #expect(desktop.displayLayer.frame == desktop.bounds)
}

/// What Windows 11 sends as black outside a window's corners is clipped off by the layer around the
/// video, without a mask. A picture with transparency is left as it is.
@MainActor
@Test func aWindowsBlackCornersAreClippedOff() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let container = try #require(view.displayLayer.superlayer)
    view.showRemoteAppWindow(viewport(windowX: 0, height: 100, in: view), isEnhanced: true, cornerRadius: 8)
    try view.present(presentation(width: 200, height: 100, windowID: 7), id: 1)
    #expect(container.frame == view.bounds)
    #expect(container.cornerRadius == 8)
    #expect(container.masksToBounds)
    #expect(container.mask == nil)
    // The window's outline for its shadow, whether or not the video is on the screen yet.
    #expect(container.backgroundColor != nil)

    // The corners of a picture from before the window grew are the picture's.
    try view.present(presentation(width: 160, height: 80, windowID: 7), id: 2)
    #expect(container.frame == CGRect(x: 0, y: 20, width: 160, height: 80))
    #expect(container.cornerRadius == 8)

    var clear = try presentation(width: 200, height: 100, windowID: 7)
    clear.frame.windowMapping?.hasAlpha = true
    view.present(clear, id: 3)
    #expect(container.frame == view.bounds)
    #expect(container.cornerRadius == 0)
    #expect(container.backgroundColor == nil)

    // Maximized.
    try view.present(presentation(width: 200, height: 100, windowID: 7), id: 4)
    #expect(container.cornerRadius == 8)
    view.showRemoteAppWindow(viewport(windowX: 0, height: 100, in: view), isEnhanced: true)
    #expect(container.cornerRadius == 0)
    #expect(container.backgroundColor != nil)

    // Lower than two corners.
    view.showRemoteAppWindow(viewport(windowX: 0, height: 10, in: view), isEnhanced: true, cornerRadius: 8)
    try view.present(presentation(width: 200, height: 10, windowID: 7), id: 5)
    #expect(container.cornerRadius == 5)

    // A part of the desktop's picture.
    view.showRemoteAppWindow(viewport(windowX: 0, height: 100, in: view), isEnhanced: false, cornerRadius: 8)
    try view.present(presentation(width: 640, height: 480), id: 6)
    #expect(container.cornerRadius == 0)

    // The desktop itself.
    view.videoLayout = nil
    #expect(container.backgroundColor == nil)
}

/// Black behind the desktop, and nothing behind a window whose shadow the Mac's desktop shows
/// through.
@MainActor
@Test func theVideoViewsBackgroundCanBeClear() {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    #expect(view.layer?.backgroundColor == NSColor.black.cgColor)
    #expect(view.displayLayer.backgroundColor == NSColor.black.cgColor)

    view.drawsBackground = false
    #expect(view.layer?.backgroundColor == nil)
    #expect(view.displayLayer.backgroundColor == nil)
    #expect(view.displayLayer.isOpaque == false)

    view.drawsBackground = true
    #expect(view.layer?.backgroundColor == NSColor.black.cgColor)
    #expect(view.displayLayer.backgroundColor == NSColor.black.cgColor)
}

/// A viewport's layout without a source rect is a layer the size of the view, moved as the
/// content rect moves onto a whole pixel, so the frame letterboxes in it right where the
/// content rect is; with a source rect it is the content rect.
@Test func aViewportsLayoutShowsTheDesktopOnAWholePixel() {
    // 1280x720 fits 1001x700 at 563.0625 high, 68.46875 up, which a 2x screen puts at 68.5.
    var viewport = RDPRemoteDisplayViewport(
        remotePixelSize: CGSize(width: 1280, height: 720),
        bounds: CGRect(x: 0, y: 0, width: 1001, height: 700),
        coordinateOrigin: .bottomLeft,
        backingScaleFactor: 2
    )
    #expect(viewport.contentRect.minY == 68.5)

    let whole = RDPRemoteDesktopVideoLayout(viewport: viewport)
    #expect(whole.clipRect == nil)
    #expect(whole.videoFrame == CGRect(x: 0, y: 0.03125, width: 1001, height: 700))
    let letterboxed = RDPRemoteDisplayViewport(
        remotePixelSize: viewport.remotePixelSize,
        bounds: whole.videoFrame,
        coordinateOrigin: .bottomLeft
    ).contentRect
    #expect(letterboxed == viewport.contentRect)

    viewport.sourceRect = CGRect(x: 0, y: 0, width: 640, height: 720)
    #expect(RDPRemoteDesktopVideoLayout(viewport: viewport) == RDPRemoteDesktopVideoLayout(videoFrame: viewport.contentRect))
}

/// Moving to a display of another scale changes the video's scale without animating it, once
/// the layers are on screen: layers not yet committed never animate.
@MainActor
@Test func aScaleChangeDoesNotAnimateTheVideo() {
    let window = ScaledWindow()
    window.scale = 2
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    window.contentView = view
    defer { window.contentView = nil }
    #expect(view.displayLayer.contentsScale == 2)
    CATransaction.flush()

    window.scale = 1
    view.viewDidChangeBackingProperties()
    #expect(view.displayLayer.contentsScale == 1)
    #expect(view.displayLayer.animationKeys() == nil)
}

/// `onFrame` can ask for the next refresh, and the display link keeps running for it.
@MainActor
@Test func onFrameCanRequestTheNextFrame() {
    let window = ScaledWindow()
    let clock = RDPFramePresentationClock()
    window.contentView = clock
    defer {
        clock.onFrame = nil
        window.contentView = nil
    }
    clock.isEnabled = true
    var refreshCount = 0
    clock.onFrame = { _ in
        refreshCount += 1
        if refreshCount == 1 {
            #expect(clock.requestFrame())
        }
    }
    let displayLink = window.displayLink(target: clock, selector: #selector(clock.displayLinkFired(_:)))

    #expect(clock.requestFrame())
    clock.displayLinkFired(displayLink)
    #expect(refreshCount == 1)
    #expect(clock.isDisplayLinkRunning)
    clock.displayLinkFired(displayLink)
    #expect(refreshCount == 2)
    #expect(!clock.isDisplayLinkRunning)
}

/// A window whose backing scale a test sets.
private final class ScaledWindow: NSWindow {
    var scale: CGFloat?

    convenience init() {
        self.init(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
    }

    override var backingScaleFactor: CGFloat {
        scale ?? super.backingScaleFactor
    }
}

/// A new source rect moves the picture shown, since an idle desktop sends no frame to show it with
/// and the layer shows the same picture handed to it again as before (seen on screen, 2026-12-22).
/// Only the part inside the picture shows, fitted into the view, and none of one without any of it.
@MainActor
@Test func aNewSourceRectMovesThePictureShown() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
    let size = CGSize(width: 32, height: 16)
    try view.present(presentation(width: 32), id: 1)
    #expect(view.displayLayer.frame == view.bounds)

    let left = RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16)
    view.sourceRect = left
    #expect(view.sourceRect == left)
    #expect(try shownPixel(0, 0, of: size, in: view).point == CGPoint(x: 2, y: 62))
    #expect(try shownPixel(15, 15, of: size, in: view).isShown)
    #expect(try shownPixel(16, 0, of: size, in: view).isShown == false)

    view.sourceRect = RDPFrameRect(left: 24, top: 8, right: 100, bottom: 100)
    #expect(try shownPixel(24, 8, of: size, in: view).point == CGPoint(x: 4, y: 60))
    #expect(try shownPixel(24, 8, of: size, in: view).isShown)
    #expect(try shownPixel(23, 8, of: size, in: view).isShown == false)

    view.sourceRect = RDPFrameRect(left: 32, top: 0, right: 64, bottom: 16)
    for x in [0, 16, 31] {
        #expect(try shownPixel(CGFloat(x), 8, of: size, in: view).isShown == false)
    }

    view.sourceRect = nil
    #expect(view.displayLayer.frame == view.bounds)
    #expect(view.displayLayer.superlayer?.masksToBounds == false)

    // The part goes into the layout's frame, within its clip.
    view.sourceRect = left
    view.videoLayout = RDPRemoteDesktopVideoLayout(
        videoFrame: CGRect(x: 32, y: 0, width: 32, height: 32),
        clipRect: CGRect(x: 32, y: 16, width: 32, height: 16)
    )
    #expect(try shownPixel(0, 0, of: size, in: view).point == CGPoint(x: 33, y: 31))
    #expect(try shownPixel(0, 7, of: size, in: view).isShown)
    #expect(try shownPixel(0, 8, of: size, in: view).isShown == false)
    #expect(try shownPixel(16, 0, of: size, in: view).isShown == false)
}

/// A frame that arrives while one waits replaces it, which counts as a skipped presentation.
@MainActor
@Test func thePresentationBufferHoldsTheLatestFrame() throws {
    var imageBuffer: CVPixelBuffer?
    #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &imageBuffer) == kCVReturnSuccess)
    let first = try RDPDecodedFramePresentation(frame: graphicsFrame(width: 16, height: 16), imageBuffer: #require(imageBuffer))
    let second = try RDPDecodedFramePresentation(frame: graphicsFrame(width: 16, height: 8), imageBuffer: #require(imageBuffer))
    let buffer = RDPFramePresentationBuffer()

    #expect(buffer.takePendingPresentation() == nil)
    #expect(buffer.replacePendingPresentation(first) == false)
    #expect(buffer.replacePendingPresentation(second))
    #expect(buffer.takePendingPresentation()?.frame.destinationRect.bottom == 8)
    #expect(buffer.takePendingPresentation() == nil)
    #expect(buffer.replacePendingPresentation(first) == false)
    buffer.clear()
    #expect(buffer.takePendingPresentation() == nil)
}

/// A presentation of a `width` pixel wide frame, so tests tell frames apart by width, of the
/// desktop or of a RemoteApp window's own picture.
private func presentation(width: UInt16, height: UInt16 = 16, windowID: UInt64? = nil) throws -> RDPDecodedFramePresentation {
    var imageBuffer: CVPixelBuffer?
    #expect(CVPixelBufferCreate(kCFAllocatorDefault, Int(width), Int(height), kCVPixelFormatType_32BGRA, nil, &imageBuffer) == kCVReturnSuccess)
    var frame = graphicsFrame(width: width, height: height)
    frame.windowMapping = windowID.map { RDPGraphicsWindowMapping(windowID: $0, width: width, height: height) }
    return try RDPDecodedFramePresentation(frame: frame, imageBuffer: #require(imageBuffer))
}

/// A view shows the desktop's pictures, or one window's, whatever else it is handed.
@MainActor
@Test func aViewShowsOneWindowsPictures() throws {
    let view = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
    let desktop = try presentation(width: 16)
    let window = try presentation(width: 24, windowID: 7)
    let other = try presentation(width: 32, windowID: 8)
    let beyond32Bits = try presentation(width: 40, windowID: 1 << 32 | 7)
    /// The width of the picture shown: the one that needs no new display format.
    func shownWidth() -> UInt16? {
        [desktop, window, other, beyond32Bits].first { !view.sampleBufferFactory.willChangeDisplayFormat(for: $0) }?.frame.width
    }

    view.present(window, id: 1)
    #expect(shownWidth() == nil)
    view.present(desktop, id: 2)
    #expect(shownWidth() == 16)

    view.remoteAppWindowID = 7
    #expect(shownWidth() == nil)
    for (id, presentation) in [desktop, other, beyond32Bits].enumerated() {
        view.present(presentation, id: 3 + id)
        #expect(shownWidth() == nil)
    }
    view.present(window, id: 6)
    #expect(shownWidth() == 24)
    view.present(desktop, id: 7)
    #expect(shownWidth() == 24)
}

/// Each window's presenter can be handed every frame: it neither shows nor paces the others', nor
/// has them replace its own that waits.
@MainActor
@Test func aPresenterIgnoresTheFramesOfOtherWindows() throws {
    let window = ScaledWindow()
    let videoView = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let presenter = RDPFramePresenter(videoView: videoView)
    window.contentView = videoView
    videoView.addSubview(presenter.clockView)
    defer { window.contentView = nil }
    videoView.remoteAppWindowID = 7
    var shown: [UInt16] = []
    presenter.onShow = { shown.append($0.frame.width) }

    #expect(try presenter.present(presentation(width: 16)) == .ignored)
    #expect(try presenter.present(presentation(width: 24, windowID: 7)) == .shown)
    #expect(try presenter.present(presentation(width: 32, windowID: 7)) == .waiting)
    #expect(try presenter.present(presentation(width: 40, windowID: 8)) == .ignored)
    #expect(try presenter.present(presentation(width: 48)) == .ignored)
    #expect(presenter.flush())
    #expect(shown == [24, 32])

    // A frame that waited while the view was given another window is not shown there.
    #expect(try presenter.present(presentation(width: 56, windowID: 7)) == .waiting)
    videoView.remoteAppWindowID = 8
    presenter.flush()
    #expect(shown == [24, 32])
}

/// The first frame shows at once; later ones wait for the next refresh, which shows the last
/// to come, and publishes the display link's interval. A frame that came while one waited
/// replaced it.
@MainActor
@Test func aPresenterShowsTheFirstFrameAtOnceAndPacesTheRest() throws {
    let window = ScaledWindow()
    let videoView = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let presenter = RDPFramePresenter(videoView: videoView)
    window.contentView = videoView
    videoView.addSubview(presenter.clockView)
    defer { window.contentView = nil }
    var shown: [UInt16] = []
    presenter.onShow = { shown.append($0.frame.width) }
    var timings: [RDPFramePacingState] = []
    presenter.onTimingChange = { timings.append($0) }

    #expect(try presenter.present(presentation(width: 16)) == .shown)
    #expect(shown == [16])
    #expect(try presenter.present(presentation(width: 24)) == .waiting)
    #expect(try presenter.present(presentation(width: 32)) == .replaced)
    #expect(shown == [16])
    #expect(presenter.clockView.isDisplayLinkRunning)

    let displayLink = window.displayLink(target: presenter.clockView, selector: #selector(RDPFramePresentationClock.displayLinkFired(_:)))
    presenter.clockView.displayLinkFired(displayLink)
    #expect(shown == [16, 32])
    #expect(timings.last?.displayLinkDuration == presenter.timing.displayLinkDuration)
    #expect(timings.last == presenter.timing)
    #expect(presenter.flush() == false)
}

/// Turning pacing off shows the frame waiting, and the ones after it at once; `flush()` shows
/// the frame waiting; `clear()` drops it, and the next frame is a first one again.
@MainActor
@Test func aPresenterFlushesAndClears() throws {
    let window = ScaledWindow()
    let videoView = RDPRemoteDesktopVideoView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
    let presenter = RDPFramePresenter(videoView: videoView)
    window.contentView = videoView
    videoView.addSubview(presenter.clockView)
    defer { window.contentView = nil }
    var shown: [UInt16] = []
    presenter.onShow = { shown.append($0.frame.width) }

    try presenter.present(presentation(width: 16))
    try presenter.present(presentation(width: 24))
    #expect(presenter.flush())
    #expect(shown == [16, 24])
    #expect(presenter.flush() == false)

    try presenter.present(presentation(width: 32))
    presenter.isPacing = false
    #expect(shown == [16, 24, 32])
    #expect(try presenter.present(presentation(width: 40)) == .shown)
    #expect(!presenter.clockView.isDisplayLinkRunning)

    presenter.isPacing = true
    #expect(try presenter.present(presentation(width: 48)) == .waiting)
    presenter.clear()
    #expect(presenter.flush() == false)
    #expect(try presenter.present(presentation(width: 56)) == .shown)
    #expect(shown == [16, 24, 32, 40, 56])
}

/// Without a window there is no display to wait for, so every frame shows at once.
@MainActor
@Test func aPresenterWithNoWindowShowsEveryFrame() throws {
    let presenter = RDPFramePresenter(videoView: RDPRemoteDesktopVideoView(frame: .zero))
    #expect(try presenter.present(presentation(width: 16)) == .shown)
    #expect(try presenter.present(presentation(width: 24)) == .shown)
}

private func graphicsFrame(width: UInt16, height: UInt16) -> RDPGraphicsFrameSnapshot {
    RDPGraphicsFrameSnapshot(
        frameID: nil,
        surfaceID: 0,
        codecID: 0,
        codecName: "test",
        pixelFormat: 0,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: width, bottom: height),
        regionRects: [],
        encodedVideoData: Data()
    )
}
#endif
