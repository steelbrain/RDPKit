#if os(macOS)
import AppKit
import RDPKit
@testable import RDPKitAppKit
import Testing

/// Counts how often the shadow of a window it was made the class of is drawn again.
private final class ShadowCountingWindow: RDPRemoteAppNSWindow {
    static var shadowCount = 0

    override func invalidateShadow() {
        Self.shadowCount += 1
        super.invalidateShadow()
    }
}

/// A window as the Dock and the screen have it, for what depends on nothing else.
private final class PlacedWindow: RDPRemoteAppNSWindow {
    var isInDock = false
    private(set) var wasRestored = false

    override var isVisible: Bool {
        !isInDock
    }

    override var isMiniaturized: Bool {
        isInDock
    }

    override func deminiaturize(_: Any?) {
        wasRestored = true
    }
}

/// `RDPRemoteAppWindowsController` with real windows: what the server says, what the user does, and
/// what comes of it on the Mac and at the server.
@MainActor
@Suite(.enabled(if: hasScreen))
struct RemoteAppWindowsOnTheMac {
    // MARK: - Windows come and go

    /// A clear window would show nothing: one waits for its picture, though not for ever if the user
    /// may have to answer it.
    @Test func aWindowWithoutAPictureShowsItsTitleAfterAWhile() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        // A helper of Windows' own, such as the one over half the screen while a window is dragged.
        let helper = remoteWindow(3, "Helper", style: 0x8000_0000, extendedStyle: 0x0800_0080)
        try session.open(remoteWindow(1, "Late"), withPicture: false)
        try session.open(remoteWindow(2, "Question", owner: 1, style: 0x800B_0000), withPicture: false)
        try session.open(helper, withPicture: false)
        #expect(session.shown.isEmpty)
        #expect(session.windows.phase == .starting)

        session.mac.pass(.seconds(3))
        #expect(session.shown == [2, 1])
        #expect(session.windows.phase == .windows)
        #expect(session.placeholder(1)?.isHidden == false)

