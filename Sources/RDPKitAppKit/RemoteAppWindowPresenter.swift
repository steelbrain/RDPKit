#if os(macOS)
import AppKit
import RDPKit

/// The `NSWindow` of one remote window. The server draws all of it, its title bar and buttons too,
/// so it has no title bar of its own, and what the user asks of it goes to the server.
class RDPRemoteAppNSWindow: NSWindow {
    /// A menu leaves the keyboard with the window it belongs to.
    var takesKeyboard = true
    /// Sends what the File and Window menus ask to the server, whose answer changes this window: a
    /// window told to close can stay, to ask about unsaved changes.
    var onCommand: ((RDPRemoteAppSession.WindowCommand) -> Void)?
    var isMaximized = false
    /// When the window last got the keyboard, in seconds since the Mac started.
    private(set) var lastUsed: TimeInterval = 0

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .miniaturizable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        tabbingMode = .disallowed
        // What the remote window leaves clear shows what is behind it, and still takes the mouse,
        // unless Windows clicks through all of the window.
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = false
        // Command-` goes to it, as to a window with a title bar.
        collectionBehavior = [.managed, .participatesInCycle]
    }

    // Without these a borderless window gets no keys.
    override var canBecomeKey: Bool {
        takesKeyboard
    }

    override var canBecomeMain: Bool {
        takesKeyboard
    }

    override func becomeKey() {
        super.becomeKey()
        lastUsed = ProcessInfo.processInfo.systemUptime
    }

    /// The window goes where the server has it, also past the screen's edge.
    override func constrainFrameRect(_ frameRect: NSRect, to _: NSScreen?) -> NSRect {
        frameRect
    }

    /// The app closes the window, as when it closes all of its own. The server is asked, as for any
    /// other close: gone from the Mac alone, the window could not be brought back, and its program
    /// would run on unseen.
    override func close() {
        if let onCommand {
            onCommand(.close)
        } else {
            super.close()
        }
    }

    // AppKit looks for the buttons of a title bar for these three.
    override func performClose(_: Any?) {
        onCommand?(.close)
    }

    override func performMiniaturize(_: Any?) {
        onCommand?(.minimize)
    }

    override func performZoom(_: Any?) {
        onCommand?(isMaximized ? .restore : .maximize)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(performClose(_:)), #selector(performMiniaturize(_:)), #selector(performZoom(_:)):
            takesKeyboard
        default:
            super.validateUserInterfaceItem(item)
        }
    }
}

/// Shows one remote window in an `NSWindow`: its picture, at its place on the screen, with the
/// mouse and keyboard going to the server.
@available(macOS 14, *)
@MainActor
final class RDPRemoteAppWindowPresenter: NSObject, NSWindowDelegate {
    /// How long a window waits for its first picture before it shows without one.
    static let timeForPicture: Duration = .seconds(2)

    let id: UInt32
    let window = RDPRemoteAppNSWindow()
    private(set) var remoteWindow: RDPRemoteAppWindow
    /// Whether the `NSWindow` has a picture to show, as none has at first.
    private(set) var hasPicture = false
    /// Whether `show(in:)` brought the window in. AppKit says of none that it is visible while the app
    /// is hidden.
    private(set) var isIn = false
    /// The title the Window menu lists the window under.
    private var listedTitle: String?
    let inputView = RDPRemoteInputView(frame: .zero)

    /// The user turned to the window, or away from it, by a click in it or otherwise.
    var onBecomeKey: ((_ byClick: Bool) -> Void)?
    var onResignKey: (() -> Void)?
    /// The user put the window elsewhere on the Mac, as another screen or a window manager can.
    var onMove: ((_ frame: CGRect) -> Void)?
    /// The window has its first picture, or has waited long enough for one.
    var onReady: (() -> Void)?
    /// The window has gone to the Dock, or come from there.
    var onMinimized: (() -> Void)?
    var onCommand: ((RDPRemoteAppSession.WindowCommand) -> Void)? {
        didSet {
            window.onCommand = onCommand
        }
    }

    private let videoView = RDPRemoteDesktopVideoView(frame: .zero)
    private let framePresenter: RDPFramePresenter
    /// Whether `timeForPicture` has gone by without one.
    private var hasWaited = false
    /// Shows the title in place of a picture. Windows Server 2025 sends none of a window opened while
    /// no client was connected until it is minimized and restored (observed live).
    private let placeholder = NSBox(frame: .zero)
    private let placeholderText = NSTextField(wrappingLabelWithString: "")
    private let missingPictureText: String?
    private let mac: any RDPRemoteAppMac
    private var minimizing: RDPRemoteAppMinimizing
    /// Where the server has the window, on the Mac's screen.
    private var placedFrame: CGRect?
    /// What the window's shadow was last drawn for.
    private var outline: Outline?

