import Foundation

/// The DRDYNVC client ([MS-RDPEDYC] 3.2): capabilities at any time, channel
/// create/close with responses, per-channel reassembly and decompression.
/// Malformed DRDYNVC PDUs end the session; unknown commands are ignored.
extension RDPClientConnection {
    /// Largest message reassembled from DataFirst/Data fragments per channel kind.
    private static func maximumMessageByteCount(for kind: RDPDynamicChannelKind) -> Int {
        switch kind {
        case .graphics:
            RDPStaticVirtualChannelReassembler.defaultMaximumTotalLength
        case .custom:
            4 << 20
        case .displayControl, .audio:
            1 << 20
        }
    }

    /// Reported for unknown channel names: E_NOTIMPL ([MS-RDPEDYC] 2.2.2.2).
    private static let unsupportedChannelStatus = Int32(bitPattern: 0x8000_4001)

    func handleDynamicChannelPDU(_ payload: Data, packet: Data) throws {
        report.rdpDynamicChannelRequestHexes.appendIfRoom(packet.rdpHexString, limit: RDPRecordLimit.packets)
        guard let command = RDPDynamicVirtualChannelHeader.command(of: payload) else {
            recordDynamicChannelEvent("dynvc-unknown")
            return
        }
        switch command {
        case .capabilities:
            guard let request = try RDPDynamicVirtualChannelCapabilitiesRequest.parseIfPresent(from: payload) else {
                return
            }
            recordDynamicChannelEvent(request.typeName)
            report.rdpDynamicChannelCapabilitiesVersion = request.version
            let response = RDPDynamicVirtualChannelCapabilitiesResponse(requestedVersion: request.version)
            dynamicChannelVersion = response.version
            report.rdpDynamicChannelCapabilitiesResponseHex = try sendDynamicChannelControl(response.encoded())
                .rdpHexString
        case .create:
            guard let request = try RDPDynamicVirtualChannelCreateRequest.parseIfPresent(from: payload) else {
                return
            }
            recordDynamicChannelEvent("\(request.typeName):\(request.channelName)")
            try openDynamicChannel(request)
        case .close:
            guard let close = try RDPDynamicVirtualChannelClosePDU.parseIfPresent(from: payload) else {
                return
            }
            recordDynamicChannelEvent(close.typeName)
            try closeDynamicChannel(close)
        case .dataFirst, .data, .dataFirstCompressed, .dataCompressed:
            try receiveDynamicChannelData(payload, command: command, packet: packet)
        case .softSyncRequest, .softSyncResponse:
            // Soft-Sync applies only to multitransport, which this client does not offer.
            recordDynamicChannelEvent(command.typeName)
        }
    }

    private func recordDynamicChannelEvent(_ event: String) {
        report.rdpDynamicChannelRequestTypes.appendIfRoom(event, limit: RDPRecordLimit.messages)
    }

    /// Sends a DRDYNVC PDU on the drdynvc static channel.
    @discardableResult
    func sendDynamicChannelControl(_ payload: Data) throws -> Data {
        guard let channelID = drdynvcChannelID else {
            throw RDPConnectionError.clientFailure("drdynvc channel is not joined")
        }
        return try sendStaticChannelPayload(payload, channelID: channelID)
    }

    /// Sends `payload` on a dynamic channel, split into Data PDUs as needed.
    @discardableResult
    func sendDynamicChannelData(_ payload: Data, channelID: UInt32) throws -> Data {
        var sent = Data()
        for pdu in RDPDynamicVirtualChannelDataPacketizer(channelID: channelID, payload: payload).encodedPDUs() {
            sent = try sendDynamicChannelControl(pdu)
        }
        return sent
    }

