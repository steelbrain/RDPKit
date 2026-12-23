#if os(macOS)
import AppKit
import AVFoundation
import QuartzCore
import RDPKit

/// Where `RDPRemoteDesktopVideoView` lays out its video, in the view's coordinates.
public struct RDPRemoteDesktopVideoLayout: Equatable, Sendable {
    /// Where the frame goes, or the view's `sourceRect` of it, aspect-fit and centred.
    public var videoFrame: CGRect
    /// What the video is clipped to, such as the monitors a client shows; nil shows all of it.
    public var clipRect: CGRect?
    /// The only parts of the video to show, such as those of a RemoteApp window that nothing
    /// covers; nil shows all of it, and none show nothing. More than one renders every frame
    /// through an offscreen pass.
    public var visibleRects: [CGRect]?
    /// The size of the picture that fills `videoFrame`. One of another size, such as the last from
    /// before the desktop or the window grew, keeps the same scale and top-left corner; nil fits
    /// any picture into `videoFrame`.
    var pictureSize: CGSize?
    /// How round the corners of `clipRect` are, in points. A picture with transparency has its own.
    var cornerRadius: CGFloat = 0

    public init(videoFrame: CGRect, clipRect: CGRect? = nil, visibleRects: [CGRect]? = nil) {
        self.videoFrame = videoFrame
        self.clipRect = clipRect
        self.visibleRects = visibleRects
    }
}

extension RDPRemoteDesktopVideoLayout {
    /// Shows `viewport`'s desktop where its `contentRect` is, in a view whose bounds are the
    /// viewport's. Without a source rect the video layer is the size of the bounds, moved as
    /// `contentRect` moves onto a whole screen pixel, so a frame of a new size letterboxes in
    /// it before the viewport catches up rather than stretching; with one it is `contentRect`,
    /// for a view with the same `sourceRect`.
    public init(viewport: RDPRemoteDisplayViewport) {
        let contentRect = viewport.contentRect
        guard viewport.sourceRect == nil else {
            self.init(videoFrame: contentRect)
            return
        }
        var unaligned = viewport
        unaligned.backingScaleFactor = nil
        let fitted = unaligned.contentRect
        self.init(videoFrame: viewport.bounds.offsetBy(
            dx: contentRect.minX - fitted.minX,
            dy: contentRect.minY - fitted.minY
        ))
    }

    /// Shows a RemoteApp window where the viewport has it, on a whole screen pixel: its own picture,
    /// or the desktop's, of which only what shows of the window.
    init(viewport: RDPRemoteAppWindowViewport, isEnhanced: Bool, cornerRadius: CGFloat = 0) {
        if isEnhanced {
            self.init(videoFrame: viewport.contentRect, clipRect: viewport.contentRect)
            pictureSize = CGSize(width: Int(viewport.windowSize.width), height: Int(viewport.windowSize.height))
            self.cornerRadius = cornerRadius
        } else {
            self.init(videoFrame: viewport.desktopContentRect, visibleRects: viewport.visibleContentRects)
            pictureSize = viewport.desktopSize
        }
    }

