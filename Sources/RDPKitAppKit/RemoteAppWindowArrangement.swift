#if os(macOS)
import Foundation
import RDPKit

/// What the Mac shows for one remote window: the decisions of `RDPRemoteAppWindowArrangement`.
struct RDPRemoteAppWindowPresentation: Equatable {
    var title: String
    /// The remote window it belongs to and stays in front of, as a dialog or a menu does.
    var parentID: UInt32?
    /// A menu, a tooltip or the like. The keyboard stays with the window it belongs to, and the server
    /// gets the pointer's moves over it all the same, as a menu follows them.
    var isPopup: Bool
    /// Whether the Window menu lists it, and with it the Dock icon's menu.
    var isListed: Bool
    var isMinimized: Bool
    /// How round the server draws the window's corners, in points; 0 for square ones, and for a
    /// server that sends what is outside them clear.
    var cornerRadius: CGFloat = 0
    /// Whether the mouse goes to what is behind the window, as in Windows.
    var isClickedThrough = false

    /// Whether the user is to see the window even while the server sends no picture of it: a
    /// program's window or a dialog, which may wait for an answer. Not a menu, nor a helper of
    /// Windows' own, such as the one over half the screen while a window is dragged near its top.
    var showsWithoutPicture: Bool {
        isListed || (parentID != nil && !isPopup)
    }
}

/// The windows of a RemoteApp session as its server tells of them, and what follows for the Mac:
/// which of them get an `NSWindow` and of what kind, their order, and which one has the keyboard.
/// It decides and touches no window, `RDPRemoteAppWindowsController` does.
struct RDPRemoteAppWindowArrangement {
    /// The title of a window that has none, as most have for a moment at first.
    var untitledWindowTitle: String
    private(set) var windows: [UInt32: RDPRemoteAppWindow] = [:]
    /// The server's windows from front to back, with ones it never sent.
    private(set) var order: [UInt32] = []
    /// Whether that is from before a switch the server made and has yet to speak of.
    private var isOrderOutdated = false
    /// Nil until the server says.
    private(set) var isDesktopMonitored: Bool?
    private(set) var focus = RDPRemoteAppFocus()
    var isWaitingForAnswers: Bool {
        focus.isWaiting
    }

    /// The windows the server was told to minimize a moment ago.
    private var minimizeRequests: Set<UInt32> = []
    /// The windows it hid that are minimized to the user.
    private var hiddenAsMinimized: Set<UInt32> = []
    /// The windows it hid a moment ago, which may yet turn out to be minimized.
    private var leaving: Set<UInt32> = []
    /// The windows the user has seen, on the screen or in the Dock.
    private var seen: Set<UInt32> = []
    /// The windows the server has had active.
    private var onceActive: Set<UInt32> = []
    /// `RDPRemoteAppSession.roundsCorners`.
    var roundsCorners = false

    init(untitledWindowTitle: String) {
        self.untitledWindowTitle = untitledWindowTitle
    }

    mutating func apply(_ event: RDPRemoteAppEvent) {
        switch event {
        case let .windowCreated(window), let .windowUpdated(window):
            followMinimizing(to: window)
            windows[window.id] = window
        case let .windowDeleted(id):
            windows[id] = nil
            minimizeRequests.remove(id)
            hiddenAsMinimized.remove(id)
            leaving.remove(id)
            seen.remove(id)
            onceActive.remove(id)
        case let .windowOrderChanged(order):
            self.order = order
            isOrderOutdated = false
        case let .activeWindowChanged(id):
            focus.serverActivated(id)
            if let id {
                onceActive.insert(id)
            }
        case let .desktopMonitoringChanged(isMonitored):
            isDesktopMonitored = isMonitored
        default:
            break
        }
    }

    /// The windows that get an `NSWindow`. The others are hidden, or of no size, as two of Windows'
    /// own are in every session.
    var presentations: [UInt32: RDPRemoteAppWindowPresentation] {
        windows.filter { isShown($0.value) }.mapValues(presentation(of:))
    }

    /// Whether the window gets an `NSWindow`.
    func isToShow(_ id: UInt32) -> Bool {
        windows[id].map(isShown) == true
    }

    private func isShown(_ window: RDPRemoteAppWindow) -> Bool {
        (window.showState != .hidden || hiddenAsMinimized.contains(window.id) || leaving.contains(window.id))
            && !window.isCloaked && window.size.width > 0 && window.size.height > 0
    }

    // MARK: - Minimizing

