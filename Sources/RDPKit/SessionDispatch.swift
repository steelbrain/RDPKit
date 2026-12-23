import Foundation
import NIOCore

/// The receive path after the Client Info PDU: every server message, from
/// licensing to the end of the session, goes through `dispatch(_:)`, which
/// routes it by MCS channel ([MS-RDPBCGR] 1.3.1.1, 1.3.1.3).
extension RDPClientConnection {
    func receiveAndDispatch() throws {
        guard let transport else {
            throw RDPConnectionError.receive("not connected")
        }
        let remoteAppRemaining = remoteApp?.deadline.map { $0 - .now() }
        if let remoteAppRemaining, remoteAppRemaining <= .zero {
            try handleRemoteAppDeadline()
            return
        }
        var timeout = receiveTimeout
        if let phaseDeadline {
            let remaining = phaseDeadline - .now()
            guard remaining > .zero else {
                try handleReceiveTimeout()
                return
            }
            timeout = min(timeout ?? remaining, remaining)
        }
        // The RemoteApp deadline, when it comes first, is looked at on the next turn.
        let endsForRemoteApp = remoteAppRemaining.map { remaining in timeout.map { remaining < $0 } ?? true } ?? false
        let message: Data
        do {
            message = try transport.receive(timeout: endsForRemoteApp ? remoteAppRemaining : timeout)
        } catch RDPTransportError.timedOut {
            if !endsForRemoteApp {
                try handleReceiveTimeout()
            }
            return
        } catch let error as RDPConnectionError {
            throw error
        } catch {
            try handleConnectionEnd(error)
            return
        }
        // An empty message is the transport's wake: another thread queued a clipboard, device
        // redirection or RemoteApp event, which goes out here, on the session's thread like every
        // other, or a keyframe request is due.
        guard !message.isEmpty else {
            sendDueKeyframeRequest()
            deliverPendingClipboardEvent()
            deliverPendingDeviceRedirectionEvents()
            try deliverPendingRemoteAppMoves()
            return
        }
        if report.rdpClientInfoResponseHex == nil {
            report.rdpClientInfoResponseHex = message.redactingServerSecrets(ioChannelID: ioChannelID).rdpHexString
        }
        try dispatch(message)
    }

    /// Bounds the wait for the next connection milestone by the configured
    /// timeout, however much other traffic arrives; that includes a live
    /// session's reactivation or new RDPGFX channel after its first frame.
    /// `awaitingFrame` marks a milestone whose next step is a frame: a capture
    /// run waits for each, a live session only for its first, the first the
    /// `onGraphicsFrame` handler shows. Once a live session shows frames it
    /// awaits nothing, and TCP keepalive notices a dead peer. A live RemoteApp
    /// session awaits no frame: it has none to show until its program opens a
    /// window. The server's RemoteApp handshake has a deadline of its own.
    func startPhase(awaitingFrame: Bool = false) {
        phaseDeadline = awaitingFrame && targetFrameCount == nil && !awaitsFirstFrame
            ? nil
            : .now() + .seconds(Int64(milestoneSeconds))
    }

    private var milestoneSeconds: Int {
        capturesNoRemoteAppYet ? remoteAppStartSeconds : configuration.timeoutSeconds
    }

    /// A run that captures frames of a RemoteApp session, before the first that counts.
    private var capturesNoRemoteAppYet: Bool {
        remoteApp != nil && targetFrameCount != nil && stage == .graphics && report.rdpGraphicsFirstFrame == nil
    }

    /// A live session that has to show a frame soon to go on.
    private var awaitsFirstFrame: Bool {
        targetFrameCount == nil && !hasPresentedFrame && remoteApp == nil
    }

    /// Live sessions wait indefinitely once they show frames, and RemoteApp sessions once they
    /// are activated; TCP keepalive notices a dead peer.
    private var receiveTimeout: TimeAmount? {
        if isTerminating {
            return .seconds(1)
        }
        let isRunning = hasPresentedFrame || (remoteApp != nil && stage == .graphics)
        let waitsIndefinitely = targetFrameCount == nil && isRunning && !isDeactivated
        return waitsIndefinitely ? nil : .seconds(Int64(milestoneSeconds))
    }