    /// Where a view of `bounds` puts the layer that shows `picture`, all of it, and what it clips the
    /// layer to, so that `sourceRect` of the frame, or all, shows as the layout says.
    ///
    /// The part is never cut with a clean aperture: macOS keeps that with the picture's pixels, so
    /// each view showing a part of one picture would crop the others' too, and pixels shown before
    /// with another one show with that (seen on macOS 27.0, 2026-12-22, also with a pixel buffer of
    /// its own for each view).
    static func placement(
        of picture: RDPShownPicture?,
        sourceRect: RDPFrameRect?,
        layout: RDPRemoteDesktopVideoLayout?,
        bounds: CGRect
    ) -> (frame: CGRect, clipRect: CGRect?) {
        let videoFrame = layout?.videoFrame ?? bounds
        let clipRect = layout?.clipRect
        guard let picture, picture.size.width > 0, picture.size.height > 0 else {
            return (videoFrame, clipRect)
        }
        let size = picture.size
        let isPadded = picture.codedSize != size
        var frame = videoFrame
        var shown: CGRect?
        if let pictureSize = layout?.pictureSize, pictureSize.width > 0, pictureSize.height > 0, sourceRect == nil {
            let width = size.width * videoFrame.width / pictureSize.width
            let height = size.height * videoFrame.height / pictureSize.height
            frame = CGRect(x: videoFrame.minX, y: videoFrame.maxY - height, width: width, height: height)
            if size != pictureSize {
                shown = frame
            }
        } else if isPadded || sourceRect != nil {
            let part = sourceRect.map { rect in
                CGRect(origin: .zero, size: size).intersection(CGRect(
                    x: Int(rect.left),
                    y: Int(rect.top),
                    width: Int(rect.width),
                    height: Int(rect.height)
                ))
            } ?? CGRect(origin: .zero, size: size)
            let fitted = RDPRemoteDisplayViewport(
                remotePixelSize: part.size,
                bounds: videoFrame,
                coordinateOrigin: .bottomLeft
            ).contentRect
            // None of the picture is in the part.
            guard fitted.isEmpty == false else {
                return (videoFrame, .zero)
            }
            let scale = fitted.width / part.width
            frame = CGRect(
                x: fitted.minX - part.minX * scale,
                y: fitted.maxY + part.minY * scale - size.height * scale,
                width: size.width * scale,
                height: size.height * scale
            )
            shown = fitted
        }
        if isPadded {
            shown = shown ?? frame
            let height = frame.height * picture.codedSize.height / size.height
            frame = CGRect(
                x: frame.minX,
                y: frame.maxY - height,
                width: frame.width * picture.codedSize.width / size.width,
                height: height
            )
        }
        guard let shown else {
            return (frame, clipRect)
        }
        return (frame, clipRect.map { $0.clip(to: shown) } ?? shown)
    }
}

/// The picture a layer has: the frame's pixels, and for a RemoteApp window's own picture all it was
/// coded with, which can have more of them right of and below the frame's
/// (`RDPFrameSampleBufferFactory.cropsPictures`).
struct RDPShownPicture: Equatable {
    var size: CGSize
    var codedSize: CGSize
    /// Whether it has transparency, and with it the corners and the shadow of the window it shows.
    var hasAlpha: Bool

    init(_ presentation: RDPDecodedFramePresentation) {
        hasAlpha = presentation.frame.windowMapping?.hasAlpha ?? false
        size = CGSize(width: Int(presentation.frame.width), height: Int(presentation.frame.height))
        codedSize = presentation.frame.windowMapping == nil ? size : CGSize(
            width: CVPixelBufferGetWidth(presentation.imageBuffer),
            height: CVPixelBufferGetHeight(presentation.imageBuffer)
        )
    }
}

extension CGRect {
    /// The part of the rect inside `other`; empty where the two do not meet.
    fileprivate func clip(to other: CGRect) -> CGRect {
        let common = intersection(other)
        return common.isNull ? .zero : common
    }
}

/// Shows decoded frames through an `AVSampleBufferDisplayLayer`, letterboxed in the view unless
/// `videoLayout` places them. A change of format, a layer that failed to decode and one that
/// needs a flush to resume are flushed before the next frame, and a layer that fails between
/// frames shows the last one again once, since an idle remote desktop sends no new one. Moving
/// to a display of another scale changes the layer's scale without animating it. Layers added
/// to the view's own layer go above the video.
///
/// It shows the desktop, or one window of a RemoteApp session once told to with
/// `showRemoteAppWindow(_:isEnhanced:)`. Each window has a view of its own then, and all of them can
/// be handed every frame.
public final class RDPRemoteDesktopVideoView: NSView {
    /// Holds the display layer for good: moving a sample-buffer layer to another parent may drop
    /// the image it shows, which an idle remote desktop would never send again. Without a clip
    /// it is the view's size; with one it clips the video to it. A rectangular clip with no
    /// mask stays a cheap scissor, where a mask would render every frame through an offscreen
    /// pass. A window's round corners are the layer's own, no mask either.
    private let videoContainer = CALayer()
    /// The layer the video shows in, to inspect, as tests do. The view sets its frame and
    /// gravity and enqueues each frame; changing those changes what it shows.
    public let displayLayer = AVSampleBufferDisplayLayer()
    let sampleBufferFactory = RDPFrameSampleBufferFactory()
    private var lastPresentationID: Int?
    /// Shown again when the layer fails between frames; an idle remote screen sends no new one.
    private var lastPresentation: RDPDecodedFramePresentation?
    private var didResendLastPresentation = false
    /// What places the last picture handed to the layer.
    private(set) var picture: RDPShownPicture? {
        didSet {
            if picture != oldValue {
                layOutVideo()
            }
        }
    }

