#if os(macOS)
import AppKit
import Combine
import RDPKit

/// Shows the windows of a RemoteApp session on the Mac, each in an `NSWindow` of the app, so all of
/// them are under its one Dock icon and in its Window menu, the Dock icon's menu, Command-Tab and
/// Command-`. Closing, minimizing and zooming a window go to the server, whose answer changes it
/// here; which window is active, in front or minimized follows whichever side changed it last.
///
/// Make one for each session. Before connecting, give it the screen, which answers with the desktop
/// to ask the server for; then hand it what the session reports:
///
/// ```swift
/// let windows = RDPRemoteAppWindowsController(untitledWindowTitle: "WordPad")
/// let display = windows.show(on: nsScreen)
/// configuration.desktopWidth = UInt16(display.width)
/// configuration.desktopHeight = UInt16(display.height)
/// configuration.scaleFactors = display.scaleFactors
/// ```
///
/// - `RDPLiveSession.Events`: `onFrameDecoded` to `present(_:)` and `onServerLayout` to
///   `updateLayout(_:)`;
/// - `RDPSessionClient.run`: `onRemoteAppReady` to `attach(_:)`, `onRemoteAppEvent` to `handle(_:)`
///   and `onInputReady` to `inputSession`, each through `RDPLiveSession.deliver(_:)`, and
///   `onDisplayControlReady` as `onDisplayChange` says;
/// - `reset()` when the session ends.
///
/// All windows stay on the one screen. Notification icons are not shown.
@available(macOS 14, *)
@MainActor
public final class RDPRemoteAppWindowsController {
    /// What there is to see of the session.
    public enum Phase: Equatable, Sendable {
        /// The program has shown no window yet.
        case starting
        /// Windows of the program show, or are in the Dock.
        case windows
        /// The server has its desktop up, with a logon or lock screen or an administrator prompt,
        /// and no windows: the user needs the desktop's picture to go on.
        case desktop
        /// The program's windows have gone. Another can follow, as after a splash screen, or the
        /// program has ended, which no server says: `onFinish` tells when none came for a while.
        case noWindow
    }

    // MARK: - The session's life

    /// An app with a window of its own for the desktop's picture shows it from the start and in
    /// `.desktop`, hides it in `.windows`, and leaves it as it is in between; for `sessionWindow` this
    /// does so.
    public private(set) var phase = Phase.starting
    /// Called when `phase` has changed.
    public var onPhaseChange: (() -> Void)?
    /// How long the program can be without a window before `onFinish`; 20 seconds unless set, after
    /// which Windows ends such a session itself. A program can close its splash screen a while before
    /// it opens its main window.
    public var timeWithoutWindow: Duration = .seconds(20)
    /// Called once the program's last window has been gone for `timeWithoutWindow`, for the app to
    /// disconnect.
    public var onFinish: (() -> Void)?
    /// The desktop the windows are laid out for, which the server is to have: what
    /// `show(on:isAtScreenScale:)` returned, or `onDisplayChange` was called with since.
    public private(set) var desktop: RDPDisplayRequest?
    /// Called when the screen has changed its size or scale, or went away and the windows moved to
    /// the main one, or came back and they with it, with the desktop to ask the server for now, through
    /// `RDPDisplayControlSession.send(_:)`: a window off the server's desktop takes no clicks. That
    /// session can come later than the change: once `onDisplayControlReady` hands it out, compare
    /// `desktop` with what the connection has asked for.
    public var onDisplayChange: ((RDPDisplayRequest) -> Void)?

    // MARK: - The app's window for the session

    /// The app's own window with the desktop's picture and the connection's status, if it has one.
    /// This orders it out while the program's windows show and brings it back in `Phase.desktop`, with
    /// the keyboard if the session had it. Set it to nil before closing it for good. In full screen it
    /// would leave an empty space behind: insert `.fullScreenNone` in its `collectionBehavior`.
    public weak var sessionWindow: NSWindow?
    /// Whether `sessionWindow` shows beside the program's windows too, as when the user asks for its
    /// controls.
    public var isSessionWindowRequested = false {
        didSet {
            if isSessionWindowRequested != oldValue {
                refresh()
            }
        }
    }

