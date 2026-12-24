#if os(macOS)
import Foundation
import RDPKit
@testable import RDPKitAppKit
import Testing

/// Styles as Windows Server 2025 sends them for a main window, a dialog and a menu of a test program
/// (live, 2026-12-22), and as the Windows API has them for a message box and a tooltip.
private enum Style {
    static let main: (UInt32, UInt32) = (0x000F_0000, 0x0004_0000)
    static let dialog: (UInt32, UInt32) = (0x000B_0000, 0x0004_0000)
    static let menu: (UInt32, UInt32) = (0x8000_0000, 0x0000_0008)
    static let messageBox: (UInt32, UInt32) = (0x8008_0000, 0x0000_0001)
    static let toolTip: (UInt32, UInt32) = (0x8000_0000, 0x0800_00A8)
}

private func window(
    _ id: UInt32,
    _ title: String = "",
    owner: UInt32? = nil,
    style: (UInt32, UInt32) = Style.main,
    state: RDPRemoteAppWindow.ShowState = .normal,
    size: (UInt32, UInt32) = (480, 320)
) -> RDPRemoteAppWindow {
    var window = RDPRemoteAppWindow(id: id)
    window.title = title
    window.ownerID = owner
    (window.style, window.extendedStyle) = style
    window.showState = state
    window.size = RDPRemoteAppSize(width: size.0, height: size.1)
    return window
}

private func model(_ windows: [RDPRemoteAppWindow], order: [UInt32] = []) -> RDPRemoteAppWindowArrangement {
    var model = RDPRemoteAppWindowArrangement(untitledWindowTitle: "Notepad")
    for window in windows {
        model.apply(.windowCreated(window))
    }
    model.apply(.windowOrderChanged(order))
    return model
}

/// A state whose answers change it, which `#expect` takes only by reference.
private final class Told<State> {
    var state: State

    init(_ state: State) {
        self.state = state
    }

    func asked<Answer>(_ question: (inout State) -> Answer) -> Answer {
        question(&state)
    }
}

@Test func onlyWindowsToSeeGetAnNSWindow() {
    var cloaked = window(4)
    cloaked.isCloaked = true
    // Windows' own two are shown at 0x0 in every session, and "Program Manager" is hidden.
    let shown = model([
        window(1, "Untitled - Notepad"),
        window(2, size: (0, 0)),
        window(3, "Program Manager", state: .hidden, size: (2560, 1440)),
        cloaked,
        window(5, "Minimized", state: .minimized),
        window(6, size: (100, 0)),
        window(7, size: (0, 100)),
    ]).presentations

    #expect(Set(shown.keys) == [1, 5])
    #expect(shown[1] == RDPRemoteAppWindowPresentation(
        title: "Untitled - Notepad", parentID: nil, isPopup: false, isListed: true, isMinimized: false
    ))
    #expect(shown[5]?.isMinimized == true)
}

/// How Windows Server 2025 drew windows of each kind at 100 % and 200 % (live, 2026-12-22).
@Test func cornersAreAsRoundAsTheServerDrawsThem() {
    let kinds: [(name: String, title: String, style: (UInt32, UInt32), radius: CGFloat)] = [
        ("main window", "", Style.main, 8),
        ("dialog", "", Style.dialog, 8),
        ("dialog without a system menu", "", (0x0003_0000, 0x0004_0000), 8),
        ("dialog without a close box", "Working", (0x8000_0000, 0), 8),
        ("message box", "", (0x8008_0000, 0), 8),
        ("resizable file dialog", "", (0x800C_0000, 0), 8),
        ("tool window", "", (0x000B_0000, 0x0004_0080), 4),
        ("menu of Windows' own", "", (0x8000_0000, 0x0000_0088), 4),
        ("menu of Windows Forms", "", Style.menu, 0),
        ("list of a combo box", "", (0x4000_0000, 0x0000_0088), 0),
    ]
    let id = UInt32(1)
    for kind in kinds {
        var shown = model([window(id, kind.title, style: kind.style)])
        #expect(shown.presentations[id]?.cornerRadius == 0, "\(kind.name) of a server that rounds none")
        shown.roundsCorners = true
        #expect(shown.presentations[id]?.cornerRadius == kind.radius, "\(kind.name)")
        shown.apply(.windowUpdated(window(id, kind.title, style: kind.style, state: .maximized)))
        #expect(shown.presentations[id]?.cornerRadius == 0, "maximized \(kind.name)")
    }
}

