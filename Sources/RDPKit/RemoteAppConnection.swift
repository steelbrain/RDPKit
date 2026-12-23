import Foundation
import NIOCore

/// The Remote Programs and Window List capability sets ([MS-RDPERP] 2.2.1.1).
struct RDPRemoteAppCapabilities: Equatable, Sendable {
    /// RailSupportLevel.
    var supportLevel: UInt32
    /// WndSupportLevel.
    var windowSupportLevel: UInt32
    var iconCacheSize: RDPRemoteAppIconCacheSize

    static let supported: UInt32 = 0x0000_0001
    static let shellIntegration: UInt32 = 0x0000_0004
    static let windowCloaking: UInt32 = 0x0000_0040
    static let handshakeEx: UInt32 = 0x0000_0080

    /// What xrdp offers, whatever its version (libxrdp/xrdp_caps.c).
    static let xrdp = RDPRemoteAppCapabilities(
        supportLevel: 0x0000_0003,
        windowSupportLevel: 2,
        iconCacheSize: RDPRemoteAppIconCacheSize(caches: 3, entries: 12)
    )

    /// The build number in xrdp's handshake, whatever its version (rail_send_init in
    /// chansrv/rail.c). Windows, which can offer the same sets, sends its own.
    static let xrdpBuildNumber: UInt32 = 1

    /// What the client confirms to a server offering these, or nil when that server does not
    /// run RemoteApps ([MS-RDPERP] 3.2.5.1.4, 3.2.5.1.5).
    var clientAnswer: RDPRemoteAppCapabilities? {
        guard supportLevel & Self.supported != 0, windowSupportLevel != 0 else {
            return nil
        }
        // The language bar, input method changes and hiding minimized windows are left out:
        // RDPKit does none of them.
        return RDPRemoteAppCapabilities(
            supportLevel: Self.supported | Self.shellIntegration | Self.windowCloaking | Self.handshakeEx,
            // TS_WINDOW_LEVEL_SUPPORTED_EX, or what an older server has.
            windowSupportLevel: min(2, windowSupportLevel),
            iconCacheSize: RDPRemoteAppIconCacheSize(
                caches: min(RDPRemoteAppIconCacheSize.maximum.caches, iconCacheSize.caches),
                entries: min(RDPRemoteAppIconCacheSize.maximum.entries, iconCacheSize.entries)
            )
        )
    }
}

/// What a connection keeps of its RemoteApp session, when
/// ``RDPConnectionConfiguration/remoteApp`` asks for one.
struct RDPRemoteAppConnectionState {
    /// How far the launch of the configuration's program is.
    enum Launch {
        case waitsForHandshake
        /// To be sent once the server can start programs and, on a session joined, shows none.
        case due
        case sent
        /// Refused for good, while the session may still turn out to have something to show.
        case failed(RDPRemoteAppLaunchResult)
        case done
    }

    let app: RDPRemoteApp
    let launchCondition: RDPRemoteAppLaunchCondition
    /// The rail channel, once joined.
    var channelID: UInt16?
    /// The server's sets, from its latest Demand Active.
    var serverCapabilities: RDPRemoteAppCapabilities?
    var model = RDPRemoteAppWindowModel()
    /// The session `onRemoteAppReady` got, from the server's handshake on.
    var session: RDPRemoteAppSession?
    var launch = Launch.waitsForHandshake
    /// When to stop waiting for the server's handshake or, after it, for what ``launch`` waits for.
    var deadline: NIODeadline?
    /// Whether xrdp's session has sent something: the user has logged on.
    var xrdpSessionRuns = false
    /// Whether the server is xrdp, which counts places from the desktop's top left rather than from
    /// the primary monitor's: ``RDPClientConnection/updateRemoteAppPrimaryPlace()``.
    var countsFromDesktopCorner = false
    /// Whether the server has a window or notification icon to see.
    var showsSomething = false
    /// When that last changed on the desktop the server is at, and nil while it has shown nothing
    /// there. What has gone since still counts: the user closed it, and is not to get it back.
    var lastShownChange: NIODeadline?
    /// When the server first refused the launch for the desktop it was at, on this desktop.
    var refusalStart: NIODeadline?

