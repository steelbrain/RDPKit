import AppKit
import RDPKit
import RDPKitAppKit

/// What the windows of a RemoteApp session ask of its server: `RDPRemoteAppSession`, or a test's
/// stand-in.
protocol RemoteAppWindowServer: AnyObject {
    var isEnhanced: Bool { get }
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

extension RDPRemoteAppSession: RemoteAppWindowServer {}

/// Shows the windows of a RemoteApp session, each in an `NSWindow` of the app, so all of them are
/// under its one Dock icon. `RemoteAppWindowModel` decides what each is to be, from the events the
/// session hands to `handle(_:)`; this makes it so. The session window, which has the desktop's
/// picture and the connection's status, stays the session view controller's.
@MainActor
final class RemoteAppWindowsController: NSObject {
    /// How long a session goes on without a window. A program can close its splash screen a while
    /// before it opens its main window, and no server says that a program has ended. Windows ends
    /// such a session itself after about as long.
    static let timeWithoutWindow: Duration = .seconds(20)

    /// Called when one of the session's windows got the keyboard, or lost it.
    var onKeyWindowChange: (() -> Void)?
    /// Called once the last window has been gone for `timeWithoutWindow`.
    var onFinish: (() -> Void)?
    /// The session window, which this brings in and takes away.
    weak var desktopWindow: NSWindow?
    /// Whether the user wants to see the session window beside the program's windows.
    var isDesktopRequested = false {
        didSet {
            refresh()
        }
    }

    /// The screen the server's desktop is laid over.
    private(set) var screen = RDPRemoteAppScreen(frame: .zero, pixelsPerPoint: 1)
    private var screenNumber: NSNumber?

    var inputSession: RDPInputSession? {
        didSet {
            for controller in controllers.values {
                controller.inputView.inputSession = inputSession
            }
        }
    }

    var keyboard = RDPKeyboard.unitedStates {
        didSet {
            for controller in controllers.values {
                controller.inputView.keyboard = keyboard
            }
        }
    }

    var usesMacLayoutForText = false {
        didSet {
            for controller in controllers.values {
                controller.inputView.usesMacLayoutForText = usesMacLayoutForText
            }
        }
    }

    private let programName: String
    /// Whether a window came in or the server said its order since `order()`.
    private var needsOrdering = false
    private var model: RemoteAppWindowModel
    private var server: (any RemoteAppWindowServer)?
    private var controllers: [UInt32: RemoteAppWindowController] = [:]
    private var layout: RDPServerLayout?
    /// The latest pictures, of the desktop under nil and of each window: a server sends one only when
    /// it changes, and a window can be made after it came.
    private var latestFrames: [UInt64?: RDPDecodedFramePresentation] = [:]
    private var showsDesktop = true
    private var isDesktopIn = true
    /// While this moves windows, what AppKit reports of them is no doing of the user's.
    private var isArranging = false
    /// A window of the app's that AppKit gave the keyboard when the session's window with it closed.
    private weak var substituteKeyWindow: NSWindow?
    private var finishTask: Task<Void, Never>?