    // MARK: - Input

    /// Where the windows' keyboard, mouse and scroll input goes; nil sends nothing.
    public var inputSession: (any RDPInputEventSending)? {
        didSet {
            updateInputViews()
        }
    }

    /// `RDPRemoteInputView.keyboard`, for all windows.
    public var keyboard = RDPKeyboard.unitedStates {
        didSet {
            updateInputViews()
        }
    }

    /// `RDPRemoteInputView.usesMacLayoutForText`, for all windows.
    public var usesMacLayoutForText = false {
        didSet {
            updateInputViews()
        }
    }

    /// `RDPRemoteInputView.claimsCommandShortcuts`, for all windows.
    public var claimsCommandShortcuts = false {
        didSet {
            updateInputViews()
        }
    }

    /// Whether one of the program's windows has the keyboard, so the app's commands for a session are
    /// for this one.
    public var hasKeyWindow: Bool {
        keyWindowID != nil
    }

    /// Called when a window of the program got the keyboard or lost it.
    public var onKeyWindowChange: (() -> Void)?

    // MARK: - Words

    /// What a window without a picture says under its title, such as how to get one: Windows Server
    /// 2025 sends none of a window opened while no client was connected, until the window is
    /// minimized and brought back. Nil, as it is unless set, shows the title alone.
    public var missingPictureText: String?
    private let untitledWindowTitle: String

    // MARK: -

    private let mac: any RDPRemoteAppMac

    private var arrangement: RDPRemoteAppWindowArrangement
    private var server: (any RDPRemoteAppWindowServer)?
    private(set) var presenters: [UInt32: RDPRemoteAppWindowPresenter] = [:]
    private var layout: RDPServerLayout?
    /// The latest pictures, of the desktop under nil and of each window: a server sends one only when
    /// it changes, and a window can be made after it came.
    private(set) var latestFrames: [UInt64?: RDPDecodedFramePresentation] = [:]
    /// How long the picture of a window the server has not listed is kept: one can come before its
    /// window, but Windows sends pictures as large as the desktop of windows it never lists.
    static let timeForWindow: Duration = .seconds(2)
    /// The windows such pictures are of, and what drops the picture of each.
    private var awaitedWindows: [UInt64: RDPRemoteAppTimer] = [:]
    /// How much the pictures of windows the server has not listed can take: as much as all that the
    /// graphics channel's surfaces can, so only a server that means harm gets there. And how many
    /// there can be: as many as it can list windows.
    static let unlistedPictureByteLimit = 1 << 30
    static let unlistedPictureLimit = 1_024
    /// The windows such pictures are of, the one whose picture came last at the end.
    private var unlistedWindowIDs: [UInt64] = []
    /// Whether the server has listed all the windows it had as the session began. Until then more of
    /// them can come, however long that takes.
    private var hasListedWindows = false
    /// The screen the server's desktop is laid over.
    private var screen = RDPRemoteAppScreen(frame: .zero, pixelsPerPoint: 1)
    /// The one the app chose. The windows are on the main one while that is gone.
    private var screenNumber: NSNumber?
    private var isAtScreenScale = true
    /// Whether a window came in or the server said its order since `order()`.
    private var needsOrdering = false
    private var showsSessionWindow = true
    private var isSessionWindowIn = true
    private var hasShownWindow = false
    /// While this moves windows, what AppKit reports of them is no doing of the user's.
    private var isArranging = false
    /// A window of the app's that AppKit gave the keyboard when the session's window with it closed,
    /// until another window gets it.
    private weak var substituteKeyWindow: NSWindow?
    /// Whether the session has the keyboard with no window to take it, for the next one that comes in.
    private var isKeyboardFree = false
    private var finishTimer: RDPRemoteAppTimer?
    private var answerTimer: RDPRemoteAppTimer?
    private var observations: Set<AnyCancellable> = []