    func dispatch(_ message: Data) throws {
        guard message.first == TPKT.version else {
            autoDetectMeter.countReceivedBytes(message.count)
            try handleFastPath(message)
            return
        }
        if let ultimatum = try MCSDisconnectProviderUltimatumPDU.parseIfPresent(fromTPKT: message) {
            var termination = termination ?? RDPRemoteTermination()
            termination.disconnectReason = ultimatum.reason
            self.termination = termination
            try endSession(by: termination)
            return
        }
        guard let indication = try? MCSSendDataIndicationPDU.parse(fromTPKT: message) else {
            return
        }
        if indication.channelID == messageChannelID {
            try handleMessageChannel(indication)
            return
        }
        autoDetectMeter.countReceivedBytes(message.count)
        if indication.channelID == ioChannelID {
            try handleIOChannel(message, indication: indication)
        } else if let name = staticChannelNames[indication.channelID] {
            try handleStaticChannel(indication, name: name, packet: message)
        }
    }

    // MARK: I/O channel

    private func handleIOChannel(_ message: Data, indication: MCSSendDataIndicationPDU) throws {
        let shareControl: RDPShareControlPDU
        switch try RDPIOChannelPDU.parse(indication, licensing: !licensingComplete) {
        case let .license(license):
            recordPostAutoDetectResponse(message, type: nil)
            try handleLicense(license)
            return
        case let .shareControl(pdu):
            shareControl = pdu
        case nil:
            return
        }
        recordPostAutoDetectResponse(message, type: shareControl.typeName)
        if report.rdpLicensingResponseType != nil, report.rdpPostLicensingResponseHex == nil {
            report.rdpPostLicensingResponseHex = message.redactingServerSecrets(ioChannelID: ioChannelID).rdpHexString
            report.rdpPostLicensingResponseType = shareControl.typeName
        }
        let shareData = shareControl.type == 0x7 ? try RDPShareDataPDU.parseIfPresent(from: indication) : nil
        if awaitingPostConfirmActiveResponse {
            awaitingPostConfirmActiveResponse = false
            report.rdpPostConfirmActiveResponseHex = message.redactingServerSecrets(ioChannelID: ioChannelID).rdpHexString
            report.rdpPostConfirmActiveResponseType = shareData?.typeName ?? shareControl.typeName
        }

        switch shareControl.type {
        case 0x1:
            guard let demandActive = try RDPDemandActivePDU.parseIfPresent(from: indication) else {
                return
            }
            try activate(demandActive)
        case 0x6:
            try handleDeactivateAll()
        case 0x7:
            if let shareData {
                try handleShareData(shareData, packet: message)
            }
        case 0xA:
            guard let redirection = try RDPServerRedirectionPDU.parseIfPresent(from: indication) else {
                return
            }
            // LB_NOREDIRECT: informational only, no redirection is required ([MS-RDPBCGR] 2.2.13.1).
            guard !redirection.flags.contains(.noRedirect) else {
                appendWarning(
                    code: "informational-redirection",
                    message: "server sent an informational redirection" + (redirection.targetHost.map { " for \($0)" } ?? "")
                )
                return
            }
            self.redirection = redirection
            throw RDPConnectionError.protocolViolation(redirection.targetHost.map {
                "server requested RDP redirection to \($0)"
            } ?? "server requested RDP redirection")
        default:
            break
        }
    }

    private func recordPostAutoDetectResponse(_ message: Data, type: String?) {
        guard sawConnectTimeAutoDetect, report.rdpPostAutoDetectResponseHex == nil else {
            return
        }
        report.rdpPostAutoDetectResponseHex = message.redactingServerSecrets(ioChannelID: ioChannelID).rdpHexString
        report.rdpPostAutoDetectResponseType = type
    }