    init(programName: String) {
        self.programName = programName
        model = RemoteAppWindowModel(untitledWindowTitle: programName)
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidUnhide(_:)),
            name: NSApplication.didUnhideNotification,
            object: nil
        )
    }

    /// Whether windows of the program show, or are in the Dock.
    var hasWindows: Bool {
        controllers.values.contains(where: \.isIn)
    }

    /// Whether the session had a window to show, of which the session window presents no picture.
    var hadWindow: Bool {
        model.hadWindow
    }

    /// Whether the program's last window has closed: a session that ends now is no surprise.
    var isFinished: Bool {
        model.isFinished
    }

    /// Whether the session still waits for the program's first window, with nothing to answer before.
    var isStarting: Bool {
        !model.hadWindow && model.isDesktopMonitored != false
    }

    var hasKeyWindow: Bool {
        controllers.values.contains(where: \.window.isKeyWindow)
    }

    /// Lays the server's desktop over `screen` from now on.
    func show(on screen: NSScreen) {
        screenNumber = screen.number
        self.screen = RDPRemoteAppScreen(screen)
        refresh()
    }

    /// After a change of the Mac's screens: returns what the desktop is to follow, on the same
    /// screen or, once that is gone, on the main one; nil when nothing changed for the windows.
    func followScreen() -> RDPRemoteAppScreen? {
        let screens = NSScreen.screens
        guard let next = screens.first(where: { $0.number == screenNumber }) ?? screens.first,
              RDPRemoteAppScreen(next) != screen
        else {
            return nil
        }
        show(on: next)
        return screen
    }

    func attach(_ server: any RemoteAppWindowServer) {
        self.server = server
        refresh()
    }

    /// The session has ended, or another begins: all its windows go.
    func reset() {
        finishTask?.cancel()
        finishTask = nil
        for controller in controllers.values {
            remove(controller)
        }
        server = nil
        inputSession = nil
        layout = nil
        latestFrames = [:]
        model = RemoteAppWindowModel(untitledWindowTitle: programName)
        showsDesktop = true
        isDesktopRequested = false
    }

    func handle(_ event: RDPRemoteAppEvent) {
        model.apply(event)
        switch event {
        case let .windowDeleted(id):
            latestFrames[UInt64(id)] = nil
        case .windowOrderChanged, .activeWindowChanged:
            needsOrdering = true
        default:
            break
        }
        refresh()
    }

    func updateLayout(_ layout: RDPServerLayout) {
        self.layout = layout
        refresh()
    }

    func present(_ presentation: RDPDecodedFramePresentation) {
        latestFrames[presentation.frame.windowMapping?.windowID] = presentation
        for controller in controllers.values {
            controller.present(presentation)
        }
    }

    // MARK: - Windows

    /// Brings the `NSWindow`s to what the model says. While the app is hidden that waits, as AppKit
    /// unhides an app that brings in a window.
    private func refresh() {
        if !NSApp.isHidden {
            refreshWindows()
        }
        showsDesktop = model.showsDesktop(
            isShown: showsDesktop,
            hasVisibleWindow: hasWindows,
            isRequested: isDesktopRequested
        )
        if !NSApp.isHidden {
            refreshDesktop()
        }
        scheduleFinish()
    }

    @objc private func applicationDidUnhide(_: Notification) {
        refresh()
    }

    private func refreshWindows() {
        let presentations = model.presentations
        for controller in controllers.values where presentations[controller.id] == nil {
            remove(controller)
        }
        let ids = model.idsFromParents
        arrange {
            for id in ids {
                if let window = model.windows[id], let presentation = presentations[id] {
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

    private func update(_ window: RDPRemoteAppWindow, as presentation: RemoteAppWindowPresentation) {
        let controller = controllers[window.id] ?? makeController(for: window)
        controllers[window.id] = controller
        let canShowPictures = controller.update(
            window,
            as: presentation,
            isEnhanced: server?.isEnhanced == true,
            layout: layout,
            screen: screen
        )
        if canShowPictures {
            for frame in latestFrames.values {
                controller.present(frame)
            }
        }
    }

    private func makeController(for remoteWindow: RDPRemoteAppWindow) -> RemoteAppWindowController {
        let id = remoteWindow.id
        let controller = RemoteAppWindowController(remoteWindow)
        controller.inputView.keyboard = keyboard
        controller.inputView.usesMacLayoutForText = usesMacLayoutForText
        controller.inputView.inputSession = inputSession
        controller.onReady = { [weak self] in
            // Not while `refresh` hands the window its first picture.
            DispatchQueue.main.async {
                self?.refresh()
            }
        }
        controller.onMinimized = { [weak self] in
            self?.needsOrdering = true
            self?.refresh()
        }
        controller.onCommand = { [weak self] command in
            self?.server?.perform(command, onWindow: id)
        }
        controller.onBecomeKey = { [weak self] byClick in
            self?.windowBecameKey(id, byClick: byClick)
        }
        controller.onResignKey = { [weak self] in
            self?.windowResignedKey()
        }
        controller.onMove = { [weak self] frame in
            self?.windowMoved(id, to: frame)
        }
        return controller
    }

    private func remove(_ controller: RemoteAppWindowController) {
        controllers[controller.id] = nil
        takeAway(controller.window) {
            controller.close()
        }
    }

    /// Attaches dialogs and menus to the windows they belong to, which keeps them in front, and
    /// brings in the windows that are ready.
    private func attachAndShow(_ ids: [UInt32], as presentations: [UInt32: RemoteAppWindowPresentation]) {
        func parentWindow(of id: UInt32) -> NSWindow? {
            presentations[id]?.parentID.flatMap { controllers[$0]?.window }
        }
        // Belonging to a window that is not on the screen would take it off there.
        func isParentOnScreen(of id: UInt32) -> Bool {
            presentations[id]?.parentID.flatMap { controllers[$0]?.isOnScreen } ?? false
        }
        // First, so that two windows that change places are never each other's child.
        for (id, controller) in controllers {
            if let parent = controller.window.parent, parent !== parentWindow(of: id) {
                parent.removeChildWindow(controller.window)
            }
        }
        for id in ids {
            guard let controller = controllers[id], let presentation = presentations[id],
                  controller.isReady(as: presentation)
            else {
                continue
            }
            let parent = isParentOnScreen(of: id) ? parentWindow(of: id) : nil
            if !controller.isIn {
                controller.show(in: parent)
                needsOrdering = true
            } else if let parent, controller.isOnScreen, controller.window.parent == nil {
                parent.addChildWindow(controller.window, ordered: .above)
            }
            controller.list(as: presentation.isListed ? presentation.title : nil)
        }
    }

    /// Puts the windows in the server's order. Dialogs and menus come along with their parents.
    private func order() {
        guard needsOrdering else {
            return
        }
        needsOrdering = false
        for move in model.reordering(of: idsFromFront) {
            if let window = controllers[move.id]?.window, let other = controllers[move.behind]?.window {
                window.order(.below, relativeTo: other.windowNumber)
            }
        }
    }

    /// The windows on the screen that belong to no other, from front to back.
    private var idsFromFront: [UInt32] {
        let shown = controllers.values.filter(\.isOnScreen)
        let ids = Dictionary(uniqueKeysWithValues: shown.map { (ObjectIdentifier($0.window), $0.id) })
        return NSApp.orderedWindows.compactMap { window in
            window.isVisible && window.parent == nil ? ids[ObjectIdentifier(window)] : nil
        }
    }

    // MARK: - Focus

    /// Whether the user is with this session, so that a window its server activates gets the
    /// keyboard rather than taking it from another window.
    private var hasKeyboard: Bool {
        guard NSApp.isActive else {
            return false
        }
        guard let keyWindow = NSApp.keyWindow else {
            return true
        }
        return isOwn(keyWindow) || keyWindow === substituteKeyWindow
    }

    private func isOwn(_ window: NSWindow) -> Bool {
        window === desktopWindow || controllers.values.contains { $0.window === window }
    }

    /// Takes one of the session's windows off the screen. The keyboard AppKit then gives another of
    /// the app's windows is still the session's.
    private func takeAway(_ window: NSWindow, by close: () -> Void) {
        let hadKeyboard = window.isKeyWindow
        arrange(close)
        if hadKeyboard {
            substituteKeyWindow = NSApp.keyWindow
            model.keyWindowClosed()
        }
    }

    /// Brings the window the server activated to the front, once it is there.
    private func followServer() {
        guard let id = model.windowToActivate, let controller = controllers[id], controller.isIn,
              controller.isOnScreen || controller.isInDock
        else {
            return
        }
        model.followedServer()
        if hasKeyboard, controller.isOnScreen {
            arrange {
                controller.window.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func windowBecameKey(_ id: UInt32, byClick: Bool) {
        if !isArranging {
            substituteKeyWindow = nil
            if model.windowBecameKey(id, byClick: byClick) {
                server?.setActive(true, window: id)
            }
        }
        onKeyWindowChange?()
    }

    private func windowResignedKey() {
        // AppKit says which window has the keyboard next only after this.
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            let isWithSession = NSApp.keyWindow.map { self.isOwn($0) || $0 === self.substituteKeyWindow } ?? false
            if !isWithSession, let id = model.keyboardLeft() {
                server?.setActive(false, window: id)
            }
            onKeyWindowChange?()
        }
    }

    // MARK: - Places

    /// Something other than the server moved the window, such as a window manager.
    private func windowMoved(_ id: UInt32, to frame: CGRect) {
        // macOS moves the windows of a screen that goes away: `screen` follows, and they with it.
        let isOnScreen = NSScreen.screens.contains { RDPRemoteAppScreen($0) == screen }
        guard !isArranging, isOnScreen, let server, let window = model.windows[id] else {
            return
        }
        let place = screen.place(of: window, movedTo: frame)
        server.moveWindow(window, to: place.origin, size: place.size, isSnapped: false)
    }

    // MARK: - The session window

    private func refreshDesktop() {
        guard let desktopWindow, isDesktopIn != showsDesktop else {
            return
        }
        isDesktopIn = showsDesktop
        if isDesktopIn {
            hasKeyboard ? desktopWindow.makeKeyAndOrderFront(nil) : desktopWindow.orderFront(nil)
            return
        }
        takeAway(desktopWindow) {
            desktopWindow.orderOut(nil)
        }
        guard hasKeyboard, !hasKeyWindow, let front = idsFromFront.first.flatMap({ controllers[$0]?.window }) else {
            return
        }
        if model.windowToActivate == nil {
            // The server activated none of the windows that come in its place, and is told of this one.
            front.makeKey()
        } else {
            // The one it activated gets the keyboard once it has its picture.
            arrange {
                front.makeKey()
            }
        }
    }

    private func scheduleFinish() {
        guard model.isFinished else {
            finishTask?.cancel()
            finishTask = nil
            return
        }
        if finishTask == nil {
            finishTask = Task { [weak self] in
                try? await Task.sleep(for: Self.timeWithoutWindow)
                guard !Task.isCancelled else {
                    return
                }
                self?.onFinish?()
            }
        }
    }
}

extension NSScreen {
    /// Tells this screen from the others for as long as it is connected.
    fileprivate var number: NSNumber? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    }
}

extension RDPRemoteAppScreen {
    /// `screen` without the menu bar and the Dock, so a window maximized on the server stays clear of
    /// them, at the screen's own scale.
    @MainActor
    init(_ screen: NSScreen) {
        self.init(frame: screen.visibleFrame, pixelsPerPoint: screen.backingScaleFactor)
    }

    /// The desktop to ask the server for.
    var displayRequest: RDPDisplayRequest {
        RDPDisplayRequest(pointSize: frame.size, backingScaleFactor: pixelsPerPoint)
    }
}