    private func openDynamicChannel(_ request: RDPDynamicVirtualChannelCreateRequest) throws {
        let kind: RDPDynamicChannelKind? = switch request.channelName {
        case RDPGFXChannel.name: .graphics
        case RDPDisplayControlChannel.name: .displayControl
        case RDPAudioDynamicChannel.name where configuration.audioPlaybackEnabled: .audio
        default:
            if configuration.customDynamicChannels.contains(request.channelName),
               let channel = transport?.channel,
               let staticChannelID = drdynvcChannelID
            {
                .custom(RDPDynamicChannelSession(
                    channelName: request.channelName,
                    channelID: request.channelID,
                    userChannelID: userChannelID,
                    staticChannelID: staticChannelID,
                    channel: channel,
                    connectionContext: connectionContext
                ))
            } else {
                nil
            }
        }
        let response = try sendDynamicChannelControl(RDPDynamicVirtualChannelCreateResponse(
            channelID: request.channelID,
            creationStatus: kind == nil ? Self.unsupportedChannelStatus : 0
        ).encoded())
        guard let kind else {
            return
        }
        // A second channel of a built-in singleton kind replaces the first, whose data would
        // otherwise reach the new channel's decoder or session, and whose Close would end them.
        // Custom channels are keyed by channelID so multiple channels of the same name may coexist.
        if kind.isSingletonKind,
           let previous = dynamicChannels.first(where: { $0.value.matchesSingleton(kind) && $0.key != request.channelID })?.key
        {
            dynamicChannels[previous] = nil
            discardDynamicChannelState(previous)
        }
        if case let .custom(previousSession) = dynamicChannels[request.channelID],
           previousSession.markClosedByServer()
        {
            callbacks.onDynamicChannelClose?(previousSession)
        }
        discardDynamicChannelState(request.channelID)
        dynamicChannels[request.channelID] = kind
        switch kind {
        case .graphics:
            report.rdpGraphicsChannelName = request.channelName
            report.rdpGraphicsChannelID = request.channelID
            report.rdpGraphicsChannelCreateResponseHex = response.rdpHexString
            try openGraphicsPipeline(channelID: request.channelID)
        case .displayControl:
            report.rdpDisplayControlChannelID = request.channelID
            report.rdpDisplayControlChannelCreateResponseHex = response.rdpHexString
            endDisplayControlSession()
        case .audio:
            guard let channel = transport?.channel, let staticChannelID = drdynvcChannelID else {
                return
            }
            dynamicAudio = RDPAudioSession(
                userChannelID: userChannelID,
                dynamicStaticChannelID: staticChannelID,
                dynamicChannelID: request.channelID,
                channel: channel
            )
        case let .custom(session):
            callbacks.onDynamicChannelOpen?(session)
        }
    }

    /// Answers a server Close with a Close for a channel this client opened ([MS-RDPEDYC] 3.2.5.2).
    private func closeDynamicChannel(_ close: RDPDynamicVirtualChannelClosePDU) throws {
        discardDynamicChannelState(close.channelID)
        guard let kind = dynamicChannels.removeValue(forKey: close.channelID) else {
            return
        }
        switch kind {
        case .graphics:
            graphicsChannelID = nil
        case .audio:
            dynamicAudio = nil
        case .displayControl:
            endDisplayControlSession()
        case let .custom(session):
            // If the client initiated close(), this DYNVC_CLOSE is the server's reply: do not
            // echo another DYNVC_CLOSE back or fire onDynamicChannelClose.
            guard session.markClosedByServer() else {
                return
            }
            callbacks.onDynamicChannelClose?(session)
        }
        try sendDynamicChannelControl(close.encoded())
    }

    /// Closes any still-open custom dynamic channels when the RDP connection tears down so
    /// callers always receive a matching close notification.
    func closeCustomDynamicChannelsForDisconnect() {
        var customSessions: [RDPDynamicChannelSession] = []
        for (channelID, kind) in dynamicChannels {
            if case let .custom(session) = kind {
                customSessions.append(session)
                dynamicChannels[channelID] = nil
                discardDynamicChannelState(channelID)
            }
        }
        for session in customSessions where session.markClosedByServer() {
            callbacks.onDynamicChannelClose?(session)
        }
    }

    /// The server closed or replaced the DisplayControl channel: the session for it sends nothing more.
    private func endDisplayControlSession() {
        displayControlSession?.end()
        displayControlSession = nil
        pendingDisplayControlSession = nil
    }

    func discardDynamicChannelState(_ channelID: UInt32) {
        dynamicChannelFragments[channelID] = nil
        dynamicChannelDecompressors[channelID] = nil
    }