    init?(configuration: RDPConnectionConfiguration) {
        guard let app = configuration.remoteApp else {
            return nil
        }
        self.app = app
        // A session reconnected to automatically has the program already.
        launchCondition = configuration.remoteAppLaunchCondition == .always && configuration.autoReconnectCookie != nil
            ? .ifNoWindowIsOpen
            : configuration.remoteAppLaunchCondition
    }
}

/// RemoteApp sessions ([MS-RDPERP]): the rail static virtual channel and the windowing orders.
/// What the server gets wrong there is recorded as a warning and costs that PDU or order alone.
extension RDPClientConnection {
    /// How long the client gives a server that refused a launch for the desktop it is at, or that
    /// has sent all its windows without one to see. Weston in WSL ends its synchronization before it
    /// sends the windows of a session joined, which follow at once (observed live).
    static let remoteAppSettlingSeconds: Int64 = 2

    /// What the Confirm Active says of RemoteApp: nothing without
    /// ``RDPConnectionConfiguration/remoteApp``. A client that wants RemoteApp must drop the
    /// connection to a server that does not offer it ([MS-RDPERP] 3.2.5.1.5).
    func remoteAppCapabilities(answering demandActive: RDPDemandActivePDU) throws -> RDPRemoteAppCapabilities? {
        guard remoteApp != nil else {
            return nil
        }
        guard let capabilities = demandActive.remoteAppCapabilities?.clientAnswer else {
            throw RDPConnectionError(
                .remoteAppNotSupported,
                description: "server does not offer RemoteApp in its Demand Active PDU"
            )
        }
        remoteApp?.serverCapabilities = demandActive.remoteAppCapabilities
        remoteApp?.model.iconCacheSize = capabilities.iconCacheSize
        return capabilities
    }

    /// Starts the wait for the server's handshake, once the connection is finalized and again
    /// when the user has logged on, which is when Windows starts its side.
    func awaitRemoteAppHandshake() {
        guard let remoteApp, remoteApp.session == nil else {
            return
        }
        self.remoteApp?.deadline = .now() + .seconds(Int64(remoteAppStartSeconds))
    }

    /// The server's clipboard or sound spoke. In xrdp that is its session (chansrv), which serves
    /// rail too: the user has logged on, and a launch gets there.
    ///
    /// xrdp 0.10.1 sends its handshake only in answer to a launch (rail_process_exec in
    /// chansrv/rail.c), though [MS-RDPERP] 3.1.5.1 has it come first: a client that waits gets a
    /// desktop, and no RemoteApp PDU at all. What comes before its session runs, such as while the
    /// user signs in, it drops (xrdp_mm_process_channel_data in xrdp/xrdp_mm.c). So the program is
    /// launched here, once, whichever server this turns out to be: one that queued a launch until
    /// its handshake would run a second one too.
    ///
    /// Not the drives: Windows sends their Server Announce Request before the user logs on.
    func noteServerSessionRuns() throws {
        guard let remoteApp, remoteApp.session == nil, !remoteApp.xrdpSessionRuns, mayBeXrdp else {
            return
        }
        self.remoteApp?.xrdpSessionRuns = true
        awaitRemoteAppHandshake()
        guard remoteApp.launchCondition == .always, let session = makeRemoteAppSession(flags: []) else {
            return
        }
        self.remoteApp?.launch = .sent
        try session.launchConfigured(remoteApp.app)
    }

    /// Whether the server offers just what xrdp does, runs without Network Level Authentication and
    /// has told of no logon, which xrdp 0.10.1 never does. Windows 7 and Windows Server 2008 R2 can
    /// offer the same ([MS-RDPERP] notes 1 and 2), but a Windows server is to tell of the logon
    /// ([MS-RDPBCGR] 2.2.10.1).
    private var mayBeXrdp: Bool {
        remoteApp?.serverCapabilities == .xrdp
            && !selectedProtocols.verifiesCredentials
            && report.rdpLogonNotification == nil
    }