    private var displayLayerObservers: [any NSObjectProtocol] = []

    /// The RemoteApp window whose own pictures the view shows, by `RDPRemoteAppWindow.id`; nil, the
    /// default, shows the desktop's. `present(_:id:)` ignores the pictures of all else. A change
    /// removes the shown one. `showRemoteAppWindow(_:isEnhanced:)` sets it.
    public var remoteAppWindowID: UInt32? {
        didSet {
            if remoteAppWindowID != oldValue {
                clear()
            }
        }
    }

    /// Whether the view is black where no video is, on by default. Turned off, what lies behind
    /// the view shows there and through the video's own transparency, as a RemoteApp window's
    /// shadow and rounded corners need.
    public var drawsBackground = true {
        didSet {
            if drawsBackground != oldValue {
                updateBackground()
            }
        }
    }

    /// Where the video goes, such as a frame of the whole desktop clipped to chosen monitors;
    /// nil letterboxes it in the view. Applied at once, without animation.
    public var videoLayout: RDPRemoteDesktopVideoLayout? {
        didSet {
            if videoLayout != oldValue {
                layOutVideo()
            }
        }
    }

    /// The part of each frame to show, such as one monitor of the desktop; nil shows the whole
    /// frame. Only what is inside the frame shows, and nothing of a frame without any of it. A
    /// change applies at once to the frame shown. Several views can each show another part of
    /// the same frame.
    public var sourceRect: RDPFrameRect? {
        didSet {
            if sourceRect != oldValue {
                layOutVideo()
            }
        }
    }

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayers()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    deinit {
        MainActor.assumeIsolated {
            clear()
            displayLayerObservers.forEach(NotificationCenter.default.removeObserver)
        }
    }

    override public func layout() {
        super.layout()
        layOutVideo()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateContentsScale()
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            clear()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateContentsScale()
    }

    /// Shows the RemoteApp window that `viewport` places in the view. Call it again with a new
    /// viewport each time the window, the server's layout or the view's size changes: it applies at
    /// once to the frame shown. A view made after the last frame came shows nothing until it is
    /// handed that one, as an idle server sends no other: keep the latest of the desktop and of each
    /// window, and `present` them here after this.
    ///
    /// `isEnhanced` is the session's (`RDPRemoteAppSession.isEnhanced`): whether the window has
    /// pictures of its own, or is a part of the desktop's. It sets `remoteAppWindowID` and
    /// `videoLayout` accordingly, `sourceRect` to nil, and turns `drawsBackground` off, so what the
    /// window leaves clear shows what is behind it, in an `NSWindow` that is not opaque and has a
    /// clear background color.
    ///
    /// `cornerRadius`, in points, rounds a window whose picture has black outside its corners
    /// (`RDPRemoteAppSession.roundsCorners`). It does nothing to a picture that says it has
    /// transparency (`RDPGraphicsWindowMapping.hasAlpha`), or to a part of the desktop's.
    public func showRemoteAppWindow(
        _ viewport: RDPRemoteAppWindowViewport,
        isEnhanced: Bool,
        cornerRadius: CGFloat = 0
    ) {
        drawsBackground = false
        remoteAppWindowID = isEnhanced ? viewport.windowID : nil
        sourceRect = nil
        videoLayout = RDPRemoteDesktopVideoLayout(viewport: viewport, isEnhanced: isEnhanced, cornerRadius: cornerRadius)
    }