    /// `untitledWindowTitle` is what the Window menu and the Dock call a window without a title, as
    /// most are for a moment at first: the program's name, say.
    public convenience init(untitledWindowTitle: String) {
        self.init(untitledWindowTitle: untitledWindowTitle, on: RDPRemoteAppAppKit())
    }

    init(untitledWindowTitle: String, on mac: any RDPRemoteAppMac) {
        self.untitledWindowTitle = untitledWindowTitle
        self.mac = mac
        arrangement = RDPRemoteAppWindowArrangement(untitledWindowTitle: untitledWindowTitle)
        let center = NotificationCenter.default
        center.publisher(for: NSApplication.didUnhideNotification).sink { [weak self] _ in
            self?.refresh()
        }.store(in: &observations)
        center.publisher(for: NSApplication.didChangeScreenParametersNotification).sink { [weak self] _ in
            self?.followScreen()
        }.store(in: &observations)
        center.publisher(for: NSWindow.didBecomeKeyNotification).sink { [weak self] notification in
            // The keyboard went on from the window that stood in, whoever moved it.
            if let self, notification.object as? NSWindow !== substituteKeyWindow {
                substituteKeyWindow = nil
            }
        }.store(in: &observations)
    }

    deinit {
        let presenters = presenters
        guard !presenters.isEmpty else {
            return
        }
        // AppKit keeps windows on the screen, and the last reference can go on any thread.
        Task { @MainActor in
            presenters.values.forEach { $0.close() }
        }
    }

    // MARK: - What the app hands over

    /// Lays the server's desktop over `screen`, without the menu bar and the Dock, so a window
    /// maximized on the server stays clear of them. Returns the desktop to connect with, or to ask for
    /// through Display Control when a session runs: as large as that, at the screen's scale.
    ///
    /// `isAtScreenScale` is false for a server that draws at 100 % whatever it is asked for, as xrdp
    /// does: its windows would show at half their size on a Retina screen. The desktop then has the
    /// screen's size in points, and macOS enlarges the picture.
    @discardableResult
    public func show(on screen: NSScreen, isAtScreenScale: Bool = true) -> RDPDisplayRequest {
        self.isAtScreenScale = isAtScreenScale
        screenNumber = screen.number
        return layOut(on: screen)
    }

    /// Takes the session whose windows these are, from `onRemoteAppReady`.
    public func attach(_ session: RDPRemoteAppSession) {
        attach(session as any RDPRemoteAppWindowServer)
    }

    func attach(_ server: any RDPRemoteAppWindowServer) {
        self.server = server
        arrangement.roundsCorners = server.roundsCorners
        refresh()
    }

    /// Takes what the server says of its windows, from `onRemoteAppEvent`, in turn.
    public func handle(_ event: RDPRemoteAppEvent) {
        arrangement.apply(event)
        if let id = arrangement.takeLostSwitch() {
            server?.setActive(true, window: id)
        }
        switch event {
        case let .windowDeleted(id):
            latestFrames[UInt64(id)] = nil
        case .synchronizationBegan:
            hasListedWindows = false
        case .synchronizationCompleted:
            hasListedWindows = true
            latestFrames = latestFrames.filter { id, _ in id.map(isListed) ?? true }
        case .windowOrderChanged, .activeWindowChanged:
            needsOrdering = true
        case let .windowUpdated(window) where arrangement.isLeaving(window.id):
            mac.after(RDPRemoteAppWindowArrangement.timeToLeave) { [weak self] in
                self?.arrangement.windowLeft(window.id)
                self?.refresh()
            }
        default:
            break
        }
        refresh()
    }

    /// Takes how the server lays out its desktop, from `RDPLiveSession.Events.onServerLayout`.
    public func updateLayout(_ layout: RDPServerLayout) {
        self.layout = layout
        refresh()
    }