    /// How long the server has to start its side.
    var remoteAppStartSeconds: Int {
        max(configuration.remoteAppStartSeconds, configuration.timeoutSeconds)
    }

    /// ``RDPRemoteAppConnectionState/deadline`` has passed.
    func handleRemoteAppDeadline(now: NIODeadline = .now()) throws {
        guard let remoteApp, let deadline = remoteApp.deadline, deadline <= now else {
            return
        }
        self.remoteApp?.deadline = nil
        guard remoteApp.session == nil else {
            try launchIfDue(isWaitOver: true, now: now)
            try endAfterFailedLaunch(isWaitOver: true, now: now)
            return
        }
        // The user may be at the server's logon screen or, though Network Level Authentication has
        // verified them, at another dialog of Winlogon's or in a slow first logon ([MS-RDPBCGR]
        // 2.2.10.1.1.4.1.1). The wait starts again once they are logged on.
        if hasPresentedFrame, report.rdpLogonNotification == nil, !remoteApp.xrdpSessionRuns {
            return
        }
        throw RDPConnectionError(
            .timedOut,
            description: "server did not start RemoteApp: no handshake on the rail channel within "
                + "\(remoteAppStartSeconds) seconds"
        )
    }

    // MARK: The rail channel ([MS-RDPERP] 2.2.2)

    func handleRemoteApp(_ payload: Data) throws {
        guard remoteApp != nil else {
            return
        }
        let pdu: RDPRemoteAppServerPDU
        do {
            pdu = try .parse(payload)
        } catch {
            recordChannelError(RDPStaticVirtualChannel.rail.name, error)
            return
        }
        if case let .handshake(buildNumber, flags) = pdu {
            try answerRemoteAppHandshake(buildNumber: buildNumber, flags: flags)
            return
        }
        // Nothing else counts before the handshake ([MS-RDPERP] 3.2.5.2.1.2).
        guard remoteApp?.session != nil else {
            recordRemoteAppWarning("server sent a PDU before its handshake")
            return
        }
        switch pdu {
        case .handshake:
            break
        case let .launchResult(result):
            try handleLaunchResult(result)
        case let .screenSaver(isEnabled):
            try deliverRemoteApp([.screenSaverChanged(isEnabled: isEnabled)])
        case let .screenSaverLock(isEnabled):
            try deliverRemoteApp([.screenSaverLockChanged(isEnabled: isEnabled)])
        case let .displayRequired(isRequired):
            try deliverRemoteApp([.displayRequiredChanged(isRequired)])
        case let .moveSize(isStart, moveSize):
            // Without the window there is nothing to move ([MS-RDPERP] 3.2.5.2.7.2, 3.2.5.2.7.4).
            guard remoteApp?.model.window(moveSize.windowID) != nil else {
                return
            }
            try deliverRemoteApp([isStart ? .moveSizeBegan(moveSize) : .moveSizeEnded(moveSize)])
        case let .sizeLimits(windowID, limits):
            try deliverRemoteApp(remoteApp?.model.setSizeLimits(limits, ofWindow: windowID))
        case let .cloak(windowID, isCloaked):
            try deliverRemoteApp(remoteApp?.model.setCloaked(isCloaked, window: windowID))
        case let .zOrderMarker(windowID):
            graphicsCompositor?.forgetPictures(ofWindows: [UInt64(windowID)])
            try deliverRemoteApp(remoteApp?.model.setMarkerWindow(windowID))
        case let .applicationID(windowID, applicationID, processID, processImageName):
            try deliverRemoteApp(remoteApp?.model.setApplication(
                applicationID,
                processID: processID,
                processImageName: processImageName,
                ofWindow: windowID
            ))
        case .unused:
            break
        case let .unknown(orderType):
            recordRemoteAppWarning("server sent an unknown PDU, orderType 0x\(String(orderType, radix: 16))")
        }
    }