    /// Whether `frame` is one of the desktop, or of the RemoteApp window `remoteAppWindowID` names.
    public func shows(_ frame: RDPGraphicsFrameSnapshot) -> Bool {
        frame.windowMapping?.windowID == remoteAppWindowID.map(UInt64.init)
    }

    /// Shows `presentation`, unless the frame with `id` is already shown or the view does not show
    /// such frames (`shows(_:)`).
    public func present(_ presentation: RDPDecodedFramePresentation, id: Int) {
        guard lastPresentationID != id, shows(presentation.frame) else {
            return
        }
        if enqueue(presentation) {
            lastPresentationID = id
            lastPresentation = presentation
            didResendLastPresentation = false
        }
    }

    /// Removes the shown image too, so a later session never flashes the last one's desktop
    /// and its pixel buffer is released.
    public func clear() {
        flushQueuedSamples(removingImage: true)
        lastPresentationID = nil
        lastPresentation = nil
        didResendLastPresentation = false
        picture = nil
        sampleBufferFactory.reset()
    }

    private func layOutVideo() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let placement = RDPRemoteDesktopVideoLayout.placement(
            of: picture,
            sourceRect: sourceRect,
            layout: videoLayout,
            bounds: bounds
        )
        var clipRect = placement.clipRect
        var maskPath: CGPath?
        if let visibleRects = videoLayout?.visibleRects {
            // One rectangle stays a scissor.
            if visibleRects.count > 1 {
                let path = CGMutablePath()
                path.addRects(visibleRects)
                maskPath = path
            } else {
                let visibleRect = visibleRects.first ?? .zero
                clipRect = clipRect.map { visibleRect.clip(to: $0) } ?? visibleRect
            }
        }
        let containerFrame = clipRect ?? bounds
        videoContainer.masksToBounds = clipRect != nil
        videoContainer.frame = containerFrame
        videoContainer.cornerRadius = picture?.hasAlpha == false
            ? min(videoLayout?.cornerRadius ?? 0, containerFrame.width / 2, containerFrame.height / 2)
            : 0
        // The outline of an opaque RemoteApp window, which its shadow follows: the video itself comes
        // onto the screen on a clock of its own, maybe after the shadow is drawn.
        let isOpaqueWindow = videoLayout?.pictureSize != nil && picture?.hasAlpha == false
        videoContainer.backgroundColor = isOpaqueWindow ? NSColor.black.cgColor : nil
        updateMask(maskPath, containerFrame: containerFrame)
        displayLayer.frame = placement.frame.offsetBy(dx: -containerFrame.minX, dy: -containerFrame.minY)
        updateContentsScale()
        CATransaction.commit()
    }

    /// Shows only what lies in `path`, in the view's coordinates; nil shows all of the container.
    private func updateMask(_ path: CGPath?, containerFrame: CGRect) {
        guard let path else {
            videoContainer.mask = nil
            return
        }
        let mask = videoContainer.mask as? CAShapeLayer ?? CAShapeLayer()
        mask.frame = CGRect(origin: CGPoint(x: -containerFrame.minX, y: -containerFrame.minY), size: bounds.size)
        mask.path = path
        videoContainer.mask = mask
    }

    private func updateBackground() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let color = drawsBackground ? NSColor.black.cgColor : nil
        layer?.backgroundColor = color
        displayLayer.backgroundColor = color
        CATransaction.commit()
    }

    private func enqueue(_ presentation: RDPDecodedFramePresentation) -> Bool {
        sampleBufferFactory.cropsPictures = presentation.frame.windowMapping == nil
        let disposition = rdpSampleBufferDisplayDisposition(
            displayFormatWillChange: sampleBufferFactory.willChangeDisplayFormat(for: presentation),
            rendererFailed: rendererFailed,
            requiresFlushToResume: rendererRequiresFlushToResume
        )
        switch disposition {
        case .flushAndEnqueue:
            flushQueuedSamples()
        case .enqueue:
            break
        }

        do {
            let sampleBuffer = try sampleBufferFactory.makeSampleBuffer(for: presentation)
            picture = RDPShownPicture(presentation)
            enqueueSampleBuffer(sampleBuffer)
            return true
        } catch {
            flushQueuedSamples()
            return false
        }
    }

    /// Shows the last frame again once, so a layer that failed or needs a flush does not stay
    /// blank until the remote screen changes.
    private func displayLayerNeedsRecovery() {
        guard rdpShouldResendLastPresentation(
            hasLastPresentation: lastPresentation != nil,
            didResendLastPresentation: didResendLastPresentation,
            rendererFailed: rendererFailed,
            requiresFlushToResume: rendererRequiresFlushToResume
        ),
            let lastPresentation
        else {
            return
        }
        didResendLastPresentation = true
        _ = enqueue(lastPresentation)
    }

    private func configureLayers() {
        wantsLayer = true
        layer = CALayer()
        updateBackground()
        displayLayer.videoGravity = .resizeAspect
        videoContainer.addSublayer(displayLayer)
        layer?.addSublayer(videoContainer)
        updateContentsScale()
        observeDisplayLayer()
    }

    /// AVFoundation can post these on its own threads. The observer runs on the posting thread
    /// and only schedules the recovery on the main thread, so the post never waits for it.
    private func observeDisplayLayer() {
        let names: [NSNotification.Name]
        let object: AnyObject
        if #available(macOS 15, *) {
            names = [
                AVSampleBufferVideoRenderer.didFailToDecodeNotification,
                AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
            ]
            object = displayLayer.sampleBufferRenderer
        } else {
            names = [
                .AVSampleBufferDisplayLayerFailedToDecode,
                .AVSampleBufferDisplayLayerRequiresFlushToResumeDecodingDidChange,
            ]
            object = displayLayer
        }
        displayLayerObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.displayLayerNeedsRecovery()
                }
            }
        }
    }

    /// Without actions: the layer is no view's own, so nothing turns off its implicit animations,
    /// and moving to a display of another scale would animate the change.
    private func updateContentsScale() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        CATransaction.commit()
    }

    // macOS 15 deprecates the layer's own queue for its `sampleBufferRenderer`, which these use
    // there; macOS 13 and 14 keep the layer's calls.

    private var rendererFailed: Bool {
        if #available(macOS 15, *) {
            displayLayer.sampleBufferRenderer.status == .failed
        } else {
            displayLayer.status == .failed
        }
    }

    private var rendererRequiresFlushToResume: Bool {
        if #available(macOS 15, *) {
            displayLayer.sampleBufferRenderer.requiresFlushToResumeDecoding
        } else {
            displayLayer.requiresFlushToResumeDecoding
        }
    }

    private func enqueueSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        if #available(macOS 15, *) {
            displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
        } else {
            displayLayer.enqueue(sampleBuffer)
        }
    }

    private func flushQueuedSamples(removingImage: Bool = false) {
        if #available(macOS 15, *) {
            if removingImage {
                displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            } else {
                displayLayer.sampleBufferRenderer.flush()
            }
        } else if removingImage {
            displayLayer.flushAndRemoveImage()
        } else {
            displayLayer.flush()
        }
    }
}

enum RDPRemoteDesktopSampleBufferDisplayDisposition: Equatable {
    case enqueue
    case flushAndEnqueue
}

func rdpSampleBufferDisplayDisposition(
    displayFormatWillChange: Bool,
    rendererFailed: Bool,
    requiresFlushToResume: Bool
) -> RDPRemoteDesktopSampleBufferDisplayDisposition {
    if displayFormatWillChange || rendererFailed || requiresFlushToResume {
        return .flushAndEnqueue
    }
    return .enqueue
}

/// Once per frame: a layer that fails again on the same frame waits for the next one rather than
/// retrying in a loop.
func rdpShouldResendLastPresentation(
    hasLastPresentation: Bool,
    didResendLastPresentation: Bool,
    rendererFailed: Bool,
    requiresFlushToResume: Bool
) -> Bool {
    hasLastPresentation && !didResendLastPresentation && (rendererFailed || requiresFlushToResume)
}
#endif
