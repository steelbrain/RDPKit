import Foundation
@preconcurrency import NIOCore

/// Launches programs in a RemoteApp session and acts on their windows ([MS-RDPERP]).
///
/// `onRemoteAppReady` hands it out once the server's handshake is done. Mouse and keyboard input
/// goes through ``RDPInputSession`` as in any session, in the desktop's coordinates. Every method
/// may be called from any thread, sends in the order called, and returns false when nothing was
/// sent: the session ``isEnded``, or as the method says.
public final class RDPRemoteAppSession: @unchecked Sendable {
    /// What a window's title bar or system menu can ask for ([MS-RDPERP] 2.2.2.6.3).
    public enum WindowCommand: UInt16, Sendable {
        case size = 0xF000
        case move = 0xF010
        case minimize = 0xF020
        case maximize = 0xF030
        case close = 0xF060
        /// Opens the system menu, as Alt+Space does.
        case systemMenu = 0xF100
        case restore = 0xF120
        case defaultAction = 0xF160
    }

    /// What the user did at a notification icon ([MS-RDPERP] 2.2.2.6.4). From ``contextMenu`` on
    /// they are only for icons whose ``RDPRemoteAppNotificationIcon/version`` is above 0.
    public enum NotificationIconEvent: UInt32, Sendable {
        case leftButtonDown = 0x0201
        case leftButtonUp = 0x0202
        case leftButtonDoubleClick = 0x0203
        case rightButtonDown = 0x0204
        case rightButtonUp = 0x0205
        case rightButtonDoubleClick = 0x0206
        /// The icon's menu was asked for with the keyboard.
        case contextMenu = 0x007B
        case select = 0x0400
        case keyboardSelect = 0x0401
        case notificationShown = 0x0402
        /// The notification went away with its icon.
        case notificationHidden = 0x0403
        case notificationTimedOut = 0x0404
        case notificationClicked = 0x0405
    }

    /// The connection this session belongs to.
    public let connectionContext: RDPConnectionContext
    /// Whether the server runs Enhanced RemoteApp, in which each window's graphics come on their
    /// own, with alpha, as `RDPGraphicsFrameSnapshot.windowMapping` says. Otherwise windows are
    /// parts of the desktop's picture.
    public let isEnhanced: Bool
    private let flags: RDPRemoteAppHandshakeFlags
    private let serverSupportsCloaking: Bool
    private let userChannelID: UInt16
    private let staticChannelID: UInt16
    private let channel: Channel
    private let chunkSize: RDPStaticVirtualChannelChunkSize
    private let lock = NSLock()
    /// The latest PDU for each system parameter sent, in the order first sent.
    private var systemParameters: [(type: UInt32, pdu: Data)] = []
    /// Whether the app has sent a work area, which RDPKit then leaves to it.
    private var hasWorkAreaOfApp = false
    /// Where the server's desktop has the primary monitor's top left: 0,0 but on xrdp.
    private var primaryPlace = RDPRemoteAppPoint.zero
    /// What was sent that the window model does not have yet.
    private var pendingActions: [RDPRemoteAppWindowAction] = []
    /// The programs the app launched that the server has not answered for, and whether it has
    /// started one.
    private var unansweredPrograms: [String] = []
    private var latestLaunch = NIODeadline.now()
    private var hasStartedProgram = false
    /// Has the session thread take ``takePendingActions()``.
    private let pendingMoveHandler: @Sendable () -> Void

    init(
        flags: RDPRemoteAppHandshakeFlags,
        serverSupportsCloaking: Bool,
        userChannelID: UInt16,
        staticChannelID: UInt16,
        channel: Channel,
        chunkSize: RDPStaticVirtualChannelChunkSize,
        connectionContext: RDPConnectionContext,
        pendingMoveHandler: @escaping @Sendable () -> Void
    ) {
        self.flags = flags
        self.serverSupportsCloaking = serverSupportsCloaking
        isEnhanced = flags.contains(.enhanced)
        self.userChannelID = userChannelID
        self.staticChannelID = staticChannelID
        self.channel = channel
        self.chunkSize = chunkSize
        self.connectionContext = connectionContext
        self.pendingMoveHandler = pendingMoveHandler
    }