    private func handleShareData(_ shareData: RDPShareDataPDU, packet: Data) throws {
        if var share, !share.finalization.isComplete {
            report.rdpFinalizationResponseHexes.appendIfRoom(
                packet.redactingServerSecrets(ioChannelID: ioChannelID).rdpHexString,
                limit: RDPRecordLimit.messages
            )
            report.rdpFinalizationResponseTypes.appendIfRoom(shareData.typeName, limit: RDPRecordLimit.messages)
            share.finalization.observe(shareData)
            self.share = share
            if share.finalization.isComplete {
                finishActivation(share)
            }
        }
        // ERRINFO_NONE clears the status ([MS-RDPBCGR] 2.2.5.1.1), so a Deactivate All or close
        // after it is not the earlier code's end. A termination with a disconnect reason has
        // already ended the session.
        if shareData.errorInfo == 0 {
            termination = nil
            isTerminating = false
        } else if let errorInfo = shareData.errorInfo {
            var termination = termination ?? RDPRemoteTermination()
            termination.errorInfo = errorInfo
            self.termination = termination
        }
        if let saveSessionInfo = shareData.saveSessionInfo {
            if let notification = saveSessionInfo.logonNotification {
                report.rdpLogonNotification = notification
                awaitRemoteAppHandshake()
            }
            if let errorInfo = saveSessionInfo.logonErrorInfo {
                report.rdpLogonErrorInfo = errorInfo
            }
            if let cookie = saveSessionInfo.autoReconnectPacket {
                report.rdpAutoReconnectCookie = cookie
            }
        }
        if let indicators = shareData.keyboardIndicatorFlags {
            report.rdpKeyboardIndicators = indicators
            keyboardIndicators.flags = indicators
        }
        if let monitors = shareData.monitorLayout {
            let layout = monitors.boundingBoxLayout
            report.rdpMonitorLayout = layout.monitors
            report.rdpMonitorLayoutIssues = layout.issues
            displayLayouts.noteMonitorLayout(monitors.outputLayout(
                width: UInt32(desktopWidth),
                height: UInt32(desktopHeight)
            ))
            try updateRemoteAppPrimaryPlace()
            if stage == .graphics {
                updateRemoteAppWorkArea()
            }
        }
        if let update = shareData.graphicsUpdate {
            try handleSlowPathGraphics(update, packet: packet)
        }
        if let pointer = shareData.pointerUpdate {
            applyPointer(pointer)
        } else if let error = shareData.pointerDecodeError {
            appendWarning(code: "pointer-error", message: String(describing: error))
        }
    }

    // MARK: Licensing ([MS-RDPELE] 3.1.5)

    private func handleLicense(_ license: RDPServerLicensePDU) throws {
        stage = .licensing
        if report.rdpLicensingResponseType == nil {
            report.rdpLicensingResponseType = license.typeName
            if case let .errorAlert(alert) = license.message {
                report.rdpLicensingErrorCode = alert.errorCode
            }
        }
        switch license.message {
        case let .errorAlert(alert):
            guard alert.isValidClient else {
                throw RDPConnectionError(
                    .licensing(errorCode: alert.errorCode),
                    description: "server licensing failed: \(alert.description)"
                )
            }
            licensingComplete = true
            startPhase()
        case let .licenseRequest(request):
            try answerLicenseRequest(request)
        case let .platformChallenge(challenge):
            guard let licenseKeys else {
                throw RDPDecodeError.invalidLicensePDU
            }
            let response = try RDPClientPlatformChallengeResponsePDU(
                channelID: ioChannelID,
                platformChallenge: licenseKeys.openVerified(challenge.encryptedChallenge, mac: challenge.mac),
                keys: licenseKeys
            )
            try send(response.encodedTPKT(userChannelID: userChannelID))
        case let .newLicense(issued), let .upgradeLicense(issued):
            guard let licenseKeys else {
                throw RDPDecodeError.invalidLicensePDU
            }
            let licenseInfo = try licenseKeys.openVerified(issued.encryptedLicenseInfo, mac: issued.mac)
            let license = try RDPServerNewLicenseInformation.parse(licenseInfo).storedClientLicense
            report.rdpIssuedClientLicense = license
            callbacks.onClientLicenseIssued?(license)
            licensingComplete = true
            // After the handler, which may have saved the license to the Keychain.
            startPhase()
        }
    }