@Test func aWindowGoesWhenItIsHiddenOrDeleted() {
    var notepad = model([window(1), window(2)])
    notepad.apply(.windowUpdated(window(1, state: .hidden)))
    notepad.apply(.windowDeleted(id: 2))

    #expect(notepad.presentations.isEmpty)
}

@Test func dialogsAndMenusBelongToTheirWindowAndAreNotListed() throws {
    let shown = model([
        window(1, "Untitled - Notepad"),
        window(2, "Save As", owner: 1, style: Style.dialog),
        window(3, owner: 2, style: Style.menu),
        window(4, "Notepad", owner: 1, style: Style.messageBox),
        window(5, owner: 1, style: Style.toolTip),
    ]).presentations

    let children = try [2, 3, 4, 5].map { try #require(shown[$0]) }
    #expect(children.map(\.parentID) == [1, 2, 1, 1])
    #expect(children.map(\.isListed) == [false, false, false, false])
    // The two that take no keyboard.
    #expect(children.map(\.isPopup) == [false, true, false, true])
}

/// xrdp's main windows have an owner it never sends, and some programs keep a hidden window that
/// owns their main one. On Windows neither has a taskbar button in its place.
@Test func aWindowWhoseOwnerIsNotToSeeIsOneOfItsOwn() {
    let shown = model([
        window(1, "On xrdp", owner: 99),
        window(2, "Hidden owner", state: .hidden),
        window(3, "Main form", owner: 2),
        // Without a title either, as Style.menu.
        window(4, owner: 2, style: Style.menu),
        // The nearest owner that shows, past one that does not.
        window(5, owner: 3, style: Style.dialog, state: .hidden),
        window(6, "Dialog", owner: 5, style: Style.dialog),
    ]).presentations

    #expect(shown[1]?.parentID == nil)
    #expect(shown[1]?.isListed == true)
    #expect(shown[3]?.parentID == nil)
    #expect(shown[3]?.isListed == true)
    #expect(shown[4]?.isPopup == false)
    #expect(shown[6]?.parentID == 3)
}

/// AppKit refuses a window that is its own child, however many are in between.
@Test func windowsThatOwnEachOtherHaveNoParent() {
    let circle = model([
        window(1, owner: 2),
        window(2, owner: 3),
        window(3, owner: 1),
        window(4, owner: 1),
        window(5, owner: 5),
    ])

    let shown = circle.presentations
    #expect([1, 2, 3, 5].allSatisfy { shown[$0]?.parentID == nil })
    #expect(shown[4]?.parentID == 1)
    #expect(Set(circle.idsFromParents) == [1, 2, 3, 4, 5])
}

@Test func toolWindowsAndOnesTheServerLeavesOutAreNotListed() {
    var withoutButton = window(2, "Inspector")
    withoutButton.hasTaskbarButton = false
    let shown = model([window(1, "Palette", style: (0x0008_0000, 0x0000_0080)), withoutButton]).presentations

    #expect(shown[1]?.isListed == false)
    #expect(shown[1]?.isPopup == false)
    #expect(shown[2]?.isListed == false)
}

/// Windows clicks through a window only if it is layered and transparent, not one that is either.
@Test func onlyLayeredTransparentWindowsLeaveTheMouseToTheOnesBehind() {
    let shown = model([
        window(1),
        window(2, "Faded", style: (0x000F_0000, 0x0008_0000)),
        window(3, style: Style.toolTip),
        window(4, style: (0x9400_0000, 0x0028_00A8)),
    ]).presentations

    #expect(shown.filter(\.value.isClickedThrough).map(\.key) == [4])
}

/// What Windows Server 2025 and xrdp sent of windows of each kind (live, 2026-12-22): never whether one
/// has a caption, so dialogs without a close box look like menus but for their title.
@Test func onlyMenusAndTheLikeLeaveTheKeyboardWithTheirWindow() {
    let kinds: [(name: String, title: String, owner: UInt32?, style: (UInt32, UInt32), isPopup: Bool)] = [
        ("dialog without a close box", "Working", 1, (0x8000_0000, 0), false),
        ("one that can be resized", "Working", 1, (0x8004_0000, 0), false),
        ("one that is no popup window", "Working", 1, (0, 0), false),
        ("dialog behind another, thus disabled", "Working", 1, (0x8800_0000, 0), false),
        ("palette with text fields", "Find", 1, (0x000B_0000, 0x0004_0080), false),
        ("splash screen", "", nil, (0x8000_0000, 0), false),
        ("window that is never activated", "Keyboard", 1, (0x8000_0000, 0x0800_0000), true),
        ("menu of Windows' own", "", nil, (0x8000_0000, 0x0000_0088), true),
        ("menu of Windows Forms", "", 1, Style.menu, true),
        ("one before its window", "", 98, Style.menu, true),
        ("list of a combo box", "", 1, (0x4000_0000, 0x0000_0088), true),
        ("menu on xrdp", "title", 98, (0x8000_0000, 0x0000_0088), true),
        ("dialog on xrdp", "Open", 98, (0x8000_0000, 0x0004_0000), false),
    ]
    for kind in kinds {
        let shown = model([window(1), window(2, kind.title, owner: kind.owner, style: kind.style)]).presentations
        #expect(shown[2]?.isPopup == kind.isPopup, "\(kind.name)")
        #expect(shown[2]?.showsWithoutPicture == !kind.isPopup, "\(kind.name)")
    }
}

/// Such as a program's search bar, which the user could not type into otherwise.
@Test func aToolWindowOfItsOwnTakesTheKeyboardOnceItWasActive() {
    var launcher = model([window(1, style: (0x8000_0000, 0x0000_0088))])
    #expect(launcher.presentations[1]?.isPopup == true)
    launcher.apply(.activeWindowChanged(id: 1))
    #expect(launcher.presentations[1]?.isPopup == false)
    #expect(launcher.windowToActivate == 1)
    launcher.apply(.activeWindowChanged(id: nil))
    #expect(launcher.presentations[1]?.isPopup == false)
    // Windows can use the number again, for a menu.
    launcher.apply(.windowDeleted(id: 1))
    launcher.apply(.windowCreated(window(1, style: (0x8000_0000, 0x0000_0088))))
    #expect(launcher.presentations[1]?.isPopup == true)
}

/// Windows says that a dialog is active before it says its title, 190 ms later once (observed live).
@Test func aDialogGetsTheKeyboardOnceItHasItsTitle() {
    let notepad = Told(model([window(1), window(2, owner: 1, style: (0x8000_0000, 0))]))
    notepad.state.apply(.activeWindowChanged(id: 2))
    #expect(notepad.state.windowToActivate == 1)
    notepad.asked { $0.followedServer() }
    #expect(notepad.state.windowToActivate == nil)
    notepad.state.apply(.windowUpdated(window(2, "Working", owner: 1, style: (0x8000_0000, 0))))
    #expect(notepad.state.windowToActivate == 2)
    notepad.asked { $0.followedServer() }
    #expect(notepad.state.windowToActivate == nil)
}

/// Windows sends none of a window opened while no client was connected. The helper is the one Windows
/// Server 2025 has over the screen's upper part while a window is dragged there (live, 2026-12-22).
@Test func windowsTheUserMayHaveToAnswerShowWithoutAPicture() {
    let shown = model([
        window(1, "Untitled - Notepad"),
        window(2, "Save As", owner: 1, style: Style.dialog),
        window(3, owner: 2, style: Style.menu),
        window(4, style: (0x8000_0000, 0x0008_0088), size: (3456, 720)),
    ]).presentations

    #expect(shown.mapValues(\.showsWithoutPicture) == [1: true, 2: true, 3: false, 4: false])
}

@Test func aWindowIsListedUnderItsLatestTitle() {
    var notepad = model([window(1)])
    #expect(notepad.presentations[1]?.title == "Notepad")
    notepad.apply(.windowUpdated(window(1, " ")))
    #expect(notepad.presentations[1]?.title == "Notepad")
    notepad.apply(.windowUpdated(window(1, "*a.txt - Notepad")))
    #expect(notepad.presentations[1]?.title == "*a.txt - Notepad")
}

@Test func windowsArePlacedFromBackToFrontAfterTheOnesTheyBelongTo() {
    let windows = [
        window(1), window(2), window(3, owner: 1, style: Style.dialog), window(4, owner: 3, style: Style.menu),
        // Nothing said of its place yet: in front, as a new window is.
        window(5),
    ]
    #expect(model(windows, order: [4, 3, 1, 2]).idsFromParents == [2, 1, 5, 3, 4])
    #expect(model(windows, order: [4, 3, 2, 1, 77]).idsFromParents == [1, 2, 5, 3, 4])
}

// MARK: - Order

@Test func windowsFollowTheServersOrderByComingForward() {
    func moves(_ shown: [UInt32], order: [UInt32]) -> [[UInt32]] {
        model([window(1), window(2), window(3)], order: order).reordering(of: shown).map { [$0.id, $0.inFrontOf] }
    }
    #expect(moves([1, 2, 3], order: [9, 1, 8, 2, 3]).isEmpty)
    #expect(moves([1, 2, 3], order: [3, 1, 2]) == [[3, 1]])
    #expect(moves([1, 2, 3], order: [2, 3, 1]) == [[3, 1], [2, 3]])
    // One the server says nothing of stays where it is.
    #expect(moves([2, 3, 1], order: [1, 2]) == [[1, 2]])
    #expect(moves([1, 2, 3], order: []).isEmpty)
}

/// The user switches to a window and the server says its order from before that: the switch stands
/// until the server has answered it.
@Test func anOrderFromBeforeTheUsersSwitchIsNotFollowed() {
    let notepad = Told(model([window(1), window(2)], order: [1, 2]))
    notepad.state.apply(.activeWindowChanged(id: 1))
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) })
    #expect(notepad.state.reordering(of: [2, 1]).isEmpty)
    notepad.state.apply(.windowOrderChanged([2, 1]))
    #expect(notepad.state.reordering(of: [1, 2]).map(\.id) == [2])
    notepad.state.apply(.activeWindowChanged(id: 2))
    notepad.state.apply(.windowOrderChanged([1, 2]))
    #expect(notepad.state.reordering(of: [2, 1]).map(\.id) == [1])
}