    /// Shows a frame in the windows it has pixels of. Hand over every frame, those of the desktop
    /// too: in some sessions the windows are parts of it.
    public func present(_ presentation: RDPDecodedFramePresentation) {
        let oldLayout = completeLayout
        let id = presentation.frame.windowMapping?.windowID
        latestFrames[id] = presentation
        if let id, !isListed(id) {
            keepOnlyIfListed(id)
            limitUnlistedPictures(latest: id)
        }
        for presenter in presenters.values {
            presenter.present(presentation)
        }
        if completeLayout != oldLayout {
            refresh()
        }
    }

    private func isListed(_ id: UInt64) -> Bool {
        UInt32(exactly: id).map { arrangement.windows[$0] != nil } == true
    }

    private func keepOnlyIfListed(_ id: UInt64) {
        guard hasListedWindows, awaitedWindows[id] == nil else {
            return
        }
        awaitedWindows[id] = mac.after(Self.timeForWindow) { [weak self] in
            guard let self else {
                return
            }
            awaitedWindows[id] = nil
            if !isListed(id) {
                latestFrames[id] = nil
            }
        }
    }

    private func limitUnlistedPictures(latest id: UInt64) {
        unlistedWindowIDs.removeAll { $0 == id || latestFrames[$0] == nil || isListed($0) }
        unlistedWindowIDs.append(id)
        func byteCount(_ id: UInt64) -> Int {
            latestFrames[id].map { CVPixelBufferGetDataSize($0.imageBuffer) } ?? 0
        }
        var total = unlistedWindowIDs.reduce(0) { $0 + byteCount($1) }
        while total > Self.unlistedPictureByteLimit || unlistedWindowIDs.count > Self.unlistedPictureLimit,
              unlistedWindowIDs.count > 1 {
            let oldest = unlistedWindowIDs.removeFirst()
            total -= byteCount(oldest)
            latestFrames[oldest] = nil
        }
    }

    /// The session has ended, or another begins: all its windows go, and `sessionWindow` comes back.
    public func reset() {
        finishTimer?.cancel()
        finishTimer = nil
        // First, for it not to be told where the keyboard goes as the windows close.
        server = nil
        for presenter in presenters.values {
            remove(presenter)
        }
        answerTimer?.cancel()
        inputSession = nil
        layout = nil
        latestFrames = [:]
        awaitedWindows.values.forEach { $0.cancel() }
        awaitedWindows = [:]
        hasListedWindows = false
        arrangement = RDPRemoteAppWindowArrangement(untitledWindowTitle: untitledWindowTitle)
        hasShownWindow = false
        isKeyboardFree = false
        showsSessionWindow = true
        isSessionWindowRequested = false
        refresh()
    }

    /// What a click on the Dock icon does beyond bringing the app's windows forward, for
    /// `NSApplicationDelegate.applicationShouldHandleReopen(_:hasVisibleWindows:)` to return. macOS
    /// restores a window from the Dock only when none of the app's shows, and one that is no remote
    /// window may. So this restores the remote window used last, of all sessions, when all of them are
    /// minimized, and returns false then.
    public static func shouldHandleReopen() -> Bool {
        let remoteWindows = NSApp.windows.compactMap { $0 as? RDPRemoteAppNSWindow }
        guard !remoteWindows.contains(where: \.isVisible),
              let lastUsed = remoteWindows.filter(\.isMiniaturized).max(by: { $0.lastUsed < $1.lastUsed })
        else {
            return true
        }
        lastUsed.deminiaturize(nil)
        return false
    }

    // MARK: - Windows

    /// Whether windows of the program show, or are in the Dock. Ones the server has yet to send a
    /// picture of do not count: Windows' shell can announce a window for a moment before the program
    /// runs, and a helper of the program's may never have one.
    private var hasWindows: Bool {
        presenters.values.contains { $0.isIn && arrangement.isToShow($0.id) }
    }

    /// Whether the program's last window has gone. No notification icons are shown, so this does not
    /// wait for a program that has only one of those left. While the app is hidden no window comes in,
    /// so then those count that would.
    private var isFinished: Bool {
        guard hasShownWindow, !hasWindows, arrangement.isDesktopMonitored != false else {
            return false
        }
        return !mac.isHidden || !arrangement.presentations.values.contains { $0.showsWithoutPicture || $0.isMinimized }
    }