    /// Answers the handshake and tells the server about this device ([MS-RDPERP] 1.3.2.1): the
    /// Client Information and System Parameters Update PDUs go right after it.
    ///
    /// A server can start over within the connection: xrdp does for every launch (rail_startup in
    /// chansrv/rail.c), and lists its windows once it has the work area. The session then goes on,
    /// with nothing launched again.
    private func answerRemoteAppHandshake(buildNumber: UInt32, flags: RDPRemoteAppHandshakeFlags) throws {
        guard let remoteApp, let session = remoteApp.session ?? makeRemoteAppSession(flags: flags) else {
            return
        }
        _ = session.send(RDPRemoteAppClientPDU.handshake(buildNumber: MCSConnectInitialConfiguration.clientBuild))
        _ = session.send(RDPRemoteAppClientPDU.clientStatus(
            features: configuration.remoteAppFeatures,
            isAutoReconnecting: configuration.autoReconnectCookie != nil
        ))
        self.remoteApp?.countsFromDesktopCorner = remoteApp.serverCapabilities == .xrdp
            && buildNumber == RDPRemoteAppCapabilities.xrdpBuildNumber
        guard remoteApp.session == nil else {
            session.resendSystemParameters()
            return
        }
        for parameter: RDPRemoteAppSystemParameter in [
            .dragsFullWindows(true),
            .showsKeyboardCues(false),
            .prefersKeyboard(false),
            .swapsMouseButtons(false),
            .highContrast(isOn: false, colorScheme: ""),
        ] {
            session.send(parameter)
        }
        self.remoteApp?.session = session
        updateRemoteAppWorkArea()
        self.remoteApp?.deadline = nil
        try updateRemoteAppPrimaryPlace()
        report.rdpRemoteAppServerBuild = buildNumber
        report.rdpRemoteAppEnhanced = session.isEnhanced
        if targetFrameCount != nil, stage == .graphics {
            // The program has as long again to show something.
            startPhase(awaitingFrame: true)
        }
        // The app's own parameters, such as its work area, reach the server before the launch.
        callbacks.onRemoteAppReady?(session)
        // Otherwise this answers the launch.
        guard case .waitsForHandshake = remoteApp.launch else {
            return
        }
        self.remoteApp?.launch = remoteApp.launchCondition == .never ? .done : .due
        try launchIfDue()
    }

    /// Has the session and the window model count places as the server does, once it is known to and
    /// whenever its monitors change.
    ///
    /// A window's place counts from the primary monitor's top left ([MS-RDPERP] 2.2.1.3.1.2.1), as
    /// Weston does too (to_client_coordinate in rdpdisp.c). xrdp moves its monitors so that 0,0 is
    /// the top left of them all (libxrdp_init_display_size_description in libxrdp/libxrdp.c) and
    /// counts a window's place from there both ways (rail_create_window and
    /// rail_process_window_move in chansrv/rail.c). Observed live with xrdp 0.10.1: beside a
    /// monitor at -800,-600, its window at 210,210 on the primary came as 1010,810, and with one at
    /// -800,0 a window moved to -700,100 went 700 pixels left of every monitor. When Display Control
    /// gets another layout, xrdp's windows stay where they were on that desktop, so their places from
    /// the primary monitor change.
    ///
    /// A system menu's place goes the same way, though xrdp only logs it. The other places are left
    /// as they are: xrdp sends 0,0 for every client area and no other PDU with a place, and reads
    /// only which system parameter it gets, not its rectangle.
    func updateRemoteAppPrimaryPlace() throws {
        guard let remoteApp, remoteApp.countsFromDesktopCorner else {
            return
        }
        let place = displayLayouts.primaryMonitorRect.map {
            RDPRemoteAppPoint(x: Int32($0.left), y: Int32($0.top))
        } ?? .zero
        remoteApp.session?.setPrimaryPlace(place)
        try deliverRemoteApp(self.remoteApp?.model.setPrimaryPlace(place))
    }