// MARK: - Focus

@Test func theServersActiveWindowGetsTheKeyboardOnce() {
    let notepad = Told(model([window(1), window(2)]))
    notepad.state.apply(.activeWindowChanged(id: 2))
    #expect(notepad.state.windowToActivate == 2)
    notepad.state.followedServer()
    #expect(notepad.state.windowToActivate == nil)
    // AppKit then says it has the keyboard, which is no news for the server.
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) } == false)

    // A hidden window, such as Windows' "Rdptray", or none.
    notepad.state.apply(.windowCreated(window(3, "Rdptray", state: .hidden)))
    notepad.state.apply(.activeWindowChanged(id: 3))
    #expect(notepad.state.windowToActivate == nil)
    notepad.state.apply(.activeWindowChanged(id: nil))
    #expect(notepad.state.windowToActivate == nil)
}

/// Windows says it again with every change of its windows (live, 2026-12-22). The user may have
/// turned to another window, which the server has yet to hear of.
@Test func anActiveWindowSaidAgainIsNoNews() {
    let notepad = Told(model([window(1), window(2)]))
    notepad.state.apply(.activeWindowChanged(id: 1))
    notepad.state.followedServer()
    notepad.state.apply(.activeWindowChanged(id: 1))
    #expect(notepad.state.windowToActivate == nil)
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) })
    notepad.state.apply(.activeWindowChanged(id: 1))
    #expect(notepad.state.windowToActivate == nil)
    notepad.state.apply(.activeWindowChanged(id: 2))
    #expect(notepad.state.windowToActivate == 2)

    // It counts once more when the window with the keyboard closes, and AppKit picks another.
    notepad.state.followedServer()
    notepad.state.keyWindowClosed()
    #expect(notepad.state.windowToActivate == 2)
}

