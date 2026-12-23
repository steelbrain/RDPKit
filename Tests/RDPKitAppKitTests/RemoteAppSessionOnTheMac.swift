#if os(macOS)
import AppKit
import Combine
import RDPKit
@testable import RDPKitAppKit
import Testing

/// Whether this Mac has a screen, as one that nobody is logged in to has not: without one there is no
/// order of windows and no place for them.
let hasScreen = CGMainDisplayID() != kCGNullDirectDisplay

/// Stands in for AppKit where a test runner is no app: it is not active, so none of its windows has
/// the keyboard. The windows are real, and so is their order. As with AppKit, one that goes gives
/// the keyboard to the frontmost of the others.
@MainActor
final class RemoteAppMacStandIn: RDPRemoteAppMac {
    var isActive = true
    var isHidden = false
    var screens = NSScreen.screens
    private(set) var keyWindow: NSWindow?
    private(set) var currentEvent: NSEvent?
    /// The windows on their way into the Dock or out of it.
    private(set) var animations: [(window: NSWindow, isMinimizing: Bool)] = []
    private var timers: [(id: Int, due: Duration, action: @MainActor () -> Void)] = []
    private var timerCount = 0
    private var now = Duration.zero
    private var observation: AnyCancellable?

    init() {
        _ = NSApplication.shared
        observation = NotificationCenter.default
            .publisher(for: NSWindow.willCloseNotification)
            .sink { [weak self] notification in
                (notification.object as? NSWindow).map { self?.windowLeaves($0) }
            }
    }

    func makeKey(_ window: NSWindow) {
        if window.canBecomeKey {
            giveKeyboard(to: window)
        }
    }

    func makeKeyAndOrderFront(_ window: NSWindow) {
        window.orderFront(nil)
        makeKey(window)
    }

    func minimize(_ window: NSWindow) {
        animations.append((window, true))
    }

    func restore(_ window: NSWindow) {
        animations.append((window, false))
    }

    func after(_ time: Duration, _ action: @escaping @MainActor () -> Void) -> RDPRemoteAppTimer {
        timerCount += 1
        let id = timerCount
        timers.append((id, now + time, action))
        return RDPRemoteAppTimer { [weak self] in
            self?.timers.removeAll { $0.id == id }
        }
    }

    /// What is to be done now, or within `time`, happens.
    func pass(_ time: Duration = .zero) {
        let end = now + time
        while let next = timers.filter({ $0.due <= end }).min(by: { ($0.due, $0.id) < ($1.due, $1.id) }) {
            now = max(now, next.due)
            timers.removeAll { $0.id == next.id }
            next.action()
        }
        now = end
    }

    /// The user clicks into the window, which has it become key with the click under way.
    func click(_ window: NSWindow) {
        currentEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )
        makeKeyAndOrderFront(window)
        currentEvent = nil
        pass()
    }

    /// The user turns to the window otherwise, as in the Window menu.
    func choose(_ window: NSWindow) {
        makeKeyAndOrderFront(window)
        pass()
    }

    /// The user turns to another app.
    func deactivate() {
        isActive = false
        giveKeyboard(to: nil)
        pass()
    }

    /// AppKit's animations end, in turn.
    func finishAnimations() {
        while !animations.isEmpty {
            let (window, isMinimizing) = animations.removeFirst()
            if isMinimizing {
                window.orderOut(nil)
                windowLeaves(window)
                NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
            } else {
                window.orderFront(nil)
                NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
            }
        }
        pass()
    }

    /// Off the screen, by whatever does that.
    func windowLeaves(_ window: NSWindow) {
        animations.removeAll { $0.window === window }
        if window === keyWindow || keyWindow?.sheetParent === window {
            giveKeyboard(to: NSApp.orderedWindows.first {
                $0.isVisible && $0.canBecomeKey && $0 !== window && $0.sheetParent !== window
            })
        }
    }

    private func giveKeyboard(to window: NSWindow?) {
        guard window !== keyWindow else {
            return
        }
        let old = keyWindow
        keyWindow = window
        old?.resignKey()
        window?.becomeKey()
    }
}

/// A window of the app's that is none of the program's.
final class AppWindow: NSWindow {
    private weak var mac: RemoteAppMacStandIn?
    /// The window this is a sheet of.
    weak var parentOfSheet: NSWindow?

    override var sheetParent: NSWindow? {
        parentOfSheet
    }

    init(_ mac: RemoteAppMacStandIn) {
        self.mac = mac
        super.init(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        alphaValue = 0
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        mac?.windowLeaves(self)
    }
}

/// The server's end, which records what the windows ask of it.
final class RemoteAppServerStandIn: RDPRemoteAppWindowServer {
    let isEnhanced = true
    let roundsCorners = true
    private(set) var asked: [String] = []
    var onActivate: ((_ id: UInt32) -> Void)?