    /// Has the server maximize windows to all of the primary monitor, whenever that has another size.
    ///
    /// A work area is that of the monitor it is in ([MS-RDPERP] 2.2.2.4.1), and counts from the
    /// primary monitor's top left. When Display Control changes the desktop, Weston keeps the last one
    /// it was sent, and goes on maximizing windows to the size of the monitor it had. Windows Server
    /// 2025 fits the last one to the new monitor by itself, at the same distances from its edges (both
    /// observed live). xrdp does not read the rectangle (rail_process_system_param in chansrv/rail.c).
    ///
    /// Weston takes a work area larger than its monitor, and Windows leaves it out. So one goes out
    /// only once the server has the monitor: after its ResetGraphics or, without RDPGFX, once it has
    /// activated the desktop anew, since virtual channels wait for that ([MS-RDPBCGR] 1.3.1.1).
    func updateRemoteAppWorkArea() {
        let primaryMonitor = displayLayouts.primaryMonitorRect
        remoteApp?.session?.sendWorkArea(
            width: primaryMonitor?.width ?? desktopWidth,
            height: primaryMonitor?.height ?? desktopHeight
        )
    }

    /// Nil without the rail channel.
    private func makeRemoteAppSession(flags: RDPRemoteAppHandshakeFlags) -> RDPRemoteAppSession? {
        guard let remoteApp, let transport, let channelID = remoteApp.channelID else {
            return nil
        }
        let cloaking = (remoteApp.serverCapabilities?.supportLevel ?? 0) & RDPRemoteAppCapabilities.windowCloaking
        return RDPRemoteAppSession(
            flags: flags,
            serverSupportsCloaking: cloaking != 0,
            userChannelID: userChannelID,
            staticChannelID: channelID,
            channel: transport.channel,
            chunkSize: staticChannelChunkSize,
            connectionContext: connectionContext,
            pendingMoveHandler: transport.wake
        )
    }

    private func recordRemoteAppWarning(_ message: String) {
        appendWarning(code: "remote-app-error", message: message)
    }

    // MARK: Launching

    /// Launches the program once that is due and the server can: at its logon or secure desktop it
    /// has no windows and starts no program, and the order that says it is at another brings this
    /// back. A session joined gets the time to show the windows it has first, and a server that has
    /// just refused the launch the time to get ready.
    ///
    /// What shows by the time the server has listed its windows is the session's own. What shows
    /// later can be one of the shell's: untitled and 1265x4, Windows Server 2025 showed it for up to
    /// 0.8 seconds, and left the desktop 1.1 seconds after it came at the latest (observed live in 12
    /// sessions). So that settles it only once the server has stayed for a while.
    private func launchIfDue(
        isListComplete: Bool = false,
        isWaitOver: Bool = false,
        wasRefused: Bool = false,
        now: NIODeadline = .now()
    ) throws {
        guard let remoteApp, let session = remoteApp.session, case .due = remoteApp.launch else {
            return
        }
        self.remoteApp?.deadline = nil
        let joinsSession = remoteApp.launchCondition == .ifNoWindowIsOpen
        if joinsSession, remoteApp.lastShownChange != nil {
            settleLaunch(isListComplete: isListComplete, now: now)
            return
        }
        guard remoteApp.model.isDesktopMonitored != false else {
            return
        }
        if !isWaitOver, joinsSession || wasRefused {
            let seconds = joinsSession && !remoteApp.model.hasSynchronized
                ? Int64(configuration.timeoutSeconds)
                : Self.remoteAppSettlingSeconds
            self.remoteApp?.deadline = .now() + .seconds(seconds)
            return
        }
        self.remoteApp?.launch = .sent
        try session.launchConfigured(remoteApp.app)
    }

    /// Counts what the server shows as the session's own, now or once it has stayed for long enough.
    private func settleLaunch(isListComplete: Bool, now: NIODeadline) {
        if !isListComplete, let lastShownChange = remoteApp?.lastShownChange,
           case let end = lastShownChange + .seconds(Self.remoteAppSettlingSeconds), end > now {
            remoteApp?.deadline = end
        } else {
            remoteApp?.launch = .done
            remoteApp?.deadline = nil
        }
    }