@Test func theServerIsToldOfAWindowTheUserTurnsTo() {
    let notepad = Told(model([window(1), window(2)]))
    notepad.state.apply(.activeWindowChanged(id: 1))
    notepad.state.followedServer()
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) })
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) } == false)
    // It sees a click in the window itself. xrdp never says which window is active.
    #expect(notepad.asked { $0.windowBecameKey(1, byClick: true) } == false)
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) })
}

/// Two switches in a row, as with Command-`, and the server's answers to both: the first must not
/// take the user back.
@Test func anAnswerToAnEarlierSwitchDoesNotUndoTheNext() {
    let notepad = Told(model([window(1), window(2), window(3)]))
    notepad.state.apply(.activeWindowChanged(id: 1))
    notepad.state.followedServer()
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) })
    #expect(notepad.asked { $0.windowBecameKey(3, byClick: false) })
    notepad.state.apply(.activeWindowChanged(id: 2))
    #expect(notepad.state.windowToActivate == nil)
    notepad.state.apply(.activeWindowChanged(id: 3))
    #expect(notepad.state.windowToActivate == 3)
}

/// The server can say again what it said before those switches, and as the keyboard comes back that
/// it had left: neither is an answer.
@Test func whatTheServerSaidBeforeASwitchIsNoAnswer() {
    let notepad = Told(model([window(1), window(2)]))
    notepad.state.apply(.activeWindowChanged(id: 1))
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) })
    #expect(notepad.asked { $0.windowBecameKey(1, byClick: false) })
    notepad.state.apply(.activeWindowChanged(id: 1))
    notepad.state.apply(.activeWindowChanged(id: 2))
    #expect(notepad.state.windowToActivate == nil)
    #expect(notepad.asked { $0.takeLostSwitch() } == 1)
    #expect(notepad.asked { $0.takeLostSwitch() } == nil)

    #expect(notepad.asked { $0.keyboardLeft() } == 1)
    notepad.state.apply(.activeWindowChanged(id: 1))
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: true) } == false)
    notepad.state.apply(.activeWindowChanged(id: nil))
    #expect(notepad.asked { $0.timeToAnswerEnded(keyWindowID: 2) } == 2)
}

