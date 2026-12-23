import Foundation
import NIOCore

/// One connection to one server, from TCP connect to the end of the session
/// ([MS-RDPBCGR] 1.3.1.1). It runs on the thread that called
/// `RDPSessionClient.run`/`connect` and keeps everything it learns in
/// `report`.
final class RDPClientConnection {
    let configuration: RDPConnectionConfiguration
    let callbacks: RDPSessionCallbacks
    /// Frames to capture before the session ends; nil runs until the server ends it.
    let targetFrameCount: Int?
    /// Holds `report`, for `RDPLiveConnectionReport` to copy while the connection runs.
    let reportStorage: RDPConnectionReportStorage
    var stage = RDPConnectionStage.negotiation {
        didSet { report.stage = stage.rawValue }
    }
    var transport: RDPTransport?
    /// A Server Redirection PDU that ended this connection ([MS-RDPBCGR] 3.1.5.2).
    var redirection: RDPServerRedirectionPDU?

    // Security and channel connection.
    var selectedProtocols = RDPSecurityProtocols(rawValue: 0)
    /// From the CredSSP message proving the credentials until the server's first message after
    /// them: a close then is `credSSPClosedAfterCredentials`.
    var awaitsCredentialVerdict = false
    var userChannelID: UInt16 = 0
    var ioChannelID: UInt16 = 0
    var messageChannelID: UInt16?
    var staticChannelNames: [UInt16: String] = [:]
    var drdynvcChannelID: UInt16?
    /// Display control, held back until the first graphics frame.
    var pendingDisplayControlSession: RDPDisplayControlSession?
    /// The display control session onDisplayControlReady last handed out.
    var displayControlSession: RDPDisplayControlSession?
    /// What the display control sessions have asked for; set again once the connect-time
    /// layout is known.
    var displayLayouts: RDPDisplayLayoutRecord
    var serverCertificatePublicKey: RDPRSAPublicKey?
    /// The configuration's client name, made valid again in case it was set after init, so
    /// the NTLM workstation, the Client Core Data, licensing and the rdpdr Client Name
    /// Request send the same one.
    let clientName: String

    // Licensing and activation.
    var licensingComplete = false
    var licenseKeys: RDPLicenseKeys?
    /// What `storedClientLicenseProvider` returned, once it was asked.
    var providedClientLicense: RDPStoredClientLicense??
    /// The Client License Information PDU presented a stored license.
    var presentedStoredClientLicense = false
    var sawConnectTimeAutoDetect = false
    var autoDetectMeter = RDPAutoDetectBandwidthMeter()
    var share: RDPActiveShare?
    var awaitingPostConfirmActiveResponse = false
    var isDeactivated = false
    /// The input session `onInputReady` last handed out.
    var inputSession: RDPInputSession?
    /// The server's toggle keys, which every input session of the connection reads.
    let keyboardIndicators = RDPKeyboardIndicatorRecord()
    var termination: RDPRemoteTermination? {
        didSet {
            report.rdpRemoteTerminationErrorInfo = termination?.errorInfo
            report.rdpRemoteTerminationErrorInfoName = termination?.errorInfoName
            report.rdpRemoteTerminationDisconnectReason = termination?.disconnectReason
            report.rdpRemoteTerminationDisconnectReasonName = termination?.disconnectReasonName
        }
    }
    /// A non-zero Set Error Info was followed by Deactivate All: the server is
    /// disconnecting, and only the disconnect reason is still to come.
    var isTerminating = false
    var sessionEnded = false
    /// When the connection milestone being waited for must be reached.
    var phaseDeadline: NIODeadline?
    /// The session's desktop size: the one requested, then each Demand
    /// Active's ([MS-RDPBCGR] 1.3.1.3, 2.2.7.1.2).
    var desktopWidth: UInt16
    var desktopHeight: UInt16

    // Static virtual channels.
    let staticChannelChunkSize = RDPStaticVirtualChannelChunkSize()
    var staticChannelReassemblers: [UInt16: RDPStaticVirtualChannelReassembler] = [:]
    var clipboard: RDPClipboardSession?
    var audio: RDPAudioSession?
    var deviceRedirection: RDPDeviceRedirectionSession?
    /// Set when the configuration asks for a RemoteApp session.
    var remoteApp: RDPRemoteAppConnectionState?

