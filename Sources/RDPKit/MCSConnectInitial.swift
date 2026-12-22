import Foundation

struct RDPStaticVirtualChannel: Equatable, Sendable {
    var name: String
    var options: UInt32

    init(name: String, options: UInt32) {
        precondition(!name.isEmpty)
        precondition(name.utf8.count <= 7)
        precondition(name.utf8.allSatisfy { $0 < 0x80 })

        self.name = name
        self.options = options
    }

    static let drdynvc = RDPStaticVirtualChannel(
        name: "drdynvc",
        options: ChannelOptions.initialized
            | ChannelOptions.encryptRDP
            | ChannelOptions.compressRDP
    )

    static let cliprdr = RDPStaticVirtualChannel(
        name: "cliprdr",
        options: ChannelOptions.initialized
            | ChannelOptions.encryptRDP
            | ChannelOptions.compressRDP
    )

    static let rdpdr = RDPStaticVirtualChannel(
        name: "rdpdr",
        options: ChannelOptions.initialized
    )

    static let rdpsnd = RDPStaticVirtualChannel(
        name: "rdpsnd",
        options: ChannelOptions.initialized
            | ChannelOptions.encryptRDP
    )

    /// RemoteApp ([MS-RDPERP] 2.2.2), with FreeRDP's options.
    static let rail = RDPStaticVirtualChannel(
        name: "rail",
        options: ChannelOptions.initialized
            | ChannelOptions.encryptRDP
            | ChannelOptions.compressRDP
            | ChannelOptions.showProtocol
    )
}

enum ChannelOptions {
    static let initialized: UInt32 = 0x8000_0000
    static let encryptRDP: UInt32 = 0x4000_0000
    static let compressRDP: UInt32 = 0x0080_0000
    static let showProtocol: UInt32 = 0x0020_0000
}

private enum ClientEarlyCapabilityFlags {
    static let supportErrorInfoPDU: UInt16 = 0x0001
    static let want32BPPSession: UInt16 = 0x0002
    static let supportStatusInfoPDU: UInt16 = 0x0004
    static let strongAsymmetricKeys: UInt16 = 0x0008
    static let validConnectionType: UInt16 = 0x0020
    static let supportMonitorLayoutPDU: UInt16 = 0x0040
    static let supportNetworkAutoDetect: UInt16 = 0x0080
    static let supportDynamicVirtualChannelGraphics: UInt16 = 0x0100
    static let base: UInt16 = supportErrorInfoPDU
        | want32BPPSession
        | supportStatusInfoPDU
        | strongAsymmetricKeys
        | validConnectionType
        | supportNetworkAutoDetect

    static func flags(for configuration: MCSConnectInitialConfiguration) -> UInt16 {
        var flags = base
        if configuration.channels.contains(where: { $0.name == RDPStaticVirtualChannel.drdynvc.name }) {
            flags |= supportDynamicVirtualChannelGraphics
        }
        // The client records the Monitor Layout PDU ([MS-RDPBCGR] 2.2.12.1) a server then sends.
        if configuration.monitorLayout != nil || configuration.requestsMonitorLayoutPDU {
            flags |= supportMonitorLayoutPDU
        }
        return flags
    }
}

private enum ClientClusterFlags {
    static let redirectionSupported: UInt32 = 0x0000_0001
    static let redirectedSessionIDFieldValid: UInt32 = 0x0000_0002
    static let serverSessionRedirectionVersion4: UInt32 = 0x0000_000C

    static let defaults: UInt32 = redirectionSupported | serverSessionRedirectionVersion4

    static func flags(redirectedSessionID: UInt32?) -> UInt32 {
        var flags = defaults
        // [MS-RDPBCGR] 2.2.1.3.5: REDIRECTED_SESSIONID_FIELD_VALID with session ID 0
        // requests the administrative/console session, which non-admin logons (including AVD)
        // fail with "The requested session access is denied". Set the flag only for a non-zero
        // redirected session ID, matching FreeRDP's gcc_write_client_cluster_data and IronRDP#2701.
        if let redirectedSessionID, redirectedSessionID != 0 {
            flags |= redirectedSessionIDFieldValid
        }
        return flags
    }
}