    /// `layout` with the size of the desktop, which without the graphics channel only the desktop's
    /// picture has: each frame shows all of it then.
    private var completeLayout: RDPServerLayout? {
        guard var layout else {
            return nil
        }
        if layout.graphicsOutputRect == nil, let frame = latestFrames[nil]?.frame {
            layout.graphicsOutputRect = RDPFrameRect(left: 0, top: 0, right: frame.width, bottom: frame.height)
        }
        return layout
    }

    /// Brings the `NSWindow`s to what the arrangement says. While the app is hidden that waits, as
    /// AppKit unhides an app that brings in a window.
    private func refresh() {
        let isHidden = mac.isHidden
        if !isHidden {
            refreshWindows()
        }
        showsSessionWindow = arrangement.showsDesktop(
            isShown: showsSessionWindow,
            hasVisibleWindow: hasWindows,
            isRequested: isSessionWindowRequested
        )
        if !isHidden {
            refreshSessionWindow()
            giveFreeKeyboard()
        }
        scheduleFinish()
        updatePhase()
    }

    private func updatePhase() {
        hasShownWindow = hasShownWindow || hasWindows
        let newPhase: Phase = if arrangement.isDesktopMonitored == false {
            .desktop
        } else if hasWindows {
            .windows
        } else if hasShownWindow {
            .noWindow
        } else {
            .starting
        }
        if newPhase != phase {
            phase = newPhase
            onPhaseChange?()
        }
    }

    private func refreshWindows() {
        let presentations = arrangement.presentations
        for presenter in presenters.values where presentations[presenter.id] == nil {
            remove(presenter)
        }
        let ids = arrangement.idsFromParents
        arrange {
            for id in ids {
                if let window = arrangement.windows[id], let presentation = presentations[id] {
                    update(window, as: presentation)
                }
            }
            attachAndShow(ids, as: presentations)
            order()
        }
        followServer()
    }

    private func arrange(_ change: () -> Void) {
        let wasArranging = isArranging
        isArranging = true
        change()
        isArranging = wasArranging
    }

    private func update(_ window: RDPRemoteAppWindow, as presentation: RDPRemoteAppWindowPresentation) {
        let presenter = presenters[window.id] ?? makePresenter(for: window)
        presenters[window.id] = presenter
        let canShowPictures = presenter.update(
            window,
            as: presentation,
            isEnhanced: server?.isEnhanced == true,
            layout: completeLayout,
            screen: screen
        )
        if canShowPictures {
            for frame in latestFrames.values {
                presenter.present(frame)
            }
        }
    }

    private func makePresenter(for remoteWindow: RDPRemoteAppWindow) -> RDPRemoteAppWindowPresenter {
        let id = remoteWindow.id
        let presenter = RDPRemoteAppWindowPresenter(
            remoteWindow,
            missingPictureText: missingPictureText,
            on: mac
        )
        updateInputView(of: presenter)
        presenter.onReady = { [weak self] in
            // Not while `refresh` hands the window its first picture.
            self?.mac.after(.zero) {
                self?.refresh()
            }
        }
        presenter.onMinimized = { [weak self] in
            self?.needsOrdering = true
            self?.refresh()
        }
        presenter.onCommand = { [weak self] command in
            self?.perform(command, onWindow: id)
        }
        presenter.onBecomeKey = { [weak self] byClick in
            self?.windowBecameKey(id, byClick: byClick)
        }
        presenter.onResignKey = { [weak self] in
            self?.windowResignedKey()
        }
        presenter.onMove = { [weak self] frame in
            self?.windowMoved(id, to: frame)
        }
        return presenter
    }