        session.windows.present(try picture(windowID: 1))
        #expect(session.placeholder(1)?.isHidden == true)
        #expect(session.placeholder(2)?.isHidden == false)
    }

    /// The server sends a picture only as it changes, and the first can come before its window.
    @Test func aWindowTakesThePictureThatCameBeforeIt() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        session.windows.present(try picture(windowID: 1))
        try session.open(remoteWindow(1), withPicture: false)
        #expect(session.shown == [1])
    }

    @Test func aDialogAndAMenuGoWithTheirWindow() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2, "Question", owner: 1, style: 0x800B_0000))
        try session.open(remoteWindow(3, "", owner: 1, style: 0x8000_0000, extendedStyle: 0x88))
        #expect(session.nsWindow(2)?.parent === session.nsWindow(1))
        #expect(session.nsWindow(3)?.parent === session.nsWindow(1))
        #expect(session.nsWindow(2)?.canBecomeKey == true)
        #expect(session.nsWindow(3)?.canBecomeKey == false)
        #expect(session.nsWindow(3)?.canBecomeMain == false)
        // A dialog without a close box, which is active before it has its title.
        session.mac.choose(try #require(session.nsWindow(1)))
        try session.open(remoteWindow(4, "", owner: 1, style: 0x8000_0000))
        session.handle(.activeWindowChanged(id: 4))
        #expect(session.keyWindowID == 1)
        session.handle(.windowUpdated(remoteWindow(4, "Working", owner: 1, style: 0x8000_0000)))
        #expect(session.keyWindowID == 4)
        #expect(session.videoView(4)?.videoLayout?.cornerRadius == 8)
        // The server sees the pointer move over the menu, though another window has the keyboard.
        #expect(session.inputView(3)?.tracksPointerWithoutKeyWindow == true)
        #expect(session.inputView(1)?.tracksPointerWithoutKeyWindow == false)
    }

    /// Such as the snap layouts of Windows Server 2025, which lie clear over the top of the screen
    /// while a window is dragged (live, 2026-12-24).
    @Test func aWindowThatWindowsClicksThroughLeavesTheMouseToTheOnesBehind() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2, "", style: 0x9400_0000, extendedStyle: 0x0028_00A8))
        #expect(session.nsWindow(1)?.ignoresMouseEvents == false)
        #expect(session.nsWindow(2)?.ignoresMouseEvents == true)
        // A program can change it at any time.
        session.handle(.windowUpdated(remoteWindow(2, "", style: 0x9400_0000, extendedStyle: 0x0028_0088)))
        #expect(session.nsWindow(2)?.ignoresMouseEvents == false)
        session.handle(.windowUpdated(remoteWindow(1, extendedStyle: 0x0008_0020)))
        #expect(session.nsWindow(1)?.ignoresMouseEvents == true)
    }

    @Test func theWindowMenuListsMainWindowsUnderTheirTitles() throws {
        let session = RemoteAppSessionOnTheMac()
        let menu = NSMenu(title: "Window")
        let menuBefore = NSApp.windowsMenu
        NSApp.windowsMenu = menu
        defer {
            session.end()
            NSApp.windowsMenu = menuBefore
        }
        try session.open(remoteWindow(1, "Untitled"))
        try session.open(remoteWindow(2, "Question", owner: 1, style: 0x800B_0000))
        #expect(menu.items.map(\.title) == ["Untitled"])
        session.handle(.windowUpdated(remoteWindow(1, "Letter")))
        #expect(menu.items.map(\.title) == ["Letter"])
        session.windows.reset()
        #expect(menu.items.isEmpty)
    }

    /// AppKit unhides an app that brings in a window.
    @Test func whileTheAppIsHiddenNoWindowComesIn() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        session.mac.isHidden = true
        try session.open(remoteWindow(1))
        #expect(session.nsWindow(1) == nil)

        session.mac.isHidden = false
        NotificationCenter.default.post(name: NSApplication.didUnhideNotification, object: nil)
        session.nsWindow(1)?.alphaValue = 0
        session.mac.pass()
        #expect(session.shown == [1])
    }

    @Test func afterResetNothingIsLeftOfTheSession() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let sessionWindow = session.appWindow()
        session.windows.sessionWindow = sessionWindow
        session.windows.inputSession = InputStandIn()
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2))
        let window = try #require(session.nsWindow(1))
        #expect(window.isVisible)
        #expect(sessionWindow.isVisible == false)
        session.mac.choose(window)
        _ = session.server.takeAsked()

        session.windows.reset()
        #expect(session.server.asked.isEmpty)
        #expect(window.isVisible == false)
        #expect(session.windows.presenters.isEmpty)
        #expect(session.windows.inputSession == nil)
        #expect(session.windows.phase == .starting)
        #expect(sessionWindow.isVisible)
    }

    /// The largest and farthest RDPKit has any be, whatever the server says: more than AppKit takes
    /// would end the app.
    @Test func aWindowAtTheBoundsIsNoTroubleForAppKit() throws {
        for (place, hasPicture) in [(-1_000_000, true), (2_000_000, false)] as [(Int32, Bool)] {
            let session = RemoteAppSessionOnTheMac()
            defer { session.end() }
            var window = remoteWindow(1)
            window.origin = RDPRemoteAppPoint(x: place, y: place)
            window.size = RDPRemoteAppSize(width: 32_767, height: 32_767)
            window.resizeMargins = .init(left: 32_767, top: 32_767, right: 32_767, bottom: 32_767)
            try session.open(window, withPicture: hasPicture)
            session.mac.pass(.seconds(3))
            CATransaction.flush()
            #expect(session.shown == [1])
            #expect(session.nsWindow(1)?.frame.width == 98_301)
        }
    }

    // MARK: - The end

    /// Runs the session's steps and tells after how many seconds it is over, if within a minute.
    private func finish(_ steps: (RemoteAppSessionOnTheMac) throws -> Void) rethrows -> Int? {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        var isFinished = false
        session.windows.onFinish = { isFinished = true }
        try steps(session)
        for second in 1 ... 60 {
            session.mac.pass(.seconds(1))
            if isFinished {
                return second
            }
        }
        return nil
    }

    @Test func theSessionIsOverSomeTimeAfterItsLastWindow() throws {
        let programsEnd = try finish { session in
            var phases: [RDPRemoteAppWindowsController.Phase] = []
            session.windows.onPhaseChange = { [windows = session.windows] in phases.append(windows.phase) }
            // A logon screen comes before the program: nothing to finish.
            session.handle(.desktopMonitoringChanged(isMonitored: false))
            session.handle(.desktopMonitoringChanged(isMonitored: true))
            session.mac.pass(.seconds(30))
            // The splash screen, and the main window a while later.
            try session.open(remoteWindow(1))
            session.handle(.windowDeleted(id: 1))
            session.mac.pass(.seconds(19))
            try session.open(remoteWindow(2))
            session.mac.pass(.seconds(30))
            session.handle(.windowDeleted(id: 2))
            #expect(phases == [.desktop, .starting, .windows, .noWindow, .windows, .noWindow])
        }
        #expect(programsEnd == 20)
        let shorterTime = try finish { session in
            session.windows.timeWithoutWindow = .seconds(3)
            try session.open(remoteWindow(1))
            session.handle(.windowDeleted(id: 1))
        }
        #expect(shorterTime == 3)
        // Windows takes all windows away while the screen is locked.
        let locked = try finish { session in
            try session.open(remoteWindow(1))
            session.handle(.windowDeleted(id: 1))
            session.handle(.desktopMonitoringChanged(isMonitored: false))
        }
        #expect(locked == nil)
    }

    /// Windows' shell announces a window for a moment before the program runs (observed live).
    @Test func aWindowNobodySawIsNotTheProgramsLast() throws {
        let flashed = try finish { session in
            try session.open(remoteWindow(1), withPicture: false)
            session.handle(.windowDeleted(id: 1))
            #expect(session.windows.phase == .starting)
        }
        #expect(flashed == nil)
    }

    /// A helper window whose picture never comes is nothing to see or restore.
    @Test func aHelperWithoutAPictureDoesNotKeepTheSession() throws {
        let helper = remoteWindow(2, "", style: 0x8000_0000, extendedStyle: 0x0800_0080)
        let helperLeft = try finish { session in
            try session.open(remoteWindow(1))
            try session.open(helper, withPicture: false)
            session.handle(.windowDeleted(id: 1))
            #expect(session.windows.phase == .noWindow)
        }
        #expect(helperLeft == 20)
        // The user sees the title of a window that has one.
        let titledLeft = try finish { session in
            try session.open(remoteWindow(1))
            try session.open(remoteWindow(2), withPicture: false)
            session.handle(.windowDeleted(id: 1))
        }
        #expect(titledLeft == nil)
    }

    /// Windows come in once the app shows again.
    @Test func aWindowOpenedWhileTheAppIsHiddenKeepsTheSession() throws {
        let openedHidden = try finish { session in
            try session.open(remoteWindow(1))
            session.mac.isHidden = true
            session.handle(.windowDeleted(id: 1))
            try session.open(remoteWindow(2))
            #expect(session.windows.presenters[2] == nil)
        }
        #expect(openedHidden == nil)
        let closedHidden = try finish { session in
            try session.open(remoteWindow(1))
            session.mac.isHidden = true
            session.handle(.windowDeleted(id: 1))
        }
        #expect(closedHidden == 20)
    }

    // MARK: - The session window

    @Test func theSessionWindowShowsWhileTheProgramHasNone() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let sessionWindow = session.appWindow()
        session.mac.choose(sessionWindow)
        session.windows.sessionWindow = sessionWindow
        try session.open(remoteWindow(1))
        #expect(sessionWindow.isVisible == false)
        // The keyboard goes with it, and the server, which has named no window, is told.
        #expect(session.keyWindowID == 1)
        #expect(session.server.takeAsked() == ["activate 1"])

        // The user wants it beside the program's.
        session.windows.isSessionWindowRequested = true
        #expect(sessionWindow.isVisible)
        session.windows.isSessionWindowRequested = false
        #expect(sessionWindow.isVisible == false)

        // Between a splash screen and a main window it stays away, and it is back at the lock screen.
        session.handle(.windowDeleted(id: 1))
        #expect(sessionWindow.isVisible == false)
        session.handle(.desktopMonitoringChanged(isMonitored: false))
        #expect(sessionWindow.isVisible)
        #expect(session.mac.keyWindow === sessionWindow)
    }

    /// The first window comes in with its picture, which can be after the server activated it.
    /// The first is a menu, or a tip, and the server names no active window, as xrdp never does.
    @Test func theFirstWindowThatTakesTheKeyboardGetsIt() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let sessionWindow = session.appWindow()
        session.mac.choose(sessionWindow)
        session.windows.sessionWindow = sessionWindow
        try session.open(remoteWindow(1, "", style: 0x8000_0000, extendedStyle: 0x88))
        #expect(sessionWindow.isVisible == false)
        #expect(session.mac.keyWindow == nil)
        try session.open(remoteWindow(2))
        #expect(session.keyWindowID == 2)
        #expect(session.server.takeAsked() == ["activate 2"])
        // The next one leaves it there, unless the server activates it.
        try session.open(remoteWindow(3))
        #expect(session.keyWindowID == 2)
        session.handle(.activeWindowChanged(id: 4))
        try session.open(remoteWindow(4))
        #expect(session.keyWindowID == 4)
        #expect(session.server.asked.isEmpty)
    }

    /// The user asks for the session window while a menu is all there is.
    @Test func theSessionWindowKeepsTheKeyboard() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let sessionWindow = session.appWindow()
        session.mac.choose(sessionWindow)
        session.windows.sessionWindow = sessionWindow
        try session.open(remoteWindow(1, "", style: 0x8000_0000, extendedStyle: 0x88))
        session.windows.isSessionWindowRequested = true
        #expect(session.mac.keyWindow === sessionWindow)
        try session.open(remoteWindow(2))
        #expect(session.mac.keyWindow === sessionWindow)
        #expect(session.server.asked.isEmpty)
    }

    /// Such as a program's splash screen and its main window on xrdp, which names no active window.
    @Test func theNextWindowGetsTheKeyboardOfTheLast() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        session.mac.choose(try #require(session.nsWindow(1)))
        session.handle(.windowDeleted(id: 1))
        #expect(session.mac.keyWindow == nil)
        try session.open(remoteWindow(2))
        #expect(session.keyWindowID == 2)
        #expect(session.server.takeAsked() == ["activate 1", "activate 2"])

        // Another one can have it by then.
        session.handle(.windowDeleted(id: 2))
        let settings = session.appWindow()
        session.mac.choose(settings)
        try session.open(remoteWindow(3))
        #expect(session.mac.keyWindow === settings)
    }

    /// The user has gone to another window of the app's by then.
    @Test func theFirstWindowTakesTheKeyboardFromNoOther() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let sessionWindow = session.appWindow()
        let settings = session.appWindow()
        session.mac.choose(sessionWindow)
        session.windows.sessionWindow = sessionWindow
        settings.orderOut(nil)
        try session.open(remoteWindow(1, "", style: 0x8000_0000, extendedStyle: 0x88))
        session.mac.choose(settings)
        try session.open(remoteWindow(2))
        #expect(session.mac.keyWindow === settings)
        #expect(session.server.asked.isEmpty)
    }

    @Test func theServerIsNotToldOfTheWindowItActivatedItself() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let sessionWindow = session.appWindow()
        session.mac.choose(sessionWindow)
        session.windows.sessionWindow = sessionWindow
        session.handle(.activeWindowChanged(id: 1))
        try session.open(remoteWindow(1))
        #expect(session.keyWindowID == 1)
        #expect(session.server.asked.isEmpty)
    }

    /// Such as a question of the app's: the keyboard is the session's there too.
    @Test func theKeyboardGoesFromASheetOfTheSessionWindowToTheProgram() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let sessionWindow = session.appWindow()
        let sheet = session.appWindow()
        let settings = session.appWindow()
        sheet.parentOfSheet = sessionWindow
        session.windows.sessionWindow = sessionWindow
        try session.open(remoteWindow(1))
        session.windows.isSessionWindowRequested = true
        settings.orderFront(nil)
        session.mac.choose(sheet)

        // AppKit gives the keyboard to the window in front.
        session.windows.isSessionWindowRequested = false
        #expect(session.keyWindowID == 1)

        session.windows.isSessionWindowRequested = true
        session.mac.choose(sheet)
        session.handle(.activeWindowChanged(id: 1))
        #expect(session.keyWindowID == 1)
    }

    // MARK: - Focus

    @Test func theKeyboardGoesWhereTheServerActivatesAWindow() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2))
        #expect(session.keyWindowID == nil)
        session.handle(.activeWindowChanged(id: 1))
        #expect(session.keyWindowID == 1)
        #expect(session.shown == [1, 2])
        #expect(session.windows.hasKeyWindow)
        session.handle(.activeWindowChanged(id: 2))
        #expect(session.keyWindowID == 2)
        #expect(session.shown == [2, 1])
        #expect(session.server.asked.isEmpty)
    }

    /// The user is in another window of the app, or in another app.
    @Test func theServerTakesTheKeyboardFromNoOtherWindow() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        session.mac.choose(settings)
        try session.open(remoteWindow(1))
        session.handle(.activeWindowChanged(id: 1))
        #expect(session.mac.keyWindow === settings)

        session.mac.deactivate()
        try session.open(remoteWindow(2))
        session.handle(.activeWindowChanged(id: 2))
        #expect(session.mac.keyWindow == nil)
        #expect(session.windows.hasKeyWindow == false)
    }

    @Test func theServerIsToldWhereTheUserTurns() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2))
        session.handle(.activeWindowChanged(id: 1))

        session.mac.choose(try #require(session.nsWindow(2)))
        #expect(session.server.takeAsked() == ["activate 2"])
        session.handle(.activeWindowChanged(id: 2))
        // It sees a click by itself.
        session.mac.click(try #require(session.nsWindow(1)))
        #expect(session.server.takeAsked().isEmpty)
        session.handle(.activeWindowChanged(id: 1))

        session.mac.choose(settings)
        #expect(session.server.takeAsked() == ["deactivate 1"])
        session.mac.choose(try #require(session.nsWindow(1)))
        #expect(session.server.takeAsked() == ["activate 1"])
        session.handle(.activeWindowChanged(id: 1))
        session.mac.deactivate()
        #expect(session.server.takeAsked() == ["deactivate 1"])
    }

    /// What the server says of its active window right after the keyboard left can be from before that.
    @Test func theServerIsToldThatTheKeyboardIsBack() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        try session.open(remoteWindow(1))
        session.handle(.activeWindowChanged(id: 1))
        session.mac.choose(settings)
        session.handle(.activeWindowChanged(id: 1))
        #expect(session.mac.keyWindow === settings)
        session.mac.choose(try #require(session.nsWindow(1)))
        #expect(session.server.takeAsked() == ["deactivate 1", "activate 1"])
    }

    /// The keyboard AppKit gives another window of the app as the program's closes is still the
    /// session's, for the next window.
    @Test func theKeyboardComesBackFromTheWindowThatStoodIn() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        settings.orderFront(nil)
        try session.open(remoteWindow(1))
        session.handle(.activeWindowChanged(id: 1))
        session.handle(.windowDeleted(id: 1))
        #expect(session.mac.keyWindow === settings)
        #expect(session.server.asked.isEmpty)

        try session.open(remoteWindow(2))
        session.handle(.activeWindowChanged(id: 2))
        #expect(session.keyWindowID == 2)

        // From then on it is a window like any other.
        session.mac.choose(settings)
        #expect(session.server.takeAsked() == ["deactivate 2"])
        try session.open(remoteWindow(3))
        session.handle(.activeWindowChanged(id: 3))
        #expect(session.mac.keyWindow === settings)
    }

    /// For the app's commands, which are for a session only while its window has the keyboard.
    @Test func theAppIsToldWhenTheKeyboardComesAndGoes() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        settings.orderFront(nil)
        var told: [Bool] = []
        session.windows.onKeyWindowChange = { [windows = session.windows] in told.append(windows.hasKeyWindow) }
        try session.open(remoteWindow(1))
        session.handle(.activeWindowChanged(id: 1))
        #expect(told == [true])
        // The window closes, and the keyboard goes to one of the app's.
        session.handle(.windowDeleted(id: 1))
        #expect(session.mac.keyWindow === settings)
        #expect(told == [true, false])
    }

    /// Windows Server 2025 makes one of several quick switches (observed live). One left waiting for
    /// its answer had a later switch of the program's taken for that: the Mac showed one window and
    /// what was typed went to another.
    @Test func theServersWordCountsWhereItMadeOneOfSeveralSwitches() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        for id in 1 ... 3 as ClosedRange<UInt32> {
            try session.open(remoteWindow(id))
        }
        session.handle(.activeWindowChanged(id: 1))
        for id in [2, 1, 2] as [UInt32] {
            session.mac.choose(try #require(session.nsWindow(id)))
        }
        #expect(session.server.takeAsked() == ["activate 2", "activate 1", "activate 2"])
        // Window 3 stays on top, which may be from before the last switch.
        session.handle(.activeWindowChanged(id: 2), .windowOrderChanged([3, 2, 1]))
        #expect(session.keyWindowID == 2)
        #expect(session.shown == [2, 1, 3])

        session.mac.pass(.seconds(1))
        #expect(session.shown == [3, 2, 1])
        session.handle(.windowOrderChanged([1, 2, 3]), .activeWindowChanged(id: 1))
        #expect(session.keyWindowID == 1)
        #expect(session.shown == [1, 2, 3])
        #expect(session.server.asked.isEmpty)
    }

    /// Told of a switch back while it makes one, Windows Server 2025 does not make that (observed
    /// live).
    @Test func theServerIsToldAgainOfASwitchItLost() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2))
        session.handle(.activeWindowChanged(id: 1))
        session.mac.choose(try #require(session.nsWindow(2)))
        session.mac.choose(try #require(session.nsWindow(1)))
        #expect(session.server.takeAsked() == ["activate 2", "activate 1"])
        session.handle(.activeWindowChanged(id: 2))
        #expect(session.keyWindowID == 1)
        #expect(session.server.takeAsked() == ["activate 1"])
        session.handle(.activeWindowChanged(id: 1))
        #expect(session.keyWindowID == 1)
        #expect(session.server.asked.isEmpty)
    }

    /// It has neither a frame nor a window it belongs to, as a menu of Windows' own.
    @Test func theKeyboardComesBackToAToolWindow() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        try session.open(remoteWindow(1, "Launcher", style: 0x8000_0000, extendedStyle: 0x80))
        session.handle(.activeWindowChanged(id: 1))
        #expect(session.keyWindowID == 1)
        session.mac.choose(settings)
        session.handle(.activeWindowChanged(id: nil))
        session.mac.choose(try #require(session.nsWindow(1)))
        #expect(session.keyWindowID == 1)
        #expect(session.server.takeAsked() == ["deactivate 1", "activate 1"])
    }

    /// The user leaves the app and is back within 20 ms: Windows Server 2025 loses the switch back,
    /// says that no window is active, and what is typed goes nowhere (observed live).
    @Test func theServerIsToldAgainWhereItHasNoWindowActive() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2))
        let window = try #require(session.nsWindow(1))
        func leaveAndReturn() {
            session.mac.choose(settings)
            session.mac.choose(window)
            #expect(session.server.takeAsked() == ["deactivate 1", "activate 1"])
        }
        session.handle(.activeWindowChanged(id: 1))
        leaveAndReturn()
        session.handle(.activeWindowChanged(id: nil))
        session.mac.pass(.milliseconds(999))
        #expect(session.server.asked.isEmpty)
        session.mac.pass(.milliseconds(1))
        #expect(session.server.takeAsked() == ["activate 1"])
        session.handle(.activeWindowChanged(id: 1))

        // Its answer to a switch from before that comes first.
        leaveAndReturn()
        session.handle(.activeWindowChanged(id: 1), .activeWindowChanged(id: nil))
        session.mac.pass(.seconds(1))
        #expect(session.server.takeAsked() == ["activate 1"])

        // It had none active before, and says nothing. Told in vain it is left alone.
        leaveAndReturn()
        session.mac.pass(.seconds(10))
        #expect(session.server.takeAsked() == ["activate 1"])
        #expect(session.keyWindowID == 1)
        session.mac.choose(try #require(session.nsWindow(2)))
        session.mac.pass(.seconds(10))
        #expect(session.server.takeAsked() == ["activate 2", "activate 2"])
        session.mac.choose(window)
        #expect(session.server.takeAsked() == ["activate 1"])
        session.handle(.activeWindowChanged(id: 1))

        // The window it names is active, whatever it said before.
        leaveAndReturn()
        session.handle(.activeWindowChanged(id: nil), .activeWindowChanged(id: 1))
        session.mac.pass(.seconds(10))
        #expect(session.server.asked.isEmpty)
    }

    /// Weston says which window is active when it next draws (observed live): until then neither the
    /// user's switch nor the order of the windows is undone.
    @Test func aServerThatSaysNothingHasMadeTheSwitch() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        for id in 1 ... 3 as ClosedRange<UInt32> {
            try session.open(remoteWindow(id))
        }
        session.handle(.windowOrderChanged([1, 2, 3]), .activeWindowChanged(id: 1))
        session.mac.choose(try #require(session.nsWindow(2)))
        session.mac.pass(.seconds(5))
        #expect(session.keyWindowID == 2)
        #expect(session.shown == [2, 1, 3])
        session.mac.choose(try #require(session.nsWindow(1)))
        #expect(session.server.takeAsked() == ["activate 2", "activate 1"])
        session.handle(.windowOrderChanged([1, 3, 2]), .activeWindowChanged(id: 1))
        #expect(session.keyWindowID == 1)
        #expect(session.shown == [1, 3, 2])
    }

    /// The server sees a click by itself, but need not follow it.
    @Test func theServerIsToldOfAClickItDoesNotFollow() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2))
        session.handle(.activeWindowChanged(id: 1))
        session.mac.click(try #require(session.nsWindow(2)))
        session.mac.pass(.milliseconds(900))
        #expect(session.server.asked.isEmpty)
        session.mac.pass(.milliseconds(100))
        #expect(session.server.takeAsked() == ["activate 2"])
        session.mac.pass(.seconds(5))
        #expect(session.keyWindowID == 2)
        #expect(session.server.asked.isEmpty)
        // What it says from then on counts.
        session.handle(.windowOrderChanged([1, 2]))
        #expect(session.shown == [1, 2])
    }

    /// Windows ignores a click on a window behind its modal dialog, and says nothing (observed live).
    @Test func aWindowBehindItsDialogLeavesItTheKeyboard() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        try session.open(remoteWindow(1, style: 0x080F_0000))
        try session.open(remoteWindow(2, "Question", owner: 1, style: 0x880B_0000))
        try session.open(remoteWindow(3, "Really?", owner: 2, style: 0x800B_0000))
        // Of the same program, but with no dialog of its own.
        try session.open(remoteWindow(4, style: 0x080F_0000))
        session.handle(.windowOrderChanged([3, 2, 1, 4]), .activeWindowChanged(id: 3))
        for id in [1, 2, 4] as [UInt32] {
            session.mac.click(try #require(session.nsWindow(id)))
            #expect(session.keyWindowID == 3)
            #expect(session.shown == [3, 2, 1, 4])
        }
        session.mac.choose(try #require(session.nsWindow(1)))
        #expect(session.keyWindowID == 3)
        // The program can turn to it all the same.
        session.handle(.activeWindowChanged(id: 1))
        #expect(session.keyWindowID == 1)
        session.handle(.activeWindowChanged(id: 3))
        #expect(session.keyWindowID == 3)
        #expect(session.server.asked.isEmpty)

        session.mac.choose(settings)
        session.mac.click(try #require(session.nsWindow(1)))
        #expect(session.keyWindowID == 3)
        #expect(session.server.takeAsked() == ["deactivate 3", "activate 3"])
    }

    /// xrdp says nothing of its active window: it is where the user turned, or AppKit for them.
    @Test func aServerThatNamesNoActiveWindowIsToldOfEveryOne() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        for id in 1 ... 3 as ClosedRange<UInt32> {
            try session.open(remoteWindow(id))
        }
        session.mac.choose(try #require(session.nsWindow(1)))
        session.mac.pass(.seconds(2))
        #expect(session.keyWindowID == 1)
        session.mac.click(try #require(session.nsWindow(2)))
        session.mac.pass(.seconds(2))
        session.mac.choose(try #require(session.nsWindow(3)))
        #expect(session.keyWindowID == 3)
        #expect(session.server.takeAsked() == ["activate 1", "activate 3"])

        session.handle(.windowDeleted(id: 3))
        #expect(session.keyWindowID == 2)
        #expect(session.server.takeAsked() == ["activate 2"])
    }

    /// Whatever the server does with the user's switches and whatever it does by itself: once it is
    /// quiet for a while, the Mac has the keyboard where the server has it. Every other server is one
    /// that need not say so.
    @Test(arguments: [3, 6, 14, 35] as [UInt64])
    func inTheEndTheKeyboardIsWhereTheServerHasIt(seed: UInt64) throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        var server = try SwitchingServer(for: session, seed: seed)
        for step in 0 ..< 40 {
            switch server.random(8) {
            case 0, 1, 2:
                session.mac.choose(try #require(session.nsWindow(server.someWindow())))
            case 3:
                let id = server.someWindow()
                session.mac.click(try #require(session.nsWindow(id)))
                server.receive(.click(id))
            case 4:
                server.switchByItself()
            case 5 where server.random(4) == 0:
                session.mac.choose(settings)
                if server.random(2) == 0 {
                    session.mac.choose(try #require(session.nsWindow(server.someWindow())))
                }
            case 6 where server.random(4) == 0:
                try server.replaceWindow()
            default:
                break
            }
            server.pass(.milliseconds(server.random(5) == 0 ? 900 : server.random(150)))
            guard step % 8 == 7 else {
                continue
            }
            if session.mac.keyWindow === settings {
                session.mac.choose(try #require(session.nsWindow(server.someWindow())))
            }
            server.pass(.seconds(4))
            #expect(server.active != nil)
            #expect(session.keyWindowID == server.active, "step \(step)")
        }
    }

    // MARK: - Order

    @Test func theWindowsAreInTheServersOrder() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        for id in 1 ... 4 as ClosedRange<UInt32> {
            try session.open(remoteWindow(id))
        }
        #expect(session.shown == [4, 3, 2, 1])
        for order in [[2, 4, 1, 3], [3, 1, 4, 2], [1, 2, 3, 4]] as [[UInt32]] {
            session.handle(.windowOrderChanged(order))
            #expect(session.shown == order)
        }
    }

    /// Putting the front window behind the others had it disappear behind another app's.
    @Test func noWindowGoesBehindAnotherOfTheAppsToFollowTheOrder() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let settings = session.appWindow()
        let behind = session.appWindow()
        behind.orderFront(nil)
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2))
        settings.orderFront(nil)
        try session.open(remoteWindow(3))
        func order() -> [String] {
            NSApp.orderedWindows.filter(\.isVisible).compactMap { window in
                if window === settings {
                    return "settings"
                }
                return window === behind ? "behind" : session.windows.presenters.first { $1.window === window }.map { "\($0.key)" }
            }
        }
        #expect(order() == ["3", "settings", "2", "1", "behind"])
        session.handle(.windowOrderChanged([2, 1, 3]))
        #expect(order() == ["2", "1", "3", "settings", "behind"])
        session.handle(.windowOrderChanged([2, 3, 1]))
        #expect(order() == ["2", "3", "1", "settings", "behind"])
    }

    // MARK: - Minimizing

    @Test func aWindowTheServerMinimizesGoesToTheDockAndBack() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        let place = session.nsWindow(1)?.frame
        // Windows puts it far off its desktop.
        var minimized = remoteWindow(1, state: .minimized)
        minimized.origin = RDPRemoteAppPoint(x: -32_000, y: -32_000)
        session.handle(.windowUpdated(minimized))
        #expect(session.mac.animations.map(\.isMinimizing) == [true])
        #expect(session.nsWindow(1)?.frame == place)
        session.mac.finishAnimations()
        #expect(session.shown.isEmpty)
        #expect(session.windows.phase == .windows)

        session.handle(.windowUpdated(remoteWindow(1)))
        #expect(session.mac.animations.map(\.isMinimizing) == [false])
        session.mac.finishAnimations()
        #expect(session.shown == [1])
        #expect(session.server.asked.isEmpty)
    }

    /// Windows says that it is active before it says that it is not minimized any more (observed live).
    @Test func aWindowTheProgramRestoresGetsTheKeyboard() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2))
        session.handle(.windowUpdated(remoteWindow(1, state: .minimized)), .activeWindowChanged(id: 2))
        session.mac.finishAnimations()
        #expect(session.keyWindowID == 2)

        session.handle(.windowOrderChanged([1, 2]), .activeWindowChanged(id: 1))
        session.handle(.windowUpdated(remoteWindow(1, state: .minimized)))
        #expect(session.keyWindowID == 2)
        session.handle(.windowUpdated(remoteWindow(1)))
        session.mac.finishAnimations()
        #expect(session.keyWindowID == 1)
        #expect(session.shown == [1, 2])
        #expect(session.server.asked.isEmpty)
    }

    /// As from the Dock, and by an app that minimizes others' windows.
    @Test func theServerIsToldOfAWindowTheUserMinimizesAndRestores() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        let window = try #require(session.nsWindow(1))
        session.mac.minimize(window)
        session.mac.finishAnimations()
        #expect(session.server.takeAsked() == ["minimize 1"])
        session.handle(.windowUpdated(remoteWindow(1, state: .minimized)))
        #expect(session.mac.animations.isEmpty)

        session.mac.restore(window)
        session.mac.finishAnimations()
        #expect(session.server.takeAsked() == ["restore 1"])
        session.handle(.windowUpdated(remoteWindow(1)))
        #expect(session.mac.animations.isEmpty)
        #expect(session.server.asked.isEmpty)
    }

    /// xrdp 0.10.1 says of a window it was told to minimize that it is hidden, and so does Windows of a
    /// program that goes to the notification area then (observed live). It went from the screen with no
    /// way back, and the session ended while the program ran.
    @Test func aWindowTheServerHidesToMinimizeItIsInTheDock() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        var isFinished = false
        session.windows.onFinish = { isFinished = true }
        try session.open(remoteWindow(1))
        let window = try #require(session.nsWindow(1))
        window.performMiniaturize(nil)
        // As Windows does at first, before it hides the window.
        var offTheDesktop = remoteWindow(1)
        offTheDesktop.origin = RDPRemoteAppPoint(x: -63_986, y: -64_000)
        session.handle(.windowUpdated(offTheDesktop))
        session.handle(.windowUpdated(remoteWindow(1, state: .hidden)))
        #expect(session.mac.animations.map(\.isMinimizing) == [true])
        session.mac.finishAnimations()
        #expect(session.windows.phase == .windows)
        session.mac.pass(.seconds(60))
        #expect(!isFinished)
        // Its title can still change.
        session.handle(.windowUpdated(remoteWindow(1, "Letter", state: .hidden)))
        #expect(session.nsWindow(1) === window)
        #expect(window.title == "Letter")

        #expect(session.server.takeAsked() == ["minimize 1"])
        session.mac.restore(window)
        session.mac.finishAnimations()
        #expect(session.server.takeAsked() == ["restore 1"])
        session.handle(.windowUpdated(remoteWindow(1)))
        #expect(session.shown == [1])
        #expect(session.mac.animations.isEmpty)

        // The program hides it by itself.
        session.handle(.windowUpdated(remoteWindow(1, state: .hidden)))
        session.mac.pass(.seconds(1))
        #expect(session.nsWindow(1) == nil)
        #expect(session.windows.phase == .noWindow)
        session.mac.pass(.seconds(60))
        #expect(isFinished)
    }

    /// Hiding is no answer to a request the server had left without one.
    /// As Windows Server 2025 says it at 200 %.
    private func minimizedPlace(_ id: UInt32, state: RDPRemoteAppWindow.ShowState = .hidden) -> RDPRemoteAppWindow {
        var window = remoteWindow(id, state: state)
        window.origin = RDPRemoteAppPoint(x: -63_986, y: -64_000)
        window.size = RDPRemoteAppSize(width: 24, height: 56)
        return window
    }

    /// The user minimizes a program that goes to the notification area with the button in its own
    /// title bar: Windows hides its window, and puts it with the minimized ones up to 80 ms later
    /// (observed live).
    @Test func aWindowMinimizedByItsOwnButtonIsInTheDock() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        var isFinished = false
        session.windows.onFinish = { isFinished = true }
        var phases: [RDPRemoteAppWindowsController.Phase] = []
        session.windows.onPhaseChange = { [windows = session.windows] in phases.append(windows.phase) }
        try session.open(remoteWindow(1))
        let window = try #require(session.nsWindow(1))
        session.handle(.windowUpdated(remoteWindow(1, state: .hidden)))
        session.mac.pass(.milliseconds(80))
        #expect(session.shown == [1])
        session.handle(.windowUpdated(minimizedPlace(1)))
        #expect(session.mac.animations.map(\.isMinimizing) == [true])
        session.mac.finishAnimations()
        session.mac.pass(.seconds(60))
        #expect(session.nsWindow(1) === window)
        #expect(phases == [.windows])
        #expect(!isFinished)
        #expect(session.server.asked.isEmpty)

        session.mac.restore(window)
        session.mac.finishAnimations()
        #expect(session.server.takeAsked() == ["restore 1"])
        // It is at its place first, and then there.
        session.handle(.windowUpdated(remoteWindow(1, state: .hidden)))
        session.handle(.windowUpdated(remoteWindow(1)))
        session.mac.pass(.seconds(1))
        #expect(session.shown == [1])
        #expect(session.mac.animations.isEmpty)
    }

    /// However late Windows says it, the user has the window back.
    @Test func aWindowThatGoesToTheMinimizedOnesLateIsInTheDock() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        var isFinished = false
        session.windows.onFinish = { isFinished = true }
        try session.open(remoteWindow(1))
        session.handle(.windowUpdated(remoteWindow(1, state: .hidden)))
        session.mac.pass(.seconds(10))
        #expect(session.shown.isEmpty)
        session.handle(.windowUpdated(minimizedPlace(1)))
        session.mac.finishAnimations()
        session.mac.pass(.seconds(60))
        #expect(session.nsWindow(1)?.title == "Window")
        #expect(session.windows.phase == .windows)
        #expect(!isFinished)
    }

    /// Some programs go to the notification area only a moment after they are minimized.
    @Test func aMinimizedWindowThatIsHiddenStaysInTheDock() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        let window = try #require(session.nsWindow(1))
        window.performMiniaturize(nil)
        session.handle(.windowUpdated(minimizedPlace(1, state: .minimized)))
        session.mac.pass(.milliseconds(100))
        session.handle(.windowUpdated(minimizedPlace(1)))
        session.mac.finishAnimations()
        session.mac.pass(.seconds(60))
        #expect(session.nsWindow(1) === window)
        #expect(session.windows.phase == .windows)
        // Until the program ends.
        session.handle(.windowDeleted(id: 1))
        #expect(session.nsWindow(1) == nil)
    }

    /// Windows hides a window's dialogs as it minimizes the window, and a program can hide its window
    /// as the user closes it: neither goes where the minimized ones are (observed live).
    @Test func aWindowHiddenWhereItIsGoes() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        try session.open(remoteWindow(2, "Find", owner: 1))
        try session.open(remoteWindow(3))
        session.handle(.windowUpdated(remoteWindow(2, "Find", owner: 1, state: .hidden)))
        #expect(session.nsWindow(2) == nil)
        session.handle(.windowUpdated(minimizedPlace(1, state: .minimized)))
        session.handle(.windowUpdated(remoteWindow(3, state: .hidden)))
        #expect(session.nsWindow(3) != nil)
        session.mac.pass(.milliseconds(250))
        #expect(session.nsWindow(3) == nil)
        // Nor does one without a button to minimize it wait for that.
        try session.open(remoteWindow(5, style: 0x000D_0000))
        session.handle(.windowUpdated(remoteWindow(5, style: 0x000D_0000, state: .hidden)))
        #expect(session.nsWindow(5) == nil)
        // One that closes is deleted at once, and need not wait.
        try session.open(remoteWindow(4))
        session.handle(.windowUpdated(remoteWindow(4, state: .hidden)), .windowDeleted(id: 4))
        #expect(session.nsWindow(4) == nil)
    }

    /// A window of a program's own use, far off the desktop, which never came in.
    @Test func aWindowNobodySawDoesNotComeIntoTheDock() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        try session.open(minimizedPlace(2, state: .normal), withPicture: false)
        session.handle(.windowUpdated(minimizedPlace(2)))
        #expect(session.nsWindow(2) == nil)
        #expect(session.mac.animations.isEmpty)
    }

    @Test func aWindowHiddenLaterOnIsNotTakenForAMinimizedOne() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        for id in [1, 2] as [UInt32] {
            try session.open(remoteWindow(id))
        }
        try #require(session.nsWindow(1)).performMiniaturize(nil)
        session.mac.pass(.seconds(2))
        session.handle(.windowUpdated(remoteWindow(1, state: .hidden)))
        session.mac.pass(.seconds(1))
        #expect(session.nsWindow(1) == nil)

        try #require(session.nsWindow(2)).performMiniaturize(nil)
        session.handle(.windowUpdated(remoteWindow(2, state: .minimized)))
        session.handle(.windowUpdated(remoteWindow(2, state: .hidden)))
        #expect(session.nsWindow(2) == nil)
    }

    /// AppKit shows a window again only if it was on the screen before it was minimized: it is there
    /// as a clear one.
    @Test func aWindowThatComesMinimizedIsNotSeenOnTheScreen() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        session.windows.handle(.windowCreated(remoteWindow(1, state: .minimized)))
        let window = try #require(session.nsWindow(1))
        #expect(window.alphaValue == 0)
        session.mac.finishAnimations()
        #expect(window.alphaValue == 1)
        #expect(window.isVisible == false)
    }

    /// macOS restores a window by itself only while none of the app's shows.
    @Test func theDockIconBringsBackTheWindowUsedLast() {
        _ = NSApplication.shared
        let windows = [PlacedWindow(), PlacedWindow(), PlacedWindow()]
        defer { windows.forEach { $0.close() } }
        #expect(RDPRemoteAppWindowsController.shouldHandleReopen())
        windows.forEach { $0.isInDock = true }
        windows[1].becomeKey()
        #expect(RDPRemoteAppWindowsController.shouldHandleReopen() == false)
        #expect(windows.map(\.wasRestored) == [false, true, false])

        windows[0].isInDock = false
        #expect(RDPRemoteAppWindowsController.shouldHandleReopen())
        #expect(windows.map(\.wasRestored) == [false, true, false])
    }

    // MARK: - How a window looks

    @Test func aWindowGetsTheRadiusOfTheServersCorners() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1), withPicture: false)
        #expect(session.videoView(1)?.videoLayout?.cornerRadius == 8)
        #expect(session.placeholder(1)?.cornerRadius == 8)
        session.handle(.windowUpdated(remoteWindow(1, state: .maximized)))
        #expect(session.videoView(1)?.videoLayout?.cornerRadius == 0)
        #expect(session.placeholder(1)?.cornerRadius == 0)
    }

    /// AppKit keeps the shadow of a window that is not opaque as it was until told.
    @Test func theShadowIsDrawnAgainWhenTheOutlineChanges() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1), withPicture: false)
        let window = try #require(session.nsWindow(1))
        object_setClass(window, ShadowCountingWindow.self)
        defer { object_setClass(window, RDPRemoteAppNSWindow.self) }
        func redraws(_ change: () throws -> Void) rethrows -> Int {
            let before = ShadowCountingWindow.shadowCount
            try change()
            return ShadowCountingWindow.shadowCount - before
        }
        #expect(try redraws { session.windows.present(try picture(windowID: 1)) } == 1)
        #expect(try redraws { session.windows.present(try picture(windowID: 1)) } == 0)
        #expect(redraws { session.handle(.windowUpdated(remoteWindow(1, state: .maximized))) } == 1)
        session.mac.minimize(window)
        #expect(redraws { session.mac.finishAnimations() } == 0)
        session.mac.restore(window)
        #expect(redraws { session.mac.finishAnimations() } == 1)
    }

    /// It is all the server's picture: round corners show what is behind them, and one partly off the
    /// screen stays there.
    @Test func theWindowIsAsTheServerHasIt() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        let window = try #require(session.nsWindow(1))
        #expect(window.isOpaque == false)
        #expect(window.backgroundColor == .clear)
        #expect(window.collectionBehavior.contains(.participatesInCycle))
        // AppKit would put it below the menu bar.
        let outside = CGRect(x: 0, y: 100_000, width: 800, height: 600)
        #expect(window.constrainFrameRect(outside, to: NSScreen.screens.first) == outside)
        // An assistive app closes it, say.
        #expect(window.delegate?.windowShouldClose?(window) == false)
        #expect(session.server.takeAsked() == ["close 1"])
    }

    /// The app closes all its windows, say. Only the server can end the program, which would run on
    /// unseen with its window gone from the Mac.
    @Test func aWindowTheAppClosesStaysUntilTheServerClosesIt() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        try session.open(remoteWindow(1))
        let window = try #require(session.nsWindow(1))
        _ = session.server.takeAsked()
        window.close()
        #expect(window.isVisible)
        #expect(session.server.takeAsked() == ["close 1"])
        session.handle(.windowDeleted(id: 1))
        #expect(!window.isVisible)
        #expect(session.server.takeAsked().isEmpty)
    }
}