private enum ClientConnectionType {
    static let autodetect: UInt8 = 0x07
}

extension MCSConnectInitialConfiguration {
    /// clientBuild in Client Core Data, and buildNumber in a RemoteApp handshake.
    static let clientBuild: UInt32 = 3790

    /// The layout this asks for, as Display Control would ask for it: ``monitorLayout``, or one
    /// primary monitor of the desktop, its width made even.
    var displayControlLayout: RDPMonitorLayout {
        if let monitorLayout {
            return monitorLayout
        }
        var monitor = RDPDisplayControlMonitorLayout.singlePrimary(
            width: UInt32(desktopWidth),
            height: UInt32(desktopHeight),
            desktopScaleFactor: scaleFactors.desktopScaleFactor,
            deviceScaleFactor: scaleFactors.deviceScaleFactor
        )
        if let physicalSize {
            monitor.physicalWidth = physicalSize.widthMillimeters
            monitor.physicalHeight = physicalSize.heightMillimeters
        }
        return RDPMonitorLayout(validated: [monitor])
    }
}

struct MCSConnectInitialConfiguration: Equatable, Sendable {
    var desktopWidth: UInt16
    var desktopHeight: UInt16
    var scaleFactors: RDPDisplayScaleFactors
    var physicalSize: RDPDisplayPhysicalSize?
    var clientName: String
    var selectedProtocol: RDPSecurityProtocols
    var requestedProtocols: RDPSecurityProtocols
    var channels: [RDPStaticVirtualChannel]
    var advertiseMessageChannel: Bool
    var redirectedSessionID: UInt32?
    var keyboard: RDPClientKeyboard
    /// The monitors for Client Monitor Data and Client Monitor Extended Data, extended client
    /// data blocks a server takes only with EXTENDED_CLIENT_DATA_SUPPORTED ([MS-RDPBCGR] 2.2.1.3).
    var monitorLayout: RDPMonitorLayout?
    /// Asks for the server's Monitor Layout PDU without `monitorLayout`, which asks for it anyway.
    var requestsMonitorLayoutPDU: Bool

    /// With `monitorLayout`, the desktop is its bounding box, at most the 32,766 pixels each way
    /// Client Monitor Data allows ([MS-RDPBCGR] 2.2.1.3.6); `desktopWidth` and `desktopHeight` go
    /// unused. A server takes a Client Core Data desktop past its largest as that largest
    /// (3.3.5.3.3), 8,192 pixels for Windows; Windows 11 and gnome-remote-desktop 51 make the
    /// desktop of the monitors either way (observed live).
    init(
        desktopWidth: UInt16 = 1280,
        desktopHeight: UInt16 = 720,
        scaleFactors: RDPDisplayScaleFactors = RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100),
        physicalSize: RDPDisplayPhysicalSize? = nil,
        clientName: String = "RDPKIT",
        selectedProtocol: RDPSecurityProtocols = .tls,
        requestedProtocols: RDPSecurityProtocols = [.tls, .credSSP],
        channels: [RDPStaticVirtualChannel] = [.drdynvc],
        advertiseMessageChannel: Bool = false,
        redirectedSessionID: UInt32? = nil,
        keyboard: RDPClientKeyboard = RDPClientKeyboard(),
        monitorLayout: RDPMonitorLayout? = nil,
        requestsMonitorLayoutPDU: Bool = false
    ) {
        precondition(!channels.isEmpty)
        precondition(channels.count <= 31)
        precondition(Set(channels.map(\.name)).count == channels.count)
        precondition(requestedProtocols.canSelect(selectedProtocol))

        if let monitorLayout {
            self.desktopWidth = UInt16(monitorLayout.desktopWidth)
            self.desktopHeight = UInt16(monitorLayout.desktopHeight)
        } else {
            self.desktopWidth = desktopWidth
            self.desktopHeight = desktopHeight
        }
        self.scaleFactors = scaleFactors
        self.physicalSize = physicalSize
        self.clientName = clientName
        self.selectedProtocol = selectedProtocol
        self.requestedProtocols = requestedProtocols
        self.channels = channels
        self.advertiseMessageChannel = advertiseMessageChannel
        self.redirectedSessionID = redirectedSessionID
        self.keyboard = keyboard
        self.monitorLayout = monitorLayout
        self.requestsMonitorLayoutPDU = requestsMonitorLayoutPDU
    }
}