    /// Whether the server draws its windows with round corners and sends what is outside them as
    /// opaque black, as Windows Server 2025 does (observed live). It goes by a flag that only that,
    /// Windows 11, version 24H2, and later versions set ([MS-RDPERP] note 12), so it is false for
    /// earlier versions of Windows 11. The handshake's build number tells nothing: Windows Server
    /// 2025 sends 0, as Weston does.
    public var roundsCorners: Bool {
        flags.contains(.extendedParameters3)
    }

    /// Whether this session sends nothing more: the connection has closed. Read from any thread.
    public var isEnded: Bool {
        !channel.isActive
    }

    /// Starts another program; ``RDPRemoteAppEvent/launchCompleted(_:)`` brings the server's
    /// answer. Throws when a string of `app` is too long to send or its program is empty.
    ///
    /// xrdp 0.10.1 answers no launch, and Weston says every program started: when no window comes
    /// after a while, the program may not have.
    @discardableResult
    public func launch(_ app: RDPRemoteApp) throws -> Bool {
        let pdu = try RDPRemoteAppClientPDU.encoded(RDPRemoteAppOrderType.execute, app.encodedExecuteBody())
        return lock.withLock {
            guard send(pdu) else {
                return false
            }
            unansweredPrograms.append(app.program)
            latestLaunch = .now()
            return true
        }
    }

    /// Starts ``RDPConnectionConfiguration/remoteApp``, which the connection keeps track of.
    func launchConfigured(_ app: RDPRemoteApp) throws {
        _ = try send(RDPRemoteAppClientPDU.encoded(RDPRemoteAppOrderType.execute, app.encodedExecuteBody()))
    }

    /// Whether the app launched `program` itself and has no answer yet.
    func isAwaitingResult(of program: String) -> Bool {
        lock.withLock { unansweredPrograms.contains(program) }
    }

    func noteLaunchResult(_ result: RDPRemoteAppLaunchResult) {
        lock.withLock {
            guard let index = unansweredPrograms.firstIndex(of: result.program) else {
                return
            }
            unansweredPrograms.remove(at: index)
            hasStartedProgram = hasStartedProgram || result.succeeded
        }
    }

    enum OtherLaunches: Equatable {
        case none
        case pending(since: NIODeadline)
        case succeeded
    }

    /// What became of the programs the app launched itself.
    var otherLaunches: OtherLaunches {
        lock.withLock {
            hasStartedProgram ? .succeeded : unansweredPrograms.isEmpty ? .none : .pending(since: latestLaunch)
        }
    }

    /// Activates or deactivates a window after the user did, other than by a click in it, which
    /// the server sees by itself. When a window that is not remote is activated, deactivate the
    /// remote window that was active.
    @discardableResult
    public func setActive(_ isActive: Bool, window id: UInt32) -> Bool {
        send(RDPRemoteAppClientPDU.windowFlag(RDPRemoteAppOrderType.activate, windowID: id, isActive))
    }

    /// Minimizes, closes or otherwise commands a window. The server's events show the outcome: a
    /// window told to close can stay to ask about unsaved changes. Windows Server 2025 can ignore a
    /// command in the first seconds after a client has joined a session (observed live).
    @discardableResult
    public func perform(_ command: WindowCommand, onWindow id: UInt32) -> Bool {
        lock.withLock {
            guard send(RDPRemoteAppClientPDU.systemCommand(windowID: id, command: command.rawValue)) else {
                return false
            }
            pendingActions.append(.command(windowID: id))
            return true
        }
    }

    /// Has places counted as the server does from now on.
    func setPrimaryPlace(_ place: RDPRemoteAppPoint) {
        lock.withLock { primaryPlace = place }
    }

    /// Opens a window's system menu at a place on the desktop.
    @discardableResult
    public func showSystemMenu(ofWindow id: UInt32, at point: RDPRemoteAppPoint) -> Bool {
        lock.withLock {
            let serverPoint = point + primaryPlace
            return send(RDPRemoteAppClientPDU.systemMenu(
                windowID: id,
                x: Int16(clamping: serverPoint.x),
                y: Int16(clamping: serverPoint.y)
            ))
        }
    }

