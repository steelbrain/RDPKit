#if os(macOS)
import AppKit
import AVFoundation
import QuartzCore
import RDPKit

/// Where `RDPRemoteDesktopVideoView` lays out its video, in the view's coordinates.
public struct RDPRemoteDesktopVideoLayout: Equatable, Sendable {
    /// Where the video layer goes; the layer aspect-fits the frame into it.
    public var videoFrame: CGRect
    /// What the video is clipped to, such as the monitors a client shows; nil shows all of it.
    public var clipRect: CGRect?
    /// The only parts of the video to show, such as those of a RemoteApp window that nothing
    /// covers; nil shows all of it, and none show nothing. More than one renders every frame
    /// through an offscreen pass.
    public var visibleRects: [CGRect]?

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
    /// for a view whose `sourceRect` crops each frame to that rect.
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
    /// or the viewport's `sourceRect` of the desktop's, of which only what shows of the window.
    init(viewport: RDPRemoteAppWindowViewport, isEnhanced: Bool) {
        if isEnhanced {
            self.init(videoFrame: viewport.contentRect)
        } else {
            self.init(videoFrame: viewport.sourceContentRect, visibleRects: viewport.visibleContentRects)
        }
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
    /// pass.
    private let videoContainer = CALayer()
    /// The layer the video shows in, to inspect, as tests do. The view sets its frame and
    /// gravity and enqueues each frame; changing those changes what it shows.
    public let displayLayer = AVSampleBufferDisplayLayer()
    let sampleBufferFactory = RDPFrameSampleBufferFactory()
    private var lastPresentationID: Int?
    /// Shown again when the layer fails between frames; an idle remote screen sends no new one.
    private var lastPresentation: RDPDecodedFramePresentation?
    private var didResendLastPresentation = false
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

    /// The part of each frame to show, such as one monitor of the desktop
    /// (`RDPFrameSampleBufferFactory.sourceRect`); nil shows the whole frame. A change shows
    /// the last frame again, cropped the new way.
    public var sourceRect: RDPFrameRect? {
        get {
            sampleBufferFactory.sourceRect
        }
        set {
            guard newValue != sampleBufferFactory.sourceRect else {
                return
            }
            sampleBufferFactory.sourceRect = newValue
            if let lastPresentation {
                _ = enqueue(lastPresentation)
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
    /// viewport each time the window, the server's layout or the view's size changes; it shows the
    /// last frame again if need be.
    ///
    /// `isEnhanced` is the session's (`RDPRemoteAppSession.isEnhanced`): whether the window has
    /// pictures of its own, or is a part of the desktop's. It sets `remoteAppWindowID`,
    /// `sourceRect` and `videoLayout` accordingly and turns `drawsBackground` off, so what the
    /// window leaves clear shows what is behind it, in an `NSWindow` that is not opaque and has a
    /// clear background color.
    public func showRemoteAppWindow(_ viewport: RDPRemoteAppWindowViewport, isEnhanced: Bool) {
        drawsBackground = false
        remoteAppWindowID = isEnhanced ? viewport.windowID : nil
        sourceRect = isEnhanced ? nil : viewport.sourceRect
        videoLayout = RDPRemoteDesktopVideoLayout(viewport: viewport, isEnhanced: isEnhanced)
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
        sampleBufferFactory.reset()
    }

    private func layOutVideo() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var clipRect = videoLayout?.clipRect
        var maskPath: CGPath?
        if let visibleRects = videoLayout?.visibleRects {
            // One rectangle stays a scissor.
            if visibleRects.count > 1 {
                let path = CGMutablePath()
                path.addRects(visibleRects)
                maskPath = path
            } else {
                let visibleRect = visibleRects.first ?? .zero
                let shownRect = clipRect.map(visibleRect.intersection) ?? visibleRect
                clipRect = shownRect.isNull ? .zero : shownRect
            }
        }
        let containerFrame = clipRect ?? bounds
        videoContainer.masksToBounds = clipRect != nil
        videoContainer.frame = containerFrame
        updateMask(maskPath, containerFrame: containerFrame)
        displayLayer.frame = (videoLayout?.videoFrame ?? bounds).offsetBy(dx: -containerFrame.minX, dy: -containerFrame.minY)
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
            try enqueueSampleBuffer(sampleBufferFactory.makeSampleBuffer(for: presentation))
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