    /// Presents the stored license when it matches the server's product and fits
    /// the PDU, otherwise asks for a new one.
    private func answerLicenseRequest(_ request: RDPServerLicenseRequest) throws {
        let storedLicense = storedClientLicenseToPresent()
        guard let serverPublicKey = request.serverCertificatePublicKey ?? serverCertificatePublicKey else {
            throw RDPConnectionError.protocolViolation("server did not provide a usable licensing public key")
        }
        let packet: Data
        let clientRandom: Data
        let premasterSecret: Data?
        if let storedLicense,
           let information = try storedLicenseInformation(storedLicense, answering: request, serverPublicKey: serverPublicKey)
        {
            packet = information.packet
            clientRandom = information.pdu.clientRandom
            premasterSecret = information.pdu.premasterSecret
            presentedStoredClientLicense = true
        } else {
            let newLicenseRequest = try RDPClientNewLicenseRequestPDU(
                channelID: ioChannelID,
                serverPublicKey: serverPublicKey,
                username: configuration.credentials?.username ?? clientName,
                machineName: clientName
            )
            packet = try newLicenseRequest.encodedTPKT(userChannelID: userChannelID)
            clientRandom = newLicenseRequest.clientRandom
            premasterSecret = newLicenseRequest.premasterSecret
        }
        licenseKeys = try premasterSecret.map {
            try RDPLicenseKeys.derive(clientRandom: clientRandom, serverRandom: request.serverRandom, premasterSecret: $0)
        }
        try send(packet)
    }

    /// The license to present: the provider's, asked for once per connection, or the
    /// configuration's; none once the server's licensing failed with it.
    private func storedClientLicenseToPresent() -> RDPStoredClientLicense? {
        guard !configuration.omitsStoredClientLicense else {
            return nil
        }
        guard let provider = callbacks.storedClientLicenseProvider else {
            return configuration.storedClientLicense
        }
        if let providedClientLicense {
            return providedClientLicense
        }
        let license = provider()
        providedClientLicense = .some(license)
        // A Keychain prompt in the provider takes none of the time for the next step.
        startPhase()
        return license
    }

    /// The Client License Information PDU presenting the stored license, or nil when there is
    /// none, it does not match the server's product, or it is too large to present.
    private func storedLicenseInformation(
        _ storedLicense: RDPStoredClientLicense,
        answering request: RDPServerLicenseRequest,
        serverPublicKey: RDPRSAPublicKey
    ) throws -> (pdu: RDPClientLicenseInformationPDU, packet: Data)? {
        guard storedLicense.matches(request) else {
            return nil
        }
        let information = try RDPClientLicenseInformationPDU(
            channelID: ioChannelID,
            serverPublicKey: serverPublicKey,
            serverRandom: request.serverRandom,
            storedLicense: storedLicense
        )
        do {
            return (information, try information.encodedTPKT(userChannelID: userChannelID))
        } catch {
            // The rest of the PDU is fixed-size but for the premaster secret encrypted to the
            // server's key, 512 bytes for a 4096-bit key: the stored license is too large. Failing
            // would fail every connect until the app drops it; a new license request still works.
            appendWarning(
                code: "stored-license-too-large",
                message: "storedClientLicense (\(storedLicense.licenseInfo.count) bytes) is too large to present "
                    + "in a Client License Information PDU (\(error)); asked for a new license"
            )
            return nil
        }
    }

    // MARK: Message channel ([MS-RDPBCGR] 2.2.14)