    private func handleLaunchResult(_ result: RDPRemoteAppLaunchResult) throws {
        report.rdpRemoteAppLaunchResults.appendCapped(result, limit: RDPRecordLimit.messages)
        var isToBeRetried = false
        // One that names neither this program nor another the app launched is taken for this one's.
        if let remoteApp, case .sent = remoteApp.launch,
           result.program == remoteApp.app.program || remoteApp.session?.isAwaitingResult(of: result.program) != true {
            let refusalStart = remoteApp.refusalStart ?? .now()
            // The order that the server is at another desktop can come late, or never.
            isToBeRetried = result.code.isTransient && (
                remoteApp.model.isDesktopMonitored == false
                    || .now() - refusalStart < .seconds(Int64(remoteAppStartSeconds))
            )
            self.remoteApp?.refusalStart = isToBeRetried ? refusalStart : nil
            self.remoteApp?.launch = isToBeRetried ? .due : result.succeeded ? .done : .failed(result)
        } else {
            remoteApp?.session?.noteLaunchResult(result)
        }
        try deliverRemoteApp([.launchCompleted(result)])
        if isToBeRetried {
            try launchIfDue(wasRefused: true)
        }
        if case .failed = remoteApp?.launch {
            remoteApp?.deadline = .now() + .seconds(Int64(configuration.timeoutSeconds))
        }
        try endAfterFailedLaunch()
    }

    /// A session whose program could not start has nothing to show, unless it was there before
    /// with other windows, or the app launched another program. In a session joined, Windows Server
    /// 2025 can refuse the launch before it lists the windows there (observed live). The server need
    /// not say when it has sent them: Weston's ARC_COMPLETED stays in its buffer until a window opens.
    /// Nor need it answer the other launch. A window that shows can be the shell's, as for
    /// ``launchIfDue(isListComplete:isWaitOver:wasRefused:now:)``.
    private func endAfterFailedLaunch(
        isListComplete: Bool = false,
        isWaitOver: Bool = false,
        now: NIODeadline = .now()
    ) throws {
        guard let remoteApp, case let .failed(result) = remoteApp.launch else {
            return
        }
        let otherLaunches = remoteApp.session?.otherLaunches
        guard otherLaunches != .succeeded else {
            self.remoteApp?.launch = .done
            self.remoteApp?.deadline = nil
            return
        }
        guard remoteApp.model.isDesktopMonitored != false,
              isWaitOver || remoteApp.model.hasSynchronized
        else {
            return
        }
        guard remoteApp.model.showsNothing else {
            settleLaunch(isListComplete: isListComplete, now: now)
            return
        }
        if case let .pending(since) = otherLaunches {
            guard isWaitOver else {
                return
            }
            let end = since + .seconds(Int64(configuration.timeoutSeconds))
            guard end <= now else {
                self.remoteApp?.deadline = end
                return
            }
        }
        throw RDPConnectionError(
            .remoteAppLaunch(result: result),
            description: "server could not launch the RemoteApp \(result.program): \(result.code)"
                + (result.systemError == 0 ? "" : ", Win32 error \(result.systemError)")
        )
    }

    // MARK: Windowing orders ([MS-RDPERP] 2.2.1.3)