    private func perform(_ command: RDPRemoteAppSession.WindowCommand, onWindow id: UInt32) {
        if command == .minimize {
            arrangement.requestedMinimize(id)
            mac.after(RDPRemoteAppFocus.timeToAnswer) { [weak self] in
                self?.arrangement.minimizeRequestEnded(id)
            }
        }
        server?.perform(command, onWindow: id)
    }

    private func updateInputViews() {
        presenters.values.forEach(updateInputView(of:))
    }

    private func updateInputView(of presenter: RDPRemoteAppWindowPresenter) {
        let view = presenter.inputView
        view.keyboard = keyboard
        view.usesMacLayoutForText = usesMacLayoutForText
        view.claimsCommandShortcuts = claimsCommandShortcuts
        // Setting it releases the keys and buttons the old one holds.
        if view.inputSession !== inputSession {
            view.inputSession = inputSession
        }
    }

    private func remove(_ presenter: RDPRemoteAppWindowPresenter) {
        presenters[presenter.id] = nil
        let hadKeyboard = takeAway(presenter.window) {
            presenter.close()
        }
        // One of the program's that got it has said so.
        if hadKeyboard, !hasKeyWindow {
            onKeyWindowChange?()
        }
    }

    /// Attaches dialogs and menus to the windows they belong to, which keeps them in front, and
    /// brings in the windows that are ready.
    private func attachAndShow(_ ids: [UInt32], as presentations: [UInt32: RDPRemoteAppWindowPresentation]) {
        func parentWindow(of id: UInt32) -> NSWindow? {
            presentations[id]?.parentID.flatMap { presenters[$0]?.window }
        }
        // Belonging to a window that is not on the screen would take it off there.
        func isParentOnScreen(of id: UInt32) -> Bool {
            presentations[id]?.parentID.flatMap { presenters[$0]?.isOnScreen } ?? false
        }
        // First, so that two windows that change places are never each other's child.
        for (id, presenter) in presenters {
            if let parent = presenter.window.parent, parent !== parentWindow(of: id) {
                parent.removeChildWindow(presenter.window)
            }
        }
        for id in ids {
            guard let presenter = presenters[id], let presentation = presentations[id],
                  presenter.isReady(as: presentation)
            else {
                continue
            }
            let parent = isParentOnScreen(of: id) ? parentWindow(of: id) : nil
            if !presenter.isIn {
                presenter.show(in: parent)
                arrangement.windowCameIn(id)
                needsOrdering = true
            } else if let parent, presenter.isOnScreen, presenter.window.parent == nil {
                parent.addChildWindow(presenter.window, ordered: .above)
            }
            presenter.list(as: presentation.isListed ? presentation.title : nil)
        }
    }

    /// Puts the windows in the server's order. Dialogs and menus come along with their parents.
    private func order() {
        guard needsOrdering else {
            return
        }
        needsOrdering = false
        // xrdp says no order.
        guard !arrangement.order.isEmpty else {
            return
        }
        for move in arrangement.reordering(of: idsFromFront) {
            if let window = presenters[move.id]?.window, let other = presenters[move.inFrontOf]?.window {
                window.order(.above, relativeTo: other.windowNumber)
            }
        }
    }

    /// The windows on the screen that belong to no other, from front to back.
    private var idsFromFront: [UInt32] {
        let shown = presenters.values.filter(\.isOnScreen)
        let ids = Dictionary(uniqueKeysWithValues: shown.map { (ObjectIdentifier($0.window), $0.id) })
        return NSApp.orderedWindows.compactMap { window in
            window.isVisible && window.parent == nil ? ids[ObjectIdentifier(window)] : nil
        }
    }

    // MARK: - Focus

    /// Whether the user is with this session, so that a window its server activates gets the
    /// keyboard rather than taking it from another window.
    private var hasKeyboard: Bool {
        guard mac.isActive else {
            return false
        }
        guard let keyWindow = mac.keyWindow else {
            return true
        }
        return isOwn(keyWindow) || keyWindow === substituteKeyWindow
    }

    private var keyWindowID: UInt32? {
        presenters.first { $0.value.window === mac.keyWindow }?.key
    }