    /// What was asked since the last time.
    func takeAsked() -> [String] {
        defer { asked = [] }
        return asked
    }

    func setActive(_ isActive: Bool, window id: UInt32) -> Bool {
        asked.append("\(isActive ? "activate" : "deactivate") \(id)")
        if isActive {
            onActivate?(id)
        }
        return true
    }

    func perform(_ command: RDPRemoteAppSession.WindowCommand, onWindow id: UInt32) -> Bool {
        asked.append("\(command) \(id)")
        return true
    }

    func moveWindow(
        _ window: RDPRemoteAppWindow,
        to origin: RDPRemoteAppPoint,
        size: RDPRemoteAppSize,
        isSnapped _: Bool
    ) -> Bool {
        asked.append("move \(window.id) to \(origin.x),\(origin.y) \(size.width)x\(size.height)")
        return true
    }
}

/// A server that activates windows as it likes, by itself too: one as Windows, which takes its time,
/// loses a switch it is told of while it makes another, or right after the keyboard left, and ignores
/// a click on a window behind its modal dialog, or one as Weston, which says what it did only when it next draws.
@MainActor
struct SwitchingServer {
    enum Message {
        case activate(UInt32)
        case click(UInt32)
        case deactivate
    }

    private let session: RemoteAppSessionOnTheMac
    private let drawsSeldom: Bool
    /// How long it goes on to draw.
    private var drawing = Duration.zero
    private var state: UInt64
    private(set) var active: UInt32?
    /// Window 1 has a modal dialog, 2.
    private var windows: [UInt32] = [1, 2, 3, 4]
    private var nextID: UInt32 = 5
    private var received: [Message] = []
    /// What is on its way to the Mac.
    private var said: [(after: Duration, event: RDPRemoteAppEvent)] = []

    init(for session: RemoteAppSessionOnTheMac, seed: UInt64) throws {
        self.session = session
        state = seed
        drawsSeldom = seed.isMultiple(of: 2)
        try session.open(remoteWindow(1, style: 0x080F_0000))
        try session.open(remoteWindow(2, "Question", owner: 1, style: 0x800B_0000))
        try session.open(remoteWindow(3))
        try session.open(remoteWindow(4))
        active = 2
        session.handle(.activeWindowChanged(id: 2))
        _ = session.server.takeAsked()
    }

    /// SplitMix64, for the same run each time.
    mutating func random(_ bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((value ^ (value >> 31)) % UInt64(bound))
    }

    mutating func someWindow() -> UInt32 {
        windows[random(windows.count)]
    }

    mutating func receive(_ message: Message) {
        received.append(message)
    }

    mutating func switchByItself() {
        let id = someWindow()
        active = id == 1 ? 2 : id
        tell()
    }

    /// Closes a window that has no dialog, and opens another.
    mutating func replaceWindow() throws {
        let old = windows.removeLast()
        said.append((.zero, .windowDeleted(id: old)))
        if active == old {
            active = 2
        }
        tell()
        deliver(all: true)
        try session.open(remoteWindow(nextID))
        windows.append(nextID)
        active = nextID
        nextID += 1
        tell()
    }

    /// Time passes: what was asked arrives, and the server does some of it and says so.
    mutating func pass(_ time: Duration) {
        var rest = time
        while rest > .zero {
            let slice = min(rest, .milliseconds(20))
            rest -= slice
            session.mac.pass(slice)
            for index in said.indices {
                said[index].after -= slice
            }
            deliver(all: false)
            takeAsked()
            if drawsSeldom {
                take()
                if drawing > .zero {
                    drawing -= slice
                    say()
                }
            } else if !received.isEmpty, random(6) == 0 {
                // All it has got by then, with one answer.
                take()
                say()
            }
        }
    }

    private mutating func takeAsked() {
        for asked in session.server.takeAsked() {
            let words = asked.split(separator: " ")
            switch words.first {
            case "activate": words.last.flatMap { UInt32($0) }.map { receive(.activate($0)) }
            case "deactivate": receive(.deactivate)
            default: Issue.record("asked to \(asked)")
            }
        }
    }

    private mutating func take() {
        var before = active
        var hasLeft = false
        for message in received {
            switch message {
            case let .activate(id):
                if windows.contains(id), drawsSeldom || id != before && !(hasLeft && random(2) == 0) {
                    active = id
                }
            case let .click(id):
                if windows.contains(id), id != 1 {
                    active = id
                }
            case .deactivate:
                active = nil
                before = nil
                hasLeft = true
            }
        }
        received = []
    }

    /// It does something by itself, which it draws.
    private mutating func tell() {
        drawing = .seconds(1)
        say()
    }