    /// A malformed request is recorded and skipped: auto-detection is advisory.
    private func handleMessageChannel(_ indication: MCSSendDataIndicationPDU) throws {
        let request: RDPServerAutoDetectRequest
        do {
            guard let parsed = try RDPServerAutoDetectRequest.parseIfPresent(from: indication) else {
                return
            }
            request = parsed
        } catch {
            appendWarning(code: "auto-detect-error", message: String(describing: error))
            return
        }
        let isConnectTime = share == nil
        if isConnectTime {
            sawConnectTimeAutoDetect = true
            if stage == .clientInfo {
                stage = .autoDetect
            }
            if report.rdpAutoDetectRequestType == nil {
                report.rdpAutoDetectRequestType = request.requestTypeName
                report.rdpAutoDetectSequenceNumber = request.sequenceNumber
            }
        }
        guard let response = autoDetectMeter.response(to: request) else {
            return
        }
        let packet = response.encodedTPKT(userChannelID: userChannelID, messageChannelID: indication.channelID)
        if isConnectTime {
            report.rdpAutoDetectResponseHex = packet.rdpHexString
        }
        try send(packet)
    }

    // MARK: Activation ([MS-RDPBCGR] 3.2.5.3.13-22)

    /// Answers a Demand Active, at connection time or after Deactivate All
    /// (deactivation-reactivation, [MS-RDPBCGR] 1.3.1.3).
    private func activate(_ demandActive: RDPDemandActivePDU) throws {
        // Without a Deactivate All before it, the last activation's input session is still on.
        inputSession?.deactivate()
        licensingComplete = true
        isDeactivated = false
        startPhase()
        // A reactivation means the server is not disconnecting after all.
        isTerminating = false
        termination = nil
        stage = .confirmActive
        report.rdpDemandActiveShareID = demandActive.shareID
        report.rdpDemandActiveCapabilitySets = demandActive.capabilitySets
        let remoteAppCapabilities = try remoteAppCapabilities(answering: demandActive)
        // The client confirms the desktop size the server set ([MS-RDPBCGR] 2.2.7.1.2). Windows 11
        // reactivates a session without RDPGFX at 11520x2160 for a Display Control layout of three
        // 3840x2160 monitors (observed live).
        if let width = demandActive.desktopWidth, let height = demandActive.desktopHeight,
           Self.acceptsDesktopSize(width: width, height: height)
        {
            resizeDesktop(width: width, height: height)
            displayLayouts.noteDesktopSize(width: width, height: height)
            try updateRemoteAppPrimaryPlace()
        }

        let confirmActive = RDPClientConfirmActivePDU(
            shareID: demandActive.shareID,
            desktopWidth: desktopWidth,
            desktopHeight: desktopHeight,
            keyboard: configuration.clientKeyboard,
            remoteApp: remoteAppCapabilities
        )
        let confirmActivePacket = confirmActive.encodedTPKT(userChannelID: userChannelID, ioChannelID: ioChannelID)
        report.rdpConfirmActiveRequestHex = confirmActivePacket.rdpHexString
        report.rdpConfirmActiveCapabilitySets = confirmActive.capabilitySets

        // Synchronize targets the Demand Active pduSource, or the fixed server
        // channel when that is zero ([MS-RDPBCGR] 3.2.5.3.13.1, 3.2.5.3.14).
        let targetUser = demandActive.pduSource != 0 ? demandActive.pduSource : RDPServerChannelID.fixed
        let shareID = demandActive.shareID
        let synchronize = RDPClientSynchronizePDU(shareID: shareID, targetUser: targetUser)
            .encodedTPKT(userChannelID: userChannelID, ioChannelID: ioChannelID)
        let cooperate = RDPClientControlPDU.cooperate(shareID: shareID)
            .encodedTPKT(userChannelID: userChannelID, ioChannelID: ioChannelID)
        let requestControl = RDPClientControlPDU.requestControl(shareID: shareID)
            .encodedTPKT(userChannelID: userChannelID, ioChannelID: ioChannelID)
        let fontList = RDPClientFontListPDU(shareID: shareID)
            .encodedTPKT(userChannelID: userChannelID, ioChannelID: ioChannelID)
        report.rdpClientSynchronizeRequestHex = synchronize.rdpHexString
        report.rdpClientControlCooperateRequestHex = cooperate.rdpHexString
        report.rdpClientControlRequestHex = requestControl.rdpHexString
        report.rdpClientFontListRequestHex = fontList.rdpHexString

        staticChannelChunkSize.byteCount = demandActive.serverVirtualChannelChunkSize
            ?? RDPStaticVirtualChannelPDU.maximumPayloadByteCount
        fastPathReassembler = RDPFastPathOutputFragmentReassembler(
            maximumBufferedByteCount: confirmActive.multifragmentUpdateMaxRequestSize
        )
        share = RDPActiveShare(
            shareID: shareID,
            serverInputFlags: demandActive.serverInputFlags,
            acknowledgesFrames: demandActive.capabilitySets.contains { $0.type == RDPCapabilitySetType.frameAcknowledge }
        )
        awaitingPostConfirmActiveResponse = true
        try send(confirmActivePacket)
        // The finalization PDUs do not wait for the server's ([MS-RDPBCGR] 1.3.1.1).
        stage = .finalization
        for packet in [synchronize, cooperate, requestControl, fontList] {
            try send(packet)
        }
    }