struct MCSConnectInitialPDU: Equatable, Sendable {
    var configuration: MCSConnectInitialConfiguration

    init(configuration: MCSConnectInitialConfiguration = MCSConnectInitialConfiguration()) {
        self.configuration = configuration
    }

    func encodedTPKT() -> Data {
        X224DataTPDU.wrap(encodedMCSConnectInitial())
    }

    func encodedMCSConnectInitial() -> Data {
        var fields = Data()
        fields.append(berOctetString(Data([0x01])))
        fields.append(berOctetString(Data([0x01])))
        fields.append(berBoolean(true))
        fields.append(berDomainParameters(.target))
        fields.append(berDomainParameters(.minimum))
        fields.append(berDomainParameters(.maximum))
        fields.append(berOctetString(encodedGCCConnectData()))

        var data = Data()
        data.appendUInt8(0x7F)
        data.appendUInt8(0x65)
        data.appendBERLength(fields.count)
        data.append(fields)
        return data
    }

    func encodedGCCConnectData() -> Data {
        let request = encodedGCCConferenceCreateRequest()

        var data = Data()
        data.append(contentsOf: [
            0x00, 0x05,
            0x00, 0x14, 0x7C, 0x00, 0x01,
        ])
        data.appendPERLength(request.count)
        data.append(request)
        return data
    }

    func encodedGCCConferenceCreateRequest() -> Data {
        let userData = encodedClientDataBlocks()

        var data = Data()
        data.append(contentsOf: [
            0x00, 0x08, 0x00, 0x10,
            0x00, 0x01, 0xC0, 0x00,
        ])
        data.append(contentsOf: [0x44, 0x75, 0x63, 0x61])
        data.appendPERLength(userData.count)
        data.append(userData)
        return data
    }

    func encodedClientDataBlocks() -> Data {
        // GCC user data blocks: core, cluster, security, network, optional monitor, monitor
        // extended and message. Servers tell them apart by type ([MS-RDPBCGR] 2.2.1.3.1).
        var data = Data()
        data.append(encodedClientCoreData())
        data.append(encodedClientClusterData())
        data.append(encodedClientSecurityData())
        data.append(encodedClientNetworkData())
        if let monitorLayout = configuration.monitorLayout {
            data.append(encodedClientMonitorData(monitorLayout))
            data.append(encodedClientMonitorExtendedData(monitorLayout))
        }
        if configuration.advertiseMessageChannel {
            data.append(encodedClientMessageChannelData())
        }
        return data
    }