    private func receiveDynamicChannelData(
        _ payload: Data,
        command: RDPDynamicVirtualChannelCommand,
        packet: Data
    ) throws {
        let channelID: UInt32
        let totalLength: UInt32?
        let data: Data
        switch command {
        case .dataFirst:
            guard let pdu = try RDPDynamicVirtualChannelDataFirstPDU.parseIfPresent(from: payload) else {
                return
            }
            (channelID, totalLength, data) = (pdu.channelID, pdu.totalLength, pdu.payload)
        case .data:
            guard let pdu = try RDPDynamicVirtualChannelDataPDU.parseIfPresent(from: payload) else {
                return
            }
            (channelID, totalLength, data) = (pdu.channelID, nil, pdu.payload)
        default:
            guard let pdu = try RDPDynamicVirtualChannelCompressedDataPDU.parseIfPresent(from: payload) else {
                return
            }
            // Compressed data needs DYNVC_CAPS_VERSION3 ([MS-RDPEDYC] 3.1.5.1.4).
            guard dynamicChannelVersion == 3 else {
                throw RDPDecodeError.invalidDynamicVirtualChannelPDU
            }
            guard dynamicChannels[pdu.channelID] != nil else {
                return
            }
            channelID = pdu.channelID
            totalLength = pdu.totalLength
            data = try decompressDynamicChannelData(pdu)
        }
        guard let kind = dynamicChannels[channelID] else {
            return
        }
        switch kind {
        case .graphics: recordDynamicChannelEvent(command.typeName)
        case .displayControl: recordDynamicChannelEvent("\(command.typeName):display-control")
        case .audio: recordDynamicChannelEvent("\(command.typeName):audio")
        case let .custom(session): recordDynamicChannelEvent("\(command.typeName):\(session.channelName)")
        }
        guard let message = try reassembleDynamicChannelMessage(
            channelID: channelID,
            totalLength: totalLength,
            data: data,
            limit: Self.maximumMessageByteCount(for: kind)
        ) else {
            return
        }
        switch kind {
        case .graphics:
            try handleGraphicsMessage(message, packet: packet)
        case .displayControl:
            handleDisplayControl(message, channelID: channelID, packet: packet)
        case .audio:
            if let dynamicAudio {
                handleAudio(message, session: dynamicAudio)
            }
        case let .custom(session):
            if !session.isEnded {
                callbacks.onDynamicChannelData?(session, message)
            }
        }
    }

    /// Each channel has its own RDP8-lite history ([MS-RDPEDYC] 3.1.5.1.4).
    private func decompressDynamicChannelData(_ pdu: RDPDynamicVirtualChannelCompressedDataPDU) throws -> Data {
        let decompressor = dynamicChannelDecompressors[pdu.channelID] ?? RDPZGFXDecompressor.rdp8Lite()
        dynamicChannelDecompressors[pdu.channelID] = decompressor
        do {
            return try decompressor.decompress(pdu.compressedPayload)
        } catch {
            throw RDPDecodeError.invalidDynamicVirtualChannelPDU
        }
    }

    /// DataFirst starts a message of `totalLength` bytes; Data continues it, or
    /// is a whole message when none is pending ([MS-RDPEDYC] 3.1.5.1.2).
    private func reassembleDynamicChannelMessage(
        channelID: UInt32,
        totalLength: UInt32?,
        data: Data,
        limit: Int
    ) throws -> Data? {
        if let totalLength {
            guard Int(totalLength) <= limit, data.count <= Int(totalLength) else {
                throw RDPDecodeError.invalidDynamicVirtualChannelPDU
            }
            guard data.count < Int(totalLength) else {
                dynamicChannelFragments[channelID] = nil
                return data
            }
            dynamicChannelFragments[channelID] = RDPDynamicChannelFragment(totalLength: Int(totalLength), payload: data)
            return nil
        }
        // Taken out of the dictionary so the append does not copy the partial message.
        guard var fragment = dynamicChannelFragments.removeValue(forKey: channelID) else {
            return data
        }
        fragment.payload.append(data)
        guard fragment.payload.count <= fragment.totalLength else {
            throw RDPDecodeError.invalidDynamicVirtualChannelPDU
        }
        guard fragment.payload.count == fragment.totalLength else {
            dynamicChannelFragments[channelID] = fragment
            return nil
        }
        return fragment.payload
    }

    /// Hands the display control session over once frames flow: KRdp 6.8 opens DisplayControl
    /// before its video stream and ignores a monitor layout that arrives before that stream.
    func announceDisplayControl() {
        guard let session = pendingDisplayControlSession else {
            return
        }
        pendingDisplayControlSession = nil
        displayControlSession = session
        callbacks.onDisplayControlReady?(session)
        sendHeldKeyframeRequest()
    }

    private func handleDisplayControl(_ message: Data, channelID: UInt32, packet: Data) {
        do {
            guard let caps = try RDPDisplayControlCapsPDU.parseIfPresent(from: message) else {
                return
            }
            report.rdpDisplayControlCapsHex = packet.rdpHexString
            report.rdpDisplayControlCaps = caps.capabilities
            guard let channel = transport?.channel, let staticChannelID = drdynvcChannelID else {
                return
            }
            pendingDisplayControlSession = RDPDisplayControlSession(
                dynamicChannelID: channelID,
                capabilities: caps.capabilities,
                userChannelID: userChannelID,
                staticChannelID: staticChannelID,
                channel: channel,
                layouts: displayLayouts,
                connectionContext: connectionContext
            )
            if report.rdpGraphicsFirstFrame != nil {
                announceDisplayControl()
            }
        } catch {
            recordChannelError(RDPDisplayControlChannel.name, error)
        }
    }
}