/// A program with a search dialog open asks something: both its windows are disabled.
@Test func theDialogInFrontOfADisabledWindowIsOneThatTakesInput() {
    let disabled: (UInt32, UInt32) = (0x080F_0000, 0)
    let state = model([
        window(1, style: disabled),
        window(2, "Find", owner: 1, style: disabled),
        window(3, "Save?", owner: 1, style: Style.messageBox),
    ], order: [2, 3, 1])
    #expect(state.windowInstead(of: 1, byClick: false) == 3)
    #expect(state.windowInstead(of: 2, byClick: false) == nil)
    #expect(state.windowInstead(of: 3, byClick: true) == nil)
}

/// The window the user turns to has a dialog open, which the server activates in its place.
@Test func theServerCanAnswerWithAnotherWindow() {
    let notepad = Told(model([window(1), window(2), window(3, owner: 2, style: Style.dialog)]))
    notepad.state.apply(.activeWindowChanged(id: 1))
    #expect(notepad.asked { $0.windowBecameKey(2, byClick: false) })
    notepad.state.apply(.activeWindowChanged(id: 3))
    #expect(notepad.state.windowToActivate == 3)
}

@Test func aMenuLeavesTheKeyboardWithItsWindow() {
    let notepad = Told(model([window(1), window(2, owner: 1, style: Style.menu), window(3, owner: 2, style: Style.menu)]))
    notepad.state.apply(.activeWindowChanged(id: 3))
    #expect(notepad.state.windowToActivate == 1)
    // Nothing to tell the server: that would close the menu.
    #expect(notepad.asked { $0.windowBecameKey(1, byClick: false) } == false)
}

@Test func theActiveWindowIsDeactivatedAsTheKeyboardLeaves() {
    let notepad = Told(model([window(1), window(2)]))
    #expect(notepad.asked { $0.keyboardLeft() } == nil)
    notepad.state.apply(.activeWindowChanged(id: 1))
    #expect(notepad.asked { $0.keyboardLeft() } == 1)
    #expect(notepad.asked { $0.keyboardLeft() } == nil)
    // Coming back to it is a switch.
    #expect(notepad.asked { $0.windowBecameKey(1, byClick: false) })
    #expect(notepad.asked { $0.keyboardLeft() } == 1)

    notepad.state.apply(.activeWindowChanged(id: 2))
    notepad.state.apply(.windowDeleted(id: 2))
    #expect(notepad.asked { $0.keyboardLeft() } == nil)
}

// MARK: - Minimizing

@Test func minimizingGoesBothWaysOnce() {
    let notepad = Told(RDPRemoteAppMinimizing(isMinimized: false))
    #expect(notepad.asked { $0.comesIn() } == false)
    // The server minimizes the window; AppKit then says it is.
    #expect(notepad.asked { $0.serverSays(true, isIn: true) })
    #expect(notepad.asked { $0.windowChanged(to: true) } == false)
    // The user restores it from the Dock; the server says a title before it hears of that.
    #expect(notepad.asked { $0.windowChanged(to: false) })
    #expect(notepad.asked { $0.serverSays(true, isIn: true) } == false)
    // Its answer changes nothing more here.
    #expect(notepad.asked { $0.serverSays(false, isIn: true) } == false)
    // The user can minimize it again right away.
    #expect(notepad.asked { $0.windowChanged(to: true) })
}

