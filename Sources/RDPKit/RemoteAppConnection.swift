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
        /// The server may still run the program of the session reconnected to.
        case waitsForSynchronization
        /// The server could not launch on the desktop it is at; the next one it watches may do.
        case waitsForDesktop
        case sent
        case failed(RDPRemoteAppLaunchResult)
        case done
    }

    let app: RDPRemoteApp
    /// The rail channel, once joined.
    var channelID: UInt16?
    /// The server's sets, from its latest Demand Active.
    var serverCapabilities: RDPRemoteAppCapabilities?
    var model = RDPRemoteAppWindowModel()
    /// The session `onRemoteAppReady` got, from the server's handshake on.
    var session: RDPRemoteAppSession?
    var launch = Launch.waitsForHandshake
    /// When to stop waiting for the server's handshake or, on a reconnect, for its windows.
    var deadline: NIODeadline?

    init(app: RDPRemoteApp) {
        self.app = app
    }
}

/// RemoteApp sessions ([MS-RDPERP]): the rail static virtual channel and the windowing orders.
/// What the server gets wrong there is recorded as a warning and costs that PDU or order alone.
extension RDPClientConnection {
    /// Client-side handshake timer: Microsoft's is 30 seconds ([MS-RDPERP] 3.1.2, note 28).
    static let remoteAppHandshakeTimeoutSeconds = 30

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
        self.remoteApp?.deadline = .now() + .seconds(Int64(remoteAppHandshakeSeconds))
    }

    private var remoteAppHandshakeSeconds: Int {
        max(Self.remoteAppHandshakeTimeoutSeconds, configuration.timeoutSeconds)
    }

    /// ``RDPRemoteAppConnectionState/deadline`` has passed.
    func handleRemoteAppDeadline() throws {
        remoteApp?.deadline = nil
        guard remoteApp?.session == nil else {
            try launchUnlessReconnected()
            return
        }
        // Without Network Level Authentication, the user may be signing in at the server's logon
        // screen; the wait starts again when they have.
        if !selectedProtocols.verifiesCredentials, hasPresentedFrame, report.rdpLogonNotification == nil {
            return
        }
        throw RDPConnectionError(
            .timedOut,
            description: "server did not start RemoteApp: no handshake on the rail channel within "
                + "\(remoteAppHandshakeSeconds) seconds"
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
            guard remoteApp?.model.windows[moveSize.windowID] != nil else {
                return
            }
            try deliverRemoteApp([isStart ? .moveSizeBegan(moveSize) : .moveSizeEnded(moveSize)])
        case let .sizeLimits(windowID, limits):
            try deliverRemoteApp(remoteApp?.model.setSizeLimits(limits, ofWindow: windowID))
        case let .cloak(windowID, isCloaked):
            try deliverRemoteApp(remoteApp?.model.setCloaked(isCloaked, window: windowID))
        case let .zOrderMarker(windowID):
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
        guard let remoteApp, let transport, let channelID = remoteApp.channelID else {
            return
        }
        let cloaking = (remoteApp.serverCapabilities?.supportLevel ?? 0) & RDPRemoteAppCapabilities.windowCloaking
        let session = remoteApp.session ?? RDPRemoteAppSession(
            flags: flags,
            serverSupportsCloaking: cloaking != 0,
            userChannelID: userChannelID,
            staticChannelID: channelID,
            channel: transport.channel,
            chunkSize: staticChannelChunkSize,
            connectionContext: connectionContext
        )
        let isReconnect = configuration.autoReconnectCookie != nil
        _ = session.send(RDPRemoteAppClientPDU.handshake(buildNumber: MCSConnectInitialConfiguration.clientBuild))
        _ = session.send(RDPRemoteAppClientPDU.clientStatus(
            features: configuration.remoteAppFeatures,
            isAutoReconnecting: isReconnect
        ))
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
            .workArea(RDPFrameRect(left: 0, top: 0, right: desktopWidth, bottom: desktopHeight)),
        ] {
            session.send(parameter)
        }
        self.remoteApp?.session = session
        self.remoteApp?.deadline = nil
        report.rdpRemoteAppServerBuild = buildNumber
        report.rdpRemoteAppEnhanced = session.isEnhanced
        // The app's own parameters, such as its work area, reach the server before the launch.
        callbacks.onRemoteAppReady?(session)
        guard isReconnect else {
            try launchConfiguredRemoteApp()
            return
        }
        self.remoteApp?.launch = .waitsForSynchronization
        if self.remoteApp?.model.hasSynchronized == true {
            try launchUnlessReconnected()
        } else {
            self.remoteApp?.deadline = .now() + .seconds(Int64(configuration.timeoutSeconds))
        }
    }

    private func recordRemoteAppWarning(_ message: String) {
        appendWarning(code: "remote-app-error", message: message)
    }

    // MARK: Launching

    private func launchConfiguredRemoteApp() throws {
        guard let remoteApp, let session = remoteApp.session else {
            return
        }
        self.remoteApp?.launch = .sent
        try session.launch(remoteApp.app)
    }

    /// Launches on a reconnected session only when the server, having sent all its windows, has
    /// none: the program is no longer there, or the server gave the client a new session.
    private func launchUnlessReconnected() throws {
        guard let remoteApp, case .waitsForSynchronization = remoteApp.launch else {
            return
        }
        self.remoteApp?.deadline = nil
        if remoteApp.model.showsNothing {
            try launchConfiguredRemoteApp()
        } else {
            self.remoteApp?.launch = .done
        }
    }

    private func handleLaunchResult(_ result: RDPRemoteAppLaunchResult) throws {
        report.rdpRemoteAppLaunchResults.appendCapped(result, limit: RDPRecordLimit.messages)
        if let remoteApp, case .sent = remoteApp.launch, result.program == remoteApp.app.program {
            self.remoteApp?.launch = if result.succeeded {
                .done
            } else if result.code.isTransient {
                .waitsForDesktop
            } else {
                .failed(result)
            }
        }
        try deliverRemoteApp([.launchCompleted(result)])
        try endAfterFailedLaunch()
    }

    /// A session whose program could not start has nothing to show, unless it was there before
    /// with other windows, which the server may still be sending.
    private func endAfterFailedLaunch() throws {
        guard let remoteApp, case let .failed(result) = remoteApp.launch, !remoteApp.model.isSynchronizing else {
            return
        }
        self.remoteApp?.launch = .done
        guard remoteApp.model.showsNothing else {
            return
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
                let events: [RDPRemoteAppEvent]?
                do {
                    events = try remoteApp?.model.apply(order)
                } catch {
                    recordRemoteAppWarning("window order: \(error)")
                    return
                }
                try deliverRemoteApp(events)
            }
        } catch let error as RDPDecodeError {
            recordRemoteAppWarning("dropped the rest of an Orders update: \(error)")
        }
    }

    private func deliverRemoteApp(_ events: [RDPRemoteAppEvent]?) throws {
        for event in events ?? [] {
            callbacks.onRemoteAppEvent?(event)
            switch event {
            case .synchronizationCompleted:
                try launchUnlessReconnected()
                try endAfterFailedLaunch()
                try launchOnMonitoredDesktop()
            case .desktopMonitoringChanged(isMonitored: true):
                try launchOnMonitoredDesktop()
            default:
                break
            }
        }
    }

    private func launchOnMonitoredDesktop() throws {
        if case .waitsForDesktop = remoteApp?.launch {
            try launchConfiguredRemoteApp()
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