    /// The server is told to minimize the window. It has `RDPRemoteAppFocus.timeToAnswer` to do so,
    /// `minimizeRequestEnded(_:)` tells when that is over.
    mutating func requestedMinimize(_ id: UInt32) {
        minimizeRequests.insert(id)
    }

    mutating func minimizeRequestEnded(_ id: UInt32) {
        minimizeRequests.remove(id)
    }

    /// The window is on the screen or in the Dock.
    mutating func windowCameIn(_ id: UInt32) {
        seen.insert(id)
    }

    /// How long a window the server hides stays for the server to say that it is minimized. One that
    /// closes is deleted by then, and gone at once.
    static let timeToLeave: Duration = .milliseconds(250)

    /// Whether the window goes `timeToLeave` from now, `windowLeft(_:)`.
    func isLeaving(_ id: UInt32) -> Bool {
        leaving.contains(id)
    }

    mutating func windowLeft(_ id: UInt32) {
        leaving.remove(id)
    }

    /// Some windows are hidden as they are minimized. Gone from the Mac they would leave the user
    /// nothing to bring them back by, as notification icons are not shown, and the program running
    /// unseen.
    ///
    /// - xrdp 0.10.1 answers a request to minimize a window by saying that it is hidden, 12 ms later,
    ///   and one to restore it by saying that it is there again (observed live).
    /// - A program on Windows can go to the notification area when it is minimized, also by the button
    ///   in its own title bar. Windows Server 2025 says that its window is hidden, and puts it where
    ///   it has the minimized ones, before that or up to 80 ms after it (observed live). A window that
    ///   goes there as it is closed keeps its place.
    private mutating func followMinimizing(to window: RDPRemoteAppWindow) {
        let id = window.id
        let before = windows[id]?.showState
        let wasRequested = before != window.showState && minimizeRequests.remove(id) != nil
        guard window.showState == .hidden else {
            hiddenAsMinimized.remove(id)
            leaving.remove(id)
            return
        }
        if wasRequested && before != .minimized || seen.contains(id) && isAtMinimizedPlace(window) {
            hiddenAsMinimized.insert(id)
            leaving.remove(id)
        } else if before == .normal || before == .maximized, seen.contains(id), window.style & WindowStyle.minimizable != 0, parentID(of: window) == nil {
            leaving.insert(id)
        }
    }

    /// Whether the window is where Windows puts the minimized ones, but for a border: at
    /// -32,000, -32,000 times the desktop's scale. No monitor is that far out.
    private func isAtMinimizedPlace(_ window: RDPRemoteAppWindow) -> Bool {
        window.origin.x < -30_000 && window.origin.y < -30_000
    }

    private func presentation(of window: RDPRemoteAppWindow) -> RDPRemoteAppWindowPresentation {
        let parentID = parentID(of: window)
        let title = title(of: window)
        let isPopup = isPopup(window)
        return RDPRemoteAppWindowPresentation(
            title: title.isEmpty ? untitledWindowTitle : title,
            parentID: parentID,
            isPopup: isPopup,
            // Windows says of dialogs and menus too that they have a taskbar button.
            isListed: window.hasTaskbarButton && parentID == nil && !isPopup
                && window.extendedStyle & (WindowStyle.toolWindow | WindowStyle.noActivate) == 0,
            isMinimized: window.showState == .minimized || hiddenAsMinimized.contains(window.id),
            cornerRadius: cornerRadius(of: window),
            isClickedThrough: window.extendedStyle & WindowStyle.clickedThrough == WindowStyle.clickedThrough
        )
    }

    /// What Windows Server 2025 draws at 100 % and 200 %, in the server's pixels at 100 %, which are
    /// points: a tool window and a menu of Windows' own have the small corners, all others with a
    /// frame the large ones, and a maximized window none (observed live).
    ///
    /// No style says for sure that a window has a frame. One without it that is no popup window
    /// either, such as a splash screen, loses the outermost pixels of its square corners, and so
    /// does one whose program keeps them square.
    private func cornerRadius(of window: RDPRemoteAppWindow) -> CGFloat {
        guard roundsCorners, window.showState != .maximized, window.style & WindowStyle.child == 0 else {
            return 0
        }
        if window.extendedStyle & WindowStyle.toolWindow != 0 {
            return 4
        }
        // Such as the menus of Windows Forms. With a title it has a caption, and so a frame.
        return isFrameless(window) && window.style & WindowStyle.popup != 0 && title(of: window).isEmpty ? 0 : 8
    }