    /// `missingPictureText` goes under the title of a window whose picture does not come.
    init(_ remoteWindow: RDPRemoteAppWindow, missingPictureText: String?, on mac: any RDPRemoteAppMac) {
        id = remoteWindow.id
        self.remoteWindow = remoteWindow
        self.missingPictureText = missingPictureText
        self.mac = mac
        minimizing = RDPRemoteAppMinimizing(isMinimized: remoteWindow.showState == .minimized)
        framePresenter = RDPFramePresenter(videoView: videoView)
        super.init()
        let contentView = NSView(frame: .zero)
        window.contentView = contentView
        placeholder.boxType = .custom
        placeholder.fillColor = .windowBackgroundColor
        placeholder.borderColor = .separatorColor
        placeholder.contentViewMargins = NSSize(width: 16, height: 12)
        placeholder.contentView = placeholderText
        // The input view in front, as it takes the mouse for all of the window.
        for view in [videoView, framePresenter.clockView, placeholder, inputView] as [NSView] {
            view.autoresizingMask = [.width, .height]
            contentView.addSubview(view)
        }
        window.makeFirstResponder(inputView)
        window.delegate = self
        framePresenter.onShow = { [weak self] _ in
            self?.notePicture()
            self?.updateShadow()
        }
    }

    /// Takes over what the server says of the window, or a new layout. Returns whether the window can
    /// show pictures from now on, or others than before, and is to be handed the latest ones.
    func update(
        _ remoteWindow: RDPRemoteAppWindow,
        as presentation: RDPRemoteAppWindowPresentation,
        isEnhanced: Bool,
        layout: RDPServerLayout?,
        screen: RDPRemoteAppScreen
    ) -> Bool {
        self.remoteWindow = remoteWindow
        window.takesKeyboard = !presentation.isPopup
        window.isMaximized = remoteWindow.showState == .maximized
        window.ignoresMouseEvents = presentation.isClickedThrough
        inputView.tracksPointerWithoutKeyWindow = presentation.isPopup
        if window.title != presentation.title {
            window.title = presentation.title
        }
        // For the Dock, while the window has no picture to show there.
        window.miniwindowImage = hasPicture ? nil : icon

        if minimizing.serverSays(presentation.isMinimized, isIn: isIn) {
            // Not only if `isMiniaturized`, which changes at the end of the animation.
            presentation.isMinimized ? mac.minimize(window) : mac.restore(window)
        }
        // A minimized window's place is one of Windows' own, far off the desktop.
        guard !presentation.isMinimized else {
            return false
        }
        let frame = screen.frame(of: remoteWindow)
        placedFrame = frame
        if window.frame != frame {
            window.setFrame(frame, display: true)
        }
        guard let layout, let viewport = RDPRemoteAppWindowViewport(
            window: remoteWindow,
            layout: layout,
            view: videoView,
            screen: screen
        ) else {
            return false
        }
        let isFirst = inputView.pointMapping == nil
        let oldPictureID = videoView.remoteAppWindowID
        videoView.showRemoteAppWindow(viewport, isEnhanced: isEnhanced, cornerRadius: presentation.cornerRadius)
        inputView.pointMapping = viewport
        if !hasPicture {
            placeholder.cornerRadius = presentation.cornerRadius
            layOutPlaceholder(in: screen)
        }
        updateShadow()
        if isFirst {
            waitForPicture()
        }
        // Whether the window has pictures of its own is known only once the session is attached.
        return isFirst || videoView.remoteAppWindowID != oldPictureID
    }

    /// Shows a picture of the window, among those of the desktop and of all windows.
    func present(_ presentation: RDPDecodedFramePresentation) {
        if inputView.pointMapping != nil {
            framePresenter.present(presentation)
        }
    }

    /// Whether the window can come in as `presentation`.
    func isReady(as presentation: RDPRemoteAppWindowPresentation) -> Bool {
        hasPicture || minimizing.isMinimized || (hasWaited && presentation.showsWithoutPicture)
    }

    /// Whether the window is on the screen, and can be put behind another or get the keyboard.
    var isOnScreen: Bool {
        isIn && minimizing.isOnScreen
    }