    // Dynamic virtual channels.
    var dynamicChannelVersion: UInt16?
    var dynamicChannels: [UInt32: RDPDynamicChannelKind] = [:]
    var dynamicChannelFragments: [UInt32: RDPDynamicChannelFragment] = [:]
    var dynamicChannelDecompressors: [UInt32: RDPZGFXDecompressor] = [:]
    var dynamicAudio: RDPAudioSession?

    // Graphics.
    var graphicsChannelID: UInt32?
    var graphicsDecoder = RDPGFXServerTransportDecoder()
    var graphicsCompositor: RDPGFXSurfaceCompositor?
    var clearCodec = RDPClearCodecDecoder()
    var graphicsFrameTracker = RDPGFXLogicalFrameTracker()
    /// The current RDPGFX frame's updates for the decoder, in wire order.
    var pendingGraphicsUpdates: [RDPPendingGraphicsUpdate] = []
    /// The access units the current frame's staged video copies have carried so far.
    var stagedVideoExpansionCount = 0
    /// Surfaces deleted, and the decoder's cache slots evicted, after the last delivered
    /// snapshot; the next one names them, each once.
    var deletedGraphicsSurfaceIDs: Set<UInt16> = []
    var evictedGraphicsCacheSlots: Set<UInt16> = []
    var graphicsFramesDecoded: UInt32 = 0
    /// Those of them that count for a run that captures frames.
    var graphicsFramesCaptured = 0
    /// The `onGraphicsFrame` handler showed a frame: it returned without throwing
    /// `RDPGraphicsFrameNotPresented`. Until then a live session awaits its first frame.
    var hasPresentedFrame = false
    /// Why the handler last could not show a frame, for the error when none is shown in time.
    var frameNotPresentedReason: String?
    /// The frames handed to the `onGraphicsFrame` handler.
    var framesHandedOver = 0
    var keyframeRequests = RDPKeyframeRequests()
    /// A keyframe request is due and waits for a Display Control session that sends.
    var isKeyframeRequestHeld = false
    /// When the session wakes for a keyframe request that is not due before.
    var keyframeWakeAt: NIODeadline?
    /// Created on first use at the current desktop size, again after a resize.
    private var primarySurfaceStorage: RDPPrimarySurfaceCompositor?
    var fastPathReassembler = RDPFastPathOutputFragmentReassembler(
        maximumBufferedByteCount: RDPStaticVirtualChannelReassembler.defaultMaximumTotalLength
    )
    var primaryFramesCaptured = 0
    let pointerState = RDPRemotePointerState()

    /// `presentedFramesBefore` is the run's earlier connections' `runPresentedFrameCount`,
    /// which this connection's report goes on counting.
    init(configuration: RDPConnectionConfiguration, callbacks: RDPSessionCallbacks, presentedFramesBefore: Int? = nil) {
        var configuration = configuration
        // Clamped as the configuration's initializer clamps it, since it can be set after it:
        // with 0 or less every deadline has passed before the connection starts.
        configuration.timeoutSeconds = max(1, configuration.timeoutSeconds)
        self.configuration = configuration
        self.callbacks = callbacks
        targetFrameCount = configuration.graphicsFrameCaptureLimit.map { max(1, $0) }
        desktopWidth = configuration.desktopWidth
        desktopHeight = configuration.desktopHeight
        displayLayouts = RDPDisplayLayoutRecord(connectLayout: .singlePrimary(
            width: UInt32(configuration.desktopWidth),
            height: UInt32(configuration.desktopHeight)
        ))
        clientName = RDPConnectionConfiguration.validClientName(configuration.clientName)
        remoteApp = RDPRemoteAppConnectionState(configuration: configuration)
        let request = configuration.connectionRequest
        let user = configuration.clientInfoCredentials
        reportStorage = RDPConnectionReportStorage(RDPConnectionReport(
            status: "running",
            stage: RDPConnectionStage.negotiation.rawValue,
            target: configuration.target,
            targetHost: configuration.host,
            targetPort: configuration.port,
            redirectionNamedHost: configuration.redirectionNamedHost,
            redirectionDepth: configuration.redirectionDepth,
            username: user?.username,
            domain: user?.domain,
            passwordConfigured: configuration.credentials != nil,
            requestedProtocols: request.negotiationRequest.requestedProtocols.names,
            requestHex: request.encodedTPKT().rdpHexString,
            rdpGraphicsCapabilityProfile: configuration.graphicsCapabilityProfile,
            warnings: []
        ))
        if configuration.omitsStoredClientLicense {
            report.rdpStoredClientLicenseRejected = true
        }
        report.runPresentedFrameCount = presentedFramesBefore
        callbacks.liveReport?.follow(reportStorage)
    }