    private mutating func say() {
        let delay = max(said.last?.after ?? .zero, .milliseconds(random(300)))
        said.append((delay, .activeWindowChanged(id: active)))
    }

    private mutating func deliver(all: Bool) {
        while let next = said.first, all || next.after <= .zero {
            said.removeFirst()
            session.handle(next.event)
        }
    }
}

/// A RemoteApp session whose windows show, clear ones, as nobody is to see them.
@MainActor
final class RemoteAppSessionOnTheMac {
    let mac: RemoteAppMacStandIn
    let server = RemoteAppServerStandIn()
    let windows: RDPRemoteAppWindowsController
    /// Of tests' own, closed with the session.
    private var appWindows: [AppWindow] = []

    init(on mac: RemoteAppMacStandIn = RemoteAppMacStandIn()) {
        self.mac = mac
        windows = RDPRemoteAppWindowsController(untitledWindowTitle: "Program", on: mac)
        windows.updateLayout(RDPServerLayout(
            monitors: [],
            graphicsResetCount: 1,
            graphicsOutputRect: RDPFrameRect(left: 0, top: 0, right: 1_600, bottom: 900)
        ))
        windows.attach(server)
    }

    func end() {
        windows.reset()
        mac.pass()
        appWindows.forEach { $0.close() }
    }

    func appWindow() -> AppWindow {
        let window = AppWindow(mac)
        appWindows.append(window)
        return window
    }

    /// The server opens a window, whose picture comes with it unless said otherwise.
    func open(_ window: RDPRemoteAppWindow, withPicture: Bool = true) throws {
        handle(.windowCreated(window))
        // Before it comes in, for nothing to flash up on the screen of whoever runs the tests.
        nsWindow(window.id)?.alphaValue = 0
        if withPicture {
            windows.present(try picture(windowID: UInt64(window.id)))
        }
        mac.pass()
    }

    func handle(_ events: RDPRemoteAppEvent...) {
        events.forEach(windows.handle)
        mac.pass()
    }

    func nsWindow(_ id: UInt32) -> RDPRemoteAppNSWindow? {
        windows.presenters[id]?.window
    }

    func videoView(_ id: UInt32) -> RDPRemoteDesktopVideoView? {
        subview(of: id)
    }

    func inputView(_ id: UInt32) -> RDPRemoteInputView? {
        subview(of: id)
    }

    /// Shows the window's title in place of its picture.
    func placeholder(_ id: UInt32) -> NSBox? {
        subview(of: id)
    }

    private func subview<View: NSView>(of id: UInt32) -> View? {
        nsWindow(id)?.contentView?.subviews.lazy.compactMap { $0 as? View }.first
    }

    /// The program's window with the keyboard.
    var keyWindowID: UInt32? {
        windows.presenters.first { $1.window === mac.keyWindow }?.key
    }

    /// The program's windows on the screen, from front to back.
    var shown: [UInt32] {
        NSApp.orderedWindows.compactMap { window in
            window.isVisible ? windows.presenters.first { $1.window === window }?.key : nil
        }
    }
}

final class InputStandIn: RDPInputEventSending {
    let supportsUnicodeInput = true
    func send(_: [RDPSlowPathInputEvent]) {}
}

/// A main window, unless said otherwise.
func remoteWindow(
    _ id: UInt32,
    _ title: String = "Window",
    owner: UInt32? = nil,
    style: UInt32 = 0x000F_0000,
    extendedStyle: UInt32 = 0,
    state: RDPRemoteAppWindow.ShowState = .normal
) -> RDPRemoteAppWindow {
    var window = RDPRemoteAppWindow(id: id)
    window.title = title
    window.ownerID = owner
    window.style = style
    window.extendedStyle = extendedStyle
    window.showState = state
    window.origin = RDPRemoteAppPoint(x: 100, y: 50)
    window.size = RDPRemoteAppSize(width: 800, height: 600)
    return window
}

/// A picture of the desktop, or of one window.
func picture(width: UInt16 = 16, height: UInt16 = 16, windowID: UInt64? = nil) throws -> RDPDecodedFramePresentation {
    var imageBuffer: CVPixelBuffer?
    #expect(CVPixelBufferCreate(kCFAllocatorDefault, Int(width), Int(height), kCVPixelFormatType_32BGRA, nil, &imageBuffer) == kCVReturnSuccess)
    var frame = RDPGraphicsFrameSnapshot(
        frameID: nil,
        surfaceID: 0,
        codecID: 0,
        codecName: "test",
        pixelFormat: 0,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: width, bottom: height),
        regionRects: [],
        encodedVideoData: Data()
    )
    frame.windowMapping = windowID.map { RDPGraphicsWindowMapping(windowID: $0, width: width, height: height) }
    return try RDPDecodedFramePresentation(frame: frame, imageBuffer: #require(imageBuffer))
}
#endif