    func encodedClientCoreData() -> Data {
        var body = Data()
        body.appendLittleEndianUInt32(0x0008_0005)
        body.appendLittleEndianUInt16(configuration.desktopWidth)
        body.appendLittleEndianUInt16(configuration.desktopHeight)
        body.appendLittleEndianUInt16(0xCA01)
        body.appendLittleEndianUInt16(0xAA03)
        body.appendLittleEndianUInt32(configuration.keyboard.layout.rawValue)
        body.appendLittleEndianUInt32(MCSConnectInitialConfiguration.clientBuild)
        body.append(Data(fixedUTF16LittleEndian: configuration.clientName, codeUnitCount: 16))
        body.appendLittleEndianUInt32(configuration.keyboard.type.rawValue)
        body.appendLittleEndianUInt32(configuration.keyboard.subType)
        body.appendLittleEndianUInt32(configuration.keyboard.functionKeyCount)
        body.append(Data(repeating: 0, count: 64))
        body.appendLittleEndianUInt16(0xCA04)
        body.appendLittleEndianUInt16(1)
        body.appendLittleEndianUInt32(0)
        body.appendLittleEndianUInt16(24)
        body.appendLittleEndianUInt16(0x000F)
        let earlyFlags = ClientEarlyCapabilityFlags.flags(for: configuration)
        body.appendLittleEndianUInt16(earlyFlags)
        body.append(Data(fixedUTF16LittleEndian: "00000-000-0000000-00000", codeUnitCount: 32))
        // MS-RDPBCGR 2.2.1.3.2: when RNS_UD_CS_VALID_CONNECTION_TYPE is set,
        // connectionType is meaningful. With RNS_UD_CS_SUPPORT_NETCHAR_AUTODETECT,
        // CONNECTION_TYPE_AUTODETECT (0x07) is the consistent choice.
        body.appendUInt8(ClientConnectionType.autodetect)
        body.appendUInt8(0x00)
        body.appendLittleEndianUInt32(configuration.selectedProtocol.rawValue)
        // Optional trailing fields (desktopPhysicalWidth through deviceScaleFactor). Each
        // one may be sent only with every field before it, so all of them are. Servers
        // ignore a physical size under 10 mm, such as 0 for none, and scale factors
        // outside 100-500 and 100, 140 or 180.
        body.appendLittleEndianUInt32(configuration.physicalSize?.widthMillimeters ?? 0) // desktopPhysicalWidth
        body.appendLittleEndianUInt32(configuration.physicalSize?.heightMillimeters ?? 0) // desktopPhysicalHeight
        body.appendLittleEndianUInt16(0) // desktopOrientation: landscape
        body.appendLittleEndianUInt32(configuration.scaleFactors.desktopScaleFactor) // percent
        body.appendLittleEndianUInt32(configuration.scaleFactors.deviceScaleFactor) // percent

        precondition(body.count == 230)
        return userDataBlock(type: 0xC001, body: body)
    }

    func encodedClientClusterData() -> Data {
        var body = Data()
        body.appendLittleEndianUInt32(ClientClusterFlags.flags(redirectedSessionID: configuration.redirectedSessionID))
        body.appendLittleEndianUInt32(configuration.redirectedSessionID ?? 0)
        return userDataBlock(type: 0xC004, body: body)
    }

    func encodedClientSecurityData() -> Data {
        var body = Data()
        body.appendLittleEndianUInt32(0x0000_001B)
        body.appendLittleEndianUInt32(0)
        return userDataBlock(type: 0xC002, body: body)
    }

    func encodedClientNetworkData() -> Data {
        var body = Data()
        body.appendLittleEndianUInt32(UInt32(configuration.channels.count))
        for channel in configuration.channels {
            body.append(fixedASCII(channel.name, byteCount: 8))
            body.appendLittleEndianUInt32(channel.options)
        }
        return userDataBlock(type: 0xC003, body: body)
    }

    func encodedClientMessageChannelData() -> Data {
        var body = Data()
        body.appendLittleEndianUInt32(0)
        return userDataBlock(type: 0xC006, body: body)
    }

    /// TS_UD_CS_MONITOR ([MS-RDPBCGR] 2.2.1.3.6): a TS_MONITOR_DEF for each monitor, right and
    /// bottom inclusive, in pixels from the primary monitor's top-left.
    func encodedClientMonitorData(_ layout: RDPMonitorLayout) -> Data {
        var body = Data()
        body.appendLittleEndianUInt32(0) // flags: unused
        body.appendLittleEndianUInt32(UInt32(layout.monitors.count))
        for monitor in layout.monitors {
            body.append(RDPMonitorDefinition(monitor).encoded())
        }
        return userDataBlock(type: 0xC005, body: body)
    }

    /// TS_UD_CS_MONITOR_EX ([MS-RDPBCGR] 2.2.1.3.10): a TS_MONITOR_ATTRIBUTES for each monitor,
    /// in Client Monitor Data's order. Servers ignore a physical size under 10 mm, such as 0
    /// for none.
    func encodedClientMonitorExtendedData(_ layout: RDPMonitorLayout) -> Data {
        var body = Data()
        body.appendLittleEndianUInt32(0) // flags: unused
        body.appendLittleEndianUInt32(20) // monitorAttributeSize
        body.appendLittleEndianUInt32(UInt32(layout.monitors.count))
        for monitor in layout.monitors {
            body.appendLittleEndianUInt32(monitor.physicalWidth)
            body.appendLittleEndianUInt32(monitor.physicalHeight)
            body.appendLittleEndianUInt32(monitor.orientation)
            body.appendLittleEndianUInt32(monitor.desktopScaleFactor)
            body.appendLittleEndianUInt32(monitor.deviceScaleFactor)
        }
        return userDataBlock(type: 0xC008, body: body)
    }