/// A frame clock's test counts the screen changes posted, by this one too: they run in turn.
extension FramePresentationClockPublishingTests {
    /// The screen the windows show on, before it changed its size, or another one.
    private final class SmallerScreen: NSScreen {
        var number = CGMainDisplayID()

        override var visibleFrame: NSRect {
            NSRect(x: 0, y: 0, width: 1_000, height: 700)
        }

        override var backingScaleFactor: CGFloat {
            1
        }

        override var deviceDescription: [NSDeviceDescriptionKey: Any] {
            [NSDeviceDescriptionKey("NSScreenNumber"): NSNumber(value: number)]
        }
    }

    @Test(.enabled(if: hasScreen)) func theAppIsToldOfTheDesktopForAScreenThatChanged() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        var asked: [RDPDisplayRequest] = []
        session.windows.onDisplayChange = { asked.append($0) }
        func screenChanges() {
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        }
        screenChanges()
        #expect(session.windows.desktop == nil)
        let first = session.windows.show(on: SmallerScreen())
        #expect(session.windows.desktop == first)
        screenChanges()
        let desktop = try #require(session.windows.desktop)
        #expect(asked == [desktop])
        #expect(desktop != first)
        screenChanges()
        #expect(asked.count == 1)
    }

    /// An external display goes away as it sleeps, and is a screen again when it wakes.
    @Test(.enabled(if: hasScreen)) func theWindowsGoBackToTheirScreenOnceItIsBack() throws {
        let session = RemoteAppSessionOnTheMac()
        defer { session.end() }
        let external = SmallerScreen()
        external.number = CGMainDisplayID() &+ 1
        var asked: [RDPDisplayRequest] = []
        session.windows.onDisplayChange = { asked.append($0) }
        func screensChange(to screens: [NSScreen]) {
            session.mac.screens = screens
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        }
        let screens = NSScreen.screens
        let desktop = session.windows.show(on: external)
        screensChange(to: screens + [external])
        #expect(asked.isEmpty)
        screensChange(to: screens)
        let main = try #require(session.windows.desktop)
        #expect(main != desktop)
        screensChange(to: screens + [external])
        #expect(asked == [main, desktop])
        #expect(session.windows.desktop == desktop)
    }
}
#endif