    deinit {
        transport?.close()
    }

    /// Each access holds `reportStorage`'s lock, so what runs during one, such
    /// as an `appendIfRoom` element, must not touch `report` again.
    var report: RDPConnectionReport {
        _read { yield reportStorage.report }
        _modify { yield &reportStorage.report }
    }

    var primarySurface: RDPPrimarySurfaceCompositor {
        if let primarySurfaceStorage {
            return primarySurfaceStorage
        }
        let surface = RDPPrimarySurfaceCompositor(
            width: desktopWidth,
            height: desktopHeight,
            isCancelled: callbacks.isCancelledWithoutPolling
        )
        primarySurfaceStorage = surface
        return surface
    }

    /// Whether the client takes a Demand Active's desktop size: 1 to the 32,766 pixels each way
    /// of the largest desktop Client Monitor Data and ResetGraphics describe ([MS-RDPBCGR]
    /// 2.2.1.3.6, [MS-RDPEGFX] 2.2.2.14), and a primary surface of that size within the memory
    /// bound RDPGFX surfaces have.
    static func acceptsDesktopSize(width: UInt16, height: UInt16) -> Bool {
        let maximum = UInt16(RDPGFXResetGraphicsPDU.maximumDimension)
        return (1 ... maximum).contains(width)
            && (1 ... maximum).contains(height)
            && Int(width) * Int(height) * 4 <= RDPGFXSurfaceCompositor.maximumSurfaceByteCount
    }

    /// Takes the desktop size a Demand Active sets; a new size replaces the primary surface.
    func resizeDesktop(width: UInt16, height: UInt16) {
        guard (width, height) != (desktopWidth, desktopHeight) else {
            return
        }
        desktopWidth = width
        desktopHeight = height
        primarySurfaceStorage = nil
    }

    /// What the sessions this connection hands out carry of it.
    var connectionContext: RDPConnectionContext {
        RDPConnectionContext(
            redirectionDepth: configuration.redirectionDepth,
            credentialsVerifiedBeforeActivation: selectedProtocols.verifiesCredentials
        )
    }

    /// Connects and runs the X.224 negotiation ([MS-RDPBCGR] 3.2.5.3.1-2).
    /// Returns false when the negotiation response ends the connection; the
    /// reason is in `report.failure` and `report.error`.
    func negotiate() throws -> Bool {
        let configuration = configuration
        let callbacks = callbacks
        do {
            if configuration.remoteAppLaunchCondition != .never {
                _ = try configuration.remoteApp?.encodedExecuteBody()
            }
        } catch {
            throw RDPConnectionError.invalidConfiguration(String(describing: error))
        }
        let transport = try connectRetrying(
            attempts: configuration.connectAttempts,
            delay: configuration.connectRetryDelay,
            callbacks: callbacks,
            onAttempt: { report.noteConnectAttempt($0, nextAttemptDate: $1) }
        ) {
            if let webSocket = configuration.webSocketTransport {
                try RDPTransport.connectWebSocket(
                    webSocket,
                    timeoutSeconds: configuration.timeoutSeconds,
                    keepalive: configuration.tcpKeepalive,
                    callbacks: callbacks
                )
            } else {
                try RDPTransport.connect(
                    host: configuration.host,
                    port: configuration.port,
                    timeoutSeconds: configuration.timeoutSeconds,
                    keepalive: configuration.tcpKeepalive,
                    callbacks: callbacks
                )
            }
        }
        self.transport = transport
        let request = configuration.connectionRequest
        try transport.send(request.encodedTPKT())
        let confirm: X224ConnectionConfirm
        do {
            let response = try receive("X224 Connection Confirm")
            report.responseHex = response.rdpHexString
            confirm = try X224ConnectionConfirm.parse(fromTPKT: response)
        } catch {
            throw noConnectionConfirmError(error)
        }
        report.negotiationFlags = confirm.negotiationFlags

        switch confirm.negotiationResult {
        case let .selected(protocols):
            report.selectedProtocols = protocols.names
            report.credentialsVerifiedBeforeActivation = protocols.verifiesCredentials
            guard request.negotiationRequest.requestedProtocols.canSelect(protocols) else {
                return end(.protocolViolation, "server selected an unrequested security protocol")
            }
            guard protocols.usesTLS else {
                return end(.unsupportedSecurityProtocol, protocols.rawValue == 0
                    ? "standard RDP security is not supported"
                    : "selected security protocol is not supported")
            }
            selectedProtocols = protocols
            return true
        case let .failure(code):
            report.failureCode = code
            let failureCode = RDPNegotiationFailureCode(rawValue: code)
            return end(.negotiation(code: failureCode), "RDP negotiation failed with \(failureCode)")
        case nil:
            return end(.unsupportedSecurityProtocol, "standard RDP security is not supported")
        }
    }