    private func finishActivation(_ share: RDPActiveShare) {
        stage = .graphics
        startPhase(awaitingFrame: true)
        awaitRemoteAppHandshake()
        updateRemoteAppWorkArea()
        guard let transport else {
            return
        }
        let session = RDPInputSession(
            shareID: share.shareID,
            userChannelID: userChannelID,
            ioChannelID: ioChannelID,
            channel: transport.channel,
            serverInputFlags: share.serverInputFlags,
            connectionContext: connectionContext,
            keyboardIndicators: keyboardIndicators
        )
        if let earlier = inputSession {
            session.replace(earlier)
        }
        inputSession = session
        transport.noteInputSession(session)
        callbacks.onInputReady?(session)
    }

    /// Deactivate All starts a reactivation, unless a Set Error Info said the
    /// server is disconnecting.
    private func handleDeactivateAll() throws {
        isDeactivated = true
        inputSession?.deactivate()
        startPhase()
        if let termination, termination.errorInfo != nil {
            if termination.isNormalEnd, graphicsOpened {
                try endSession(by: termination)
            } else {
                isTerminating = true
            }
        }
    }

    // MARK: Session end

    /// Ends a session this client is done with, such as once it has the
    /// frames it asked for.
    func disconnect() {
        sessionEnded = true
        transport?.disconnect()
    }

    /// Ends the session for a termination. Once the graphics pipeline opened,
    /// one that `isNormalEnd` (the user, an administrator, a time limit or
    /// another connection ended the session) ends it normally; anything else
    /// is a failure. In a cancelled session it is only the server's answer: xrdp 0.10.1 sends a
    /// Disconnect Provider Ultimatum back.
    func endSession(by termination: RDPRemoteTermination) throws {
        try callbacks.throwIfCancelled()
        if termination.isNormalEnd, graphicsOpened {
            sessionEnded = true
            return
        }
        let suffix = stage == .graphics && !graphicsOpened ? " before opening RDPGFX dynamic channel" : ""
        throw RDPConnectionError(.serverTermination(termination: termination), description: "\(termination)\(suffix)")
    }

    /// A close after the server announced the end is that end; otherwise only
    /// a close, never a lost connection, can end a live session normally.
    private func handleConnectionEnd(_ error: Error) throws {
        try callbacks.throwIfCancelled()
        if let termination {
            try endSession(by: termination)
            return
        }
        guard isConnectionClose(error) else {
            throw RDPConnectionError.receive("connection lost: \(connectionErrorDescription(error))")
        }
        if isDeactivated {
            throw RDPConnectionError(.connectionClosed, description: deactivatedMessage)
        }
        let hasRun = report.rdpGraphicsFirstFrame != nil || (targetFrameCount == nil && remoteApp?.session != nil)
        if stage == .graphics, hasRun, !hasPartialGraphicsData {
            sessionEnded = true
            return
        }
        throw RDPConnectionError.receive("connection closed before receiving \(awaitedMessage)", failure: .connectionClosed)
    }