    /// Brings a window that is ready onto the screen, or into the Dock when it is minimized.
    func show(in parent: NSWindow?) {
        isIn = true
        if minimizing.comesIn() {
            if window.frame.isEmpty {
                // It has no place until it is restored.
                window.setFrame(CGRect(x: 0, y: 0, width: 640, height: 480), display: false)
            }
            // AppKit never shows a window again that it restores right after minimizing it, if that
            // was not on the screen before. The user is not to see it there.
            window.alphaValue = 0
            window.orderFront(nil)
            mac.minimize(window)
            return
        }
        if let parent {
            parent.addChildWindow(window, ordered: .above)
        } else {
            window.orderFront(nil)
        }
    }

    /// Has the Window menu list the window under `title`, or not at all. AppKit lists only windows
    /// with a title bar by itself. The Dock icon's menu has the same windows.
    func list(as title: String?) {
        guard title != listedTitle else {
            return
        }
        if let title {
            if listedTitle == nil {
                NSApp.addWindowsItem(window, title: title, filename: false)
            } else {
                NSApp.changeWindowsItem(window, title: title, filename: false)
            }
        } else {
            NSApp.removeWindowsItem(window)
        }
        listedTitle = title
    }

    func close() {
        // First, or the server would be asked to close it.
        window.onCommand = nil
        window.delegate = nil
        inputView.inputSession = nil
        window.parent?.removeChildWindow(window)
        for child in window.childWindows ?? [] {
            window.removeChildWindow(child)
        }
        window.close()
    }

    private func notePicture() {
        guard !hasPicture else {
            return
        }
        hasPicture = true
        window.miniwindowImage = nil
        placeholder.isHidden = true
        onReady?()
    }

    /// AppKit keeps the shadow of a window that is not opaque as it was until told. The Mac draws the
    /// one that neither Windows nor xrdp sends; a picture with transparency, as Weston's all are, has
    /// its own if any.
    private func updateShadow() {
        let current = Outline(layout: videoView.videoLayout, picture: videoView.picture)
        guard current != outline else {
            return
        }
        outline = current
        window.hasShadow = current.picture?.hasAlpha != true
        window.invalidateShadow()
    }

    private func waitForPicture() {
        mac.after(Self.timeForPicture) { [weak self] in
            guard let self, !hasPicture else {
                return
            }
            hasWaited = true
            writePlaceholder()
            onReady?()
        }
    }

    /// Over the window itself, without the margins that only take the mouse.
    private func layOutPlaceholder(in screen: RDPRemoteAppScreen) {
        let margins = remoteWindow.resizeMargins
        let scale = screen.pixelsPerPoint
        let size = window.frame.size
        placeholder.frame = CGRect(
            x: CGFloat(margins.left) / scale,
            y: CGFloat(margins.bottom) / scale,
            width: size.width - CGFloat(margins.left + margins.right) / scale,
            height: size.height - CGFloat(margins.top + margins.bottom) / scale
        )
        writePlaceholder()
    }

    private func writePlaceholder() {
        let text = NSMutableAttributedString(string: window.title, attributes: [
            .font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.labelColor,
        ])
        if hasWaited, let missingPictureText {
            text.append(NSAttributedString(
                string: "\n\(missingPictureText)",
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            ))
        }
        placeholderText.attributedStringValue = text
    }

    private var icon: NSImage? {
        guard let icon = remoteWindow.largeIcon ?? remoteWindow.smallIcon, let image = icon.cgImage else {
            return nil
        }
        return NSImage(cgImage: image, size: NSSize(width: icon.width, height: icon.height))
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_: Notification) {
        let event = mac.currentEvent
        let isClick = switch event?.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: event?.window === window
        default: false
        }
        onBecomeKey?(isClick)
    }

    func windowDidResignKey(_: Notification) {
        onResignKey?()
    }

    /// Something other than the server closes the window, such as an assistive app.
    func windowShouldClose(_: NSWindow) -> Bool {
        onCommand?(.close)
        return false
    }

    func windowDidMiniaturize(_: Notification) {
        window.alphaValue = 1
        if minimizing.windowChanged(to: true) {
            onCommand?(.minimize)
        }
        onMinimized?()
    }

    func windowDidDeminiaturize(_: Notification) {
        window.invalidateShadow()
        if minimizing.windowChanged(to: false) {
            onCommand?(.restore)
        }
        onMinimized?()
    }

    func windowDidMove(_: Notification) {
        guard !minimizing.isMinimized, let placedFrame, window.frame != placedFrame else {
            return
        }
        onMove?(window.frame)
    }
}

/// What the outline of a remote window on the Mac follows from. Without a picture it is that of the
/// title in its place.
private struct Outline: Equatable {
    var layout: RDPRemoteDesktopVideoLayout?
    var picture: RDPShownPicture?
}
#endif