    private func isOwn(_ window: NSWindow) -> Bool {
        window === sessionWindow || window.sheetParent.map { $0 === sessionWindow } == true
            || presenters.values.contains { $0.window === window }
    }

    /// Takes one of the session's windows off the screen, and returns whether it had the keyboard. What
    /// AppKit then gives another of the app's windows is still the session's.
    @discardableResult
    private func takeAway(_ window: NSWindow, by close: () -> Void) -> Bool {
        // A sheet goes with its window, and comes back with it.
        let hadKeyboard = window === mac.keyWindow || mac.keyWindow?.sheetParent === window
        arrange(close)
        if hadKeyboard {
            substituteKeyWindow = mac.keyWindow.flatMap { isOwn($0) ? nil : $0 }
            arrangement.keyWindowClosed()
            // A server that names no active window cannot say which one is next: AppKit has chosen, or
            // it is the next that comes in.
            if !arrangement.focus.isNamedByServer {
                if let id = keyWindowID {
                    tellServer(ofKeyWindow: id, byClick: false)
                }
                isKeyboardFree = mac.keyWindow == nil
            }
        }
        return hadKeyboard
    }

    /// Brings the window the server activated to the front, once it is there. One in the Dock may be
    /// on its way out: Windows says that a window a program restores is active before it says that it
    /// is not minimized any more (observed live).
    private func followServer() {
        guard let id = arrangement.windowToActivate, let presenter = presenters[id], presenter.isOnScreen else {
            return
        }
        arrangement.followedServer()
        if hasKeyboard {
            arrange {
                mac.makeKeyAndOrderFront(presenter.window)
            }
        }
    }

    private func windowBecameKey(_ id: UInt32, byClick: Bool) {
        if !isArranging {
            if let otherID = arrangement.windowInstead(of: id, byClick: byClick), let other = presenters[otherID], other.isOnScreen {
                // AppKit is not done with the click yet.
                mac.after(.zero) { [weak self] in
                    self?.giveKeyboard(of: id, to: other.window, otherID)
                }
            } else {
                tellServer(ofKeyWindow: id, byClick: byClick)
            }
        }
        onKeyWindowChange?()
    }

    private func giveKeyboard(of id: UInt32, to other: NSWindow, _ otherID: UInt32) {
        guard keyWindowID == id, presenters[otherID]?.window === other else {
            return
        }
        arrange {
            mac.makeKey(other)
        }
        tellServer(ofKeyWindow: otherID, byClick: false)
        // The click brought the window forward.
        needsOrdering = true
        refresh()
    }

    private func tellServer(ofKeyWindow id: UInt32, byClick: Bool) {
        if arrangement.windowBecameKey(id, byClick: byClick) {
            server?.setActive(true, window: id)
        }
        if arrangement.isWaitingForAnswers {
            waitForAnswer()
        }
    }

    private func waitForAnswer() {
        answerTimer?.cancel()
        answerTimer = mac.after(RDPRemoteAppFocus.timeToAnswer) { [weak self] in
            guard let self else {
                return
            }
            if let id = arrangement.timeToAnswerEnded(keyWindowID: keyWindowID) {
                server?.setActive(true, window: id)
                waitForAnswer()
            }
            // The server's order waited for its answer too.
            needsOrdering = true
            refresh()
        }
    }

    private func windowResignedKey() {
        // AppKit says which window has the keyboard next only after this.
        mac.after(.zero) { [weak self] in
            guard let self else {
                return
            }
            let isWithSession = mac.keyWindow.map { self.isOwn($0) || $0 === self.substituteKeyWindow } ?? false
            if !isWithSession, let id = arrangement.keyboardLeft() {
                server?.setActive(false, window: id)
            }
            onKeyWindowChange?()
        }
    }

    // MARK: - Places

    private func layOut(on nsScreen: NSScreen) -> RDPDisplayRequest {
        screen = place(of: nsScreen)
        let desktop = RDPDisplayRequest(pointSize: screen.frame.size, backingScaleFactor: screen.pixelsPerPoint)
        self.desktop = desktop
        refresh()
        return desktop
    }