    private func handleReceiveTimeout() throws {
        if let termination, isTerminating {
            try endSession(by: termination)
            return
        }
        if isDeactivated {
            throw RDPConnectionError(.timedOut, description: deactivatedMessage)
        }
        switch stage {
        case .confirmActive, .finalization:
            throw RDPConnectionError(.timedOut, description: share?.finalization.receivedControlGranted == true
                ? "server did not send Font Map during connection finalization"
                : "server did not grant control during connection finalization")
        case .graphics:
            if targetFrameCount != nil, report.rdpGraphicsFirstFrame != nil, !hasPartialGraphicsData {
                disconnect()
                return
            }
            // A live session that has shown nothing yet: it activated, but there is no desktop to see.
            let failure: RDPConnectionFailure = awaitsFirstFrame
                ? .noFramePresented(framesReceived: framesHandedOver, lastNotPresentedReason: frameNotPresentedReason)
                : .timedOut
            if graphicsChannelID != nil, graphicsCompositor == nil {
                throw RDPConnectionError(failure, description: graphicsChannelID.flatMap { dynamicChannelFragments[$0] } != nil
                    ? "server did not complete fragmented RDPGFX capabilities data"
                    : "server did not confirm RDPGFX capabilities")
            }
            // Frames came, but the handler could show none of them.
            if awaitsFirstFrame, let frameNotPresentedReason {
                throw RDPConnectionError(
                    failure,
                    description: "graphics frame handler showed no frame within \(configuration.timeoutSeconds) seconds: "
                        + frameNotPresentedReason
                )
            }
            throw RDPConnectionError.receive(
                "\(awaitedMessage) timed out after \(milestoneSeconds) seconds",
                failure: failure
            )
        default:
            break
        }
        throw RDPConnectionError.receive(
            "\(awaitedMessage) timed out after \(configuration.timeoutSeconds) seconds",
            failure: .timedOut
        )
    }

    /// Graphics flow: RDPGFX capabilities are confirmed, or a frame arrived without RDPGFX. A
    /// RemoteApp session runs from its handshake on, whether or not a window opened.
    private var graphicsOpened: Bool {
        graphicsCompositor != nil || report.rdpGraphicsFirstFrame != nil || remoteApp?.session != nil
    }

    private var deactivatedMessage: String {
        graphicsCompositor == nil
            ? "server deactivated the session before opening RDPGFX dynamic channel"
            : "server deactivated the session during RDP graphics updates"
    }

    private var awaitedMessage: String {
        switch stage {
        case .autoDetect: "RDP Post Auto-Detect Response"
        case .licensing: "RDP Post Licensing Response"
        case .graphics: capturesNoRemoteAppYet ? "RemoteApp window" : "RDP Graphics Update"
        default: "RDP Client Info Response"
        }
    }

    private var hasPartialGraphicsData: Bool {
        fastPathReassembler.isActive || graphicsChannelID.map { dynamicChannelFragments[$0] != nil } == true
            || transport?.hasPartialMessage == true
    }
}

/// A server PDU on the I/O channel. Licensing PDUs come before the first
/// Demand Active and never after ([MS-RDPBCGR] 1.3.1.1), and the two headers
/// can be mistaken for each other: a Share Control totalLength can have the
/// SEC_LICENSE_PKT bit set, and a licensing flagsHi can read as a Share
/// Control type (4.1.11). So licensing is tried first, and only while it is
/// in progress.
enum RDPIOChannelPDU {
    case license(RDPServerLicensePDU)
    case shareControl(RDPShareControlPDU)

    static func parse(_ indication: MCSSendDataIndicationPDU, licensing: Bool) throws -> RDPIOChannelPDU? {
        if licensing, let license = try RDPServerLicensePDU.parseIfPresent(from: indication) {
            return .license(license)
        }
        return try RDPShareControlPDU.parseIfPresent(from: indication).map { .shareControl($0) }
    }
}