    /// The server's licensing failed, or the server ended the connection for a licensing reason
    /// (`RDPRemoteTermination.Category.licensing`), after this connection presented a stored
    /// license and before the session activated.
    var storedClientLicenseWasRejected: Bool {
        guard presentedStoredClientLicense, report.rdpDemandActiveShareID == nil else {
            return false
        }
        return switch report.failure {
        case .licensing:
            true
        case let .serverTermination(termination):
            termination.category == .licensing
        default:
            false
        }
    }

    /// Runs everything after the negotiation and returns the final report.
    func runSession() -> RDPConnectionReport {
        do {
            try establishSecurity()
            try connectChannels()
            try sendClientInfo()
            while !sessionEnded {
                try receiveAndDispatch()
            }
        } catch {
            fail(error)
        }
        return finishReport()
    }

    /// Clears a previously recorded failure so a subsequent `failedReport`/`thrownError`
    /// replaces it (for example, when `onServerRedirection` throws after a redirection PDU).
    func clearRecordedFailure() {
        report.error = nil
        report.failure = nil
    }

    /// Ends the attempt with `error` as the reason, for `run` after a thrown
    /// negotiation error and for both after the redirection handler throws.
    func failedReport(_ error: Error) -> RDPConnectionReport {
        fail(error)
        return finishReport()
    }

    /// Ends the attempt like `failedReport`, for `connect`: the reason that
    /// report records, to throw with the report attached.
    func thrownError(_ error: Error) -> RDPConnectionError {
        let report = failedReport(error)
        // Read back rather than mapped again: cancellation may have landed since.
        guard let failure = report.failure, let description = report.error else {
            return connectionError(error)
        }
        return RDPConnectionError(failure, description: description, report: report)
    }

    /// `error`, from the answer to the connection request, as `noConnectionConfirm` when the
    /// server closed, reset, timed out or sent something else; a cancellation stays one.
    private func noConnectionConfirmError(_ error: Error) -> Error {
        let connectionError = connectionError(error)
        let reason: RDPNoConnectionConfirmReason
        switch connectionError.failure {
        case .connectionClosed:
            reason = .closed
        case .connectionLost:
            reason = .reset
        case .timedOut:
            reason = .timedOut
        case .protocolViolation:
            reason = .unexpectedReply(firstBytes: transport?.firstReceivedBytes() ?? Data())
        default:
            return error
        }
        return RDPConnectionError(
            .noConnectionConfirm(reason: reason),
            description: "server did not answer with an X.224 Connection Confirm: \(connectionError.description)"
        )
    }

    private func end(_ failure: RDPConnectionFailure, _ error: String) -> Bool {
        report.error = error
        report.failure = failure
        return false
    }

    private func fail(_ error: Error) {
        defer {
            transport?.close()
        }
        guard report.error == nil else {
            return
        }
        let error = connectionError(error)
        report.error = error.description
        report.failure = error.failure
        // Input the application sent before this still goes out, so no key stays down there. The
        // ultimatum goes only when the application ended the session, by cancelling or by throwing
        // from `onGraphicsFrame`: the only reason a client may give is rn-user-requested, for a
        // disconnection the user asked for, while a connection whose data is wrong is just dropped
        // ([MS-RDPBCGR] 1.3.1.4.1, 3.1.5.1.1, 3.2.5.2), as is one that timed out.
        transport?.disconnect(sendingUltimatum: error.failure == .cancelled || error.failure == .graphicsFrameHandler)
    }

