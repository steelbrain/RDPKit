import Foundation

extension RDPClientConnection {
    /// MCS Connect Initial/Response, Erect Domain, Attach User and a Channel
    /// Join for every channel ([MS-RDPBCGR] 3.2.5.3.3-8). The client never
    /// advertises skip-channel-join, so it always joins.
    func connectChannels() throws {
        stage = .channelConnection
        resetSessionRecord()
        let extendedClientDataSupported = (report.negotiationFlags ?? 0)
            & RDPNegotiationResponseFlags.extendedClientDataSupported != 0
        // Checked as the configuration's initializer checks them: they can be set after it.
        let desktopSize = RDPConnectionConfiguration.validDesktopSize(
            width: configuration.desktopWidth,
            height: configuration.desktopHeight
        )
        let mcsConfiguration = MCSConnectInitialConfiguration(
            desktopWidth: desktopSize.width,
            desktopHeight: desktopSize.height,
            scaleFactors: configuration.scaleFactors.clamped,
            physicalSize: configuration.physicalSize.flatMap { $0.isValid ? $0 : nil },
            clientName: clientName,
            selectedProtocol: selectedProtocols,
            requestedProtocols: configuration.negotiationRequest.requestedProtocols,
            channels: configuration.staticVirtualChannels,
            advertiseMessageChannel: extendedClientDataSupported,
            redirectedSessionID: configuration.redirectionSessionID,
            keyboard: configuration.clientKeyboard,
            monitorLayout: configuration.connectionMonitorLayout(
                extendedClientDataSupported: extendedClientDataSupported
            ),
            // A RemoteApp window's place counts from the primary monitor, so where that is on the
            // desktop's picture is to be known.
            requestsMonitorLayoutPDU: configuration.receivesServerMonitorLayout || configuration.remoteApp != nil
        )
        // The desktop is the one asked for until a Demand Active sets one.
        resizeDesktop(width: mcsConfiguration.desktopWidth, height: mcsConfiguration.desktopHeight)
        displayLayouts = RDPDisplayLayoutRecord(connectLayout: mcsConfiguration.displayControlLayout)
        let connectInitial = MCSConnectInitialPDU(configuration: mcsConfiguration).encodedTPKT()
        report.mcsConnectInitialHex = connectInitial.rdpHexString
        try send(connectInitial)
        let connectResponseData = try receive("MCS Connect Response")
        report.mcsConnectResponseHex = connectResponseData.rdpHexString
        let connectResponse = try MCSConnectResponse.parse(
            fromTPKT: connectResponseData,
            requestedChannels: mcsConfiguration.channels,
            expectedRequestedProtocols: mcsConfiguration.requestedProtocols,
            expectedMessageChannelAdvertised: mcsConfiguration.advertiseMessageChannel
        )
        report.mcsConnectResult = connectResponse.resultName
        report.mcsServerUserDataKey = connectResponse.serverUserDataKey
        report.mcsIOChannelID = connectResponse.ioChannelID
        report.mcsMessageChannelID = connectResponse.messageChannelID
        report.mcsStaticChannels = connectResponse.staticChannelAssignments
        guard connectResponse.result == 0 else {
            throw RDPConnectionError.protocolViolation("MCS Connect Response result: \(connectResponse.resultName)")
        }
        guard let ioChannelID = connectResponse.ioChannelID else {
            throw RDPConnectionError.protocolViolation("MCS Connect Response did not include an I/O channel")
        }
        self.ioChannelID = ioChannelID
        callbacks.wireTranscript?.noteIOChannel(ioChannelID)
        messageChannelID = connectResponse.messageChannelID.flatMap { $0 == 0 ? nil : $0 }
        serverCertificatePublicKey = connectResponse.serverCertificatePublicKey

        let erectDomain = MCSErectDomainRequestPDU().encodedTPKT()
        report.mcsErectDomainRequestHex = erectDomain.rdpHexString
        try send(erectDomain)
        let attachUser = MCSAttachUserRequestPDU().encodedTPKT()
        report.mcsAttachUserRequestHex = attachUser.rdpHexString
        try send(attachUser)
        let attachUserConfirmData = try receive("MCS Attach User Confirm")
        report.mcsAttachUserConfirmHex = attachUserConfirmData.rdpHexString
        let attachUserConfirm = try MCSAttachUserConfirm.parse(fromTPKT: attachUserConfirmData)
        report.mcsAttachUserResult = attachUserConfirm.resultName
        guard attachUserConfirm.result == 0 else {
            throw RDPConnectionError.protocolViolation("MCS Attach User Confirm result: \(attachUserConfirm.resultName)")
        }
        guard let userChannelID = attachUserConfirm.userChannelID else {
            throw RDPConnectionError.protocolViolation("MCS Attach User Confirm did not include a user channel ID")
        }
        self.userChannelID = userChannelID
        transport?.noteJoinedDomain()
        report.mcsUserChannelID = userChannelID

        var joins = [("user", userChannelID), ("io", ioChannelID)]
        joins += connectResponse.staticChannelAssignments.map { ($0.name, $0.channelID) }
        if let messageChannelID {
            joins.append(("message", messageChannelID))
        }
        report.mcsJoinedChannels = []
        for (name, channelID) in joins {
            let request = MCSChannelJoinRequestPDU(initiator: userChannelID, channelID: channelID).encodedTPKT()
            try send(request)
            let confirmData = try receive("MCS Channel Join Confirm for \(name)")
            let confirm = try MCSChannelJoinConfirm.parse(fromTPKT: confirmData)
            let joined = confirm.validates(requestedChannelID: channelID)
            let result = joined
                ? confirm.resultName
                : "\(confirm.resultName)-channel-\(confirm.channelID)-for-\(channelID)"
            report.mcsJoinedChannels?.append(RDPChannelJoinReport(
                name: name,
                channelID: channelID,
                requestHex: request.rdpHexString,
                confirmHex: confirmData.rdpHexString,
                result: result
            ))
            guard joined else {
                throw RDPConnectionError.protocolViolation("MCS Channel Join Confirm result for \(name): \(result)")
            }
        }
        for assignment in connectResponse.staticChannelAssignments {
            staticChannelNames[assignment.channelID] = assignment.name
            if assignment.name == RDPStaticVirtualChannel.drdynvc.name {
                drdynvcChannelID = assignment.channelID
            }
        }
        openStaticChannelSessions()
    }