/// AppKit reports both only after its animations, when the server has long changed its mind. Told of
/// them, the server would minimize the window and restore it again.
@Test func aWindowTheServerMinimizesAndRestoresAtOnceIsNoNewsToIt() {
    let notepad = Told(RDPRemoteAppMinimizing(isMinimized: false))
    #expect(notepad.asked { $0.serverSays(true, isIn: true) })
    #expect(notepad.asked { $0.serverSays(false, isIn: true) })
    #expect(notepad.asked { $0.windowChanged(to: true) } == false)
    #expect(notepad.asked { $0.windowChanged(to: false) } == false)

    #expect(notepad.asked { $0.windowChanged(to: true) })
}

/// AppKit takes a window that is ordered on its way to the Dock out of it again.
@Test func aWindowOnItsWayToTheDockOrBackIsLeftAlone() {
    let notepad = Told(RDPRemoteAppMinimizing(isMinimized: false))
    #expect(notepad.state.isOnScreen)
    #expect(notepad.asked { $0.serverSays(true, isIn: true) })
    #expect(notepad.state.isOnScreen == false)
    #expect(notepad.asked { $0.serverSays(false, isIn: true) })
    #expect(notepad.state.isOnScreen == false)
    #expect(notepad.asked { $0.windowChanged(to: true) } == false)
    #expect(notepad.state.isOnScreen == false)
    #expect(notepad.asked { $0.windowChanged(to: false) } == false)
    #expect(notepad.state.isOnScreen)
}

@Test func aWindowMinimizedBeforeItComesInGoesToTheDock() {
    let notepad = Told(RDPRemoteAppMinimizing(isMinimized: true))
    #expect(notepad.asked { $0.comesIn() })
    #expect(notepad.asked { $0.serverSays(false, isIn: true) })
    #expect(notepad.asked { $0.windowChanged(to: true) } == false)
    #expect(notepad.asked { $0.windowChanged(to: false) } == false)

    // Restored before that, it comes in as any other.
    let other = Told(RDPRemoteAppMinimizing(isMinimized: true))
    #expect(other.asked { $0.serverSays(false, isIn: false) } == false)
    #expect(other.asked { $0.comesIn() } == false)
}

@Test func restoringAWindowJustMinimizedHereReachesTheServer() {
    let notepad = Told(RDPRemoteAppMinimizing(isMinimized: false))
    #expect(notepad.asked { $0.windowChanged(to: true) })
    #expect(notepad.asked { $0.windowChanged(to: false) })
    // Its answers, in turn, end where the user did.
    #expect(notepad.asked { $0.serverSays(true, isIn: true) })
    #expect(notepad.asked { $0.serverSays(false, isIn: true) })
}

/// The user restores a window as it goes to the Dock, and AppKit reports only that.
@Test func aMinimizingAppKitDidNotReportIsNotAwaited() {
    let notepad = Told(RDPRemoteAppMinimizing(isMinimized: false))
    #expect(notepad.asked { $0.serverSays(true, isIn: true) })
    #expect(notepad.asked { $0.windowChanged(to: false) })
    #expect(notepad.asked { $0.windowChanged(to: true) })
}

// MARK: - The window with the desktop

@Test func theDesktopShowsWhileThereIsNoWindowToShow() {
    var notepad = RDPRemoteAppWindowArrangement(untitledWindowTitle: "Notepad")
    func shows(_ isShown: Bool, visible: Bool, requested: Bool = false) -> Bool {
        notepad.showsDesktop(isShown: isShown, hasVisibleWindow: visible, isRequested: requested)
    }
    // Before the first window, such as at the logon screen of a server without NLA.
    #expect(shows(true, visible: false))
    notepad.apply(.desktopMonitoringChanged(isMonitored: true))
    notepad.apply(.windowCreated(window(1)))
    // Created, and shown once it has a picture.
    #expect(shows(true, visible: false))
    #expect(shows(true, visible: true) == false)
    #expect(shows(false, visible: true, requested: true))

    // Locked: the server deletes every window, and the user has to unlock the desktop.
    notepad.apply(.windowDeleted(id: 1))
    notepad.apply(.desktopMonitoringChanged(isMonitored: false))
    #expect(shows(false, visible: false))
    notepad.apply(.desktopMonitoringChanged(isMonitored: true))
    notepad.apply(.windowCreated(window(1)))
    #expect(shows(true, visible: true) == false)

    // Between a splash screen and the main window, or once the last one has closed.
    notepad.apply(.windowDeleted(id: 1))
    #expect(shows(false, visible: false) == false)
}
#endif