    private func place(of nsScreen: NSScreen) -> RDPRemoteAppScreen {
        RDPRemoteAppScreen(
            frame: nsScreen.visibleFrame,
            pixelsPerPoint: isAtScreenScale ? nsScreen.backingScaleFactor : 1
        )
    }

    /// After a change of the Mac's screens: stays on the app's one, or goes to the main one until that
    /// is back, as an external display is that slept.
    private func followScreen() {
        let screens = mac.screens
        guard screenNumber != nil,
              let next = screens.first(where: { $0.number == screenNumber }) ?? screens.first,
              place(of: next) != screen
        else {
            return
        }
        onDisplayChange?(layOut(on: next))
    }

    /// Something other than the server moved the window, such as a window manager. A menu, which AppKit
    /// moves along with its window, is not the user's to place.
    private func windowMoved(_ id: UInt32, to frame: CGRect) {
        // macOS moves the windows of a screen that goes away: `screen` follows, and they with it.
        let isOnScreen = mac.screens.contains { place(of: $0) == screen }
        guard !isArranging, isOnScreen, let server, let window = arrangement.windows[id],
              arrangement.presentations[id]?.isPopup == false
        else {
            return
        }
        let target = screen.place(of: window, movedTo: frame)
        server.moveWindow(window, to: target.origin, size: target.size, isSnapped: false)
    }

    // MARK: - The session window

    private func refreshSessionWindow() {
        guard let sessionWindow, isSessionWindowIn != showsSessionWindow else {
            return
        }
        isSessionWindowIn = showsSessionWindow
        if isSessionWindowIn {
            hasKeyboard ? mac.makeKeyAndOrderFront(sessionWindow) : sessionWindow.orderFront(nil)
            return
        }
        takeAway(sessionWindow) {
            sessionWindow.orderOut(nil)
        }
        isKeyboardFree = true
    }

    private func giveFreeKeyboard() {
        // The user may have gone elsewhere since, and the session window may be back.
        guard isKeyboardFree, hasKeyboard, sessionWindow == nil || !isSessionWindowIn else {
            return
        }
        // AppKit may have given one of them the keyboard already. A menu does not take it.
        guard let id = keyWindowID ?? idsFromFront.first(where: { arrangement.presentations[$0]?.isPopup == false }),
              let front = presenters[id]?.window
        else {
            return
        }
        isKeyboardFree = false
        arrange {
            mac.makeKey(front)
        }
        // The one the server activated gets the keyboard once it has its picture. When it activated
        // none of the windows that come in the session window's place, it is told of this one.
        if arrangement.windowToActivate == nil, hasKeyWindow {
            tellServer(ofKeyWindow: id, byClick: false)
        }
    }

    private func scheduleFinish() {
        guard isFinished else {
            finishTimer?.cancel()
            finishTimer = nil
            return
        }
        if finishTimer == nil {
            finishTimer = mac.after(timeWithoutWindow) { [weak self] in
                self?.onFinish?()
            }
        }
    }
}

/// What the windows of a RemoteApp session ask of its server: `RDPRemoteAppSession`, or a test's
/// stand-in.
protocol RDPRemoteAppWindowServer: AnyObject {
    var isEnhanced: Bool { get }
    var roundsCorners: Bool { get }
    @discardableResult
    func setActive(_ isActive: Bool, window id: UInt32) -> Bool
    @discardableResult
    func perform(_ command: RDPRemoteAppSession.WindowCommand, onWindow id: UInt32) -> Bool
    @discardableResult
    func moveWindow(
        _ window: RDPRemoteAppWindow,
        to origin: RDPRemoteAppPoint,
        size: RDPRemoteAppSize,
        isSnapped: Bool
    ) -> Bool
}

extension RDPRemoteAppSession: RDPRemoteAppWindowServer {}

extension NSScreen {
    /// Tells this screen from the others for as long as it is connected.
    fileprivate var number: NSNumber? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    }
}
#endif