    /// Moves and resizes a window on the server to where the user left it on this device, as a
    /// local move or resize ends. `origin` and `size` are those of the window without its
    /// ``RDPRemoteAppWindow/resizeMargins``, which RDPKit adds as the PDU wants them
    /// ([MS-RDPERP] 3.2.5.1.6).
    ///
    /// The window's place and size are these from then on, as a
    /// ``RDPRemoteAppEvent/windowUpdated(_:)`` says: xrdp never confirms a move. A server that
    /// puts the window elsewhere says where with its next order; Weston keeps the size as it was.
    /// Move no menu or other popup: the version of Weston in WSL crashes on it.
    ///
    /// Windows takes a frame nobody sees off the place asked for, and does not always tell it:
    /// Windows Server 2025 made a dialog 4x2 pixels smaller (observed live). RDPKit then sends the
    /// move once more, larger by what the answer lacks, and includes that in later moves. The window
    /// stays smaller when the program keeps to sizes of its own, such as whole characters, or when it
    /// was already where the frame's loss puts it, as Windows then says nothing.
    ///
    /// Call this once, as the user lets go. After many moves in a row the events have the window
    /// where the earlier ones put it for a while, and smaller at first.
    ///
    /// Nearly every move can be ignored in the first seconds after a client has joined a session that
    /// was open already: Windows Server 2025 did nothing with 7 of 8 (observed live). RDPKit does not
    /// send those again. A second or more later the desktop stops being monitored for a while, and
    /// the list after that has the window where it was. An app that wants it elsewhere asks again
    /// then, once an update has the window at another place than it asked for.
    ///
    /// What the server said before it got the move can still come after it, and puts the window
    /// back in the events. A server that confirms the move puts that right. After one that does
    /// not, such as xrdp, move the window again when an update has it back where it was, but only
    /// once: a program can also refuse to be moved.
    ///
    /// `isSnapped` says this device's window arrangement put it there, for servers that arrange
    /// their windows in the same way; any other just moves it.
    @discardableResult
    public func moveWindow(
        _ window: RDPRemoteAppWindow,
        to origin: RDPRemoteAppPoint,
        size: RDPRemoteAppSize,
        isSnapped: Bool = false
    ) -> Bool {
        // Under one lock: the window model gets the moves of several threads in the order they were
        // sent, and each before the server's answer to it, as the session thread takes the pending
        // ones ahead of every order.
        let isSent = lock.withLock {
            let move = RDPRemoteAppWindowMove(
                windowID: window.id,
                serverOrigin: origin + primaryPlace,
                size: size,
                margins: window.moveMargins ?? window.resizeMargins,
                isSnapped: isSnapped
            )
            guard send(move) else {
                return false
            }
            pendingActions.append(.move(move))
            return true
        }
        if isSent {
            pendingMoveHandler()
        }
        return isSent
    }

    /// Sends a move again, unless the app has done something with the window since. The window model
    /// takes it over anew, as the server may have placed the window elsewhere meanwhile.
    func repeatMove(_ move: RDPRemoteAppWindowMove) {
        lock.withLock {
            if !pendingActions.contains(where: { $0.windowID == move.windowID }), send(move) {
                pendingActions.append(.move(move))
            }
        }
    }

    private func send(_ move: RDPRemoteAppWindowMove) -> Bool {
        let left = Int64(move.serverOrigin.x) - Int64(move.margins.left)
        let top = Int64(move.serverOrigin.y) - Int64(move.margins.top)
        let right = Int64(move.serverOrigin.x) + Int64(move.size.width) + Int64(move.margins.right)
        let bottom = Int64(move.serverOrigin.y) + Int64(move.size.height) + Int64(move.margins.bottom)
        return send(RDPRemoteAppClientPDU.windowMove(
            move.isSnapped && flags.contains(.snapArrange)
                ? RDPRemoteAppOrderType.snapArrange
                : RDPRemoteAppOrderType.windowMove,
            windowID: move.windowID,
            edges: [left, top, right, bottom].map { Int16(clamping: $0) }
        ))
    }

    func takePendingActions() -> [RDPRemoteAppWindowAction] {
        lock.withLock {
            defer { pendingActions = [] }
            return pendingActions
        }
    }

    /// Passes on what the user did at a notification icon. A click is a button's down and up.
    @discardableResult
    public func send(_ event: NotificationIconEvent, to id: RDPRemoteAppNotificationIcon.ID) -> Bool {
        send(RDPRemoteAppClientPDU.notifyEvent(iconID: id, message: event.rawValue))
    }