    /// `error` as the `RDPConnectionError` that `connect` throws and the report
    /// records. Other errors come from parsing the server's data, so they are
    /// protocol violations; a failure on this side, such as a configuration
    /// RDPKit cannot send, is thrown with its own failure where it happens.
    func connectionError(_ error: Error) -> RDPConnectionError {
        if callbacks.isCancelled {
            return .cancelled
        }
        let connectionError: RDPConnectionError = switch error {
        case let error as RDPConnectionError:
            error
        case let error as RDPCredSSPError:
            RDPConnectionError(error.failure, description: error.description)
        default:
            .protocolViolation(String(describing: error))
        }
        guard awaitsCredentialVerdict,
              connectionError.failure == .connectionClosed || connectionError.failure == .connectionLost
        else {
            return connectionError
        }
        return RDPConnectionError(
            .credSSPClosedAfterCredentials,
            description: "server ended the connection after the CredSSP credentials without a status: "
                + connectionError.description
        )
    }

    func finishReport() -> RDPConnectionReport {
        transport?.close()
        closeCustomDynamicChannelsForDisconnect()
        if report.error == nil {
            report.status = "success"
            report.nextStage = nextStage
        } else {
            report.status = "failure"
            report.nextStage = nil
        }
        return reportStorage.finish()
    }

    private var nextStage: String {
        if termination != nil {
            return "rdp-session-ended"
        }
        if graphicsCompositor != nil {
            return report.rdpGraphicsFrameAcknowledgeHexes?.isEmpty == false
                ? "rdp-graphics-frame-decode"
                : "rdp-graphics-pipeline-updates"
        }
        return "rdp-open-graphics-dynamic-channel"
    }

    // MARK: Sending and receiving

    func send(_ packet: Data) throws {
        guard let transport else {
            throw RDPConnectionError.send("not connected")
        }
        try transport.send(packet)
    }

    /// Sends `payload` on a static virtual channel as one complete chunk.
    func sendStaticChannelPayload(_ payload: Data, channelID: UInt16) throws -> Data {
        let packet = RDPStaticVirtualChannelPDU(payload: payload, flags: RDPStaticVirtualChannelFlags.complete)
            .encodedTPKT(initiator: userChannelID, channelID: channelID)
        try send(packet)
        return packet
    }

    /// Receives one message during the fixed request/response steps of the
    /// connection sequence.
    func receive(_ description: String) throws -> Data {
        guard let transport else {
            throw RDPConnectionError.receive("not connected")
        }
        do {
            let message = try transport.receive(timeout: .seconds(Int64(configuration.timeoutSeconds)))
            // The server answered the credentials in the next layer's format.
            if stage != .credSSP {
                awaitsCredentialVerdict = false
            }
            return message
        } catch RDPTransportError.timedOut {
            throw RDPConnectionError.receive(
                "\(description) timed out after \(configuration.timeoutSeconds) seconds",
                failure: .timedOut
            )
        } catch let error as RDPConnectionError {
            throw error
        } catch let error as RDPCredSSPError {
            // The server rejected the CredSSP credentials.
            throw error
        } catch {
            try callbacks.throwIfCancelled()
            guard isConnectionClose(error) else {
                // Not the server's answer to the credentials. A gateway's error can be: it may
                // report that the server dropped its connection.
                if error is IOError, isNetworkLoss(error) {
                    awaitsCredentialVerdict = false
                }
                throw RDPConnectionError.receive(
                    "connection lost before receiving \(description): \(connectionErrorDescription(error))"
                )
            }
            throw RDPConnectionError.receive("connection closed before receiving \(description)", failure: .connectionClosed)
        }
    }

    func appendWarning(code: String, message: String) {
        report.warnings.appendCapped(RDPConnectionWarning(code: code, message: message), limit: RDPRecordLimit.warnings)
    }
}

/// The share established by the last Demand Active / Confirm Active exchange.
struct RDPActiveShare {
    var shareID: UInt32
    var serverInputFlags: UInt16?
    /// Both sides sent TS_FRAME_ACKNOWLEDGE_CAPABILITYSET ([MS-RDPBCGR] 2.2.7.2.11).
    var acknowledgesFrames: Bool
    var finalization = RDPConnectionFinalizationTracker()
}

enum RDPDynamicChannelKind {
    case graphics
    case displayControl
    case audio
    case custom(RDPDynamicChannelSession)

    /// Whether both are the same built-in kind, of which a connection has one channel at a time.
    func matchesSingleton(_ other: RDPDynamicChannelKind) -> Bool {
        switch (self, other) {
        case (.graphics, .graphics), (.displayControl, .displayControl), (.audio, .audio):
            true
        default:
            false
        }
    }
}

struct RDPDynamicChannelFragment {
    var totalLength: Int
    var payload: Data
}