    /// The Client Info PDU carries the credentials ([MS-RDPBCGR] 3.2.5.3.11).
    func sendClientInfo() throws {
        stage = .clientInfo
        try callbacks.throwIfCancelled()
        let clientInfo = RDPClientInfoPDU(
            credentials: configuration.clientInfoCredentials,
            passwordCookie: configuration.redirectionPasswordCookie,
            audioPlaybackEnabled: configuration.audioPlaybackEnabled,
            autoReconnectCookie: configuration.autoReconnectCookie,
            requestsRemoteApp: configuration.remoteApp != nil
        )
        report.rdpClientInfoCredentialsIncluded = clientInfo.credentialsIncluded
        let packet: Data
        do {
            packet = try clientInfo.encodedTPKT(userChannelID: userChannelID, ioChannelID: ioChannelID)
        } catch where configuration.redirectionDepth == 0 {
            // Before a redirection only the configured credentials can be too long. A
            // redirected connection's user name, domain and cookie can be the server's, and
            // the configured credentials already fit the Client Info PDU that preceded it.
            throw RDPConnectionError.invalidConfiguration("credentials do not fit the Client Info PDU: \(error)")
        }
        try send(packet)
        report.rdpClientInfoSent = true
        report.rdpClientInfoRequestBytes = packet.count
        startPhase()
    }

    /// Lists start empty once the channels exist, so "none seen" reads as [] rather than nil.
    private func resetSessionRecord() {
        report.rdpClientInfoSent = false
        report.rdpFinalizationResponseHexes = []
        report.rdpFinalizationResponseTypes = []
        report.rdpDynamicChannelRequestHexes = []
        report.rdpDynamicChannelRequestTypes = []
        report.rdpGraphicsUpdateResponseCount = 0
        report.rdpGraphicsUpdateResponseHexes = []
        report.rdpGraphicsUpdateMessages = []
        report.rdpFastPathUpdateMessages = []
        report.rdpGraphicsFailureUpdateMessages = []
        report.rdpGraphicsFrameAcknowledgeHexes = []
        report.rdpGraphicsFrameAcknowledgeCount = 0
        report.rdpGraphicsFrames = []
        report.rdpClipboardMessages = []
        report.rdpClipboardSentMessages = []
        report.rdpAudioMessages = []
    }

    private func openStaticChannelSessions() {
        guard let transport else {
            return
        }
        let channel = transport.channel
        for (channelID, name) in staticChannelNames {
            switch name {
            case RDPStaticVirtualChannel.cliprdr.name:
                report.rdpClipboardChannelID = channelID
                let storage = reportStorage
                clipboard = RDPClipboardSession(
                    userChannelID: userChannelID,
                    staticChannelID: channelID,
                    channel: channel,
                    chunkSize: staticChannelChunkSize,
                    requestsRichFormats: callbacks.onClipboardContent != nil,
                    requestsFileLists: callbacks.onClipboardFileGroupDescriptor != nil,
                    fetchesRemoteCopies: configuration.clipboardFetchesRemoteCopies,
                    connectionContext: connectionContext,
                    sentMessageHandler: { summary, _ in storage.recordClipboardSent(summary) },
                    // Its event goes out from the session loop, which the wake runs.
                    pendingEventHandler: transport.wake,
                    isCancelled: transport.pollCancellation
                )
            // Joined without audio too, for drives and RemoteApp, but answered only with it: xrdp
            // 0.10.1 sends audio to a client that answers its formats, INFO_NOAUDIOPLAYBACK or not
            // (observed live).
            case RDPStaticVirtualChannel.rdpsnd.name where configuration.audioPlaybackEnabled:
                report.rdpAudioChannelID = channelID
                audio = RDPAudioSession(userChannelID: userChannelID, staticChannelID: channelID, channel: channel)
            case RDPStaticVirtualChannel.rdpdr.name:
                deviceRedirection = RDPDeviceRedirectionSession(
                    userChannelID: userChannelID,
                    staticChannelID: channelID,
                    channel: channel,
                    computerName: clientName,
                    drives: configuration.sharedDrives,
                    chunkSize: staticChannelChunkSize,
                    // Its events go out from the session loop, which the wake runs.
                    pendingEventHandler: transport.wake,
                    isCancelled: transport.pollCancellation
                )
            case RDPStaticVirtualChannel.rail.name:
                remoteApp?.channelID = channelID
                // orderLength bounds a PDU to 16 bits ([MS-RDPERP] 2.2.2.1).
                staticChannelReassemblers[channelID] = RDPStaticVirtualChannelReassembler(
                    maximumTotalLength: Int(UInt16.max)
                )
            default:
                break
            }
        }
    }
}