    /// Asks which application a window belongs to. The answer comes as a
    /// ``RDPRemoteAppEvent/windowUpdated(_:)`` with
    /// ``RDPRemoteAppWindow/applicationID``; a server may not answer.
    @discardableResult
    public func requestApplicationID(ofWindow id: UInt32) -> Bool {
        send(RDPRemoteAppClientPDU.applicationIDRequest(windowID: id))
    }

    /// Tells the server that a window is hidden on this device though it stays open, such as on
    /// another desktop, or shows again. False also when the server does not support it.
    ///
    /// To the next connection, if that is without ``RDPRemoteAppFeatures/windowCloaking``, Windows
    /// Server 2025 lists such a window as hidden (observed live), and
    /// ``RDPRemoteAppLaunchCondition/ifNoWindowIsOpen`` launches the program beside it.
    @discardableResult
    public func setCloaked(_ isCloaked: Bool, window id: UInt32) -> Bool {
        guard serverSupportsCloaking else {
            return false
        }
        return send(RDPRemoteAppClientPDU.windowFlag(RDPRemoteAppOrderType.cloak, windowID: id, isCloaked))
    }

    /// Tells the server a setting of this device, at the start and whenever it changes. False
    /// also when the server is too old for the parameter, or a color scheme's name is too long.
    @discardableResult
    public func send(_ parameter: RDPRemoteAppSystemParameter) -> Bool {
        guard flags.isSuperset(of: parameter.requiredFlags), let pdu = parameter.encoded() else {
            return false
        }
        return lock.withLock {
            if case .workArea = parameter {
                hasWorkAreaOfApp = true
            }
            return sendSystemParameter(pdu, type: parameter.type)
        }
    }

    /// Sends a primary monitor of this size as the work area, unless it was the last one or the app has
    /// sent its own.
    func sendWorkArea(width: UInt16, height: UInt16) {
        let parameter = RDPRemoteAppSystemParameter.workArea(RDPFrameRect(left: 0, top: 0, right: width, bottom: height))
        guard let pdu = parameter.encoded() else {
            return
        }
        lock.withLock {
            if !hasWorkAreaOfApp, !systemParameters.contains(where: { $0.pdu == pdu }) {
                _ = sendSystemParameter(pdu, type: parameter.type)
            }
        }
    }

    /// To be called with the lock held.
    private func sendSystemParameter(_ pdu: Data, type: UInt32) -> Bool {
        if let index = systemParameters.firstIndex(where: { $0.type == type }) {
            systemParameters[index].pdu = pdu
        } else {
            systemParameters.append((type, pdu))
        }
        return send(pdu)
    }

    /// Sends every system parameter again as it was last sent, for a server that starts over.
    func resendSystemParameters() {
        lock.withLock {
            for parameter in systemParameters {
                _ = send(parameter.pdu)
            }
        }
    }

    /// Tells the server how much larger than usual this device shows text, 100 to 225 percent.
    /// False also when the server does not support it.
    @discardableResult
    public func sendTextScale(percent: UInt32) -> Bool {
        guard flags.contains(.textScale) else {
            return false
        }
        return send(RDPRemoteAppClientPDU.encoded(
            RDPRemoteAppOrderType.textScaleInfo,
            RDPRemoteAppClientPDU.uint32(min(225, max(100, percent)))
        ))
    }

    /// Tells the server how long this device's text cursor takes for each half of its blink, or nil
    /// when it does not blink. False also when the server does not support it.
    @discardableResult
    public func sendCaretBlink(milliseconds: UInt32?) -> Bool {
        guard flags.contains(.caretBlink) else {
            return false
        }
        return send(RDPRemoteAppClientPDU.encoded(
            RDPRemoteAppOrderType.caretBlinkInfo,
            RDPRemoteAppClientPDU.uint32(milliseconds ?? .max)
        ))
    }

    func send(_ pdu: Data) -> Bool {
        guard !isEnded else {
            return false
        }
        channel.eventLoop.execute { [self] in
            for packet in RDPStaticVirtualChannelPDU.encodedTPKTs(
                payload: pdu,
                flags: RDPStaticVirtualChannelFlags.showProtocol,
                chunkByteCount: chunkSize.byteCount,
                initiator: userChannelID,
                channelID: staticChannelID
            ) {
                var buffer = channel.allocator.buffer(capacity: packet.count)
                buffer.writeBytes(packet)
                channel.writeAndFlush(buffer, promise: nil)
            }
        }
        return true
    }
}