    private func title(of window: RDPRemoteAppWindow) -> String {
        window.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The nearest owner that shows. One the server never sends, as those of xrdp's main windows,
    /// or that is hidden, as some programs' main windows have, leaves a window on its own; so do
    /// owners that own each other.
    private func parentID(of window: RDPRemoteAppWindow) -> UInt32? {
        guard let parentID = shownOwnerID(of: window) else {
            return nil
        }
        var visited: Set<UInt32> = []
        var ancestorID: UInt32? = parentID
        while let id = ancestorID, visited.insert(id).inserted {
            guard id != window.id else {
                return nil
            }
            ancestorID = windows[id].flatMap(shownOwnerID(of:))
        }
        return parentID
    }

    private func shownOwnerID(of window: RDPRemoteAppWindow) -> UInt32? {
        var visited: Set<UInt32> = [window.id]
        var ownerID = window.ownerID
        while let id = ownerID, visited.insert(id).inserted, let owner = windows[id] {
            guard !isShown(owner) else {
                return id
            }
            ownerID = owner.ownerID
        }
        return nil
    }

    /// Whether the window leaves the keyboard with another. Windows never sends whether a window has a
    /// caption, so a dialog without a close box is told from a menu by its title (observed live).
    private func isPopup(_ window: RDPRemoteAppWindow) -> Bool {
        if window.extendedStyle & WindowStyle.noActivate != 0 {
            return true
        }
        guard isFrameless(window) else {
            return false
        }
        if window.extendedStyle & WindowStyle.toolWindow != 0 {
            // Windows' own menus, and xrdp's, which have a title. Windows makes none of its own the
            // active window: one that has been, is a program's window that belongs to no other. The
            // user comes back to it from another app, too, when none is active.
            return window.ownerID != nil || !onceActive.contains(window.id)
        }
        // Such as the menus of Windows Forms. One can come before the window it belongs to. An owner
        // that is hidden is that of a main window.
        guard window.style & WindowStyle.popup != 0, title(of: window).isEmpty, let ownerID = window.ownerID else {
            return false
        }
        return windows[ownerID] == nil || parentID(of: window) != nil
    }

    /// Whether the window has neither a close box nor an edge to resize it by.
    private func isFrameless(_ window: RDPRemoteAppWindow) -> Bool {
        window.style & (WindowStyle.systemMenu | WindowStyle.resizable) == 0
    }

    // MARK: - Focus

    /// The window that takes the keyboard while the server has `id` active: that window, or the one
    /// its menu belongs to. Nil when it does not show.
    func keyboardWindowID(for id: UInt32?) -> UInt32? {
        let presentations = presentations
        // Parents have no cycles.
        var next = id
        while let id = next {
            guard let presentation = presentations[id] else {
                return nil
            }
            guard presentation.isPopup else {
                return id
            }
            next = presentation.parentID
        }
        return nil
    }

    /// The user turned to a window here. Returns whether to tell the server, which sees a click by
    /// itself: activating the window again after that could close the menu the click opened.
    ///
    /// The server's answer is then awaited: `timeToAnswerEnded()` after `RDPRemoteAppFocus.timeToAnswer`.
    mutating func windowBecameKey(_ id: UInt32, byClick: Bool) -> Bool {
        focus.userActivated(id, activeWindowID: keyboardWindowID(for: focus.activeWindowID), byClick: byClick)
    }

    /// The window the user is to get in place of one that is disabled, as those behind a modal dialog
    /// are: the dialog in front of it, or where the click leaves the keyboard. Windows Server 2025 says
    /// nothing of a click it does not follow, and gives a disabled window the keyboard, which then does
    /// nothing, when it is told to (both observed live).
    func windowInstead(of id: UInt32, byClick: Bool) -> UInt32? {
        guard isDisabled(id) else {
            return nil
        }
        let presentations = presentations
        let dialogID = idsFromFront(of: presentations).first { dialogID in
            guard let dialog = presentations[dialogID], !dialog.isPopup, !dialog.isMinimized, !isDisabled(dialogID) else {
                return false
            }
            // Parents have no cycles.
            var ownerID = dialog.parentID
            while let next = ownerID, next != id {
                ownerID = presentations[next]?.parentID
            }
            return ownerID == id
        }
        let otherID = dialogID ?? (byClick ? keyboardWindowID(for: focus.wantedWindowID) : nil)
        return otherID == id ? nil : otherID
    }

    private func isDisabled(_ id: UInt32) -> Bool {
        windows[id].map { $0.style & WindowStyle.disabled != 0 } == true
    }

    /// The keyboard went to a window that is none of the session's. Returns the remote window to
    /// deactivate.
    mutating func keyboardLeft() -> UInt32? {
        focus.keyboardLeft().flatMap { windows[$0] == nil ? nil : $0 }
    }

    /// The window the server activated last, for the Mac to bring to the front as soon as it shows;
    /// nil once `followedServer()`, or when the user turned to another window since. A dialog can
    /// come without its title at first and pass for a menu: the keyboard goes to it once it does not.
    var windowToActivate: UInt32? {
        let id = keyboardWindowID(for: focus.windowToActivate)
        return id == focus.followedWindowID ? nil : id
    }

    mutating func followedServer() {
        focus.followedServer(to: keyboardWindowID(for: focus.windowToActivate))
    }

    /// The window with the keyboard went: the one the server has active is to get it.
    mutating func keyWindowClosed() {
        focus.followAgain()
    }

    /// A switch to tell the server of once more, which it lost.
    mutating func takeLostSwitch() -> UInt32? {
        focus.takeLostSwitch()
    }

    /// The server has had its time to answer the user's last switch. Returns a window to tell it of.
    /// `keyWindowID` is the one with the keyboard here.
    mutating func timeToAnswerEnded(keyWindowID: UInt32?) -> UInt32? {
        let activeWindowID = focus.activeWindowID
        let id = focus.timeToAnswerEnded(keyWindowID: keyWindowID, keyboardWindowID: keyboardWindowID(for: activeWindowID))
        isOrderOutdated = isOrderOutdated || focus.activeWindowID != activeWindowID
        return id
    }

    // MARK: - Order

    /// The windows to show, from back to front, but for each one the window it belongs to comes
    /// before it: AppKit moves a window's dialogs along with it, so they are placed after it.
    var idsFromParents: [UInt32] {
        let presentations = presentations
        // How many windows each belongs to, itself or through others.
        var depths: [UInt32: Int] = [:]
        for id in presentations.keys {
            var chain: [UInt32] = []
            var next: UInt32? = id
            // Parents have no cycles.
            while let id = next, depths[id] == nil {
                chain.append(id)
                next = presentations[id]?.parentID
            }
            var depth = next.flatMap { depths[$0] }.map { $0 + 1 } ?? 0
            for id in chain.reversed() {
                depths[id] = depth
                depth += 1
            }
        }
        let levels = Dictionary(grouping: idsFromFront(of: presentations).reversed()) { depths[$0] ?? 0 }
        return levels.sorted { $0.key < $1.key }.flatMap(\.value)
    }

    /// One the server has yet to put in its order is new, and in front.
    private func idsFromFront(of presentations: [UInt32: RDPRemoteAppWindowPresentation]) -> [UInt32] {
        let places = places
        return presentations.keys.sorted { (places[$0] ?? -1, $1) < (places[$1] ?? -1, $0) }
    }

    /// Each window's place in the order, from the front.
    private var places: [UInt32: Int] {
        Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// How to bring `shown`, the session's windows on the Mac from front to back, into the server's
    /// order: each window to put right in front of another, in turn. Clicks land where the server has
    /// the windows, so what the user sees in front has to be in front there.
    ///
    /// None goes further back, where another app's window or one of the app's own could cover it, and
    /// none gets in front of those that cover all of `shown`. Windows the server says nothing of stay
    /// out of it, and so does a switch of the user's own that the server has not answered yet.
    func reordering(of shown: [UInt32]) -> [(id: UInt32, inFrontOf: UInt32)] {
        let places = places
        var current = shown.filter { places[$0] != nil }
        let wanted = current.sorted { (places[$0] ?? 0) < (places[$1] ?? 0) }
        guard wanted != current, !isOrderOutdated, focus.isAnswered(byFrontWindow: wanted.first) else {
            return []
        }
        var moves: [(id: UInt32, inFrontOf: UInt32)] = []
        // From the back: the window behind is where it stays by then.
        for (behind, id) in zip(wanted.reversed(), wanted.reversed().dropFirst()) {
            guard let from = current.firstIndex(of: id), let to = current.firstIndex(of: behind), from > to else {
                continue
            }
            current.remove(at: from)
            current.insert(id, at: to)
            moves.append((id, behind))
        }
        return moves
    }

    // MARK: - The window with the desktop

    /// Whether the session window shows, with the desktop's picture and the connection's status.
    /// It does until the first window, and while the server waits for the user at its logon or lock
    /// screen or an administrator prompt, when there are no windows. Once windows showed it stays
    /// away between two of them, as between a program's splash screen and its main window.
    ///
    /// `isRequested` is whether the user asked for it beside the program's windows.
    func showsDesktop(isShown: Bool, hasVisibleWindow: Bool, isRequested: Bool) -> Bool {
        if isDesktopMonitored == false || isRequested {
            return true
        }
        return isShown && !hasVisibleWindow
    }
}

/// Which of the session's windows is active, as the server and the Mac tell each other. Either can
/// switch at any time, and the server's answer to a switch comes after the user may have made the
/// next one: going back to it would have the two undo each other.
///
/// What is typed goes to the window the server has active, so the two must agree in the end, and
/// not every switch gets an answer:
///
/// - Windows Server 2025 loses a switch it is told of while it makes another (observed live). It is
///   told again.
/// - It loses one, too, that comes up to 30 ms after the keyboard left: then no window is active, which
///   is its last word (observed live: so it was in 19 of 60 turns, and in none where its last word was
///   a window). It is told again.
/// - Weston says which window is active when it next draws, whenever that is (observed live, and
///   `rdp_rail_notify_window_zorder_change` in its rdprail.c). It has made the switch.
/// - xrdp never says.
///
/// So the keyboard stays where the user put it, unless the server says otherwise.
struct RDPRemoteAppFocus {
    /// How long a server has for its answer.
    static let timeToAnswer: Duration = .seconds(1)

    /// One of the user's.
    private struct Switch {
        var id: UInt32
        /// Not told of a click, which it sees by itself.
        var isTold: Bool
    }

    /// The window the server has active, by its word or, where that does not come, by what it was
    /// told.
    private(set) var activeWindowID: UInt32?
    /// Whether the server says which window is active.
    private(set) var isNamedByServer = false
    /// Whether its last word is that none is.
    private var isNoneActive = false
    /// The switches the server has not answered.
    private var openSwitches: [Switch] = []
    private var lostWindowID: UInt32?
    /// Whether the server was told again since the user's last switch, as it had none active.
    private var wasToldAgain = false
    /// Whether the server was told that the keyboard left: whatever it says until it hears of the
    /// next window can be from before that.
    private var isAway = false
    /// The window the server activated last, until the user turns to another.
    fileprivate private(set) var windowToActivate: UInt32? {
        didSet {
            followedWindowID = nil
        }
    }

    /// The one that got the keyboard for it.
    fileprivate private(set) var followedWindowID: UInt32?

    mutating func serverActivated(_ id: UInt32?) {
        isNoneActive = id == nil
        // Windows repeats it with every change of its windows: nothing new, nor an answer to a switch
        // away and back.
        guard id != activeWindowID else {
            return
        }
        activeWindowID = id
        isNamedByServer = isNamedByServer || id != nil
        if let answered = openSwitches.firstIndex(where: { $0.id == id }) {
            openSwitches.removeSubrange(...answered)
            if let last = openSwitches.last, last.isTold, last.id != id {
                lostWindowID = last.id
            }
        } else if id != nil {
            // The server's own choice, such as a dialog in front of the window asked for. With none it
            // answers that the keyboard left, which it had before.
            openSwitches = []
        }
        windowToActivate = openSwitches.isEmpty ? id : nil
    }

    /// `activeWindowID` is the one that takes the keyboard for the server's active window.
    fileprivate mutating func userActivated(_ id: UInt32, activeWindowID: UInt32?, byClick: Bool) -> Bool {
        windowToActivate = nil
        guard isAway || id != (openSwitches.last?.id ?? activeWindowID) else {
            return false
        }
        isAway = false
        wasToldAgain = false
        openSwitches.append(Switch(id: id, isTold: !byClick))
        return !byClick
    }

    fileprivate var isWaiting: Bool {
        !openSwitches.isEmpty
    }

    /// The window that is active once the server has done as the user did.
    fileprivate var wantedWindowID: UInt32? {
        openSwitches.last?.id ?? activeWindowID
    }

    /// With the server's word for one switch, a later one may be lost. If it is not, being told twice
    /// changes nothing.
    fileprivate mutating func takeLostSwitch() -> UInt32? {
        defer { lostWindowID = nil }
        return lostWindowID
    }

    /// Takes the user's last switch for made if the server was told, and has it told of a click it did
    /// not follow, and once more of the window with the keyboard here if it has none active.
    /// `keyboardWindowID` is the window that takes the keyboard for the server's active one.
    fileprivate mutating func timeToAnswerEnded(keyWindowID: UInt32?, keyboardWindowID: UInt32?) -> UInt32? {
        let last = openSwitches.last
        openSwitches = []
        if isNoneActive, !wasToldAgain, let keyWindowID {
            wasToldAgain = true
            openSwitches = [Switch(id: keyWindowID, isTold: true)]
            return keyWindowID
        }
        guard let last, keyboardWindowID != last.id else {
            return nil
        }
        // One that never says could have a menu open by the click, which this would close.
        guard last.isTold || !isNamedByServer else {
            openSwitches = [Switch(id: last.id, isTold: true)]
            return last.id
        }
        activeWindowID = last.id
        return nil
    }

    fileprivate mutating func keyboardLeft() -> UInt32? {
        let id = wantedWindowID
        let (isNamedByServer, isNoneActive) = (isNamedByServer, isNoneActive)
        self = RDPRemoteAppFocus()
        self.isNamedByServer = isNamedByServer
        self.isNoneActive = isNoneActive
        isAway = id != nil
        return id
    }

    fileprivate mutating func followedServer(to id: UInt32?) {
        followedWindowID = id
    }

    fileprivate mutating func followAgain() {
        windowToActivate = activeWindowID
    }

    fileprivate func isAnswered(byFrontWindow id: UInt32?) -> Bool {
        openSwitches.isEmpty || openSwitches.last?.id == id
    }
}

/// Whether a remote window is minimized, as the server and the Mac tell each other.
struct RDPRemoteAppMinimizing {
    /// What the server said last.
    private(set) var isMinimized: Bool
    /// Whether the window here is in the Dock, or will be once AppKit has done all it was asked.
    private(set) var isInDock = false
    /// What AppKit was asked to do with the window and has yet to report, in turn. Its animations
    /// take a second, in which the server can change its mind: Windows can say "minimized" and
    /// "normal" within 10 ms (observed live).
    private var unreported: [Bool] = []

    init(isMinimized: Bool) {
        self.isMinimized = isMinimized
    }

    /// Whether the window is on the screen to stay. Ordering one that is on its way to the Dock keeps
    /// it out of there.
    var isOnScreen: Bool {
        !isInDock && unreported.isEmpty
    }

    /// Returns whether to minimize or restore the window here, if it is in. The server repeats its
    /// state with every change of a title, so only a change of state counts: the user may just have
    /// restored the window.
    mutating func serverSays(_ isMinimized: Bool, isIn: Bool) -> Bool {
        guard isMinimized != self.isMinimized else {
            return false
        }
        self.isMinimized = isMinimized
        return isIn && follow()
    }

    /// The window comes in. Returns whether to minimize it.
    mutating func comesIn() -> Bool {
        follow()
    }

    private mutating func follow() -> Bool {
        guard isInDock != isMinimized else {
            return false
        }
        isInDock = isMinimized
        unreported.append(isMinimized)
        return true
    }

    /// AppKit reports the window minimized or restored. Returns whether the user did it, for the
    /// server to be told.
    mutating func windowChanged(to isInDock: Bool) -> Bool {
        if let reported = unreported.firstIndex(of: isInDock) {
            unreported.removeSubrange(...reported)
            return false
        }
        // AppKit skipped what it has not reported by now.
        unreported = []
        guard isInDock != self.isInDock else {
            return false
        }
        self.isInDock = isInDock
        return true
    }
}

/// The Win32 window styles that tell windows apart (Window Styles and Extended Window Styles in the
/// Windows API). The shell gives tool windows and ones that are never activated no taskbar button.
private enum WindowStyle {
    static let popup: UInt32 = 0x8000_0000
    /// Of a window without a parent it is the list of a combo box.
    static let child: UInt32 = 0x4000_0000
    static let disabled: UInt32 = 0x0800_0000
    static let systemMenu: UInt32 = 0x0008_0000
    static let resizable: UInt32 = 0x0004_0000
    static let minimizable: UInt32 = 0x0002_0000
    static let toolWindow: UInt32 = 0x0000_0080
    static let noActivate: UInt32 = 0x0800_0000
    /// Layered and transparent: Windows clicks through a window only if it is both.
    static let clickedThrough: UInt32 = 0x0008_0020
}
#endif