    /// The Orders update's data after its updateType: numberOrders and the orders, with padding
    /// around the count in a slow-path update ([MS-RDPEGDI] 2.2.2.1, 2.2.2.2).
    func handleDrawingOrders(_ data: Data, isSlowPath: Bool) throws {
        guard remoteApp != nil else {
            return
        }
        // Where the server says a window went is to come after the move that sent it there.
        try deliverPendingRemoteAppMoves()
        // The windows there are anew once the update is done, and all it deleted before that. What
        // becomes of their pictures is seen to then, as it goes over all the surfaces there are.
        var createdWindowIDs: Set<UInt64> = []
        var deletedWindowIDs: Set<UInt64> = []
        do {
            var cursor = ByteCursor(data)
            if isSlowPath {
                _ = try cursor.readLittleEndianUInt16()
            }
            let count = try Int(cursor.readLittleEndianUInt16())
            if isSlowPath {
                _ = try cursor.readLittleEndianUInt16()
            }
            try RDPDrawingOrders.forEachWindowingOrder(in: cursor.readRemainingData(), count: count) { order in
                // An update can have tens of thousands.
                try callbacks.throwIfCancelledWithoutPolling()
                let events: [RDPRemoteAppEvent]?
                do {
                    events = try remoteApp?.model.apply(order)
                } catch {
                    recordRemoteAppWarning("window order: \(error)")
                    return
                }
                if let pictureError = remoteApp?.model.pictureError {
                    recordRemoteAppWarning("notification icon without its picture: \(pictureError)")
                }
                let move = remoteApp?.model.moveToRepeat
                if let move {
                    // Ahead of any move by which the app answers this order.
                    remoteApp?.session?.repeatMove(move)
                }
                for event in events ?? [] {
                    switch event {
                    case let .windowCreated(window):
                        createdWindowIDs.insert(UInt64(window.id))
                    case let .windowDeleted(id):
                        createdWindowIDs.remove(UInt64(id))
                        deletedWindowIDs.insert(UInt64(id))
                    default:
                        break
                    }
                }
                try deliverRemoteApp(events)
                if move != nil {
                    try deliverPendingRemoteAppMoves()
                }
            }
        } catch let error as RDPDecodeError {
            recordRemoteAppWarning("dropped the rest of an Orders update: \(error)")
        }
        if !deletedWindowIDs.isEmpty {
            graphicsCompositor?.forgetPictures(ofWindows: deletedWindowIDs)
        }
        try showForgottenPictures(ofWindows: createdWindowIDs)
    }

    private func deliverRemoteApp(_ events: [RDPRemoteAppEvent]?) throws {
        if let remoteApp, remoteApp.showsSomething == remoteApp.model.showsNothing {
            self.remoteApp?.showsSomething.toggle()
            self.remoteApp?.lastShownChange = .now()
        }
        for event in events ?? [] {
            callbacks.onRemoteAppEvent?(event)
            switch event {
            case let .desktopMonitoringChanged(isMonitored):
                remoteApp?.refusalStart = nil
                if !isMonitored {
                    // The server lists all its windows again once it is back at this desktop.
                    remoteApp?.lastShownChange = nil
                }
                try launchIfDue()
                if case .failed = remoteApp?.launch {
                    remoteApp?.deadline = .now() + .seconds(Int64(configuration.timeoutSeconds))
                }
            case .synchronizationBegan, .synchronizationCompleted:
                try launchIfDue(isListComplete: event == .synchronizationCompleted)
                try endAfterFailedLaunch(isListComplete: event == .synchronizationCompleted)
            default:
                break
            }
        }
    }

    /// Whether a frame counts for a run that captures them: in a RemoteApp session, one that comes
    /// while there is a window or notification icon to see. Until then the picture is the server's
    /// logon screen or an empty desktop.
    var countsFramesForCapture: Bool {
        remoteApp.map { !$0.model.showsNothing } ?? true
    }

    /// Moves and commands the app sent from any thread, which the window model takes over here, on
    /// the session's.
    func deliverPendingRemoteAppMoves() throws {
        for action in remoteApp?.session?.takePendingActions() ?? [] {
            switch action {
            case let .command(windowID):
                remoteApp?.model.forgetMove(ofWindow: windowID)
            case let .move(move):
                try deliverRemoteApp(remoteApp?.model.moveWindow(move))
            }
        }
    }

    /// Deletes the windows left when the run goes on with another connection, which starts with
    /// none.
    func deleteRemoteAppWindows() {
        for event in remoteApp?.model.removeAll() ?? [] {
            callbacks.onRemoteAppEvent?(event)
        }
    }
}