    private func userDataBlock(type: UInt16, body: Data) -> Data {
        precondition(body.count + 4 <= Int(UInt16.max))

        var data = Data()
        data.appendLittleEndianUInt16(type)
        data.appendLittleEndianUInt16(UInt16(body.count + 4))
        data.append(body)
        return data
    }
}

private struct MCSDomainParameters {
    var maxChannelIds: UInt16
    var maxUserIds: UInt16
    var maxTokenIds: UInt16
    var numPriorities: UInt16
    var minThroughput: UInt16
    var maxHeight: UInt16
    var maxMCSPDUSize: UInt16
    var protocolVersion: UInt16

    static let target = MCSDomainParameters(
        maxChannelIds: 34,
        maxUserIds: 2,
        maxTokenIds: 0,
        numPriorities: 1,
        minThroughput: 0,
        maxHeight: 1,
        maxMCSPDUSize: UInt16.max,
        protocolVersion: 2
    )

    static let minimum = MCSDomainParameters(
        maxChannelIds: 1,
        maxUserIds: 1,
        maxTokenIds: 1,
        numPriorities: 1,
        minThroughput: 0,
        maxHeight: 1,
        maxMCSPDUSize: 1056,
        protocolVersion: 2
    )

    static let maximum = MCSDomainParameters(
        maxChannelIds: UInt16.max,
        maxUserIds: UInt16.max,
        maxTokenIds: UInt16.max,
        numPriorities: 1,
        minThroughput: 0,
        maxHeight: 1,
        maxMCSPDUSize: UInt16.max,
        protocolVersion: 2
    )
}

private func berDomainParameters(_ parameters: MCSDomainParameters) -> Data {
    var body = Data()
    body.appendBERInteger(parameters.maxChannelIds)
    body.appendBERInteger(parameters.maxUserIds)
    body.appendBERInteger(parameters.maxTokenIds)
    body.appendBERInteger(parameters.numPriorities)
    body.appendBERInteger(parameters.minThroughput)
    body.appendBERInteger(parameters.maxHeight)
    body.appendBERInteger(parameters.maxMCSPDUSize)
    body.appendBERInteger(parameters.protocolVersion)

    var data = Data()
    data.appendUInt8(0x30)
    data.appendBERLength(body.count)
    data.append(body)
    return data
}

private func berOctetString(_ value: Data) -> Data {
    var data = Data()
    data.appendUInt8(0x04)
    data.appendBERLength(value.count)
    data.append(value)
    return data
}

private func berBoolean(_ value: Bool) -> Data {
    Data([0x01, 0x01, value ? 0xFF : 0x00])
}

private func fixedASCII(_ string: String, byteCount: Int) -> Data {
    let bytes = Data(string.utf8)
    precondition(bytes.count <= byteCount)
    return bytes + Data(count: byteCount - bytes.count)
}

private extension Data {
    mutating func appendBERLength(_ length: Int) {
        precondition(length >= 0)

        if length < 0x80 {
            appendUInt8(UInt8(length))
            return
        }

        var bytes: [UInt8] = []
        var remaining = length
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }

        appendUInt8(0x80 | UInt8(bytes.count))
        append(contentsOf: bytes)
    }

    mutating func appendBERInteger(_ value: UInt16) {
        var bytes: [UInt8]
        if value <= 0xFF {
            bytes = [UInt8(value & 0xFF)]
        } else {
            bytes = [
                UInt8((value >> 8) & 0xFF),
                UInt8(value & 0xFF),
            ]
        }

        appendUInt8(0x02)
        appendUInt8(UInt8(bytes.count))
        append(contentsOf: bytes)
    }
}
