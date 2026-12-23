import Foundation
import CryptoKit
import NIOCore
import NIOPosix
@preconcurrency import NIOSSL
@testable import RDPKit

/// A server socket on 127.0.0.1 with an event loop of its own, for the
/// scripted servers: each accepted connection gets a handler from `makeHandler`.
class LoopbackTestServer {
    let port: UInt16
    private let group: MultiThreadedEventLoopGroup
    private let channel: Channel
    private let openConnections: DispatchGroup

    init(makeHandler: @escaping @Sendable () -> ChannelHandler & Sendable) throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let openConnections = DispatchGroup()
        do {
            channel = try ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { channel in
                    openConnections.enter()
                    channel.closeFuture.whenComplete { _ in openConnections.leave() }
                    return channel.pipeline.addHandler(makeHandler())
                }
                .bind(host: "127.0.0.1", port: 0)
                .wait()
            guard let port = channel.localAddress?.port.flatMap(UInt16.init(exactly:)) else {
                throw MockKRDPServerError.missingPort
            }
            self.port = port
        } catch {
            try? group.syncShutdownGracefully()
            throw error
        }
        self.group = group
        self.openConnections = openConnections
    }

    func stop() {
        try? channel.close().wait()
        // Not syncShutdownGracefully: it completes on a global queue, which
        // test threads blocked here can starve of workers.
        let shutDown = DispatchSemaphore(value: 0)
        group.shutdownGracefully(queue: Self.shutdownQueue) { _ in
            shutDown.signal()
        }
        shutDown.wait()
    }

    private static let shutdownQueue = DispatchQueue(label: "LoopbackTestServer.shutdown")

    /// Waits until the server has seen every client close, and so has handled
    /// everything they sent.
    func waitForClientsToClose() {
        _ = openConnections.wait(timeout: .now() + 5)
    }
}

/// A local RDP server for client tests. It speaks the KRdp-style flow by
/// default; `Options` switches individual steps to other server behaviors.
final class MockKRDPServer: LoopbackTestServer {
    struct Options {
        var securityProtocol = MockKRDPSecurityProtocol.tls
        var clipboardFiles: [RDPClipboardLocalFile] = []
        var graphicsBehavior = MockKRDPGraphicsBehavior.sendFirstFrame
        var graphicsCapabilitySelection = MockKRDPGraphicsCapabilitySelection.fixedVersion81
        var autoDetectBehavior = MockKRDPAutoDetectBehavior.singleRTT
        var licensingBehavior = MockKRDPLicensingBehavior.validClientThenDemandActive
        var redirectionBehavior = MockKRDPRedirectionBehavior.none
        /// The user name, domain and password cookie `redirectFirstConnection` sends the client
        /// on with.
        var redirectionUsername: String?
        var redirectionDomain: String?
        var redirectionPasswordCookie: Data?
        /// How many times `redirectLikeGnomeHandover` hands the session over, each time with
        /// new credentials, like gnome's system daemon to the greeter and the greeter to the user.
        var gnomeHandoverCount = 1
        /// The first connection whose presented license the rejecting licensing behaviors turn
        /// down; earlier ones take it.
        var firstConnectionRejectingStoredClientLicense = 1
        /// The connection `redirectFirstConnection` redirects.
        var redirectedConnection = 1
        /// The Set Error Info code `serverLicenseRequestEndingOnStoredClientLicense` ends with.
        var storedClientLicenseEndingErrorInfo: UInt32 = 0x0000_0105
        /// Whether the server selects RDSTLS when a reconnect asks for it; if not, it selects
        /// `securityProtocol`.
        var rdSTLSSupported = true
        /// The resultCode the RDSTLS Authentication Response of `redirectLikeGnomeHandover` gives.
        var rdSTLSResultCode: UInt32 = 0
        var finalizationBehavior = MockKRDPFinalizationBehavior.grantBeforeFontList
        var auxiliaryDynamicChannelBehavior = MockKRDPAuxiliaryDynamicChannelBehavior.none
        var dynamicChannelVersion: UInt16 = 2
        var remoteClipboardText: String?
        /// Offer HTML beside the text of the remote copy, and send the first frame
        /// only after the client asked for it.
        var remoteClipboardHTML: String?
        /// Announce an empty clipboard: a Format List with no formats.
        var emptyRemoteClipboard = false
        /// Announce a copy of a bitmap alone, which a client without onClipboardContent does
        /// not fetch.
        var bitmapRemoteClipboard = false
        /// Answer the request for `remoteClipboardText` with a response the client cannot read.
        var brokenRemoteClipboardText: MockKRDPBrokenClipboardResponse?
        var audioEnabled = false
        /// Offer audio on the rdpsnd channel, and send some to a client that answers.
        var staticAudio = false
        var waitForCompatibilityTraffic = false
        var requireBitmapCodecsCapability = false
        /// Serve a certificate whose key usage allows keyEncipherment but not digitalSignature.
        var keyEnciphermentOnlyCertificate = false
        /// The first connection `keyEnciphermentOnlyCertificate` applies to; earlier ones get
        /// the usual certificate.
        var firstKeyEnciphermentOnlyConnection = 1
        /// The CredSSP version the server answers with; below 5, or with a client below 5, it
        /// proves the TLS key the pre-2018 way, with the raw public key ([MS-CSSP] 3.1.5).
        var credSSPVersion = 6
        /// The version of the server's pubKeyAuth TSRequest, when not `credSSPVersion`.
        var credSSPBindingVersion: Int?
        /// The client's CredSSP message, 1 for its NEGOTIATE, 2 for its AUTHENTICATE and 3 for
        /// its credentials, on which the server closes the connection with no answer, as a
        /// server with no status to send does.
        var credSSPClosesOnMessage: Int?
        /// Whether that close resets the connection instead.
        var credSSPCloseResets = false
        /// Whether the server sends bytes that are no TLS record before that close, which the
        /// client's TLS takes for an error: a connection lost rather than closed.
        var credSSPCloseSendsNonTLSBytes = false
        /// Runs RemoteApps, without RDPGFX.
        var remoteApp: MockRemoteAppBehavior?
        /// Answers the client's Disconnect Provider Ultimatum with one of its own, as xrdp 0.10.1 does.
        var answersDisconnectUltimatum = false
        /// How the server answers the X.224 Connection Request, when not as an RDP server.
        var connectionRequestAnswer: MockKRDPForeignAnswer?
    }

    let transcript: Locked<MockKRDPServerTranscript>
    private let connections: Locked<Int>

    var connectionCount: Int {
        connections.value
    }

    init(_ options: Options = Options()) throws {
        let tlsContext = try NIOSSLContext(configuration: MockKRDPTLS.configuration())
        let keyEnciphermentOnlyTLSContext = try NIOSSLContext(configuration: MockKRDPTLS.configuration(keyEnciphermentOnly: true))
        let transcript = Locked(MockKRDPServerTranscript())
        let connections = Locked(0)
        self.transcript = transcript
        self.connections = connections
        try super.init {
            MockKRDPServerHandler(
                options: options,
                tlsContext: tlsContext,
                keyEnciphermentOnlyTLSContext: keyEnciphermentOnlyTLSContext,
                transcript: transcript,
                connections: connections
            )
        }
    }
}

/// A server on the RDP port that is not one, or that will not take the connection.
enum MockKRDPForeignAnswer {
    case close
    /// A close with SO_LINGER 0, which resets the connection.
    case reset
    case silence
    /// These bytes, such as another protocol's greeting.
    case bytes(Data)
}

enum MockKRDPSecurityProtocol {
    case tls
    case credSSP(credentials: RDPCredentials)
    case credSSPWithEarlyUserAuth(credentials: RDPCredentials, authorizationResult: RDPEarlyUserAuthorizationResult)
    case rdSTLS
    case standard
    case failure(code: UInt32)
}

/// A Format Data Response the client drops before the clipboard session reads it.
enum MockKRDPBrokenClipboardResponse: CaseIterable, Sendable {
    /// The first chunk of a response longer than the client reassembles; the rest never comes.
    case tooLongToReassemble
    /// Two chunks, the last giving a totalLength one byte longer than the first's.
    case badLastChunk
    /// One chunk whose dataLen counts the 8-byte header too, so it runs past the data.
    case headerDoesNotParse
    /// One chunk, FIRST and LAST, whose totalLength is one byte longer than its data, so the
    /// channel layer rejects it.
    case rejectedChunk
    /// The first of two chunks, then a `rejectedChunk`, then the last of the two, which
    /// finds no message to complete: the rejected FIRST chunk ended the one it belonged to.
    case rejectedChunkInsideAnother
}

enum MockKRDPGraphicsBehavior: Equatable {
    case sendFirstFrame
    case sendPointerUpdatesBeforeFirstFrame
    case sendFastPathPointerUpdatesBeforeGraphicsChannel
    case sendCompressedCapsConfirmFirstFrame
    case sendFragmentedCompressedCapsConfirmFirstFrame
    case stallAfterFragmentedCapsConfirm
    case sendFragmentedBitmapCompositionFrame
    /// The bitmap composition frame in a 37-byte DVC Data First payload, with Data PDUs
    /// carrying 37 bytes each as `sendFragmentedBitmapCompositionFrame` does: xrdp sends
    /// RDPGFX messages in blocks of 1500 bytes, short of what a PDU holds.
    case sendBitmapCompositionFrameInShortDataFirst
    /// A frame of over 1596 bytes in xrdp's layout (xrdp_egfx_send_data): a 1500-byte DVC
    /// Data First payload, short of the 1596 bytes [MS-RDPEDYC] 2.2.3.1 puts in that PDU,
    /// and Data PDUs carrying 1500 bytes each.
    case sendUncompressedFrameInXRDPBlocks
    case sendClearCodecBandsFrame
    case sendCAVideoRemoteFXFrame
    case sendCAProgressiveFrame
    case sendVideoBeforeBitmapCompositionFrame
    case sendMultipleVideoUpdatesInFrame
    case sendVideoRegionsCoveringTheSurfaceFiveTimes
    case sendTwoFramesInOnePayload
    case deleteAndRecreateSurfaceInSecondFrame
    case copyVideoFromStagingSurfacePerDamageRect
    case copyDecodedVideoThroughSurfacesAndCache
    case copyVideoThroughHiddenSurface
    case deleteSurfacesAfterCopyingOutOfThem
    case sendAlphaOverVideo
    case sendHiddenSurfaceVideoBeforeAKeyframe
    case copyOutOfHiddenSurfaceAfterVideoBeforeAKeyframe
    case mapSurfaceAfterDeletingAnotherInTheFrame
    case sendMultipleBitmapSurfacesInFrame
    case sendMalformedAVCFrame
    case sendInvalidGraphicsPDU
    case sendCompressedCAVideoRemoteFXFrame
    case sendUnsupportedCompressedDynamicData
    case sendCompressedDataLargerThanOnePDU
    case sendSoftSyncBeforeFrame
    case sendUnknownCloseBeforeFrame
    case sendEmptyFrameThenStall
    case sendFastPathEmptyFramesBeforeFirstFrame
    case closeAfterFirstFrame
    case setErrorInfoThenCloseAfterFirstFrame
    /// Set Error Info ERRINFO_LICENSE_BAD_CLIENT_LICENSE after the first frame, then a close.
    case setLicensingErrorInfoThenCloseAfterFirstFrame
    /// gnome-remote-desktop 51 when its session ends: Set Error Info
    /// ERRINFO_RPC_INITIATED_DISCONNECT and a user-requested Disconnect Provider
    /// Ultimatum right behind the frame, then a close that does not wait for the
    /// frame acknowledgement.
    case endSessionLikeGnomeAfterFirstFrame
    case setErrorInfoLogoffBeforeFrame
    /// The first frame, then the CAPROGRESSIVE refinement `progressiveRefinementMessages`
    /// describes: its first pass and its upgrade pass, each in an RDPGFX message of its own.
    case sendProgressiveRefinementAfterFirstFrame
}

enum MockKRDPGraphicsCapabilitySelection {
    case fixedVersion81
    case firstAdvertised
    case firstAdvertisedDifferentFlags
    case version10

    func selectedCapability(from advertise: RDPGFXCapsAdvertisePDU?) -> RDPGFXCapabilitySet {
        switch self {
        case .fixedVersion81:
            return Self.fixedVersion81Capability
        case .firstAdvertised:
            return advertise?.capabilitySets.first ?? Self.fixedVersion81Capability
        case .firstAdvertisedDifferentFlags:
            return Self.differentFlagsCapability(
                version: advertise?.capabilitySets.first?.version
                    ?? RDPGFXCapabilityVersion.version81
            )
        case .version10:
            return Self.version10Capability
        }
    }

    private static var fixedVersion81Capability: RDPGFXCapabilitySet {
        .version81(flags: RDPGFXCapabilityFlags.defaultVersion81)
    }

    private static func differentFlagsCapability(version: UInt32) -> RDPGFXCapabilitySet {
        switch version {
        case RDPGFXCapabilityVersion.version8:
            .version8(flags: RDPGFXCapabilityFlags.thinClient)
        case RDPGFXCapabilityVersion.version81:
            .version81(flags: RDPGFXCapabilityFlags.defaultVersion8)
        default:
            .version107(flags: RDPGFXCapabilityFlags.smallCache)
        }
    }

    private static var version10Capability: RDPGFXCapabilitySet {
        var data = Data()
        data.appendLittleEndianUInt32(RDPGFXCapabilityFlags.smallCache)
        return RDPGFXCapabilitySet(version: RDPGFXCapabilityVersion.version10, data: data)
    }
}

enum MockKRDPAutoDetectBehavior {
    case singleRTT
    case bandwidthMeasure
    /// Only a connect-time Bandwidth Measure Start, which has no response
    /// ([MS-RDPBCGR] 2.2.14.1.2), then licensing.
    case noReplyRequestOnly
}

/// A stored license matching the mock's License Request.
let mockStoredClientLicense = RDPStoredClientLicense(
    version: 0x0006_0001,
    scope: "localhost",
    companyName: "Microsoft Corporation",
    productID: "A02",
    licenseInfo: Data([0x30, 0x82, 0x01, 0x02])
)

/// The license `MockKRDPLicensingBehavior.serverLicenseRequestThenNewLicense` issues.
let mockIssuedClientLicense = RDPStoredClientLicense(
    version: 0x0006_0001,
    scope: "localhost",
    companyName: "Microsoft Corporation",
    productID: "A02",
    licenseInfo: Data([0x30, 0x82, 0x01, 0x02, 0x0A])
)

enum MockKRDPLicensingBehavior {
    case validClientThenDemandActive
    case validClientThenDemandActiveWithMonitorLayout
    /// A Monitor Layout PDU before the Demand Active, as [MS-RDPBCGR] 1.3.1.1 orders them,
    /// with the monitors of the client's Client Monitor Data.
    case validClientThenMonitorLayoutThenDemandActive
    case demandActiveOnly
    case serverLicenseRequest
    case serverLicenseRequestWithStoredClientLicense
    case serverLicenseRequestX509
    /// A License Request whose key leaves the premaster secret readable, then a New License
    /// for `mockIssuedClientLicense`, sealed with the keys the client derived.
    case serverLicenseRequestThenNewLicense
    /// A License Request answering a presented license with a Licensing Error Message,
    /// ERR_INVALID_CLIENT and ST_TOTAL_ABORT ([MS-RDPBCGR] 2.2.1.12.1.3), and a request for a
    /// new one with a Demand Active.
    case serverLicenseRequestRejectingStoredClientLicense
    /// The same, ending the connection with Set Error Info ERRINFO_LICENSE_BAD_CLIENT_LICENSE
    /// in place of the Licensing Error Message.
    case serverLicenseRequestEndingOnStoredClientLicense
    case noLicenseServerError
    case disconnectInsteadOfLicensing
    /// A close with no PDU where licensing would start.
    case closeInsteadOfLicensing
}

enum MockKRDPRedirectionBehavior {
    case none
    /// Send a server redirection PDU (carrying a routing-token load-balance
    /// cookie, no target host) on the first connection only, so the client
    /// reconnects to the same server with the token attached.
    case redirectFirstConnection
    /// Windows connection brokers redirect right after licensing, in place
    /// of the Demand Active ([MS-RDPBCGR] 1.3.1.1, 3.1.5.2).
    case redirectInsteadOfDemandActive
    /// Redirect like `redirectFirstConnection`, but to TargetNetAddress
    /// 127.0.0.1, and stop listening first, so the client's reconnect is refused.
    case redirectToClosedPort
    /// Redirect like gnome-remote-desktop 50 hands a session over: a routing token, a
    /// one-time user name and password, LB_PASSWORD_IS_PK_ENCRYPTED, a redirection GUID and
    /// a target certificate. The reconnect must ask for RDSTLS, which the server selects.
    case redirectLikeGnomeHandover
}

/// A server that runs RemoteApps ([MS-RDPERP]). A program it launches opens one window, which
/// closes again, and the session ends with the user logged off; or, with
/// `redirectFirstConnection`, the window is open when the server redirects the client.
struct MockRemoteAppBehavior {
    enum Start: Equatable {
        /// With a handshake these seconds after the connection is finalized.
        case after(TimeInterval)
        case never
        /// As xrdp 0.10.1 does: its session starts half a second after the connection is
        /// finalized and then speaks on its clipboard or else its sound channel. It drops
        /// launches before that, and answers the first after it with its handshake alone.
        case onceLaunched(speaksOnClipboard: Bool)
    }

    /// Whether the Demand Active has the Remote Programs and Window List capability sets.
    var isOffered = true
    var start = Start.after(0)
    /// Whether the server shows a picture, 4 pixels wide, as soon as the connection is finalized.
    var showsPictureFirst = false
    /// The seconds after that until it tells of the user's logon.
    var logonDelay: TimeInterval?
    /// Whether a program opens a window, and paints it 8 pixels wide.
    var opensWindow = true
    /// The ExecResult of each launch in turn, the last one for those after it. Another desktop
    /// comes up after RAIL_EXEC_E_HOOK_NOT_LOADED.
    var launchCodes: [UInt16] = [0]
    /// Whether the window stays open, and the session with it.
    var staysOpen = false
    /// Whether the server closes the connection without a word right after `start`.
    var closesOnceStarted = false
}

/// The one-time credentials and GUID of each `redirectLikeGnomeHandover` hand-over,
/// counted from 1.
enum MockGnomeHandover {
    static func username(_ handover: Int) -> String {
        "kq7Zp2_Lr9xWv4T\(handover)"
    }

    static func password(_ handover: Int) -> String {
        "Q8!vR#2mK)t5wZ&\(handover)"
    }

    static func redirectionGuid(_ handover: Int) -> Data {
        utf16LENullTerminated("AAECAwQFBgcICQoLDA0OD\(handover)==")
    }
}

enum MockKRDPFinalizationBehavior: Equatable {
    case grantBeforeFontList
    case waitForFontListBeforeGrant
    case waitForClientSynchronizeBeforeServerSynchronize
    case saveSessionInfoBeforeSynchronize
    /// Server emits Control(Cooperate) before Synchronize — legal interleaving some stacks produce.
    case controlCooperateBeforeSynchronize
    case grantControlWithoutFontMap
    case deactivateAfterFontMap
    case deactivateThenReactivateAfterFontMap
    case deactivateThenUserRequestedDisconnectAfterFontMap
    case setErrorInfoDeniedThenDeactivateAfterFontMap
    case setErrorInfoLogoffThenDeactivateAfterFontMap
    case userRequestedDisconnectAfterFontMap
}

enum MockKRDPAuxiliaryDynamicChannelBehavior {
    case none
    /// Windows-style channels this client does not implement; it must reject them.
    case unsupportedChannels
    case fragmentedGraphicsCreate

    var createRequests: [(channelID: UInt32, channelName: String)] {
        switch self {
        case .none, .fragmentedGraphicsCreate:
            []
        case .unsupportedChannels:
            [
                (1, "Microsoft::Windows::RDS::Input"),
                (2, "Microsoft::Windows::RDS::CoreInput"),
                (3, "AUDIO_INPUT"),
                (8, "Microsoft::Windows::RDS::MouseCursor"),
            ]
        }
    }
}

enum MockKRDPServerError: Error {
    case missingPort
    case invalidClientPDU
    /// The NTLM proof was not made with the expected password.
    case wrongPassword
}

struct MockDisplayControlLayoutSummary: Equatable, Sendable {
    var monitorCount: UInt32
    var primaryWidth: UInt32
    var primaryHeight: UInt32
    var primaryDesktopScaleFactor: UInt32
    var primaryDeviceScaleFactor: UInt32
}

/// What the mock received from the client.
struct MockKRDPServerTranscript: Equatable, Sendable {
    var inputEvents: [RDPSlowPathInputEvent] = []
    var clipboardStaticFlags: [UInt32] = []
    var clientClipboardMessages: [RDPClipboardMessageSummary] = []
    var receivedLocalClipboardText: String?
    var audioClientMessages: [RDPAudioMessageSummary] = []
    /// The wTimeStamp of each Wave Confirm the client sent.
    var audioWaveConfirmTimestamps: [UInt16] = []
    var dynamicCreateStatuses: [UInt32: Int32] = [:]
    var deviceRedirectionClientMessages: [String] = []
    var displayControlLayouts: [MockDisplayControlLayoutSummary] = []
    /// Layouts that arrived before the mock sent its first graphics frame.
    var displayControlLayoutsBeforeGraphicsFrame = 0
    var dynamicCreateResponseStaticFlags: [UInt32] = []
    var displayControlStaticFlags: [UInt32] = []
    var audioDynamicStaticFlags: [UInt32] = []
    var credSSPMessages: [String] = []
    /// The version of each TSRequest the client sent, over every connection.
    var credSSPClientVersions: [Int] = []
    var credSSPGates: [String] = []
    var disconnectUltimatumReasons: [UInt8] = []
    var frameAcknowledgeIDs: [UInt32] = []
    /// The Client Info PDU's user data, security header included.
    var clientInfo: Data?
    /// The ClientMachineName of a Client New License Request, without its terminator.
    var licenseMachineName: String?
    /// The Client License Information PDUs received, over every connection.
    var presentedClientLicenseCount = 0
    /// The Workstation of the NTLM AUTHENTICATE_MESSAGE, as sent.
    var ntlmWorkstation: Data?
    /// The MCS Connect Initial's client data blocks, headers included, in the order sent.
    var clientDataBlocks: [Data] = []
    /// The requestedProtocols of each connection's X.224 Connection Request, in order.
    var requestedProtocols: [UInt32] = []
    /// Each RDSTLS Authentication Request PDU, as sent.
    var rdSTLSAuthenticationRequests: [Data] = []
    /// The PDUs on the rail channel, over every connection.
    var remoteAppPDUs: [Data] = []
}

private enum MockKRDPConstants {
    static let userChannelID: UInt16 = 1002
    static let ioChannelID: UInt16 = 1003
    static let dynamicChannelID: UInt16 = 1004
    static let messageChannelID: UInt16 = 1005
    static let serverUserID: UInt16 = 1006
    static let clipboardChannelID: UInt16 = 1007
    static let deviceRedirectionChannelID: UInt16 = 1008
    static let audioChannelID: UInt16 = 1009
    static let remoteAppChannelID: UInt16 = 1010
    static let shareID: UInt32 = 0x0001_03EE
    static let graphicsDynamicChannelID: UInt32 = 7
    static let displayControlDynamicChannelID: UInt32 = 17
    static let audioDynamicChannelID: UInt32 = 19
    static let remoteFileGroupDescriptorWFormatID: UInt32 = 0xC006
    static let remoteFileContentsFormatID: UInt32 = 0xC007
    static let remoteHTMLFormatID: UInt32 = 0xC0B5
    static let frameID: UInt32 = 1
    static let width: UInt16 = 64
    static let height: UInt16 = 32
}

private typealias MockMCSSendDataRequest = (initiator: UInt16, channelID: UInt16, userData: Data)

private struct MockClientShareDataPDU {
    var pduType2: UInt8
    var payload: Data
}

/// The server side of CredSSP with NTLM ([MS-CSSP] 3.1.5, [MS-NLMP] 3.2.5).
/// It checks the client's proofs with the library's NTOWFv2 and RC4.
final class MockCredSSPServer {
    private enum Stage {
        case negotiate
        case authenticate
        case credentials
        case complete
    }

    private let credentials: RDPCredentials
    /// The TSRequest version of the CHALLENGE, and of the pubKeyAuth answer.
    private let version: Int
    private let bindingVersion: Int
    /// The version of the client's first TSRequest, which every later one must carry.
    private var clientVersion: Int?
    private let transcript: Locked<MockKRDPServerTranscript>
    private let subjectPublicKey: Data
    private let channelBindingsHash: Data
    private let serverChallenge = Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF])
    private let timestamp: UInt64 = 0x01DA_0000_0000_0000
    private var stage = Stage.negotiate
    private var clientNonce = Data()
    /// The NEGOTIATE_MESSAGE and CHALLENGE_MESSAGE, which the client's MIC covers.
    private var negotiateMessage = Data()
    private var challenge = Data()
    private var negotiatedFlags: UInt32 = 0
    private var sendSigningKey = Data()
    private var receiveSigningKey = Data()
    private var sendSealingKey: RDPRC4?
    private var receiveSealingKey: RDPRC4?
    private var sendSequenceNumber: UInt32 = 0
    private var receiveSequenceNumber: UInt32 = 0

    init(
        credentials: RDPCredentials,
        version: Int = 6,
        bindingVersion: Int = 6,
        transcript: Locked<MockKRDPServerTranscript> = Locked(MockKRDPServerTranscript())
    ) throws {
        self.credentials = credentials
        self.version = version
        self.bindingVersion = bindingVersion
        self.transcript = transcript
        subjectPublicKey = try MockKRDPTLS.subjectPublicKey()
        channelBindingsHash = try MockKRDPTLS.ntlmChannelBindingsHash()
    }

    var isComplete: Bool {
        if case .complete = stage {
            return true
        }
        return false
    }

    func handle(_ data: Data) throws -> Data? {
        let request = try RDPCredSSPTSRequest.parse(data)
        transcript.withLock { $0.credSSPClientVersions.append(request.version) }
        // FreeRDP drops a client whose version changes ("CredSSP peer changed protocol version").
        if let clientVersion, request.version != clientVersion {
            throw MockKRDPServerError.invalidClientPDU
        }
        clientVersion = request.version
        switch stage {
        case .negotiate:
            record(message: "ntlm-negotiate")
            let negotiateToken = try request.negoTokens.last.map(RDPSPNEGO.mechanismToken(from:))
            guard negotiateToken?.starts(with: Self.ntlmSignature) == true else {
                throw MockKRDPServerError.invalidClientPDU
            }
            if request.negoTokens.last == negotiateToken {
                record(gate: "raw-ntlm-negotiate-token")
            }
            if request.version >= 5 {
                guard let nonce = request.clientNonce, nonce.count == 32 else {
                    throw MockKRDPServerError.invalidClientPDU
                }
                record(gate: "initial-client-nonce")
                clientNonce = nonce
            }
            negotiateMessage = Data(negotiateToken ?? Data())
            challenge = challengeMessage()
            stage = .authenticate
            return RDPCredSSPTSRequest(
                version: version,
                // Windows and FreeRDP-based servers send the raw NTLM challenge.
                negoTokens: [challenge]
            ).encoded()

        case .authenticate:
            record(message: "ntlm-authenticate")
            if let nonce = request.clientNonce {
                if nonce == clientNonce {
                    record(gate: "authenticate-client-nonce")
                }
                clientNonce = nonce
            }
            guard let authenticateToken = request.negoTokens.last else {
                throw MockKRDPServerError.invalidClientPDU
            }
            if authenticateToken.starts(with: Self.ntlmSignature) {
                record(gate: "raw-ntlm-authenticate-token")
            }
            do {
                try installKeys(from: RDPSPNEGO.mechanismToken(from: authenticateToken))
            } catch MockKRDPServerError.wrongPassword {
                // Windows answers with the NTSTATUS in errorCode, which versions 2 and 5 lack, so a
                // server answering with them just closes ([MS-CSSP] 2.2.1).
                if version == 2 || version == 5 {
                    throw MockKRDPServerError.invalidClientPDU
                }
                return RDPCredSSPTSRequest(version: version, errorCode: RDPLogonStatus.logonFailure.rawValue).encoded()
            }
            guard let clientPubKeyAuth = request.pubKeyAuth else {
                throw MockKRDPServerError.invalidClientPDU
            }
            if min(version, request.version) >= 5 {
                guard try unwrap(clientPubKeyAuth) == RDPCredSSPPublicKeyBinding.clientServerHash(
                    subjectPublicKey: subjectPublicKey,
                    nonce: clientNonce
                ) else {
                    throw MockKRDPServerError.invalidClientPDU
                }
                record(gate: "nonce-bound-pubkeyauth")
            } else {
                guard try unwrap(clientPubKeyAuth) == subjectPublicKey else {
                    throw MockKRDPServerError.invalidClientPDU
                }
                record(gate: "legacy-pubkeyauth")
            }
            stage = .credentials
            // In the binding of the lower of the two versions.
            return try RDPCredSSPTSRequest(
                version: bindingVersion,
                pubKeyAuth: wrap(min(bindingVersion, request.version) >= 5
                    ? RDPCredSSPPublicKeyBinding.serverClientHash(subjectPublicKey: subjectPublicKey, nonce: clientNonce)
                    : RDPCredSSPPublicKeyBinding.legacyServerResponse(subjectPublicKey: subjectPublicKey))
            ).encoded()

        case .credentials:
            record(message: "credentials")
            let expectedNonce = request.version >= 5 ? clientNonce : nil
            guard let authInfo = request.authInfo,
                  request.clientNonce == expectedNonce,
                  try unwrap(authInfo).isEmpty == false
            else {
                throw MockKRDPServerError.invalidClientPDU
            }
            record(gate: "credentials-client-nonce")
            stage = .complete
            return nil

        case .complete:
            throw MockKRDPServerError.invalidClientPDU
        }
    }

    private func record(message: String) {
        transcript.withLock { $0.credSSPMessages.append(message) }
    }

    private func record(gate: String) {
        transcript.withLock { $0.credSSPGates.append(gate) }
    }

    private func challengeMessage() -> Data {
        let targetName = utf16LittleEndian("MOCK")
        let targetInfo = targetInfo()
        let payloadOffset = 56
        let targetInfoOffset = payloadOffset + targetName.count

        var message = Data()
        message.append(Self.ntlmSignature)
        message.appendLittleEndianUInt32(2)
        append(fieldLength: targetName.count, offset: payloadOffset, to: &message)
        message.appendLittleEndianUInt32(Self.challengeFlags)
        message.append(serverChallenge)
        message.append(Data(repeating: 0, count: 8))
        append(fieldLength: targetInfo.count, offset: targetInfoOffset, to: &message)
        message.append(Self.version)
        message.append(targetName)
        message.append(targetInfo)
        return message
    }

    private func targetInfo() -> Data {
        var data = Data()
        data.appendLittleEndianUInt16(2)
        data.appendLittleEndianUInt16(8)
        data.append(utf16LittleEndian("MOCK"))
        data.appendLittleEndianUInt16(7)
        data.appendLittleEndianUInt16(8)
        data.appendLittleEndianUInt64(timestamp)
        data.appendLittleEndianUInt16(0)
        data.appendLittleEndianUInt16(0)
        return data
    }

    private func installKeys(from authenticate: Data) throws {
        guard authenticate.count >= 88,
              authenticate.prefix(Self.ntlmSignature.count) == Self.ntlmSignature,
              try readLittleEndianUInt32(authenticate, at: 8) == 3
        else {
            throw MockKRDPServerError.invalidClientPDU
        }

        let ntResponse = try readSecurityBuffer(authenticate, at: 20)
        guard ntResponse.count >= 16 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        let proof = Data(ntResponse.prefix(16))
        let responsePayload = Data(ntResponse.dropFirst(16))
        let ntlmV2Hash = RDPCredSSPNTLMContext.ntowfV2(
            password: credentials.password,
            username: credentials.username,
            domain: credentials.domain ?? ""
        )
        guard Self.hmacMD5(key: ntlmV2Hash, data: serverChallenge + responsePayload) == proof else {
            throw MockKRDPServerError.wrongPassword
        }
        // NTLMv2_CLIENT_CHALLENGE: the AV pairs start 28 bytes in ([MS-NLMP] 2.2.2.7).
        if Data(responsePayload.dropFirst(28)).containsNTLMChannelBindings(channelBindingsHash) {
            record(gate: "ntlm-channel-bindings")
        }
        let keyExchangeKey = Self.hmacMD5(key: ntlmV2Hash, data: proof)
        negotiatedFlags = try readLittleEndianUInt32(authenticate, at: 60)

        var exportedSessionKey = keyExchangeKey
        if negotiatedFlags & Self.negotiateKeyExchange != 0 {
            exportedSessionKey = try RDPRC4(key: keyExchangeKey).process(readSecurityBuffer(authenticate, at: 52))
        }
        // The MIC covers all three messages, this one with its MIC zeroed ([MS-NLMP] 3.2.5.1.2).
        var zeroedMIC = Data(authenticate)
        zeroedMIC.replaceSubrange(72 ..< 88, with: Data(count: 16))
        if try Self.hmacMD5(key: exportedSessionKey, data: negotiateMessage + challenge + zeroedMIC)
            == readData(authenticate, at: 72, count: 16)
        {
            record(gate: "ntlm-mic")
        }
        let workstation = try readSecurityBuffer(authenticate, at: 44)
        transcript.withLock { $0.ntlmWorkstation = workstation }
        sendSigningKey = Self.md5(exportedSessionKey + Self.serverSigningMagic)
        receiveSigningKey = Self.md5(exportedSessionKey + Self.clientSigningMagic)
        sendSealingKey = RDPRC4(key: Self.md5(exportedSessionKey + Self.serverSealingMagic))
        receiveSealingKey = RDPRC4(key: Self.md5(exportedSessionKey + Self.clientSealingMagic))
    }

    private func wrap(_ message: Data) throws -> Data {
        guard !sendSigningKey.isEmpty,
              let sendSealingKey
        else {
            throw MockKRDPServerError.invalidClientPDU
        }

        let sequenceNumber = sendSequenceNumber
        let digest = Self.hmacMD5(
            key: sendSigningKey,
            data: Self.sequenceInput(sequenceNumber: sequenceNumber, data: message)
        )
        let encryptedMessage = sendSealingKey.process(message)
        let checksum = negotiatedFlags & Self.negotiateKeyExchange != 0
            ? sendSealingKey.process(Data(digest.prefix(8)))
            : Data(digest.prefix(8))
        sendSequenceNumber &+= 1
        return Self.signature(checksum: checksum, sequenceNumber: sequenceNumber) + encryptedMessage
    }

    private func unwrap(_ message: Data) throws -> Data {
        guard !receiveSigningKey.isEmpty,
              let receiveSealingKey,
              message.count >= Self.signatureSize
        else {
            throw MockKRDPServerError.invalidClientPDU
        }

        let signature = Data(message.prefix(Self.signatureSize))
        let sequenceNumber = try readLittleEndianUInt32(signature, at: 12)
        guard sequenceNumber == receiveSequenceNumber else {
            throw MockKRDPServerError.invalidClientPDU
        }

        let encryptedMessage = Data(message.dropFirst(Self.signatureSize))
        let decryptedMessage = receiveSealingKey.process(encryptedMessage)
        let digest = Self.hmacMD5(
            key: receiveSigningKey,
            data: Self.sequenceInput(sequenceNumber: sequenceNumber, data: decryptedMessage)
        )
        let checksum = negotiatedFlags & Self.negotiateKeyExchange != 0
            ? receiveSealingKey.process(Data(digest.prefix(8)))
            : Data(digest.prefix(8))
        guard signature == Self.signature(checksum: checksum, sequenceNumber: sequenceNumber) else {
            throw MockKRDPServerError.invalidClientPDU
        }
        receiveSequenceNumber &+= 1
        return decryptedMessage
    }

    private func readSecurityBuffer(_ data: Data, at offset: Int) throws -> Data {
        var cursor = try ByteCursor(readData(data, at: offset, count: 8))
        let length = try Int(cursor.readLittleEndianUInt16())
        _ = try cursor.readLittleEndianUInt16()
        return try readData(data, at: Int(cursor.readLittleEndianUInt32()), count: length)
    }

    private func readLittleEndianUInt32(_ data: Data, at offset: Int) throws -> UInt32 {
        var cursor = try ByteCursor(readData(data, at: offset, count: 4))
        return try cursor.readLittleEndianUInt32()
    }

    private func readData(_ data: Data, at offset: Int, count: Int) throws -> Data {
        guard offset >= 0,
              count >= 0,
              offset <= data.count,
              count <= data.count - offset
        else {
            throw MockKRDPServerError.invalidClientPDU
        }
        let start = data.index(data.startIndex, offsetBy: offset)
        return data.subdata(in: start ..< data.index(start, offsetBy: count))
    }

    private func append(fieldLength: Int, offset: Int, to data: inout Data) {
        data.appendLittleEndianUInt16(UInt16(fieldLength))
        data.appendLittleEndianUInt16(UInt16(fieldLength))
        data.appendLittleEndianUInt32(UInt32(offset))
    }

    private static func sequenceInput(sequenceNumber: UInt32, data: Data) -> Data {
        var input = Data()
        input.appendLittleEndianUInt32(sequenceNumber)
        input.append(data)
        return input
    }

    private static func signature(checksum: Data, sequenceNumber: UInt32) -> Data {
        var signature = Data()
        signature.appendLittleEndianUInt32(1)
        signature.append(checksum.prefix(8))
        signature.appendLittleEndianUInt32(sequenceNumber)
        return signature
    }

    private static func md5(_ data: Data) -> Data {
        Data(Insecure.MD5.hash(data: data))
    }

    private static func hmacMD5(key: Data, data: Data) -> Data {
        Data(HMAC<Insecure.MD5>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    private static let ntlmSignature = Data("NTLMSSP\u{0}".utf8)
    private static let signatureSize = 16
    private static let version = Data([0x06, 0x01, 0xB1, 0x1D, 0x00, 0x00, 0x00, 0x0F])
    private static let clientSigningMagic = Data("session key to client-to-server signing key magic constant\u{0}".utf8)
    private static let serverSigningMagic = Data("session key to server-to-client signing key magic constant\u{0}".utf8)
    private static let clientSealingMagic = Data("session key to client-to-server sealing key magic constant\u{0}".utf8)
    private static let serverSealingMagic = Data("session key to server-to-client sealing key magic constant\u{0}".utf8)

    private static let negotiateKeyExchange: UInt32 = 0x4000_0000
    /// 56, 128, KEY_EXCH, VERSION, TARGET_INFO, EXTENDED_SESSIONSECURITY,
    /// ALWAYS_SIGN, NTLM, SEAL, SIGN, REQUEST_TARGET and UNICODE ([MS-NLMP] 2.2.2.5).
    private static let challengeFlags: UInt32 = 0xE288_8235
}

private final class MockKRDPServerHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private enum Stage {
        case x224
        case credSSP
        case rdSTLSAuthenticationRequest
        case mcsConnectInitial
        case erectDomain
        case attachUser
        case channelJoin(Int)
        case clientInfo
        case autoDetectResponse
        case bandwidthMeasureResponse
        case clientNewLicenseRequest
        case clientLicenseInformation
        case confirmActive
        case finalization(Int)
        case finalizationFontList
        case dynamicCapabilitiesResponse
        case graphicsCreateResponse(Int)
        case graphicsCapsAdvertise
        case graphicsFrameAcknowledge
        case done
    }

    private let options: MockKRDPServer.Options
    private let usualTLSContext: NIOSSLContext
    private let keyEnciphermentOnlyTLSContext: NIOSSLContext
    private let transcript: Locked<MockKRDPServerTranscript>
    private let connections: Locked<Int>
    private var connectionIndex = 0
    private var stage = Stage.x224
    private var received = ClientByteStream()
    private var hasReactivated = false
    private var isAwaitingReactivation = false
    private var didReleaseGraphicsHandshake = false
    private var didReleaseGraphicsFrame = false
    private var credSSPServer: MockCredSSPServer?
    private var credSSPMessageCount = 0
    private var remoteAppLaunchCount = 0
    private var didStartRemoteAppSession = false

    init(
        options: MockKRDPServer.Options,
        tlsContext: NIOSSLContext,
        keyEnciphermentOnlyTLSContext: NIOSSLContext,
        transcript: Locked<MockKRDPServerTranscript>,
        connections: Locked<Int>
    ) {
        self.options = options
        usualTLSContext = tlsContext
        self.keyEnciphermentOnlyTLSContext = keyEnciphermentOnlyTLSContext
        self.transcript = transcript
        self.connections = connections
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        if let bytes = buffer.readBytes(length: buffer.readableBytes) {
            received.append(bytes)
        }

        do {
            try processAvailablePackets(context: context)
        } catch {
            context.fireErrorCaught(error)
            context.close(promise: nil)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    private func processAvailablePackets(context: ChannelHandlerContext) throws {
        while true {
            if case .credSSP = stage {
                guard let message = try received.nextCredSSPMessage() else {
                    return
                }
                try handleCredSSP(message, context: context)
            } else if case .rdSTLSAuthenticationRequest = stage {
                guard let request = received.nextRDSTLSAuthenticationRequest() else {
                    return
                }
                transcript.withLock { $0.rdSTLSAuthenticationRequests.append(request) }
                write(MockKRDPFixtures.rdSTLSAuthenticationResponse(resultCode: options.rdSTLSResultCode), context: context)
                if options.rdSTLSResultCode == 0 {
                    stage = .mcsConnectInitial
                } else {
                    stage = .done
                    context.close(promise: nil)
                }
            } else {
                guard let packet = try received.nextPacket() else {
                    return
                }
                try handle(packet, context: context)
            }
        }
    }

    private func handle(_ packet: Data, context: ChannelHandlerContext) throws {
        if let ultimatum = try? MCSDisconnectProviderUltimatumPDU.parseIfPresent(fromTPKT: packet) {
            transcript.withLock { $0.disconnectUltimatumReasons.append(ultimatum.reason) }
            if options.answersDisconnectUltimatum {
                write(MockKRDPFixtures.disconnectProviderUltimatum(), context: context)
            }
            return
        }
        if let request = try? mcsSendDataRequest(fromTPKT: packet),
           request.initiator == MockKRDPConstants.userChannelID,
           try handleChannelTraffic(request, context: context)
        {
            return
        }

        switch stage {
        case .x224:
            _ = try TPKT.unwrap(packet)
            // RDP_NEG_REQ ends the Connection Request.
            var negotiationRequest = ByteCursor(packet.suffix(4))
            let requestedProtocols = try negotiationRequest.readLittleEndianUInt32()
            transcript.withLock { $0.requestedProtocols.append(requestedProtocols) }
            connectionIndex = connections.withLock { count in
                count += 1
                return count
            }
            switch options.connectionRequestAnswer {
            case .close:
                context.close(promise: nil)
            case .reset:
                resetConnection(context: context)
            case .silence:
                break
            case let .bytes(bytes):
                write(bytes, context: context)
            case nil:
                try answerConnectionRequest(context: context)
            }

        case .credSSP, .rdSTLSAuthenticationRequest:
            throw MockKRDPServerError.invalidClientPDU

        case .mcsConnectInitial:
            let clientDataBlocks = try MockKRDPFixtures.clientDataBlocks(fromConnectInitial: packet)
            transcript.withLock { $0.clientDataBlocks = clientDataBlocks }
            write(
                MockKRDPFixtures.mcsConnectResponse(
                    clipboardEnabled: clipboardEnabled,
                    audioEnabled: options.audioEnabled,
                    remoteAppEnabled: options.remoteApp != nil,
                    clientRequestedProtocols: clientRequestedProtocols
                ),
                context: context
            )
            stage = .erectDomain

        case .erectDomain:
            _ = try X224DataTPDU.unwrap(packet)
            stage = .attachUser

        case .attachUser:
            _ = try X224DataTPDU.unwrap(packet)
            write(MockKRDPFixtures.attachUserConfirm(), context: context)
            stage = .channelJoin(0)

        case let .channelJoin(index):
            _ = try X224DataTPDU.unwrap(packet)
            let joinChannelIDs = MockKRDPFixtures.joinChannelIDs(
                clipboardEnabled: clipboardEnabled,
                audioEnabled: options.audioEnabled,
                remoteAppEnabled: options.remoteApp != nil
            )
            write(MockKRDPFixtures.channelJoinConfirm(channelID: joinChannelIDs[index]), context: context)
            stage = index + 1 == joinChannelIDs.count ? .clientInfo : .channelJoin(index + 1)

        case .clientInfo:
            let request = try MockKRDPFixtures.expectSendDataRequest(packet, channelID: MockKRDPConstants.ioChannelID)
            transcript.withLock { $0.clientInfo = request.userData }
            if options.autoDetectBehavior == .noReplyRequestOnly {
                write(MockKRDPFixtures.autoDetectRequest(requestType: 0x1014), context: context)
                write(MockKRDPFixtures.licenseValidClient(), context: context)
                write(demandActive, context: context)
                stage = .confirmActive
                break
            }
            write(MockKRDPFixtures.autoDetectRequest(), context: context)
            stage = .autoDetectResponse

        case .autoDetectResponse:
            try MockKRDPFixtures.expectSendDataRequest(packet, channelID: MockKRDPConstants.messageChannelID)
            if options.autoDetectBehavior == .bandwidthMeasure {
                write(MockKRDPFixtures.autoDetectBandwidthMeasureStop(), context: context)
                stage = .bandwidthMeasureResponse
                break
            }
            try startLicensing(context: context)

        case .bandwidthMeasureResponse:
            let request = try MockKRDPFixtures.expectSendDataRequest(packet, channelID: MockKRDPConstants.messageChannelID)
            try MockKRDPFixtures.expectAutoDetectBandwidthResult(request.userData)
            try startLicensing(context: context)

        case .clientNewLicenseRequest:
            let request = try MockKRDPFixtures.expectSendDataRequest(packet, channelID: MockKRDPConstants.ioChannelID)
            let machineName = try MockKRDPFixtures.expectClientNewLicenseRequest(request.userData)
            transcript.withLock { $0.licenseMachineName = machineName }
            // A host in its licensing grace period answers with STATUS_VALID_CLIENT
            // ([MS-RDPELE] 3.1.5.3); the X.509 variant goes straight to Demand Active.
            if options.licensingBehavior == .serverLicenseRequest {
                write(MockKRDPFixtures.licenseValidClient(), context: context)
            }
            if options.licensingBehavior == .serverLicenseRequestThenNewLicense {
                write(try MockKRDPFixtures.newLicense(answering: request.userData), context: context)
            }
            write(demandActive, context: context)
            stage = .confirmActive

        case .clientLicenseInformation:
            let request = try MockKRDPFixtures.expectSendDataRequest(packet, channelID: MockKRDPConstants.ioChannelID)
            // A client that cannot present its stored license asks for a new one instead.
            if let machineName = try? MockKRDPFixtures.expectClientNewLicenseRequest(request.userData) {
                transcript.withLock { $0.licenseMachineName = machineName }
            } else {
                try MockKRDPFixtures.expectClientLicenseInformation(request.userData)
                transcript.withLock { $0.presentedClientLicenseCount += 1 }
                switch options.licensingBehavior {
                case _ where connectionIndex < options.firstConnectionRejectingStoredClientLicense:
                    break
                case .serverLicenseRequestRejectingStoredClientLicense:
                    write(MockKRDPFixtures.licenseError(code: 0x0000_0008, stateTransition: 0x0000_0001), context: context)
                    stage = .done
                    return
                case .serverLicenseRequestEndingOnStoredClientLicense:
                    write(MockKRDPFixtures.setErrorInfo(options.storedClientLicenseEndingErrorInfo), context: context)
                    context.close(promise: nil)
                    stage = .done
                    return
                default:
                    break
                }
            }
            write(demandActive, context: context)
            stage = .confirmActive

        case .confirmActive:
            let request = try MockKRDPFixtures.expectSendDataRequest(packet, channelID: MockKRDPConstants.ioChannelID)
            if options.requireBitmapCodecsCapability {
                let capabilityTypes = try MockKRDPFixtures.clientConfirmActiveCapabilityTypes(from: request.userData)
                guard capabilityTypes.contains(0x001D) else {
                    throw MockKRDPServerError.invalidClientPDU
                }
            }
            switch options.finalizationBehavior {
            case .waitForClientSynchronizeBeforeServerSynchronize:
                break
            case .saveSessionInfoBeforeSynchronize:
                write(MockKRDPFixtures.saveSessionInfo(), context: context)
                write(MockKRDPFixtures.serverSynchronize(), context: context)
                write(MockKRDPFixtures.serverControlCooperate(), context: context)
            case .controlCooperateBeforeSynchronize:
                write(MockKRDPFixtures.serverControlCooperate(), context: context)
                write(MockKRDPFixtures.serverSynchronize(), context: context)
            default:
                write(MockKRDPFixtures.serverSynchronize(), context: context)
                write(MockKRDPFixtures.serverControlCooperate(), context: context)
            }
            stage = .finalization(0)

        case let .finalization(count):
            try receiveClientFinalization(packet, count: count + 1, context: context)

        case .finalizationFontList:
            try MockKRDPFixtures.expectSendDataRequest(packet, channelID: MockKRDPConstants.ioChannelID)
            stage = isAwaitingReactivation ? .confirmActive : .dynamicCapabilitiesResponse
            isAwaitingReactivation = false

        case .dynamicCapabilitiesResponse:
            _ = try MockKRDPFixtures.staticVirtualChannelPayload(from: packet)
            let auxiliaryChannels = options.auxiliaryDynamicChannelBehavior.createRequests
            for createRequest in auxiliaryChannels {
                write(MockKRDPFixtures.dynamicCreateRequest(
                    channelID: createRequest.channelID,
                    channelName: createRequest.channelName
                ), context: context)
            }
            if options.auxiliaryDynamicChannelBehavior == .fragmentedGraphicsCreate {
                for createPacket in MockKRDPFixtures.fragmentedGraphicsCreateRequest() {
                    write(createPacket, context: context)
                }
            } else {
                if options.graphicsBehavior == .sendFastPathPointerUpdatesBeforeGraphicsChannel {
                    write(MockKRDPFixtures.fastPathPointerUpdate(updateCode: 0x5, data: Data()), context: context)
                    write(MockKRDPFixtures.fastPathPointerUpdate(updateCode: 0x9, data: MockKRDPFixtures.colorPointerData()), context: context)
                }
                write(MockKRDPFixtures.graphicsCreateRequest(), context: context)
            }
            stage = .graphicsCreateResponse(auxiliaryChannels.count + 1)

        case let .graphicsCreateResponse(remaining):
            let staticPayload = try MockKRDPFixtures.staticVirtualChannelPayload(from: packet)
            if let response = MockKRDPFixtures.dynamicCreateResponse(staticPayload) {
                transcript.withLock { $0.dynamicCreateStatuses[response.channelID] = response.status }
            }
            stage = remaining > 1 ? .graphicsCreateResponse(remaining - 1) : .graphicsCapsAdvertise

        case .graphicsCapsAdvertise:
            try answerGraphicsCapsAdvertise(packet, context: context)

        case .graphicsFrameAcknowledge:
            _ = try MockKRDPFixtures.staticVirtualChannelPayload(from: packet)
            if options.graphicsBehavior == .setErrorInfoThenCloseAfterFirstFrame {
                // ERRINFO_DISCONNECTED_BY_OTHERCONNECTION, then TCP close.
                write(MockKRDPFixtures.setErrorInfo(0x0000_0005), context: context)
            }
            if options.graphicsBehavior == .setLicensingErrorInfoThenCloseAfterFirstFrame {
                write(MockKRDPFixtures.setErrorInfo(0x0000_0105), context: context)
            }
            if [.closeAfterFirstFrame, .setErrorInfoThenCloseAfterFirstFrame, .setLicensingErrorInfoThenCloseAfterFirstFrame]
                .contains(options.graphicsBehavior)
            {
                context.close(promise: nil)
            }
            stage = .done

        case .done:
            break
        }
    }

    private var demandActive: Data {
        guard let remoteApp = options.remoteApp, remoteApp.isOffered else {
            return MockKRDPFixtures.demandActive()
        }
        if case .onceLaunched = remoteApp.start {
            return MockKRDPFixtures.demandActive(remoteAppSupportLevel: 0x03)
        }
        return MockKRDPFixtures.demandActive(remoteAppSupportLevel: 0xFF)
    }

    /// The certificate this connection serves.
    private var tlsContext: NIOSSLContext {
        options.keyEnciphermentOnlyCertificate && connectionIndex >= options.firstKeyEnciphermentOnlyConnection
            ? keyEnciphermentOnlyTLSContext
            : usualTLSContext
    }

    private func answerConnectionRequest(context: ChannelHandlerContext) throws {
        if selectsRDSTLS {
            write(MockKRDPFixtures.x224ConnectionConfirm(selectedProtocols: .rdSTLS), context: context)
            try context.channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tlsContext), position: .first)
            // Sent once the TLS handshake completes.
            write(MockKRDPFixtures.rdSTLSCapabilities(), context: context)
            stage = .rdSTLSAuthenticationRequest
            return
        }
        let selectedProtocols: RDPSecurityProtocols
        switch options.securityProtocol {
        case .tls:
            selectedProtocols = .tls
        case let .credSSP(credentials):
            selectedProtocols = .credSSP
            credSSPServer = try MockCredSSPServer(
                credentials: connectionCredentials(credentials),
                version: options.credSSPVersion,
                bindingVersion: options.credSSPBindingVersion ?? options.credSSPVersion,
                transcript: transcript
            )
        case let .credSSPWithEarlyUserAuth(credentials, _):
            selectedProtocols = .credSSPWithEarlyUserAuth
            credSSPServer = try MockCredSSPServer(
                credentials: connectionCredentials(credentials),
                version: options.credSSPVersion,
                bindingVersion: options.credSSPBindingVersion ?? options.credSSPVersion,
                transcript: transcript
            )
        case .rdSTLS:
            write(MockKRDPFixtures.x224ConnectionConfirm(selectedProtocols: .rdSTLS), context: context)
            stage = .done
            return
        case .standard:
            write(MockKRDPFixtures.x224ConnectionConfirm(selectedProtocols: []), context: context)
            stage = .done
            return
        case let .failure(code):
            write(MockKRDPFixtures.x224ConnectionFailure(code: code), context: context)
            stage = .done
            return
        }
        write(MockKRDPFixtures.x224ConnectionConfirm(selectedProtocols: selectedProtocols), context: context)
        try context.channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tlsContext), position: .first)
        stage = credSSPServer == nil ? .mcsConnectInitial : .credSSP
    }

    private func startLicensing(context: ChannelHandlerContext) throws {
        switch options.licensingBehavior {
        case .validClientThenDemandActive where options.redirectionBehavior == .redirectInsteadOfDemandActive
            && connectionIndex == 1:
            write(MockKRDPFixtures.licenseValidClient(), context: context)
            write(MockKRDPFixtures.serverRedirection(), context: context)
            stage = .done
        case .validClientThenDemandActive, .validClientThenDemandActiveWithMonitorLayout:
            write(MockKRDPFixtures.licenseValidClient(), context: context)
            write(demandActive, context: context)
            if options.licensingBehavior == .validClientThenDemandActiveWithMonitorLayout {
                write(MockKRDPFixtures.monitorLayout(), context: context)
            }
            stage = .confirmActive
        case .validClientThenMonitorLayoutThenDemandActive:
            guard let clientMonitorData = transcript.value.clientDataBlocks.first(where: {
                $0.littleEndianUInt16(at: 0) == 0xC005
            }) else {
                throw MockKRDPServerError.invalidClientPDU
            }
            write(MockKRDPFixtures.licenseValidClient(), context: context)
            write(MockKRDPFixtures.monitorLayout(echoing: clientMonitorData), context: context)
            write(demandActive, context: context)
            stage = .confirmActive
        case .demandActiveOnly:
            write(demandActive, context: context)
            stage = .confirmActive
        case .serverLicenseRequest:
            write(MockKRDPFixtures.serverLicenseRequest(), context: context)
            stage = .clientNewLicenseRequest
        case .serverLicenseRequestWithStoredClientLicense,
             .serverLicenseRequestRejectingStoredClientLicense,
             .serverLicenseRequestEndingOnStoredClientLicense:
            write(MockKRDPFixtures.serverLicenseRequest(), context: context)
            stage = .clientLicenseInformation
        case .serverLicenseRequestX509:
            write(
                MockKRDPFixtures.serverLicenseRequest(certificatePayload: try MockKRDPTLS.rdpX509CertificateChain()),
                context: context
            )
            stage = .clientNewLicenseRequest
        case .serverLicenseRequestThenNewLicense:
            write(
                MockKRDPFixtures.serverLicenseRequest(
                    certificatePayload: proprietaryServerCertificate(publicExponent: 1, modulusByte: 0xFF)
                ),
                context: context
            )
            stage = .clientNewLicenseRequest
        case .noLicenseServerError:
            write(MockKRDPFixtures.licenseError(code: 0x0000_0006, stateTransition: 0x0000_0001), context: context)
            stage = .done
        case .disconnectInsteadOfLicensing:
            write(MockKRDPFixtures.disconnectProviderUltimatum(), context: context)
            stage = .done
        case .closeInsteadOfLicensing:
            context.close(promise: nil)
            stage = .done
        }
    }

    /// The client's Synchronize, Cooperate, Request Control and Font List
    /// ([MS-RDPBCGR] 1.3.1.1); `count` is the number received so far.
    private func receiveClientFinalization(_ packet: Data, count: Int, context: ChannelHandlerContext) throws {
        let request = try MockKRDPFixtures.expectSendDataRequest(packet, channelID: MockKRDPConstants.ioChannelID)
        let behavior = options.finalizationBehavior
        let waitsForFontList = [
            .waitForFontListBeforeGrant,
            .waitForClientSynchronizeBeforeServerSynchronize,
        ].contains(behavior)
        if count == 1 {
            // The client targets the Demand Active pduSource ([MS-RDPBCGR] 3.2.5.3.13.1).
            guard try MockKRDPFixtures.clientShareDataPDU(from: request.userData)?.pduType2 == 0x1F,
                  try MockKRDPFixtures.clientSynchronizeTargetUser(from: request.userData)
                  == MockKRDPConstants.serverUserID
            else {
                throw MockKRDPServerError.invalidClientPDU
            }
            if behavior == .waitForClientSynchronizeBeforeServerSynchronize {
                write(MockKRDPFixtures.serverSynchronize(), context: context)
                write(MockKRDPFixtures.serverControlCooperate(), context: context)
            }
        }
        if count == 4, try MockKRDPFixtures.clientShareDataPDU(from: request.userData)?.pduType2 != 0x27 {
            throw MockKRDPServerError.invalidClientPDU
        }
        guard count == (waitsForFontList ? 4 : 3) else {
            stage = .finalization(count)
            return
        }
        if behavior == .grantControlWithoutFontMap {
            write(MockKRDPFixtures.controlGranted(), context: context)
            for _ in 0 ..< 7 {
                write(MockKRDPFixtures.saveSessionInfo(), context: context)
            }
            stage = .finalizationFontList
            return
        }
        sendFinalizationResponses(context: context)
        stage = waitsForFontList ? .dynamicCapabilitiesResponse : .finalizationFontList
    }

    private func answerGraphicsCapsAdvertise(_ packet: Data, context: ChannelHandlerContext) throws {
        let staticPayload = try MockKRDPFixtures.staticVirtualChannelPayload(from: packet)
        if options.redirectionBehavior == .redirectFirstConnection, connectionIndex == options.redirectedConnection {
            write(MockKRDPFixtures.serverRedirection(
                username: options.redirectionUsername,
                domain: options.redirectionDomain,
                passwordCookie: options.redirectionPasswordCookie
            ), context: context)
            stage = .done
            return
        }
        if options.redirectionBehavior == .redirectLikeGnomeHandover, connectionIndex <= options.gnomeHandoverCount {
            write(MockKRDPFixtures.gnomeHandoverRedirection(connectionIndex), context: context)
            stage = .done
            return
        }
        if options.redirectionBehavior == .redirectToClosedPort {
            // The listener shares this event loop, so it is closed before the redirect is sent.
            context.channel.parent?.close(promise: nil)
            write(MockKRDPFixtures.serverRedirection(targetNetAddress: "127.0.0.1"), context: context)
            stage = .done
            return
        }
        let advertise = try RDPDynamicVirtualChannelDataPDU.parseIfPresent(from: staticPayload).flatMap {
            try RDPGFXCapsAdvertisePDU.parseIfPresent(from: $0.payload)
        }
        let capability = options.graphicsCapabilitySelection.selectedCapability(from: advertise)
        switch options.graphicsBehavior {
        case .sendCompressedCapsConfirmFirstFrame:
            write(MockKRDPFixtures.compressedGraphicsCapsConfirmFirst(capability: capability), context: context)
        case .sendFragmentedCompressedCapsConfirmFirstFrame:
            for packet in MockKRDPFixtures.fragmentedCompressedGraphicsCapsConfirmFirst(capability: capability) {
                write(packet, context: context)
            }
        case .stallAfterFragmentedCapsConfirm:
            write(
                MockKRDPFixtures.fragmentedCompressedGraphicsCapsConfirmFirst(capability: capability)[0],
                context: context
            )
            stage = .done
            return
        default:
            write(MockKRDPFixtures.graphicsCapsConfirm(capability: capability), context: context)
        }
        if options.waitForCompatibilityTraffic {
            write(MockKRDPFixtures.displayControlCreateRequest(), context: context)
            write(MockKRDPFixtures.displayControlCaps(), context: context)
            if options.audioEnabled {
                write(MockKRDPFixtures.audioCreateRequest(), context: context)
                write(MockKRDPFixtures.audioFormats(), context: context)
                write(MockKRDPFixtures.audioTraining(), context: context)
                write(MockKRDPFixtures.audioWave2(), context: context)
            }
            maybeReleaseCompatibilityGraphicsFrame(context: context)
            return
        }
        switch options.graphicsBehavior {
        case .sendEmptyFrameThenStall:
            write(MockKRDPFixtures.graphicsEmptyFrameUpdate(), context: context)
            stage = .graphicsFrameAcknowledge
        default:
            releaseGraphicsFrame(context: context)
        }
    }

    /// Closes the connection with SO_LINGER 0, which resets it.
    private func resetConnection(context: ChannelHandlerContext) {
        let boundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        (context.channel as? SocketOptionProvider)?.setSoLinger(linger(l_onoff: 1, l_linger: 0))
            .whenComplete { _ in boundContext.value.close(promise: nil) }
    }

    private func handleCredSSP(_ message: Data, context: ChannelHandlerContext) throws {
        guard let credSSPServer else {
            throw MockKRDPServerError.invalidClientPDU
        }
        credSSPMessageCount += 1
        if credSSPMessageCount == options.credSSPClosesOnMessage {
            if options.credSSPCloseSendsNonTLSBytes,
               let tls = try? context.pipeline.syncOperations.context(handlerType: NIOSSLServerHandler.self) {
                // Written below the TLS handler, as they are.
                tls.writeAndFlush(NIOAny(context.channel.allocator.buffer(string: "not a TLS record")), promise: nil)
            }
            if options.credSSPCloseResets {
                resetConnection(context: context)
            } else {
                context.close(promise: nil)
            }
            return
        }

        if let response = try credSSPServer.handle(message) {
            write(response, context: context)
        }
        guard credSSPServer.isComplete else {
            return
        }
        if case let .credSSPWithEarlyUserAuth(_, authorizationResult) = options.securityProtocol {
            var result = Data()
            result.appendLittleEndianUInt32(authorizationResult.rawValue)
            write(result, context: context)
            stage = authorizationResult == .success ? .mcsConnectInitial : .done
        } else {
            stage = .mcsConnectInitial
        }
    }

    private var clipboardEnabled: Bool {
        options.clipboardFiles.isEmpty == false || options.remoteClipboardText != nil || options.remoteClipboardHTML != nil
            || options.emptyRemoteClipboard || options.bitmapRemoteClipboard
            || options.remoteApp?.start == .onceLaunched(speaksOnClipboard: true)
    }

    /// A reconnect after a `redirectLikeGnomeHandover` redirection.
    private var isGnomeHandoverReconnect: Bool {
        options.redirectionBehavior == .redirectLikeGnomeHandover && connectionIndex > 1
    }

    /// A reconnect that asked for RDSTLS, which the server selects.
    private var selectsRDSTLS: Bool {
        isGnomeHandoverReconnect && options.rdSTLSSupported
            && transcript.value.requestedProtocols.last.map { $0 & RDPSecurityProtocols.rdSTLS.rawValue != 0 } == true
    }

    /// What CredSSP accepts: after a `redirectLikeGnomeHandover` hand-over, the redirection's
    /// user name with the configured password, which the client sends when RDSTLS is not selected.
    private func connectionCredentials(_ credentials: RDPCredentials) -> RDPCredentials {
        guard isGnomeHandoverReconnect else {
            return credentials
        }
        return RDPCredentials(username: MockGnomeHandover.username(connectionIndex - 1), password: credentials.password)
    }

    private var clientRequestedProtocols: RDPSecurityProtocols {
        if isGnomeHandoverReconnect, let requested = transcript.value.requestedProtocols.last {
            return RDPSecurityProtocols(rawValue: requested)
        }
        return switch options.securityProtocol {
        case .credSSPWithEarlyUserAuth:
            [.tls, .credSSP, .credSSPWithEarlyUserAuth]
        default:
            [.tls, .credSSP]
        }
    }

    // MARK: Channel traffic at any stage

    /// Handles input and virtual channel traffic; returns false for anything
    /// that belongs to the connection sequence.
    private func handleChannelTraffic(_ request: MockMCSSendDataRequest, context: ChannelHandlerContext) throws -> Bool {
        switch request.channelID {
        case MockKRDPConstants.remoteAppChannelID:
            try handleRemoteApp(completeStaticChannelPDU(request), context: context)
            return true
        case MockKRDPConstants.ioChannelID:
            guard let shareData = try MockKRDPFixtures.clientShareDataPDU(from: request.userData) else {
                return false
            }
            switch shareData.pduType2 {
            case 0x1C:
                let events = try MockKRDPFixtures.inputEvents(from: shareData.payload)
                transcript.withLock { $0.inputEvents += events }
            case 0x38:
                var cursor = ByteCursor(shareData.payload)
                let frameID = try cursor.readLittleEndianUInt32()
                transcript.withLock { $0.frameAcknowledgeIDs.append(frameID) }
            default:
                return false
            }
        case MockKRDPConstants.clipboardChannelID where clipboardEnabled:
            try handleClipboard(completeStaticChannelPDU(request), context: context)
            return true
        case MockKRDPConstants.audioChannelID where options.staticAudio:
            let pdu = try RDPAudioPDU.parse(from: completeStaticChannelPDU(request).payload)
            transcript.withLock { $0.audioClientMessages.append(.summarize(pdu)) }
            if pdu.header.messageType == RDPAudioMessageType.formats {
                write(MockKRDPFixtures.staticAudioWave2(), context: context)
            }
        case MockKRDPConstants.deviceRedirectionChannelID where options.audioEnabled:
            let pdu = try RDPDeviceRedirectionPDU.parse(from: completeStaticChannelPDU(request).payload)
            transcript.withLock { $0.deviceRedirectionClientMessages.append(pdu.typeName) }
        case MockKRDPConstants.dynamicChannelID where options.audioEnabled || options.waitForCompatibilityTraffic:
            let staticPDU = try RDPStaticVirtualChannelPDU.parse(
                fromUserData: request.userData,
                maximumChunkByteCount: RDPStaticVirtualChannelPDU.maximumPayloadByteCount
            )
            guard staticPDU.isComplete, try handleDynamicChannelTraffic(staticPDU) else {
                return false
            }
        default:
            return false
        }
        maybeReleaseCompatibilityGraphicsFrame(context: context)
        return true
    }

    private func handleRemoteApp(_ staticPDU: RDPStaticVirtualChannelPDU, context: ChannelHandlerContext) throws {
        guard let remoteApp = options.remoteApp,
              staticPDU.flags & RDPStaticVirtualChannelFlags.showProtocol != 0
        else {
            throw MockKRDPServerError.invalidClientPDU
        }
        transcript.withLock { $0.remoteAppPDUs.append(staticPDU.payload) }
        guard staticPDU.payload.littleEndianUInt16(at: 0) == RDPRemoteAppOrderType.execute else {
            return
        }
        if case .onceLaunched = remoteApp.start {
            guard didStartRemoteAppSession else {
                return
            }
            write(MockKRDPFixtures.xrdpRemoteAppHandshake(), context: context)
            openRemoteAppWindow(remoteApp, context: context)
            return
        }
        let code = remoteApp.launchCodes[min(remoteAppLaunchCount, remoteApp.launchCodes.count - 1)]
        remoteAppLaunchCount += 1
        write(MockKRDPFixtures.remoteAppLaunchResult(answering: staticPDU.payload, code: code), context: context)
        if code == 1 {
            write(MockKRDPFixtures.fastPathOrders([MockKRDPFixtures.desktopOrder(0x02)]), context: context)
        }
        guard code == 0, remoteApp.opensWindow else {
            return
        }
        openRemoteAppWindow(remoteApp, context: context)
    }

    private func startRemoteApp(_ remoteApp: MockRemoteAppBehavior, context: ChannelHandlerContext) {
        if remoteApp.showsPictureFirst {
            write(MockKRDPFixtures.fastPathBitmap(width: 4), context: context)
        }
        if let logonDelay = remoteApp.logonDelay {
            writeLater(MockKRDPFixtures.saveSessionInfo(), after: logonDelay, context: context)
        }
        switch remoteApp.start {
        case .after(0):
            write(MockKRDPFixtures.remoteAppHandshake(), context: context)
        case let .after(delay):
            writeLater(MockKRDPFixtures.remoteAppHandshake(), after: delay, context: context)
        case .never:
            break
        case let .onceLaunched(speaksOnClipboard):
            let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
            context.eventLoop.scheduleTask(in: .milliseconds(500)) {
                self.didStartRemoteAppSession = true
                self.write(
                    speaksOnClipboard ? MockKRDPFixtures.clipboardMonitorReady() : MockKRDPFixtures.staticAudioFormats(),
                    context: bound.value
                )
            }
        }
        if remoteApp.closesOnceStarted {
            context.close(promise: nil)
        }
    }

    private func writeLater(_ packet: Data, after delay: TimeInterval, context: ChannelHandlerContext) {
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        context.eventLoop.scheduleTask(in: .milliseconds(Int64(delay * 1_000))) {
            self.write(packet, context: bound.value)
        }
    }

    private func openRemoteAppWindow(_ remoteApp: MockRemoteAppBehavior, context: ChannelHandlerContext) {
        write(MockKRDPFixtures.fastPathOrders([
            MockKRDPFixtures.desktopOrder(0x0A),
            MockKRDPFixtures.newWindowOrder(id: 0x0003_0024, title: "Untitled - Notepad"),
            MockKRDPFixtures.desktopOrder(0x04),
        ]), context: context)
        write(MockKRDPFixtures.fastPathBitmap(width: 8), context: context)
        if options.redirectionBehavior == .redirectFirstConnection, connectionIndex == options.redirectedConnection {
            write(MockKRDPFixtures.serverRedirection(), context: context)
            return
        }
        guard !remoteApp.staysOpen else {
            return
        }
        // The deletion captured in [MS-RDPERP] 4.1.1.2, in a slow-path update.
        write(MockKRDPFixtures.slowPathOrders([Data([0x2E, 0x0B, 0x00, 0x00, 0x00, 0x00, 0x21, 0x24, 0x00, 0x03, 0x00])]), context: context)
        write(MockKRDPFixtures.setErrorInfo(0x0000_000C), context: context)
        write(MockKRDPFixtures.disconnectProviderUltimatum(), context: context)
    }

    private func completeStaticChannelPDU(_ request: MockMCSSendDataRequest) throws -> RDPStaticVirtualChannelPDU {
        let pdu = try RDPStaticVirtualChannelPDU.parse(
            fromUserData: request.userData,
            maximumChunkByteCount: RDPStaticVirtualChannelPDU.maximumPayloadByteCount
        )
        guard pdu.isComplete else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return pdu
    }

    /// Records the audio, display control and create-response traffic that
    /// `waitForCompatibilityTraffic` waits for.
    private func handleDynamicChannelTraffic(_ staticPDU: RDPStaticVirtualChannelPDU) throws -> Bool {
        let payload = staticPDU.payload
        if options.waitForCompatibilityTraffic, MockKRDPFixtures.isDynamicCreateResponse(payload, channelIDs: [
            MockKRDPConstants.displayControlDynamicChannelID,
            MockKRDPConstants.audioDynamicChannelID,
        ]) {
            transcript.withLock { $0.dynamicCreateResponseStaticFlags.append(staticPDU.flags) }
            return true
        }
        guard let dataPDU = try RDPDynamicVirtualChannelDataPDU.parseIfPresent(from: payload) else {
            return false
        }
        switch dataPDU.channelID {
        case MockKRDPConstants.audioDynamicChannelID where options.audioEnabled:
            let audioPDU = try RDPAudioPDU.parse(from: dataPDU.payload)
            transcript.withLock {
                $0.audioDynamicStaticFlags.append(staticPDU.flags)
                $0.audioClientMessages.append(.summarize(audioPDU))
                if audioPDU.header.messageType == RDPAudioMessageType.waveConfirm, audioPDU.payload.count >= 2 {
                    $0.audioWaveConfirmTimestamps.append(audioPDU.payload.littleEndianUInt16(at: 0))
                }
            }
        case MockKRDPConstants.displayControlDynamicChannelID where options.waitForCompatibilityTraffic:
            guard let layout = try MockKRDPFixtures.displayControlLayoutSummary(from: dataPDU.payload) else {
                return false
            }
            let didReleaseGraphicsFrame = didReleaseGraphicsFrame
            transcript.withLock {
                $0.displayControlLayouts.append(layout)
                $0.displayControlStaticFlags.append(staticPDU.flags)
                if !didReleaseGraphicsFrame {
                    $0.displayControlLayoutsBeforeGraphicsFrame += 1
                }
            }
        default:
            return false
        }
        return true
    }

    private func handleClipboard(_ staticPDU: RDPStaticVirtualChannelPDU, context: ChannelHandlerContext) throws {
        let clipboardPDU = try RDPClipboardPDU.parse(from: staticPDU.payload)
        transcript.withLock {
            $0.clipboardStaticFlags.append(staticPDU.flags)
            $0.clientClipboardMessages.append(.summarize(clipboardPDU))
        }
        if let response = try RDPClipboardFormatDataResponsePDU.parseIfPresent(from: clipboardPDU),
           response.ok,
           let text = try? response.decodedUnicodeText()
        {
            transcript.withLock { $0.receivedLocalClipboardText = text }
            maybeReleaseCompatibilityGraphicsFrame(context: context)
        } else if let request = try RDPClipboardFormatDataRequestPDU.parseIfPresent(from: clipboardPDU) {
            if request.formatID == RDPClipboardFormatID.unicodeText,
               let broken = options.brokenRemoteClipboardText,
               let text = options.remoteClipboardText
            {
                for packet in MockKRDPFixtures.brokenClipboardFormatDataResponse(broken, text: text) {
                    write(packet, context: context)
                }
                return
            }
            for chunk in MockKRDPFixtures.clipboardPackets(clipboardFormatDataResponse(for: request).encoded()) {
                write(chunk, context: context)
            }
            if request.formatID == MockKRDPConstants.remoteHTMLFormatID {
                releaseGraphicsHandshake(context: context)
            }
        } else if let formatList = try RDPClipboardFormatListPDU.parseIfPresent(from: clipboardPDU) {
            // Every list is answered, an empty one too, as KRdp does: the answer to the one sent
            // on joining comes after the copy announced at connect, which crossed it.
            write(MockKRDPFixtures.clipboardFormatListResponse(), context: context)
            if formatList.formatIDs.contains(RDPClipboardFormatID.unicodeText) {
                write(MockKRDPFixtures.clipboardUnicodeTextRequest(), context: context)
            }
        } else if let request = try RDPClipboardFileContentsRequestPDU.parseIfPresent(from: clipboardPDU) {
            // A range can span many chunks.
            for packet in MockKRDPFixtures.clipboardPackets(clipboardFileContentsResponse(for: request).encoded()) {
                write(packet, context: context)
            }
            if request.flags & RDPClipboardFileContentsFlags.range != 0 {
                releaseGraphicsHandshake(context: context)
            }
        }
    }

    private func clipboardFormatDataResponse(
        for request: RDPClipboardFormatDataRequestPDU
    ) -> RDPClipboardFormatDataResponsePDU {
        if request.formatID == RDPClipboardFormatID.unicodeText,
           let remoteClipboardText = options.remoteClipboardText
        {
            return .unicodeText(remoteClipboardText)
        }
        if request.formatID == MockKRDPConstants.remoteHTMLFormatID,
           let remoteClipboardHTML = options.remoteClipboardHTML
        {
            return RDPClipboardFormatDataResponsePDU(ok: true, data: RDPClipboardHTML.encoded(remoteClipboardHTML))
        }
        guard request.formatID == MockKRDPConstants.remoteFileGroupDescriptorWFormatID else {
            return .failure()
        }
        return .fileGroupDescriptorW(
            RDPClipboardFileGroupDescriptorW(descriptors: options.clipboardFiles.map(\.descriptor))
        )
    }

    private func clipboardFileContentsResponse(
        for request: RDPClipboardFileContentsRequestPDU
    ) -> RDPClipboardFileContentsResponse {
        guard request.fileIndex >= 0,
              Int(request.fileIndex) < options.clipboardFiles.count
        else {
            return .failure(streamID: request.streamID)
        }

        let file = options.clipboardFiles[Int(request.fileIndex)]
        if request.flags & RDPClipboardFileContentsFlags.size != 0 {
            return .fileSize(streamID: request.streamID, byteCount: file.descriptor.fileSize)
        }

        guard request.flags & RDPClipboardFileContentsFlags.range != 0,
              request.position <= UInt64(file.contents.count),
              UInt64(request.requestedByteCount) <= UInt64(file.contents.count) - request.position,
              let lowerBound = Int(exactly: request.position),
              let requestedByteCount = Int(exactly: request.requestedByteCount)
        else {
            return .failure(streamID: request.streamID)
        }

        return .range(
            streamID: request.streamID,
            data: file.contents.subdata(in: lowerBound ..< (lowerBound + requestedByteCount))
        )
    }

    // MARK: Server-driven steps

    private func releaseGraphicsHandshake(context: ChannelHandlerContext) {
        guard didReleaseGraphicsHandshake == false else {
            return
        }

        didReleaseGraphicsHandshake = true
        write(MockKRDPFixtures.dynamicCapabilitiesRequest(version: options.dynamicChannelVersion), context: context)
    }

    private func sendFinalizationResponses(context: ChannelHandlerContext) {
        write(MockKRDPFixtures.controlGranted(), context: context)
        write(MockKRDPFixtures.fontMap(), context: context)
        if let remoteApp = options.remoteApp {
            startRemoteApp(remoteApp, context: context)
            return
        }
        if clipboardEnabled {
            write(MockKRDPFixtures.clipboardCapabilities(), context: context)
            write(MockKRDPFixtures.clipboardMonitorReady(), context: context)
            write(
                MockKRDPFixtures.clipboardFormatList(
                    includeFiles: options.clipboardFiles.isEmpty == false,
                    includeText: options.remoteClipboardText != nil,
                    includeHTML: options.remoteClipboardHTML != nil,
                    includeBitmap: options.bitmapRemoteClipboard
                ),
                context: context
            )
        }
        if options.audioEnabled {
            write(MockKRDPFixtures.deviceRedirectionServerAnnounce(), context: context)
            write(MockKRDPFixtures.deviceRedirectionServerCapability(), context: context)
            write(MockKRDPFixtures.deviceRedirectionUserLoggedOn(), context: context)
        }
        if options.staticAudio {
            write(MockKRDPFixtures.staticAudioFormats(), context: context)
        }
        switch options.finalizationBehavior {
        case .setErrorInfoLogoffThenDeactivateAfterFontMap:
            write(MockKRDPFixtures.setErrorInfo(0x0000_000C), context: context)
            write(MockKRDPFixtures.deactivateAll(), context: context)
            write(MockKRDPFixtures.disconnectProviderUltimatum(), context: context)
        case .setErrorInfoDeniedThenDeactivateAfterFontMap:
            write(MockKRDPFixtures.setErrorInfo(0x0000_0007), context: context)
            write(MockKRDPFixtures.deactivateAll(), context: context)
        case .userRequestedDisconnectAfterFontMap:
            write(MockKRDPFixtures.disconnectProviderUltimatum(), context: context)
        case .deactivateThenUserRequestedDisconnectAfterFontMap:
            write(MockKRDPFixtures.deactivateAll(), context: context)
            write(MockKRDPFixtures.disconnectProviderUltimatum(), context: context)
        case .deactivateAfterFontMap:
            write(MockKRDPFixtures.deactivateAll(), context: context)
        case .deactivateThenReactivateAfterFontMap where !hasReactivated:
            // Deactivation-reactivation ([MS-RDPBCGR] 1.3.1.3): the client
            // answers the new Demand Active and finalizes again.
            hasReactivated = true
            isAwaitingReactivation = true
            write(MockKRDPFixtures.deactivateAll(), context: context)
            write(demandActive, context: context)
        default:
            if options.remoteClipboardHTML == nil,
               options.clipboardFiles.isEmpty || options.remoteClipboardText != nil || options.waitForCompatibilityTraffic
            {
                releaseGraphicsHandshake(context: context)
            }
        }
    }

    private func maybeReleaseCompatibilityGraphicsFrame(context: ChannelHandlerContext) {
        guard options.waitForCompatibilityTraffic else {
            return
        }

        let transcript = transcript.value
        let audioMessages = transcript.audioClientMessages.map(\.typeName)
        guard transcript.inputEvents.isEmpty == false,
              transcript.clientClipboardMessages.map(\.typeName).contains("clipboard-format-data-response"),
              transcript.receivedLocalClipboardText != nil,
              transcript.deviceRedirectionClientMessages.contains("rdpdr-client-id-confirm"),
              transcript.deviceRedirectionClientMessages.contains("rdpdr-client-name"),
              transcript.deviceRedirectionClientMessages.contains("rdpdr-client-capability"),
              transcript.deviceRedirectionClientMessages.contains("rdpdr-device-list-announce"),
              ["audio-formats", "audio-quality-mode", "audio-training", "audio-wave-confirm"]
              .allSatisfy(audioMessages.contains)
        else {
            return
        }

        releaseGraphicsFrame(context: context)
    }

    private func releaseGraphicsFrame(context: ChannelHandlerContext) {
        guard didReleaseGraphicsFrame == false else {
            return
        }

        didReleaseGraphicsFrame = true
        for packet in MockKRDPFixtures.graphicsFrameUpdatePackets(behavior: options.graphicsBehavior) {
            write(packet, context: context)
        }
        stage = .graphicsFrameAcknowledge
        if options.graphicsBehavior == .endSessionLikeGnomeAfterFirstFrame {
            write(MockKRDPFixtures.setErrorInfo(0x0000_0001), context: context)
            write(MockKRDPFixtures.disconnectProviderUltimatum(), context: context)
            context.close(promise: nil)
        }
    }

    private func write(_ packet: Data, context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: packet.count)
        buffer.writeBytes(packet)
        context.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
    }
}

extension MockKRDPServerHandler: @unchecked Sendable {}

private enum MockKRDPFixtures {
    static func joinChannelIDs(
        clipboardEnabled: Bool,
        audioEnabled: Bool = false,
        remoteAppEnabled: Bool = false
    ) -> [UInt16] {
        var channelIDs = [
            MockKRDPConstants.userChannelID,
            MockKRDPConstants.ioChannelID,
            MockKRDPConstants.dynamicChannelID,
        ]
        if clipboardEnabled {
            channelIDs.append(MockKRDPConstants.clipboardChannelID)
        }
        if audioEnabled {
            channelIDs.append(MockKRDPConstants.deviceRedirectionChannelID)
        }
        if audioEnabled || remoteAppEnabled {
            channelIDs.append(MockKRDPConstants.audioChannelID)
        }
        if remoteAppEnabled {
            channelIDs.append(MockKRDPConstants.remoteAppChannelID)
        }
        channelIDs.append(MockKRDPConstants.messageChannelID)
        return channelIDs
    }

    static func x224ConnectionConfirm(selectedProtocols: RDPSecurityProtocols = .tls) -> Data {
        var negotiationResponse = Data([
            0x02, 0x0B, 0x08, 0x00,
        ])
        negotiationResponse.appendLittleEndianUInt32(selectedProtocols.rawValue)
        return Data([
            0x03, 0x00, 0x00, 0x13,
            0x0E, 0xD0, 0x00, 0x00,
            0x00, 0x00, 0x00,
        ]) + negotiationResponse
    }

    static func x224ConnectionFailure(code: UInt32) -> Data {
        var negotiationFailure = Data([
            0x03, 0x00, 0x08, 0x00,
        ])
        negotiationFailure.appendLittleEndianUInt32(code)
        return Data([
            0x03, 0x00, 0x00, 0x13,
            0x0E, 0xD0, 0x00, 0x00,
            0x00, 0x00, 0x00,
        ]) + negotiationFailure
    }

    static func mcsConnectResponse(
        clipboardEnabled: Bool = false,
        audioEnabled: Bool = false,
        remoteAppEnabled: Bool = false,
        clientRequestedProtocols: RDPSecurityProtocols = [.tls, .credSSP]
    ) -> Data {
        let domainParameters = Data([
            0x30, 0x1A,
            0x02, 0x01, 0x22,
            0x02, 0x01, 0x03,
            0x02, 0x01, 0x00,
            0x02, 0x01, 0x01,
            0x02, 0x01, 0x00,
            0x02, 0x01, 0x01,
            0x02, 0x03, 0x00, 0xFF, 0xF8,
            0x02, 0x01, 0x02,
        ])
        var channelIDs = [MockKRDPConstants.dynamicChannelID]
        if clipboardEnabled {
            channelIDs.append(MockKRDPConstants.clipboardChannelID)
        }
        if audioEnabled {
            channelIDs.append(MockKRDPConstants.deviceRedirectionChannelID)
        }
        if audioEnabled || remoteAppEnabled {
            channelIDs.append(MockKRDPConstants.audioChannelID)
        }
        if remoteAppEnabled {
            channelIDs.append(MockKRDPConstants.remoteAppChannelID)
        }

        var serverNetworkData = Data()
        let serverNetworkDataLength = 8
            + channelIDs.count * 2
            + (channelIDs.count.isMultiple(of: 2) ? 0 : 2)
        serverNetworkData.append(contentsOf: [0x03, 0x0C])
        serverNetworkData.appendLittleEndianUInt16(UInt16(serverNetworkDataLength))
        serverNetworkData.appendLittleEndianUInt16(MockKRDPConstants.ioChannelID)
        serverNetworkData.appendLittleEndianUInt16(UInt16(channelIDs.count))
        for channelID in channelIDs {
            serverNetworkData.appendLittleEndianUInt16(channelID)
        }
        if channelIDs.count.isMultiple(of: 2) == false {
            serverNetworkData.appendLittleEndianUInt16(0)
        }
        let serverMessageChannelData = Data([
            0x04, 0x0C, 0x06, 0x00,
            0xED, 0x03,
        ])
        var serverCoreData = Data([
            0x01, 0x0C,
            0x0C,
            0x00,
            0x05, 0x00, 0x08, 0x00,
        ])
        serverCoreData.appendLittleEndianUInt32(clientRequestedProtocols.rawValue)
        let serverSecurityData = Data([
            0x02, 0x0C, 0x0C, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
        ])
        let serverBlocks = serverCoreData + serverNetworkData + serverSecurityData + serverMessageChannelData
        let gccConnectData = Data([
            0x00, 0x05,
            0x00, 0x14, 0x7C, 0x00, 0x01,
            0x2A,
            0x14, 0x76, 0x0A, 0x01, 0x01, 0x00, 0x01, 0xC0, 0x00,
            0x4D, 0x63, 0x44, 0x6E,
            UInt8(serverBlocks.count),
        ]) + serverBlocks

        var mcsFields = Data()
        mcsFields.append(contentsOf: [0x0A, 0x01, 0x00])
        mcsFields.append(contentsOf: [0x02, 0x01, 0x00])
        mcsFields.append(domainParameters)
        mcsFields.append(berOctetString(gccConnectData))

        var mcs = Data()
        mcs.append(contentsOf: [0x7F, 0x66])
        mcs.append(berLength(mcsFields.count))
        mcs.append(mcsFields)

        return TPKT.wrap(Data([0x02, 0xF0, 0x80]) + mcs)
    }

    static func attachUserConfirm() -> Data {
        var data = Data([0x2E, 0x00])
        data.appendBigEndianUInt16(MockKRDPConstants.userChannelID - 1001)
        return X224DataTPDU.wrap(data)
    }

    static func channelJoinConfirm(channelID: UInt16) -> Data {
        var data = Data([0x3E, 0x00])
        data.appendBigEndianUInt16(MockKRDPConstants.userChannelID - 1001)
        data.appendBigEndianUInt16(channelID)
        data.appendBigEndianUInt16(channelID)
        return X224DataTPDU.wrap(data)
    }

    static func autoDetectRequest(requestType: UInt16 = 0x1001) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x1000)
        payload.appendLittleEndianUInt16(0)
        payload.appendUInt8(0x06)
        payload.appendUInt8(0x00)
        payload.appendLittleEndianUInt16(1)
        payload.appendLittleEndianUInt16(requestType)
        return mcsSendDataIndication(
            channelID: MockKRDPConstants.messageChannelID,
            userData: payload
        )
    }

    static func autoDetectBandwidthMeasureStop() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x1000)
        payload.appendLittleEndianUInt16(0)
        payload.appendUInt8(0x08)
        payload.appendUInt8(0x00)
        payload.appendLittleEndianUInt16(1)
        payload.appendLittleEndianUInt16(0x002B)
        payload.appendLittleEndianUInt16(16)
        payload.append(Data(repeating: 0xA5, count: 16))
        return mcsSendDataIndication(
            channelID: MockKRDPConstants.messageChannelID,
            userData: payload
        )
    }

    static func expectAutoDetectBandwidthResult(_ userData: Data) throws {
        var cursor = ByteCursor(userData)
        guard try cursor.readLittleEndianUInt16() == 0x2000,
              try cursor.readLittleEndianUInt16() == 0,
              try cursor.readUInt8() == 0x0E,
              try cursor.readUInt8() == 0x01,
              try cursor.readLittleEndianUInt16() == 1,
              try cursor.readLittleEndianUInt16() == 0x0003,
              try cursor.readLittleEndianUInt32() > 0,
              try cursor.readLittleEndianUInt32() == 24,
              cursor.remaining == 0
        else {
            throw MockKRDPServerError.invalidClientPDU
        }
    }

    /// A redirection to `targetNetAddress`, or without one, to the same server
    /// with a routing token.
    static func serverRedirection(
        targetNetAddress: String? = nil,
        username: String? = nil,
        domain: String? = nil,
        passwordCookie: Data? = nil
    ) -> Data {
        var flags = RDPServerRedirectionPDU.Flags.loadBalanceInfo
        var field = Data("Cookie: msts=load-balanced\r\n".utf8)
        if let targetNetAddress {
            flags = .targetNetAddress
            field = utf16LENullTerminated(targetNetAddress)
        }
        var fields = Data()
        fields.appendLittleEndianUInt32(UInt32(field.count))
        fields.append(field)
        for (flag, optionalField) in [
            (RDPServerRedirectionPDU.Flags.username, username.map(utf16LENullTerminated)),
            (.domain, domain.map(utf16LENullTerminated)),
            (.password, passwordCookie),
        ] {
            guard let optionalField else {
                continue
            }
            flags.insert(flag)
            fields.appendLittleEndianUInt32(UInt32(optionalField.count))
            fields.append(optionalField)
        }

        let redirectionLength = UInt16(12 + fields.count)
        let totalLength = UInt16(8 + Int(redirectionLength))
        var payload = Data()
        payload.appendLittleEndianUInt16(totalLength)
        payload.appendLittleEndianUInt16(0x000A)
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt16(0x0400)
        payload.appendLittleEndianUInt16(redirectionLength)
        payload.appendLittleEndianUInt32(4)
        payload.appendLittleEndianUInt32(flags.rawValue)
        payload.append(fields)
        return mcsSendDataIndication(
            channelID: MockKRDPConstants.ioChannelID,
            userData: payload
        )
    }

    /// A redirection laid out as gnome-remote-desktop 50's
    /// grd_session_rdp_send_server_redirection: the password flagged PK-encrypted but
    /// sent as plain null-terminated UTF-16, and a GUID and certificate after it.
    static func gnomeHandoverRedirection(_ handover: Int) -> Data {
        let flags: RDPServerRedirectionPDU.Flags = [
            .loadBalanceInfo, .username, .password, .passwordIsPKEncrypted, .redirectionGuid, .targetCertificate,
        ]
        var fields = Data()
        for field in [
            Data("Cookie: msts=2830625411\r\n".utf8),
            utf16LENullTerminated(MockGnomeHandover.username(handover)),
            utf16LENullTerminated(MockGnomeHandover.password(handover)),
            MockGnomeHandover.redirectionGuid(handover),
            Data([0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
        ] {
            fields.appendLittleEndianUInt32(UInt32(field.count))
            fields.append(field)
        }
        let redirectionLength = UInt16(12 + fields.count)
        var payload = Data()
        payload.appendLittleEndianUInt16(UInt16(8 + Int(redirectionLength)))
        payload.appendLittleEndianUInt16(0x001A)
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt16(0x0400)
        payload.appendLittleEndianUInt16(redirectionLength)
        payload.appendLittleEndianUInt32(0)
        payload.appendLittleEndianUInt32(flags.rawValue)
        payload.append(fields)
        return mcsSendDataIndication(channelID: MockKRDPConstants.ioChannelID, userData: payload)
    }

    /// An RDSTLS Capabilities PDU offering versions 1 and 2, as FreeRDP 3.32's server
    /// sends it (rdstls_new, rdstls_write_capabilities).
    static func rdSTLSCapabilities() -> Data {
        Data([0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x03, 0x00])
    }

    static func rdSTLSAuthenticationResponse(resultCode: UInt32) -> Data {
        var data = Data([0x01, 0x00, 0x04, 0x00, 0x01, 0x00])
        data.appendLittleEndianUInt32(resultCode)
        return data
    }

    static func licenseValidClient() -> Data {
        licenseError(code: 0x0000_0007, stateTransition: 0x0000_0002)
    }

    static func licenseError(code: UInt32, stateTransition: UInt32) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x0080)
        payload.appendLittleEndianUInt16(0)
        payload.appendUInt8(0xFF)
        payload.appendUInt8(0x03)
        payload.appendLittleEndianUInt16(16)
        payload.appendLittleEndianUInt32(code)
        payload.appendLittleEndianUInt32(stateTransition)
        payload.appendLittleEndianUInt16(0x0004)
        payload.appendLittleEndianUInt16(0)
        return mcsSendDataIndication(
            channelID: MockKRDPConstants.ioChannelID,
            userData: payload
        )
    }

    /// A New License for `issuedClientLicense` answering a Client New License Request whose
    /// premaster secret the exponent-1 key left readable, sealed with the keys it derives
    /// ([MS-RDPELE] 2.2.2.7, 5.1.3).
    static func newLicense(answering userData: Data) throws -> Data {
        var cursor = ByteCursor(userData)
        _ = try cursor.readData(count: 4 + 4 + 4 + 4)
        let clientRandom = try cursor.readData(count: 32)
        let premasterSecret = try Data(cursor.readLicenseBlob().data.prefix(48))
        let keys = try RDPLicenseKeys.derive(
            clientRandom: clientRandom,
            serverRandom: Data((0 ..< 32).map(UInt8.init)),
            premasterSecret: premasterSecret
        )
        let license = mockIssuedClientLicense
        var licenseInfo = Data()
        licenseInfo.appendLittleEndianUInt32(license.version)
        let scope = Data((license.scope + "\u{0}").utf8)
        let companyName = utf16LENullTerminated(license.companyName)
        let productID = utf16LENullTerminated(license.productID)
        for field in [scope, companyName, productID, license.licenseInfo] {
            licenseInfo.appendLittleEndianUInt32(UInt32(field.count))
            licenseInfo.append(field)
        }

        var body = Data()
        body.appendLicenseBlob(type: 0x0009, payload: keys.encrypt(licenseInfo))
        body.append(keys.mac(licenseInfo))
        var payload = Data()
        payload.appendLittleEndianUInt16(0x0080)
        payload.appendLittleEndianUInt16(0)
        payload.appendUInt8(0x03)
        payload.appendUInt8(0x03)
        payload.appendLittleEndianUInt16(UInt16(body.count + 4))
        payload.append(body)
        return mcsSendDataIndication(channelID: MockKRDPConstants.ioChannelID, userData: payload)
    }

    static func serverLicenseRequest(certificatePayload: Data = proprietaryServerCertificate()) -> Data {
        var productInfo = Data()
        productInfo.appendLittleEndianUInt32(0x0006_0001)
        productInfo.appendLicenseUnicodeString("Microsoft Corporation")
        productInfo.appendLicenseUnicodeString("A02")

        var keyExchangeAlgorithms = Data()
        keyExchangeAlgorithms.appendLittleEndianUInt32(0x0000_0001)

        var body = Data((0 ..< 32).map(UInt8.init))
        body.append(productInfo)
        body.appendLicenseBlob(type: 0x000D, payload: keyExchangeAlgorithms)
        body.appendLicenseBlob(type: 0x0003, payload: certificatePayload)
        body.appendLittleEndianUInt32(1)
        body.appendLicenseBlob(type: 0x000E, payload: Data("localhost\u{0}".utf8))

        var payload = Data()
        payload.appendLittleEndianUInt16(0x0080)
        payload.appendLittleEndianUInt16(0)
        payload.appendUInt8(0x01)
        payload.appendUInt8(0x03)
        payload.appendLittleEndianUInt16(UInt16(body.count + 4))
        payload.append(body)
        return mcsSendDataIndication(
            channelID: MockKRDPConstants.ioChannelID,
            userData: payload
        )
    }

    /// Returns the ClientMachineName.
    static func expectClientNewLicenseRequest(_ userData: Data) throws -> String {
        var cursor = ByteCursor(userData)
        guard try cursor.readLittleEndianUInt16() == 0x0080,
              try cursor.readLittleEndianUInt16() == 0,
              try cursor.readUInt8() == 0x13,
              try cursor.readUInt8() == 0x03 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        let messageSize = try Int(cursor.readLittleEndianUInt16())
        guard messageSize == cursor.remaining + 4,
              try cursor.readLittleEndianUInt32() == 0x0000_0001,
              try cursor.readLittleEndianUInt32() == 0x0401_0000,
              (try cursor.readData(count: 32)).count == 32 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        let encryptedPremaster = try cursor.readLicenseBlob()
        let username = try cursor.readLicenseBlob()
        let machineName = try cursor.readLicenseBlob()
        guard encryptedPremaster.type == 0x0002,
              encryptedPremaster.data.count > 8,
              username.type == 0x000F,
              username.data.last == 0,
              machineName.type == 0x0010,
              machineName.data.last == 0,
              cursor.remaining == 0 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return String(decoding: machineName.data.dropLast(), as: UTF8.self)
    }

    static func expectClientLicenseInformation(_ userData: Data) throws {
        var cursor = ByteCursor(userData)
        guard try cursor.readLittleEndianUInt16() == 0x0080,
              try cursor.readLittleEndianUInt16() == 0,
              try cursor.readUInt8() == 0x12,
              try cursor.readUInt8() == 0x03 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        let messageSize = try Int(cursor.readLittleEndianUInt16())
        guard messageSize == cursor.remaining + 4,
              try cursor.readLittleEndianUInt32() == 0x0000_0001,
              try cursor.readLittleEndianUInt32() == 0x0401_0000,
              (try cursor.readData(count: 32)).count == 32 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        let encryptedPremaster = try cursor.readLicenseBlob()
        let licenseInfo = try cursor.readLicenseBlob()
        let encryptedHardwareID = try cursor.readLicenseBlob()
        let mac = try cursor.readData(count: 16)
        guard encryptedPremaster.type == 0x0002,
              encryptedPremaster.data.count > 8,
              licenseInfo.type == 0x0001,
              licenseInfo.data == Data([0x30, 0x82, 0x01, 0x02]),
              encryptedHardwareID.type == 0x0001,
              !encryptedHardwareID.data.isEmpty,
              mac.count == 16,
              cursor.remaining == 0 else {
            throw MockKRDPServerError.invalidClientPDU
        }
    }

    static func demandActive(remoteAppSupportLevel: UInt8? = nil) -> Data {
        let sourceDescriptor = Data("RDPKitMock".utf8)
        var capabilities = Data()
        capabilities.appendLittleEndianUInt16(remoteAppSupportLevel == nil ? 3 : 5)
        capabilities.appendLittleEndianUInt16(0)
        capabilities.appendLittleEndianUInt16(0x0001)
        capabilities.appendLittleEndianUInt16(4)
        capabilities.append(inputCapabilitySet())
        // Frame Acknowledge, so the client acknowledges surface frame markers.
        capabilities.appendLittleEndianUInt16(0x001E)
        capabilities.appendLittleEndianUInt16(8)
        capabilities.appendLittleEndianUInt32(2)
        if let remoteAppSupportLevel {
            capabilities.append(Data([0x17, 0x00, 0x08, 0x00, remoteAppSupportLevel, 0x00, 0x00, 0x00]))
            capabilities.append(Data([0x18, 0x00, 0x0B, 0x00, 0x02, 0x00, 0x00, 0x00, 0x03, 0x0C, 0x00]))
        }

        var data = Data()
        data.appendLittleEndianUInt16(UInt16(18 + sourceDescriptor.count + capabilities.count))
        data.appendLittleEndianUInt16(0x0011)
        data.appendLittleEndianUInt16(MockKRDPConstants.serverUserID)
        data.appendLittleEndianUInt32(MockKRDPConstants.shareID)
        data.appendLittleEndianUInt16(UInt16(sourceDescriptor.count))
        data.appendLittleEndianUInt16(UInt16(capabilities.count))
        data.append(sourceDescriptor)
        data.append(capabilities)
        data.appendLittleEndianUInt32(0)
        return mcsSendDataIndication(
            channelID: MockKRDPConstants.ioChannelID,
            userData: data
        )
    }

    private static func inputCapabilitySet() -> Data {
        var data = Data()
        data.appendLittleEndianUInt16(0x000D)
        data.appendLittleEndianUInt16(88)
        data.appendLittleEndianUInt16(0x0115)
        data.appendLittleEndianUInt16(0)
        data.append(Data(repeating: 0, count: 80))
        return data
    }

    /// HandshakeEx with TS_RAIL_ORDER_HANDSHAKEEX_FLAGS_HIDEF.
    static func remoteAppHandshake() -> Data {
        staticVirtualChannelPacket(
            Data([0x13, 0x00, 0x0C, 0x00, 0x7C, 0x4F, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]),
            channelID: MockKRDPConstants.remoteAppChannelID
        )
    }

    /// xrdp 0.10.1's, whose orderLength leaves out the header.
    static func xrdpRemoteAppHandshake() -> Data {
        staticVirtualChannelPacket(
            Data([0x05, 0x00, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00]),
            channelID: MockKRDPConstants.remoteAppChannelID
        )
    }

    /// The Server Audio Formats and Version PDU on the rdpsnd channel.
    static func staticAudioFormats() -> Data {
        staticVirtualChannelPacket(
            RDPAudioFormatsPDU(flags: 0, version: 8, formats: [.pcmStereo48k16Bit]).encoded(),
            channelID: MockKRDPConstants.audioChannelID
        )
    }

    /// A fast-path Bitmap Update ([MS-RDPBCGR] 2.2.9.1.2.1.2) of one uncompressed 32 bpp row.
    static func fastPathBitmap(width: UInt16) -> Data {
        var data = Data()
        for field in [0x0001, 1, 0, 0, width - 1, 0, width, 1, 32, 0, width * 4] {
            data.appendLittleEndianUInt16(field)
        }
        data.append(Data(repeating: 0xFF, count: Int(width) * 4))
        return fastPathPointerUpdate(updateCode: 0x1, data: data)
    }

    /// The Server Execute Result PDU for a Client Execute PDU, whose program it repeats.
    static func remoteAppLaunchResult(answering execute: Data, code: UInt16) -> Data {
        let programByteCount = execute.littleEndianUInt16(at: 6)
        var body = Data()
        body.appendLittleEndianUInt16(execute.littleEndianUInt16(at: 4))
        body.appendLittleEndianUInt16(code)
        body.appendLittleEndianUInt32(code == 0 ? 0 : 5)
        body.appendLittleEndianUInt16(0)
        body.appendLittleEndianUInt16(programByteCount)
        body.append(execute.dropFirst(12).prefix(Int(programByteCount)))
        return staticVirtualChannelPacket(
            RDPRemoteAppClientPDU.encoded(RDPRemoteAppOrderType.executeResult, body),
            channelID: MockKRDPConstants.remoteAppChannelID
        )
    }

    /// An Actively Monitored Desktop order ([MS-RDPERP] 2.2.1.3.3.2.1) with these flags.
    static func desktopOrder(_ flags: UInt8) -> Data {
        Data([0x2E, 0x07, 0x00, flags, 0x00, 0x00, 0x04])
    }

    /// A New Window order ([MS-RDPERP] 2.2.1.3.1.2.1) with a ShowState, a title and a size of 8x8.
    static func newWindowOrder(id: UInt32, title: String) -> Data {
        let title = utf16LittleEndian(title)
        var data = Data([0x2E])
        data.appendLittleEndianUInt16(UInt16(22 + title.count))
        data.appendLittleEndianUInt32(0x1100_0414)
        data.appendLittleEndianUInt32(id)
        data.appendUInt8(0x05)
        data.appendLittleEndianUInt16(UInt16(title.count))
        data += title
        data.appendLittleEndianUInt32(8)
        data.appendLittleEndianUInt32(8)
        return data
    }

    /// A fast-path Orders update ([MS-RDPEGDI] 2.2.2.2).
    static func fastPathOrders(_ orders: [Data]) -> Data {
        var data = Data()
        data.appendLittleEndianUInt16(UInt16(orders.count))
        orders.forEach { data.append($0) }
        return fastPathPointerUpdate(updateCode: 0x0, data: data)
    }

    /// A slow-path Orders update ([MS-RDPEGDI] 2.2.2.1).
    static func slowPathOrders(_ orders: [Data]) -> Data {
        var data = Data()
        for field in [0, 0xABAB, UInt16(orders.count), 0xCDCD] {
            data.appendLittleEndianUInt16(field)
        }
        orders.forEach { data.append($0) }
        return shareDataPacket(pduType2: 0x02, payload: data)
    }

    static func serverSynchronize() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x0001)
        payload.appendLittleEndianUInt16(MockKRDPConstants.serverUserID)
        return shareDataPacket(pduType2: 0x1F, payload: payload)
    }

    static func monitorLayout() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt32(1)
        payload.appendLittleEndianUInt32(0)
        payload.appendLittleEndianUInt32(0)
        payload.appendLittleEndianUInt32(1279)
        payload.appendLittleEndianUInt32(719)
        payload.appendLittleEndianUInt32(0x0000_0001)
        return shareDataPacket(pduType2: 0x37, payload: payload, pduSource: 0)
    }

    /// A Monitor Layout PDU with the monitors of a CS_MONITOR block, whose monitorCount and
    /// monitorDefArray follow its header and flags ([MS-RDPBCGR] 2.2.1.3.6, 2.2.12.1).
    static func monitorLayout(echoing clientMonitorData: Data) -> Data {
        shareDataPacket(pduType2: 0x37, payload: Data(clientMonitorData.dropFirst(8)), pduSource: 0)
    }

    /// The client data blocks of an MCS Connect Initial, headers included ([MS-RDPBCGR] 2.2.1.3).
    static func clientDataBlocks(fromConnectInitial packet: Data) throws -> [Data] {
        let payload = try X224DataTPDU.unwrap(packet)
        guard let key = payload.range(of: Data("Duca".utf8)) else {
            throw MockKRDPServerError.invalidClientPDU
        }
        var cursor = ByteCursor(payload[key.upperBound...])
        let userDataLength = try cursor.readPERLength()
        var userData = try ByteCursor(cursor.readData(count: userDataLength))
        var blocks: [Data] = []
        while userData.remaining > 0 {
            let type = try userData.readLittleEndianUInt16()
            let length = try userData.readLittleEndianUInt16()
            guard length >= 4 else {
                throw MockKRDPServerError.invalidClientPDU
            }
            var block = Data()
            block.appendLittleEndianUInt16(type)
            block.appendLittleEndianUInt16(length)
            try block.append(userData.readData(count: Int(length) - 4))
            blocks.append(block)
        }
        return blocks
    }

    static func saveSessionInfo() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt32(0x0000_0002)
        payload.append(Data(repeating: 0, count: 576))
        return shareDataPacket(pduType2: 0x26, payload: payload)
    }

    /// grantId is the client's user channel and controlId the server channel
    /// ([MS-RDPBCGR] 2.2.1.21), as KRdp and gnome-remote-desktop send them.
    static func controlGranted() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x0002)
        payload.appendLittleEndianUInt16(MockKRDPConstants.userChannelID)
        payload.appendLittleEndianUInt32(UInt32(RDPServerChannelID.fixed))
        return shareDataPacket(pduType2: 0x14, payload: payload)
    }

    static func serverControlCooperate() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x0004)
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt32(0)
        return shareDataPacket(pduType2: 0x14, payload: payload)
    }

    static func fontMap() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt16(0x0003)
        payload.appendLittleEndianUInt16(0x0004)
        return shareDataPacket(pduType2: 0x28, payload: payload)
    }

    static func setErrorInfo(_ errorInfo: UInt32) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt32(errorInfo)
        return shareDataPacket(pduType2: 0x2F, payload: payload, pduSource: 0)
    }

    /// One fast-path Surface Commands update ([MS-RDPBCGR] 2.2.9.1.2.1.10) holding a Begin
    /// and End frame marker for each ID, with no surface bits between them.
    static func fastPathFrameMarkers(frameIDs: [UInt32]) -> Data {
        var commands = Data()
        for frameID in frameIDs {
            for frameAction: UInt16 in [0, 1] {
                commands.appendLittleEndianUInt16(0x0004)
                commands.appendLittleEndianUInt16(frameAction)
                commands.appendLittleEndianUInt32(frameID)
            }
        }
        var update = Data([0x04])
        update.appendLittleEndianUInt16(UInt16(commands.count))
        update.append(commands)
        // FASTPATH_OUTPUT_ACTION_FASTPATH, then the two-byte length form.
        let length = 3 + update.count
        return Data([0x00, 0x80 | UInt8(length >> 8), UInt8(length & 0xFF)]) + update
    }

    static func pointerColorUpdate() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x0006)
        payload.appendLittleEndianUInt16(0)
        payload.append(colorPointerData())
        return shareDataPacket(pduType2: 0x1B, payload: payload)
    }

    /// TS_COLORPOINTERATTRIBUTE for a 1x1 pointer in cache slot 2 ([MS-RDPBCGR] 2.2.9.1.1.4.4).
    static func colorPointerData() -> Data {
        var data = Data()
        data.appendLittleEndianUInt16(2)
        data.appendLittleEndianUInt16(1)
        data.appendLittleEndianUInt16(3)
        data.appendLittleEndianUInt16(1)
        data.appendLittleEndianUInt16(1)
        data.appendLittleEndianUInt16(2)
        data.appendLittleEndianUInt16(4)
        data.append(Data([0xaa, 0xbb, 0xcc, 0x00]))
        data.append(Data([0xff, 0x00]))
        return data
    }

    /// One fast-path pointer update ([MS-RDPBCGR] 2.2.9.1.2.1): 0x5 hides the pointer, 0x9
    /// sets a colour pointer.
    static func fastPathPointerUpdate(updateCode: UInt8, data: Data) -> Data {
        var update = Data([updateCode])
        update.appendLittleEndianUInt16(UInt16(data.count))
        update.append(data)
        return Data([0x00, UInt8(2 + update.count)]) + update
    }

    static func cachedPointerUpdate() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x0007)
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt16(2)
        return shareDataPacket(pduType2: 0x1B, payload: payload)
    }

    static func deactivateAll() -> Data {
        var userData = Data()
        userData.appendLittleEndianUInt16(13)
        userData.appendLittleEndianUInt16(0x0016)
        userData.appendLittleEndianUInt16(MockKRDPConstants.serverUserID)
        userData.appendLittleEndianUInt32(MockKRDPConstants.shareID)
        userData.appendLittleEndianUInt16(1)
        userData.appendUInt8(0)
        return mcsSendDataIndication(
            channelID: MockKRDPConstants.ioChannelID,
            userData: userData
        )
    }

    static func disconnectProviderUltimatum() -> Data {
        MCSDisconnectProviderUltimatumPDU.userRequested.encodedTPKT()
    }

    static func dynamicCapabilitiesRequest(version: UInt16 = 2) -> Data {
        precondition((1 ... 3).contains(version))
        var payload = Data()
        payload.appendUInt8(RDPDynamicVirtualChannelHeader(command: .capabilities).encodedByte)
        payload.appendUInt8(0)
        payload.appendLittleEndianUInt16(version)
        if version >= 2 {
            payload.append(contentsOf: [0x33, 0x33, 0x11, 0x11, 0x3D, 0x0A, 0xA7, 0x04])
        }
        return staticVirtualChannelPacket(payload)
    }

    static func clipboardMonitorReady() -> Data {
        clipboardPacket(RDPClipboardPDU(
            messageType: RDPClipboardMessageType.monitorReady
        ).encoded())
    }

    static func clipboardCapabilities() -> Data {
        clipboardPacket(RDPClipboardCapabilitiesPDU().encoded())
    }

    static func clipboardFormatList(
        includeFiles: Bool = true,
        includeText: Bool = false,
        includeHTML: Bool = false,
        includeBitmap: Bool = false
    ) -> Data {
        var entries: [RDPClipboardFormatListEntry] = []
        if includeText {
            entries.append(RDPClipboardFormatListEntry(formatID: RDPClipboardFormatID.unicodeText))
        }
        if includeHTML {
            entries.append(RDPClipboardFormatListEntry(
                formatID: MockKRDPConstants.remoteHTMLFormatID,
                formatName: RDPClipboardRegisteredFormatName.html
            ))
        }
        if includeBitmap {
            entries.append(RDPClipboardFormatListEntry(formatID: RDPClipboardFormatID.dib))
        }
        if includeFiles {
            entries.append(contentsOf: [
                RDPClipboardFormatListEntry(
                    formatID: MockKRDPConstants.remoteFileGroupDescriptorWFormatID,
                    formatName: RDPClipboardRegisteredFormatName.fileGroupDescriptorW
                ),
                RDPClipboardFormatListEntry(
                    formatID: MockKRDPConstants.remoteFileContentsFormatID,
                    formatName: RDPClipboardRegisteredFormatName.fileContents
                ),
            ])
        }
        return clipboardPacket(RDPClipboardFormatListPDU(entries: entries).encoded())
    }

    static func clipboardFormatListResponse() -> Data {
        clipboardPacket(RDPClipboardPDU(
            messageType: RDPClipboardMessageType.formatListResponse,
            messageFlags: RDPClipboardMessageFlags.responseOK
        ).encoded())
    }

    static func clipboardUnicodeTextRequest() -> Data {
        clipboardPacket(RDPClipboardFormatDataRequestPDU(
            formatID: RDPClipboardFormatID.unicodeText
        ).encoded())
    }

    static func clipboardPacket(_ payload: Data) -> Data {
        staticVirtualChannelPacket(payload, channelID: MockKRDPConstants.clipboardChannelID)
    }

    /// A Format Data Response of `text` broken as `broken` says.
    static func brokenClipboardFormatDataResponse(_ broken: MockKRDPBrokenClipboardResponse, text: String) -> [Data] {
        let response = RDPClipboardFormatDataResponsePDU.unicodeText(text)
        let payload = response.encoded()
        let firstByteCount = payload.count / 2
        func chunk(totalLength: Int, flags: UInt32, _ data: Data) -> Data {
            var userData = Data()
            userData.appendLittleEndianUInt32(UInt32(totalLength))
            userData.appendLittleEndianUInt32(flags | RDPStaticVirtualChannelFlags.showProtocol)
            userData.append(data)
            return mcsSendDataIndication(channelID: MockKRDPConstants.clipboardChannelID, userData: userData)
        }
        let rejectedChunk = chunk(totalLength: payload.count + 1, flags: RDPStaticVirtualChannelFlags.complete, payload)
        switch broken {
        case .tooLongToReassemble:
            return [oversizedClipboardFormatDataResponseStart()]
        case .badLastChunk:
            return [
                chunk(totalLength: payload.count, flags: RDPStaticVirtualChannelFlags.first, payload.prefix(firstByteCount)),
                chunk(totalLength: payload.count + 1, flags: RDPStaticVirtualChannelFlags.last, payload.dropFirst(firstByteCount)),
            ]
        case .rejectedChunk:
            return [rejectedChunk]
        case .rejectedChunkInsideAnother:
            return [
                chunk(totalLength: payload.count, flags: RDPStaticVirtualChannelFlags.first, payload.prefix(firstByteCount)),
                rejectedChunk,
                chunk(totalLength: payload.count, flags: RDPStaticVirtualChannelFlags.last, payload.dropFirst(firstByteCount)),
            ]
        case .headerDoesNotParse:
            var message = Data()
            message.appendLittleEndianUInt16(RDPClipboardMessageType.formatDataResponse)
            message.appendLittleEndianUInt16(RDPClipboardMessageFlags.responseOK)
            message.appendLittleEndianUInt32(UInt32(8 + response.data.count))
            message.append(response.data)
            return [clipboardPacket(message)]
        }
    }

    /// The FIRST chunk of a Format Data Response one byte longer than a static virtual
    /// channel message may be; the rest never comes.
    static func oversizedClipboardFormatDataResponseStart() -> Data {
        let totalLength = UInt32(RDPStaticVirtualChannelReassembler.defaultMaximumTotalLength + 1)
        var userData = Data()
        userData.appendLittleEndianUInt32(totalLength)
        userData.appendLittleEndianUInt32(RDPStaticVirtualChannelFlags.first | RDPStaticVirtualChannelFlags.showProtocol)
        userData.appendLittleEndianUInt16(RDPClipboardMessageType.formatDataResponse)
        userData.appendLittleEndianUInt16(RDPClipboardMessageFlags.responseOK)
        userData.appendLittleEndianUInt32(totalLength - 8)
        userData.append(Data(count: 1_000))
        return mcsSendDataIndication(channelID: MockKRDPConstants.clipboardChannelID, userData: userData)
    }

    /// Splits a payload into the 1,600-byte chunks the client advertises
    /// (VCChunkSize, [MS-RDPBCGR] 2.2.7.1.10, 3.1.5.2.1).
    static func clipboardPackets(_ payload: Data) -> [Data] {
        let chunkSize = RDPStaticVirtualChannelPDU.defaultChunkByteCount
        return fragmentedStaticVirtualChannelPackets(
            payload,
            chunkSizes: Array(repeating: chunkSize, count: payload.count / chunkSize + 1),
            channelID: MockKRDPConstants.clipboardChannelID
        )
    }

    static func graphicsCreateRequest() -> Data {
        staticVirtualChannelPacket(graphicsCreateRequestPayload())
    }

    static func fragmentedGraphicsCreateRequest() -> [Data] {
        fragmentedStaticVirtualChannelPackets(graphicsCreateRequestPayload(), chunkSizes: [7, 11])
    }

    private static func graphicsCreateRequestPayload() -> Data {
        var payload = Data()
        payload.appendUInt8(RDPDynamicVirtualChannelHeader(command: .create).encodedByte)
        payload.appendUInt8(UInt8(MockKRDPConstants.graphicsDynamicChannelID))
        payload.append(Data(RDPGFXChannel.name.utf8))
        payload.appendUInt8(0)
        return payload
    }

    static func graphicsCapsConfirm(
        capability: RDPGFXCapabilitySet = MockKRDPGraphicsCapabilitySelection.fixedVersion81
            .selectedCapability(from: nil)
    ) -> Data {
        let capability = capability.encoded
        let confirm = graphicsMessage(commandID: RDPGFXCommandID.capsConfirm, payload: capability)
        return graphicsDynamicPacket(segmentedGraphicsData(confirm))
    }

    static func compressedGraphicsCapsConfirmFirst(
        capability: RDPGFXCapabilitySet = MockKRDPGraphicsCapabilitySelection.fixedVersion81
            .selectedCapability(from: nil)
    ) -> Data {
        let capability = capability.encoded
        let confirm = graphicsMessage(commandID: RDPGFXCommandID.capsConfirm, payload: capability)
        return compressedGraphicsDynamicFirstPacket(segmentedGraphicsData(confirm))
    }

    static func fragmentedCompressedGraphicsCapsConfirmFirst(
        capability: RDPGFXCapabilitySet = MockKRDPGraphicsCapabilitySelection.fixedVersion81
            .selectedCapability(from: nil)
    ) -> [Data] {
        let capability = capability.encoded
        let confirm = segmentedGraphicsData(graphicsMessage(commandID: RDPGFXCommandID.capsConfirm, payload: capability))
        let firstCount = min(8, confirm.count - 1)
        guard firstCount > 0 else {
            return [compressedGraphicsDynamicFirstPacket(confirm)]
        }
        return [
            compressedGraphicsDynamicFirstPacket(
                Data(confirm.prefix(firstCount)),
                totalLength: UInt32(confirm.count)
            ),
            graphicsDynamicPacket(Data(confirm.dropFirst(firstCount))),
        ]
    }

    static func displayControlCreateRequest() -> Data {
        dynamicCreateRequest(
            channelID: MockKRDPConstants.displayControlDynamicChannelID,
            channelName: RDPDisplayControlChannel.name
        )
    }

    static func displayControlCaps() -> Data {
        var payload = RDPDisplayControlHeader(
            type: RDPDisplayControlPDUType.caps,
            length: 20
        ).encoded()
        payload.appendLittleEndianUInt32(16)
        payload.appendLittleEndianUInt32(8192)
        payload.appendLittleEndianUInt32(8192)
        return dynamicPacket(
            payload,
            channelID: MockKRDPConstants.displayControlDynamicChannelID
        )
    }

    static func audioCreateRequest() -> Data {
        dynamicCreateRequest(
            channelID: MockKRDPConstants.audioDynamicChannelID,
            channelName: RDPAudioDynamicChannel.name
        )
    }

    static func audioFormats() -> Data {
        dynamicPacket(
            RDPAudioFormatsPDU(
                flags: RDPAudioCapabilityFlags.alive | RDPAudioCapabilityFlags.volume,
                version: 8,
                formats: [.pcmStereo48k16Bit]
            ).encoded(),
            channelID: MockKRDPConstants.audioDynamicChannelID
        )
    }

    static func audioTraining() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x1234)
        payload.appendLittleEndianUInt16(12)
        payload.append(Data([0xAA, 0xBB, 0xCC, 0xDD]))
        return dynamicPacket(
            RDPAudioPDU(messageType: RDPAudioMessageType.training, payload: payload).encoded(),
            channelID: MockKRDPConstants.audioDynamicChannelID
        )
    }

    static func audioWave2() -> Data {
        dynamicPacket(audioWave2PDU(), channelID: MockKRDPConstants.audioDynamicChannelID)
    }

    static func staticAudioWave2() -> Data {
        staticVirtualChannelPacket(audioWave2PDU(), channelID: MockKRDPConstants.audioChannelID)
    }

    private static func audioWave2PDU() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0x2233)
        payload.appendLittleEndianUInt16(0)
        payload.appendUInt8(7)
        payload.append(Data(repeating: 0, count: 3))
        payload.appendLittleEndianUInt32(0x0102_0304)
        payload.append(Data([0x11, 0x22, 0x33, 0x44]))
        return RDPAudioPDU(messageType: RDPAudioMessageType.wave2, payload: payload).encoded()
    }

    static func deviceRedirectionServerAnnounce() -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(RDPDeviceRedirectionVersion.major)
        payload.appendLittleEndianUInt16(RDPDeviceRedirectionVersion.minorRDP6)
        payload.appendLittleEndianUInt32(0x0BAD_F00D)
        return deviceRedirectionPacket(RDPDeviceRedirectionPDU(
            header: RDPDeviceRedirectionHeader(packetID: RDPDeviceRedirectionPacketID.serverAnnounce),
            payload: payload
        ).encoded())
    }

    static func deviceRedirectionServerCapability() -> Data {
        deviceRedirectionPacket(RDPDeviceRedirectionPDU(
            header: RDPDeviceRedirectionHeader(packetID: RDPDeviceRedirectionPacketID.serverCapability),
            payload: Data()
        ).encoded())
    }

    static func deviceRedirectionUserLoggedOn() -> Data {
        deviceRedirectionPacket(RDPDeviceRedirectionPDU(
            header: RDPDeviceRedirectionHeader(packetID: RDPDeviceRedirectionPacketID.userLoggedOn),
            payload: Data()
        ).encoded())
    }

    static func deviceRedirectionPacket(_ payload: Data) -> Data {
        staticVirtualChannelPacket(payload, channelID: MockKRDPConstants.deviceRedirectionChannelID)
    }

    static func graphicsFrameUpdatePackets(behavior: MockKRDPGraphicsBehavior) -> [Data] {
        switch behavior {
        case .sendFirstFrame,
             .sendCompressedCapsConfirmFirstFrame,
             .sendFragmentedCompressedCapsConfirmFirstFrame,
             .closeAfterFirstFrame,
             .setErrorInfoThenCloseAfterFirstFrame,
             .setLicensingErrorInfoThenCloseAfterFirstFrame,
             .endSessionLikeGnomeAfterFirstFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(avc420FrameMessages()))]
        case .sendPointerUpdatesBeforeFirstFrame:
            [pointerColorUpdate(), cachedPointerUpdate(), graphicsDynamicPacket(segmentedGraphicsData(avc420FrameMessages()))]
        case .sendFastPathPointerUpdatesBeforeGraphicsChannel:
            [cachedPointerUpdate(), graphicsDynamicPacket(segmentedGraphicsData(avc420FrameMessages()))]
        case .setErrorInfoLogoffBeforeFrame:
            [
                setErrorInfo(0x0000_000C),
                deactivateAll(),
                disconnectProviderUltimatum(),
            ]
        case .sendFragmentedBitmapCompositionFrame:
            fragmentedGraphicsDynamicPackets(zgfxMultipart(bitmapCompositionFrameMessages()))
        case .sendBitmapCompositionFrameInShortDataFirst:
            fragmentedGraphicsDynamicPackets(segmentedGraphicsData(bitmapCompositionFrameMessages()), firstPayloadCount: 37)
        case .sendUncompressedFrameInXRDPBlocks:
            fragmentedGraphicsDynamicPackets(
                segmentedGraphicsData(uncompressedFrameMessages()),
                firstPayloadCount: 1500,
                dataPayloadCount: 1500
            )
        case .sendClearCodecBandsFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(clearCodecBandsFrameMessages()))]
        case .sendCAVideoRemoteFXFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(cavideoRemoteFXFrameMessages()))]
        case .sendCAProgressiveFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(caprogressiveFrameMessages()))]
        case .sendVideoBeforeBitmapCompositionFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(videoBeforeBitmapCompositionFrameMessages()))]
        case .sendMultipleVideoUpdatesInFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(multipleVideoUpdatesInFrameMessages()))]
        case .sendTwoFramesInOnePayload:
            [graphicsDynamicPacket(segmentedGraphicsData(
                avc420FrameMessages()
                    + startFrameMessage(frameID: 2)
                    + wireToSurfaceMessage()
                    + endFrameMessage(frameID: 2)
            ))]
        case .deleteAndRecreateSurfaceInSecondFrame:
            // The first video of frame 2 belongs to the surface deleted after it.
            [graphicsDynamicPacket(segmentedGraphicsData(
                avc420FrameMessages()
                    + startFrameMessage(frameID: 2)
                    + wireToSurfaceMessage()
                    + deleteSurfaceMessage(surfaceID: 1)
                    + createSurfaceMessage(surfaceID: 1)
                    + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
                    + wireToSurfaceMessage()
                    + endFrameMessage(frameID: 2)
            ))]
        case .sendMultipleBitmapSurfacesInFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(multipleBitmapSurfacesInFrameMessages()))]
        case .sendVideoRegionsCoveringTheSurfaceFiveTimes:
            [graphicsDynamicPacket(segmentedGraphicsData(overlappingVideoRegionsFrameMessages()))]
        case .copyVideoFromStagingSurfacePerDamageRect:
            [graphicsDynamicPacket(segmentedGraphicsData(stagedVideoFrameMessages()))]
        case .copyDecodedVideoThroughSurfacesAndCache:
            [graphicsDynamicPacket(segmentedGraphicsData(decodedVideoCopyFrameMessages()))]
        case .copyVideoThroughHiddenSurface:
            [graphicsDynamicPacket(segmentedGraphicsData(hiddenSurfaceVideoFrameMessages()))]
        case .deleteSurfacesAfterCopyingOutOfThem:
            [graphicsDynamicPacket(segmentedGraphicsData(deletedSourceFrameMessages()))]
        case .sendAlphaOverVideo:
            [graphicsDynamicPacket(segmentedGraphicsData(alphaOverVideoFrameMessages()))]
        case .sendHiddenSurfaceVideoBeforeAKeyframe:
            [graphicsDynamicPacket(segmentedGraphicsData(hiddenSurfaceVideoBeforeAKeyframeMessages()))]
        case .copyOutOfHiddenSurfaceAfterVideoBeforeAKeyframe:
            [graphicsDynamicPacket(segmentedGraphicsData(copyAfterHiddenSurfaceVideoBeforeAKeyframeMessages()))]
        case .mapSurfaceAfterDeletingAnotherInTheFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(mappedAfterDeletionFrameMessages()))]
        case .sendMalformedAVCFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(malformedAVCFrameMessages()))]
        case .sendInvalidGraphicsPDU:
            [graphicsDynamicPacket(Data([0x12, 0x00, 0x00]))]
        case .sendCompressedCAVideoRemoteFXFrame:
            [compressedGraphicsDynamicPacket(segmentedGraphicsData(cavideoRemoteFXFrameMessages()))]
        case .sendUnsupportedCompressedDynamicData:
            [invalidCompressedGraphicsDynamicPacket(Data([0x12, 0x00]))]
        case .sendCompressedDataLargerThanOnePDU:
            // RDP8-lite segment that expands to 8,192 x 0x41 ([MS-RDPEDYC] 2.2.3.4).
            [invalidCompressedGraphicsDynamicPacket(Data([0xE0, 0x26, 0x20, 0xC4, 0x3F, 0xFD, 0xFF, 0xE0, 0x05]))]
        case .sendSoftSyncBeforeFrame:
            [softSyncRequest(), graphicsDynamicPacket(segmentedGraphicsData(avc420FrameMessages()))]
        case .sendUnknownCloseBeforeFrame:
            [
                dynamicCloseRequest(channelID: 0x00FE_ED00),
                graphicsDynamicPacket(segmentedGraphicsData(avc420FrameMessages())),
            ]
        case .sendEmptyFrameThenStall:
            [graphicsEmptyFrameUpdate()]
        case .sendFastPathEmptyFramesBeforeFirstFrame:
            [fastPathFrameMarkers(frameIDs: [5, 6]), graphicsDynamicPacket(segmentedGraphicsData(avc420FrameMessages()))]
        case .stallAfterFragmentedCapsConfirm:
            []
        case .sendProgressiveRefinementAfterFirstFrame:
            [graphicsDynamicPacket(segmentedGraphicsData(avc420FrameMessages()))]
                + largeGraphicsDynamicPackets(segmentedGraphicsData(progressiveRefinementMessages().firstPass))
                + largeGraphicsDynamicPackets(segmentedGraphicsData(progressiveRefinementMessages().upgrade))
        }
    }

    /// How Windows 11 refined a 5560x720 desktop (observed live, 2026-10-29): a CAPROGRESSIVE
    /// first pass over every tile of the surface as one frame, then an upgrade pass over all
    /// of them as the next. Here frames 5 and 6 refine a 1280x1280 surface 2 of 400 tiles.
    /// Upgrades build on the stored tiles, so they decode one after another: a debug build
    /// takes over a second for these.
    static func progressiveRefinementMessages() -> (firstPass: Data, upgrade: Data) {
        let size: UInt16 = 1280
        let tilePositions = (0 ..< size / 64).flatMap { y in (0 ..< size / 64).map { x in (x, y) } }
        let progressiveQuant = Data([50] + Array(repeating: UInt8(0x11), count: 15))
        let firstPass = caprogressiveRemoteFXGrayTilesStream(
            regionWidth: size,
            regionHeight: size,
            progressiveQuantTables: [progressiveQuant],
            tiles: tilePositions.map { x, y in
                CAPROGRESSIVERemoteFXGrayTile(blockType: 0xCCC6, xIndex: x, yIndex: y, progressiveQuality: 0)
            }
        )
        let upgrade = caprogressiveRemoteFXGrayTilesStream(
            frameIndex: 2,
            regionWidth: size,
            regionHeight: size,
            progressiveQuantTables: [progressiveQuant],
            tiles: tilePositions.map { x, y in
                CAPROGRESSIVERemoteFXGrayTile(
                    blockType: 0xCCC7,
                    xIndex: x,
                    yIndex: y,
                    progressiveQuality: 0xFF,
                    ySrlData: srlAllZeroComponent(count: 4015),
                    yRawData: Data(repeating: 0, count: 11),
                    cbSrlData: srlAllZeroComponent(count: 4015),
                    cbRawData: Data(repeating: 0, count: 11),
                    crSrlData: srlAllZeroComponent(count: 4015),
                    crRawData: Data(repeating: 0, count: 11)
                )
            }
        )
        let wireToSurface2: (Data) -> Data = {
            wireToSurface2Message(
                surfaceID: 2,
                codecID: RDPGFXCodecID.caProgressive,
                codecContextID: 0,
                pixelFormat: 0x20,
                bitmapData: $0
            )
        }
        return (
            createSurfaceMessage(surfaceID: 2, width: size, height: size)
                + mapSurfaceToOutputMessage(surfaceID: 2, x: 0, y: 0)
                + startFrameMessage(frameID: 5)
                + wireToSurface2(firstPass)
                + endFrameMessage(frameID: 5),
            startFrameMessage(frameID: 6) + wireToSurface2(upgrade) + endFrameMessage(frameID: 6)
        )
    }

    static func avc420FrameMessages() -> Data {
        let messages = createSurfaceMessage()
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
            + startFrameMessage()
            + wireToSurfaceMessage()
            + endFrameMessage()
        return messages
    }

    static func malformedAVCFrameMessages() -> Data {
        createSurfaceMessage()
            + startFrameMessage(frameID: 13)
            + wireToSurfaceMessage(bitmapData: Data([0x00]))
            + endFrameMessage(frameID: 13)
    }

    static func multipleVideoUpdatesInFrameMessages() -> Data {
        createSurfaceMessage(surfaceID: 1)
            + createSurfaceMessage(surfaceID: 2)
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
            + mapSurfaceToOutputMessage(surfaceID: 2, x: 64, y: 0)
            + startFrameMessage(frameID: 11)
            + wireToSurfaceMessage(surfaceID: 1)
            + wireToSurfaceMessage(surfaceID: 2)
            + endFrameMessage(frameID: 11)
    }

    static func overlappingVideoRegionsFrameMessages() -> Data {
        let fullSurface = RDPGFXRect16(left: 0, top: 0, right: MockKRDPConstants.width, bottom: MockKRDPConstants.height)
        return createSurfaceMessage()
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
            + startFrameMessage()
            + wireToSurfaceMessage(bitmapData: avc420BitmapStream(regions: Array(repeating: fullSurface, count: 5)))
            + endFrameMessage()
    }

    /// gnome-remote-desktop's: video into unmapped surface 2, then one SurfaceToSurface per
    /// damage rectangle to mapped surface 1 (blit_surface_to_surface in
    /// grd-rdp-dvc-graphics-pipeline.c).
    static func stagedVideoFrameMessages() -> Data {
        let fullSurface = RDPGFXRect16(left: 0, top: 0, right: MockKRDPConstants.width, bottom: MockKRDPConstants.height)
        let damage = [
            RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 8),
            RDPGFXRect16(left: 32, top: 16, right: 64, bottom: 32),
        ]
        var messages = createSurfaceMessage(surfaceID: 1)
        messages += createSurfaceMessage(surfaceID: 2)
        messages += mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
        messages += startFrameMessage(frameID: 1)
        messages += wireToSurfaceMessage(surfaceID: 2)
        messages += surfaceToSurfaceMessage(sourceSurfaceID: 2, destinationSurfaceID: 1, sourceRect: fullSurface)
        messages += endFrameMessage(frameID: 1)
        messages += startFrameMessage(frameID: 2)
        messages += wireToSurfaceMessage(surfaceID: 2, bitmapData: avc420BitmapStream(regions: damage))
        for rect in damage {
            messages += surfaceToSurfaceMessage(sourceSurfaceID: 2, destinationSurfaceID: 1, sourceRect: rect)
        }
        messages += endFrameMessage(frameID: 2)
        return messages
    }

    /// Video, then text over it, a scroll, and a trip through the cache of what holds both.
    static func decodedVideoCopyFrameMessages() -> Data {
        var messages = createSurfaceMessage(surfaceID: 1)
        messages += mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
        messages += startFrameMessage(frameID: 1)
        messages += wireToSurfaceMessage(surfaceID: 1)
        messages += endFrameMessage(frameID: 1)
        messages += startFrameMessage(frameID: 2)
        messages += solidFillMessage(
            surfaceID: 1,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)]
        )
        messages += surfaceToSurfaceMessage(
            sourceSurfaceID: 1,
            destinationSurfaceID: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 16),
            destinationPoint: RDPGFXPoint16(x: 0, y: 16)
        )
        messages += surfaceToCacheMessage(
            surfaceID: 1,
            cacheKey: 1,
            cacheSlot: 3,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16)
        )
        messages += cacheToSurfaceMessage(cacheSlot: 3, surfaceID: 1, points: [RDPGFXPoint16(x: 48, y: 0)])
        messages += evictCacheEntryMessage(cacheSlot: 3)
        messages += surfaceToCacheMessage(
            surfaceID: 1,
            cacheKey: 2,
            cacheSlot: 4,
            sourceRect: RDPGFXRect16(left: 16, top: 0, right: 32, bottom: 16)
        )
        messages += evictCacheEntryMessage(cacheSlot: 4)
        messages += endFrameMessage(frameID: 2)
        messages += startFrameMessage(frameID: 3)
        messages += wireToSurfaceMessage(surfaceID: 1)
        messages += endFrameMessage(frameID: 3)
        return messages
    }

    /// Video copied into unmapped surface 2, which then gets video of its own and is copied back.
    static func hiddenSurfaceVideoFrameMessages() -> Data {
        let fullSurface = RDPGFXRect16(left: 0, top: 0, right: MockKRDPConstants.width, bottom: MockKRDPConstants.height)
        var messages = createSurfaceMessage(surfaceID: 1)
        messages += createSurfaceMessage(surfaceID: 2)
        messages += mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
        messages += startFrameMessage(frameID: 1)
        messages += wireToSurfaceMessage(surfaceID: 1)
        messages += surfaceToSurfaceMessage(sourceSurfaceID: 1, destinationSurfaceID: 2, sourceRect: fullSurface)
        messages += wireToSurfaceMessage(surfaceID: 2)
        messages += surfaceToSurfaceMessage(sourceSurfaceID: 2, destinationSurfaceID: 1, sourceRect: fullSurface)
        messages += endFrameMessage(frameID: 1)
        return messages
    }

    /// Video copied out of mapped surface 2, then out of unmapped staging surface 3, each
    /// deleted right after the copy.
    static func deletedSourceFrameMessages() -> Data {
        let fullSurface = RDPGFXRect16(left: 0, top: 0, right: MockKRDPConstants.width, bottom: MockKRDPConstants.height)
        var messages = createSurfaceMessage(surfaceID: 1)
        messages += createSurfaceMessage(surfaceID: 2)
        messages += mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
        messages += mapSurfaceToOutputMessage(surfaceID: 2, x: 0, y: 0)
        messages += startFrameMessage(frameID: 1)
        messages += wireToSurfaceMessage(surfaceID: 2)
        messages += surfaceToSurfaceMessage(sourceSurfaceID: 2, destinationSurfaceID: 1, sourceRect: fullSurface)
        messages += deleteSurfaceMessage(surfaceID: 2)
        messages += endFrameMessage(frameID: 1)
        messages += startFrameMessage(frameID: 2)
        messages += createSurfaceMessage(surfaceID: 3)
        messages += wireToSurfaceMessage(surfaceID: 3)
        messages += surfaceToSurfaceMessage(sourceSurfaceID: 3, destinationSurfaceID: 1, sourceRect: fullSurface)
        messages += deleteSurfaceMessage(surfaceID: 3)
        messages += endFrameMessage(frameID: 2)
        messages += startFrameMessage(frameID: 3)
        messages += wireToSurfaceMessage(surfaceID: 1)
        messages += endFrameMessage(frameID: 3)
        return messages
    }

    /// Video copied into unmapped surface 2, which then gets a P slice, a keyframe and a P slice.
    static func hiddenSurfaceVideoBeforeAKeyframeMessages() -> Data {
        let fullSurface = RDPGFXRect16(left: 0, top: 0, right: MockKRDPConstants.width, bottom: MockKRDPConstants.height)
        var messages = createSurfaceMessage(surfaceID: 1)
        messages += createSurfaceMessage(surfaceID: 2)
        messages += mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
        messages += startFrameMessage(frameID: 1)
        messages += wireToSurfaceMessage(surfaceID: 1)
        messages += surfaceToSurfaceMessage(sourceSurfaceID: 1, destinationSurfaceID: 2, sourceRect: fullSurface)
        messages += wireToSurfaceMessage(surfaceID: 2, bitmapData: avc420BitmapStream(isKeyframe: false))
        messages += wireToSurfaceMessage(surfaceID: 2)
        messages += wireToSurfaceMessage(surfaceID: 2, bitmapData: avc420BitmapStream(isKeyframe: false))
        messages += endFrameMessage(frameID: 1)
        return messages
    }

    /// Video copied into unmapped surface 2, a fill drawn there, a P slice over both, then a
    /// copy of the fill back to mapped surface 1.
    static func copyAfterHiddenSurfaceVideoBeforeAKeyframeMessages() -> Data {
        let fullSurface = RDPGFXRect16(left: 0, top: 0, right: MockKRDPConstants.width, bottom: MockKRDPConstants.height)
        let fill = RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 8)
        var messages = createSurfaceMessage(surfaceID: 1)
        messages += createSurfaceMessage(surfaceID: 2)
        messages += mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
        messages += startFrameMessage(frameID: 1)
        messages += wireToSurfaceMessage(surfaceID: 1)
        messages += surfaceToSurfaceMessage(sourceSurfaceID: 1, destinationSurfaceID: 2, sourceRect: fullSurface)
        messages += solidFillMessage(surfaceID: 2, color: [0x01, 0x02, 0x03, 0xFF], rects: [fill])
        messages += wireToSurfaceMessage(surfaceID: 2, bitmapData: avc420BitmapStream(isKeyframe: false))
        messages += surfaceToSurfaceMessage(
            sourceSurfaceID: 2,
            destinationSurfaceID: 1,
            sourceRect: fill,
            destinationPoint: RDPGFXPoint16(x: 32, y: 16)
        )
        messages += endFrameMessage(frameID: 1)
        return messages
    }

    /// Video for unmapped surface 3, then a copy out of surface 2 and its deletion, then the
    /// mapping of surface 3, all in one frame.
    static func mappedAfterDeletionFrameMessages() -> Data {
        let fullSurface = RDPGFXRect16(left: 0, top: 0, right: MockKRDPConstants.width, bottom: MockKRDPConstants.height)
        var messages = createSurfaceMessage(surfaceID: 1)
        messages += createSurfaceMessage(surfaceID: 2)
        messages += createSurfaceMessage(surfaceID: 3)
        messages += mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
        messages += mapSurfaceToOutputMessage(surfaceID: 2, x: 0, y: 0)
        messages += startFrameMessage(frameID: 1)
        messages += wireToSurfaceMessage(surfaceID: 3)
        messages += wireToSurfaceMessage(surfaceID: 2)
        messages += surfaceToSurfaceMessage(sourceSurfaceID: 2, destinationSurfaceID: 1, sourceRect: fullSurface)
        messages += deleteSurfaceMessage(surfaceID: 2)
        messages += mapSurfaceToOutputMessage(surfaceID: 3, x: 0, y: 0)
        messages += endFrameMessage(frameID: 1)
        return messages
    }

    /// Video, then its alpha, as Windows sends for RemoteApp windows.
    static func alphaOverVideoFrameMessages() -> Data {
        // One run-length segment of 0x80 for every pixel (MS-RDPEGFX 2.2.4.3.1).
        var alpha = Data()
        alpha.appendLittleEndianUInt16(0x414C)
        alpha.appendLittleEndianUInt16(1)
        alpha.append(contentsOf: [0x80, 0xFF])
        alpha.appendLittleEndianUInt16(MockKRDPConstants.width * MockKRDPConstants.height)
        var messages = createSurfaceMessage(surfaceID: 1)
        messages += mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
        messages += startFrameMessage(frameID: 1)
        messages += wireToSurfaceMessage(surfaceID: 1)
        messages += wireToSurfaceMessage(surfaceID: 1, codecID: RDPGFXCodecID.alpha, bitmapData: alpha)
        messages += endFrameMessage(frameID: 1)
        return messages
    }

    static func multipleBitmapSurfacesInFrameMessages() -> Data {
        createSurfaceMessage(surfaceID: 1, width: 2, height: 2)
            + createSurfaceMessage(surfaceID: 2, width: 2, height: 2)
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
            + mapSurfaceToOutputMessage(surfaceID: 2, x: 2, y: 0)
            + startFrameMessage(frameID: 12)
            + solidFillMessage(
                surfaceID: 1,
                color: [0x01, 0x02, 0x03, 0xFF],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)]
            )
            + solidFillMessage(
                surfaceID: 2,
                color: [0x04, 0x05, 0x06, 0xFF],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)]
            )
            + endFrameMessage(frameID: 12)
    }

    static func bitmapCompositionFrameMessages() -> Data {
        createSurfaceMessage(width: 4, height: 4)
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 10, y: 20)
            + startFrameMessage(frameID: 2)
            + solidFillMessage(
                surfaceID: 1,
                color: [0x01, 0x02, 0x03, 0xFF],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 4)]
            )
            + surfaceToCacheMessage(
                surfaceID: 1,
                cacheKey: 0x0102_0304_0506_0708,
                cacheSlot: 7,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
            )
            + solidFillMessage(
                surfaceID: 1,
                color: [0x09, 0x08, 0x07, 0xFF],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 4)]
            )
            + cacheToSurfaceMessage(
                cacheSlot: 7,
                surfaceID: 1,
                points: [RDPGFXPoint16(x: 2, y: 2)]
            )
            + wireToSurfaceMessage(
                surfaceID: 1,
                codecID: RDPGFXCodecID.clearCodec,
                destinationRect: RDPGFXRect16(left: 1, top: 1, right: 3, bottom: 2),
                bitmapData: clearCodecRawRegionStream(width: 2, height: 1, pixels: [
                    0x10, 0x20, 0x30,
                    0x40, 0x50, 0x60,
                ])
            )
            + endFrameMessage(frameID: 2)
    }

    /// A 32x32 uncompressed bitmap of 4,096 bytes; each pixel's blue and green bytes hold its index.
    static func uncompressedFrameMessages() -> Data {
        let pixels = Data((0 ..< 32 * 32).flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8), 0x5A, 0x00] })
        return createSurfaceMessage(width: 32, height: 32)
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
            + startFrameMessage(frameID: 14)
            + wireToSurfaceMessage(
                surfaceID: 1,
                codecID: RDPGFXCodecID.uncompressed,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 32),
                bitmapData: pixels
            )
            + endFrameMessage(frameID: 14)
    }

    static func clearCodecBandsFrameMessages() -> Data {
        createSurfaceMessage(width: 2, height: 3)
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
            + startFrameMessage(frameID: 3)
            + wireToSurfaceMessage(
                surfaceID: 1,
                codecID: RDPGFXCodecID.clearCodec,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 3),
                bitmapData: clearCodecBandsStream(seqNumber: 0, bandsData: clearCodecTwoColumnBandsData())
            )
            + surfaceToCacheMessage(
                surfaceID: 1,
                cacheKey: 0x1111_2222_3333_4444,
                cacheSlot: 8,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 3)
            )
            + cacheToSurfaceMessage(
                cacheSlot: 8,
                surfaceID: 1,
                points: [RDPGFXPoint16(x: 0, y: 0)]
            )
            + endFrameMessage(frameID: 3)
    }

    static func cavideoRemoteFXFrameMessages() -> Data {
        createSurfaceMessage(width: 64, height: 64)
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 10, y: 20)
            + startFrameMessage(frameID: 4)
            + wireToSurfaceMessage(
                surfaceID: 1,
                codecID: RDPGFXCodecID.cavideo,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
                bitmapData: cavideoRemoteFXGrayTileStream()
            )
            + endFrameMessage(frameID: 4)
    }

    static func caprogressiveFrameMessages() -> Data {
        createSurfaceMessage(width: 64, height: 64)
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
            + startFrameMessage(frameID: 10)
            + wireToSurface2Message(
                surfaceID: 1,
                codecID: RDPGFXCodecID.caProgressive,
                codecContextID: 0,
                pixelFormat: 0x20,
                bitmapData: caprogressiveRemoteFXGrayTileStream(tailData: Data([0xDE, 0xAD, 0xBE, 0xEF]))
            )
            + endFrameMessage(frameID: 10)
    }

    static func videoBeforeBitmapCompositionFrameMessages() -> Data {
        createSurfaceMessage()
            + mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0)
            + startFrameMessage(frameID: 9)
            + wireToSurfaceMessage()
            + wireToSurfaceMessage(
                surfaceID: 1,
                codecID: RDPGFXCodecID.clearCodec,
                destinationRect: RDPGFXRect16(left: 1, top: 1, right: 3, bottom: 2),
                bitmapData: clearCodecRawRegionStream(width: 2, height: 1, pixels: [
                    0x10, 0x20, 0x30,
                    0x40, 0x50, 0x60,
                ])
            )
            + endFrameMessage(frameID: 9)
    }

    static func graphicsEmptyFrameUpdate() -> Data {
        let messages = createSurfaceMessage()
            + startFrameMessage()
            + wireToSurfaceMessage()
            + endFrameMessage()
        return graphicsDynamicPacket(segmentedGraphicsData(messages))
    }

    @discardableResult
    static func expectSendDataRequest(_ packet: Data, channelID expectedChannelID: UInt16) throws -> MockMCSSendDataRequest {
        let request = try mcsSendDataRequest(fromTPKT: packet)
        guard request.initiator == MockKRDPConstants.userChannelID,
              request.channelID == expectedChannelID
        else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return request
    }

    static func staticVirtualChannelPayload(from packet: Data) throws -> Data {
        let request = try mcsSendDataRequest(fromTPKT: packet)
        guard request.initiator == MockKRDPConstants.userChannelID,
              request.channelID == MockKRDPConstants.dynamicChannelID
        else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return try RDPStaticVirtualChannelPDU.parse(fromUserData: request.userData, maximumChunkByteCount: RDPStaticVirtualChannelPDU.maximumPayloadByteCount).payload
    }

    static func clientShareDataPDU(from userData: Data) throws -> MockClientShareDataPDU? {
        guard userData.count >= 18 else {
            return nil
        }

        var cursor = ByteCursor(userData)
        let totalLength = try cursor.readLittleEndianUInt16()
        let pduType = try cursor.readLittleEndianUInt16()
        let type = pduType & 0x000F
        let protocolVersion = pduType >> 4
        guard type == 0x0007, protocolVersion == 0x0001 else {
            return nil
        }

        _ = try cursor.readLittleEndianUInt16()
        _ = try cursor.readLittleEndianUInt32()
        _ = try cursor.readUInt8()
        _ = try cursor.readUInt8()
        _ = try cursor.readLittleEndianUInt16()
        let pduType2 = try cursor.readUInt8()
        _ = try cursor.readUInt8()
        _ = try cursor.readLittleEndianUInt16()
        let payloadLength = totalLength == 0x8000
            ? cursor.remaining
            : Int(totalLength) - 18
        guard payloadLength >= 0, payloadLength <= cursor.remaining else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return try MockClientShareDataPDU(
            pduType2: pduType2,
            payload: cursor.readData(count: payloadLength)
        )
    }

    static func clientConfirmActiveCapabilityTypes(from userData: Data) throws -> [UInt16] {
        var cursor = ByteCursor(userData)
        let totalLength = try Int(cursor.readLittleEndianUInt16())
        let pduType = try cursor.readLittleEndianUInt16()
        _ = try cursor.readLittleEndianUInt16()
        guard totalLength == userData.count,
              pduType == 0x0013
        else {
            throw MockKRDPServerError.invalidClientPDU
        }

        _ = try cursor.readLittleEndianUInt32()
        _ = try cursor.readLittleEndianUInt16()
        let sourceDescriptorLength = try Int(cursor.readLittleEndianUInt16())
        let combinedCapabilitiesLength = try Int(cursor.readLittleEndianUInt16())
        guard sourceDescriptorLength <= cursor.remaining,
              combinedCapabilitiesLength >= 4,
              combinedCapabilitiesLength <= cursor.remaining - sourceDescriptorLength
        else {
            throw MockKRDPServerError.invalidClientPDU
        }

        _ = try cursor.readData(count: sourceDescriptorLength)
        var capabilityCursor = try ByteCursor(cursor.readData(count: combinedCapabilitiesLength))
        let capabilityCount = try Int(capabilityCursor.readLittleEndianUInt16())
        _ = try capabilityCursor.readLittleEndianUInt16()

        var capabilityTypes: [UInt16] = []
        capabilityTypes.reserveCapacity(capabilityCount)
        for _ in 0 ..< capabilityCount {
            guard capabilityCursor.remaining >= 4 else {
                throw MockKRDPServerError.invalidClientPDU
            }
            let type = try capabilityCursor.readLittleEndianUInt16()
            let length = try Int(capabilityCursor.readLittleEndianUInt16())
            guard length >= 4,
                  length - 4 <= capabilityCursor.remaining
            else {
                throw MockKRDPServerError.invalidClientPDU
            }
            _ = try capabilityCursor.readData(count: length - 4)
            capabilityTypes.append(type)
        }
        guard capabilityCursor.remaining == 0 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return capabilityTypes
    }

    static func clientSynchronizeTargetUser(from userData: Data) throws -> UInt16? {
        guard let shareData = try clientShareDataPDU(from: userData),
              shareData.pduType2 == 0x1F,
              shareData.payload.count == 4
        else {
            return nil
        }
        var cursor = ByteCursor(shareData.payload)
        let messageType = try cursor.readLittleEndianUInt16()
        guard messageType == 0x0001 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return try cursor.readLittleEndianUInt16()
    }

    static func inputEvents(from payload: Data) throws -> [RDPSlowPathInputEvent] {
        guard payload.count >= 4 else {
            throw MockKRDPServerError.invalidClientPDU
        }

        var cursor = ByteCursor(payload)
        let eventCount = try Int(cursor.readLittleEndianUInt16())
        _ = try cursor.readLittleEndianUInt16()
        var events: [RDPSlowPathInputEvent] = []
        events.reserveCapacity(eventCount)
        for _ in 0 ..< eventCount {
            _ = try cursor.readLittleEndianUInt32()
            let messageType = try cursor.readLittleEndianUInt16()
            switch messageType {
            case 0x0000:
                _ = try cursor.readLittleEndianUInt16()
                let toggleFlags = try cursor.readLittleEndianUInt32()
                events.append(.synchronize(toggleFlags: RDPToggleKeyFlags(rawValue: toggleFlags)))
            case 0x0004:
                let flags = try cursor.readLittleEndianUInt16()
                let code = try cursor.readLittleEndianUInt16()
                _ = try cursor.readLittleEndianUInt16()
                events.append(.scancode(code: code, flags: flags))
            case 0x0005:
                let flags = try cursor.readLittleEndianUInt16()
                let codeUnit = try cursor.readLittleEndianUInt16()
                _ = try cursor.readLittleEndianUInt16()
                events.append(.unicode(codeUnit: codeUnit, isReleased: flags & 0x8000 != 0))
            case 0x8001:
                let flags = try cursor.readLittleEndianUInt16()
                let x = try cursor.readLittleEndianUInt16()
                let y = try cursor.readLittleEndianUInt16()
                if flags & 0x0800 != 0 {
                    events.append(.pointerMove(x: x, y: y))
                } else if flags & 0x0200 != 0 {
                    events.append(.verticalWheel(rotation: wheelRotation(from: flags), x: x, y: y))
                } else if flags & 0x0400 != 0 {
                    events.append(.horizontalWheel(rotation: wheelRotation(from: flags), x: x, y: y))
                } else if let button = pointerButton(from: flags) {
                    events.append(.pointerButton(button: button, isDown: flags & 0x8000 != 0, x: x, y: y))
                } else {
                    throw MockKRDPServerError.invalidClientPDU
                }
            case 0x8002:
                let flags = try cursor.readLittleEndianUInt16()
                let x = try cursor.readLittleEndianUInt16()
                let y = try cursor.readLittleEndianUInt16()
                if flags & RDPPointerButton.extended1.pointerFlag != 0 {
                    events.append(.pointerButton(
                        button: .extended1,
                        isDown: flags & 0x8000 != 0,
                        x: x,
                        y: y
                    ))
                } else if flags & RDPPointerButton.extended2.pointerFlag != 0 {
                    events.append(.pointerButton(
                        button: .extended2,
                        isDown: flags & 0x8000 != 0,
                        x: x,
                        y: y
                    ))
                } else {
                    throw MockKRDPServerError.invalidClientPDU
                }
            default:
                throw MockKRDPServerError.invalidClientPDU
            }
        }

        guard cursor.remaining == 0 else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return events
    }

    static func displayControlLayoutSummary(from payload: Data) throws -> MockDisplayControlLayoutSummary? {
        guard let layout = try RDPDisplayControlMonitorLayoutPDU.parseIfPresent(from: payload) else {
            return nil
        }
        let primary: RDPDisplayControlMonitorLayout = layout.monitors.first(where: {
            $0.flags & RDPDisplayControlMonitorFlags.primary != 0
        }) ?? layout.monitors[0]
        return MockDisplayControlLayoutSummary(
            monitorCount: UInt32(layout.monitors.count),
            primaryWidth: primary.width,
            primaryHeight: primary.height,
            primaryDesktopScaleFactor: primary.desktopScaleFactor,
            primaryDeviceScaleFactor: primary.deviceScaleFactor
        )
    }

    static func dynamicCreateResponse(_ payload: Data) -> (channelID: UInt32, status: Int32)? {
        var cursor = ByteCursor(payload)
        guard let header = try? RDPDynamicVirtualChannelHeader(byte: cursor.readUInt8()),
              header.command == .create,
              let channelID = try? cursor.readDynamicVirtualChannelID(lengthCode: header.channelIDLength),
              let status = try? cursor.readLittleEndianUInt32(),
              cursor.remaining == 0
        else {
            return nil
        }
        return (channelID, Int32(bitPattern: status))
    }

    static func isDynamicCreateResponse(_ payload: Data, channelIDs: Set<UInt32>) -> Bool {
        guard payload.count >= 6 else {
            return false
        }

        do {
            var cursor = ByteCursor(payload)
            let header = try RDPDynamicVirtualChannelHeader(byte: cursor.readUInt8())
            guard header.command == .create else {
                return false
            }
            let channelID = try cursor.readDynamicVirtualChannelID(lengthCode: header.channelIDLength)
            guard channelIDs.contains(channelID),
                  cursor.remaining == 4
            else {
                return false
            }
            _ = try cursor.readLittleEndianUInt32()
            return true
        } catch {
            return false
        }
    }

    private static func pointerButton(from flags: UInt16) -> RDPPointerButton? {
        if flags & RDPPointerButton.left.pointerFlag != 0 {
            return .left
        }
        if flags & RDPPointerButton.right.pointerFlag != 0 {
            return .right
        }
        if flags & RDPPointerButton.middle.pointerFlag != 0 {
            return .middle
        }
        return nil
    }

    private static func wheelRotation(from flags: UInt16) -> Int {
        let encodedRotation = Int(flags & RDPPointerFlags.wheelRotationMask)
        return flags & RDPPointerFlags.wheelNegative == 0
            ? encodedRotation
            : encodedRotation - 0x0200
    }

    private static func shareDataPacket(
        pduType2: UInt8,
        payload: Data,
        pduSource: UInt16 = MockKRDPConstants.serverUserID
    ) -> Data {
        let userData = rdpShareDataPDUData(
            shareID: MockKRDPConstants.shareID,
            pduSource: pduSource,
            pduType2: pduType2,
            payload: payload
        )
        return mcsSendDataIndication(
            channelID: MockKRDPConstants.ioChannelID,
            userData: userData
        )
    }

    private static func staticVirtualChannelPacket(
        _ payload: Data,
        channelID: UInt16 = MockKRDPConstants.dynamicChannelID
    ) -> Data {
        mcsSendDataIndication(
            channelID: channelID,
            userData: RDPStaticVirtualChannelPDU(payload: payload).encodedUserData()
        )
    }

    private static func fragmentedStaticVirtualChannelPackets(
        _ payload: Data,
        chunkSizes: [Int],
        channelID: UInt16 = MockKRDPConstants.dynamicChannelID
    ) -> [Data] {
        var packets: [Data] = []
        var offset = 0
        var chunkIndex = 0
        while offset < payload.count {
            let requestedSize = chunkIndex < chunkSizes.count ? chunkSizes[chunkIndex] : payload.count - offset
            let chunkSize = min(requestedSize, payload.count - offset)
            var flags = RDPStaticVirtualChannelFlags.showProtocol
            if offset == 0 {
                flags |= RDPStaticVirtualChannelFlags.first
            }
            if offset + chunkSize == payload.count {
                flags |= RDPStaticVirtualChannelFlags.last
            }
            var userData = Data()
            userData.appendLittleEndianUInt32(UInt32(payload.count))
            userData.appendLittleEndianUInt32(flags)
            userData.append(payload.subdata(in: offset ..< offset + chunkSize))
            packets.append(mcsSendDataIndication(channelID: channelID, userData: userData))
            offset += chunkSize
            chunkIndex += 1
        }
        return packets
    }

    /// Wraps graphics messages in an uncompressed single RDP_SEGMENTED_DATA segment.
    private static func segmentedGraphicsData(_ messages: Data) -> Data {
        Data([0xE0, 0x04]) + messages
    }

    private static func graphicsDynamicPacket(_ payload: Data) -> Data {
        dynamicPacket(payload, channelID: MockKRDPConstants.graphicsDynamicChannelID)
    }

    /// `payload` as the DVC Data First and Data PDUs a client must reassemble, each in a
    /// virtual channel chunk of its own, for payloads larger than one PDU takes.
    private static func largeGraphicsDynamicPackets(_ payload: Data) -> [Data] {
        RDPDynamicVirtualChannelDataPacketizer(channelID: MockKRDPConstants.graphicsDynamicChannelID, payload: payload)
            .encodedPDUs()
            .map { staticVirtualChannelPacket($0) }
    }

    private static func compressedGraphicsDynamicPacket(_ payload: Data) -> Data {
        invalidCompressedGraphicsDynamicPacket(rdp8UncompressedBulkSegment(payload))
    }

    private static func compressedGraphicsDynamicFirstPacket(_ payload: Data, totalLength: UInt32? = nil) -> Data {
        let totalLength = totalLength ?? UInt32(payload.count)
        precondition(totalLength <= UInt16.max)
        var dynamicPayload = Data()
        dynamicPayload.appendUInt8(RDPDynamicVirtualChannelHeader(
            channelIDLength: dynamicVirtualChannelIDLengthCode(MockKRDPConstants.graphicsDynamicChannelID),
            sp: 1,
            command: .dataFirstCompressed
        ).encodedByte)
        dynamicPayload.appendDynamicVirtualChannelID(MockKRDPConstants.graphicsDynamicChannelID)
        dynamicPayload.appendLittleEndianUInt16(UInt16(totalLength))
        dynamicPayload.append(rdp8UncompressedBulkSegment(payload))
        return staticVirtualChannelPacket(dynamicPayload)
    }

    private static func invalidCompressedGraphicsDynamicPacket(_ payload: Data) -> Data {
        var dynamicPayload = Data()
        dynamicPayload.appendUInt8(RDPDynamicVirtualChannelHeader(
            channelIDLength: dynamicVirtualChannelIDLengthCode(MockKRDPConstants.graphicsDynamicChannelID),
            command: .dataCompressed
        ).encodedByte)
        dynamicPayload.appendDynamicVirtualChannelID(MockKRDPConstants.graphicsDynamicChannelID)
        dynamicPayload.append(payload)
        return staticVirtualChannelPacket(dynamicPayload)
    }

    private static func rdp8UncompressedBulkSegment(_ payload: Data) -> Data {
        var data = Data()
        data.appendUInt8(0xE0)
        data.appendUInt8(0x06)
        data.append(payload)
        return data
    }

    private static func softSyncRequest() -> Data {
        var payload = Data()
        payload.appendUInt8(RDPDynamicVirtualChannelHeader(command: .softSyncRequest).encodedByte)
        payload.appendUInt8(0)
        payload.appendLittleEndianUInt32(8)
        payload.appendLittleEndianUInt16(0x0001)
        payload.appendLittleEndianUInt16(0)
        return staticVirtualChannelPacket(payload)
    }

    private static func fragmentedGraphicsDynamicPackets(
        _ payload: Data,
        firstPayloadCount: Int? = nil,
        dataPayloadCount: Int = 37
    ) -> [Data] {
        let firstPayloadCount = firstPayloadCount ?? Int(dynamicVirtualChannelDataFirstPayloadLength(
            channelIDLengthCode: dynamicVirtualChannelIDLengthCode(MockKRDPConstants.graphicsDynamicChannelID),
            lengthCode: 1,
            totalLength: UInt32(payload.count)
        ))
        guard firstPayloadCount < payload.count else {
            return [graphicsDynamicPacket(payload)]
        }
        var packets: [Data] = [
            staticVirtualChannelPacket(dataFirstPayload(
                Data(payload.prefix(firstPayloadCount)),
                totalLength: UInt32(payload.count),
                channelID: MockKRDPConstants.graphicsDynamicChannelID
            )),
        ]

        var offset = firstPayloadCount
        while offset < payload.count {
            let count = min(dataPayloadCount, payload.count - offset)
            packets.append(dynamicPacket(
                payload.subdata(in: offset ..< offset + count),
                channelID: MockKRDPConstants.graphicsDynamicChannelID
            ))
            offset += count
        }
        return packets
    }

    private static func dataFirstPayload(_ payload: Data, totalLength: UInt32, channelID: UInt32) -> Data {
        precondition(totalLength <= UInt16.max)
        var data = Data()
        data.appendUInt8(RDPDynamicVirtualChannelHeader(
            channelIDLength: dynamicVirtualChannelIDLengthCode(channelID),
            sp: 1,
            command: .dataFirst
        ).encodedByte)
        data.appendDynamicVirtualChannelID(channelID)
        data.appendLittleEndianUInt16(UInt16(totalLength))
        data.append(payload)
        return data
    }

    private static func dynamicPacket(_ payload: Data, channelID: UInt32) -> Data {
        let dynamicPayload = RDPDynamicVirtualChannelDataPDU(
            channelID: channelID,
            payload: payload
        ).encoded()
        return staticVirtualChannelPacket(dynamicPayload)
    }

    static func dynamicCloseRequest(channelID: UInt32) -> Data {
        staticVirtualChannelPacket(RDPDynamicVirtualChannelClosePDU(channelID: channelID).encoded())
    }

    static func dynamicCreateRequest(channelID: UInt32, channelName: String) -> Data {
        var payload = Data()
        payload.appendUInt8(RDPDynamicVirtualChannelHeader(
            channelIDLength: dynamicVirtualChannelIDLengthCode(channelID),
            command: .create
        ).encodedByte)
        payload.appendDynamicVirtualChannelID(channelID)
        payload.append(Data(channelName.utf8))
        payload.appendUInt8(0)
        return staticVirtualChannelPacket(payload)
    }

    private static func createSurfaceMessage(
        surfaceID: UInt16 = 1,
        width: UInt16 = MockKRDPConstants.width,
        height: UInt16 = MockKRDPConstants.height
    ) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(surfaceID)
        payload.appendLittleEndianUInt16(width)
        payload.appendLittleEndianUInt16(height)
        payload.appendUInt8(0x20)
        return graphicsMessage(commandID: RDPGFXCommandID.createSurface, payload: payload)
    }

    private static func deleteSurfaceMessage(surfaceID: UInt16) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(surfaceID)
        return graphicsMessage(commandID: RDPGFXCommandID.deleteSurface, payload: payload)
    }

    private static func mapSurfaceToOutputMessage(surfaceID: UInt16, x: UInt32, y: UInt32) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(surfaceID)
        payload.appendLittleEndianUInt16(0)
        payload.appendLittleEndianUInt32(x)
        payload.appendLittleEndianUInt32(y)
        return graphicsMessage(commandID: RDPGFXCommandID.mapSurfaceToOutput, payload: payload)
    }

    private static func startFrameMessage(frameID: UInt32 = MockKRDPConstants.frameID) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt32(0)
        payload.appendLittleEndianUInt32(frameID)
        return graphicsMessage(commandID: RDPGFXCommandID.startFrame, payload: payload)
    }

    private static func wireToSurfaceMessage(
        surfaceID: UInt16 = 1,
        codecID: UInt16 = RDPGFXCodecID.avc420,
        pixelFormat: UInt8 = 0x20,
        destinationRect: RDPGFXRect16 = RDPGFXRect16(
            left: 0,
            top: 0,
            right: MockKRDPConstants.width,
            bottom: MockKRDPConstants.height
        ),
        bitmapData: Data = avc420BitmapStream()
    ) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(surfaceID)
        payload.appendLittleEndianUInt16(codecID)
        payload.appendUInt8(pixelFormat)
        payload.append(rectangleData(destinationRect))
        payload.appendLittleEndianUInt32(UInt32(bitmapData.count))
        payload.append(bitmapData)
        return graphicsMessage(commandID: RDPGFXCommandID.wireToSurface1, payload: payload)
    }

    private static func wireToSurface2Message(
        surfaceID: UInt16,
        codecID: UInt16,
        codecContextID: UInt32,
        pixelFormat: UInt8,
        bitmapData: Data
    ) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(surfaceID)
        payload.appendLittleEndianUInt16(codecID)
        payload.appendLittleEndianUInt32(codecContextID)
        payload.appendUInt8(pixelFormat)
        payload.appendLittleEndianUInt32(UInt32(bitmapData.count))
        payload.append(bitmapData)
        return graphicsMessage(commandID: RDPGFXCommandID.wireToSurface2, payload: payload)
    }

    private static func solidFillMessage(
        surfaceID: UInt16,
        color: [UInt8],
        rects: [RDPGFXRect16]
    ) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(surfaceID)
        payload.append(contentsOf: color)
        payload.appendLittleEndianUInt16(UInt16(rects.count))
        for rect in rects {
            payload.append(rectangleData(rect))
        }
        return graphicsMessage(commandID: RDPGFXCommandID.solidFill, payload: payload)
    }

    private static func surfaceToCacheMessage(
        surfaceID: UInt16,
        cacheKey: UInt64,
        cacheSlot: UInt16,
        sourceRect: RDPGFXRect16
    ) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(surfaceID)
        payload.appendLittleEndianUInt64(cacheKey)
        payload.appendLittleEndianUInt16(cacheSlot)
        payload.append(rectangleData(sourceRect))
        return graphicsMessage(commandID: RDPGFXCommandID.surfaceToCache, payload: payload)
    }

    private static func cacheToSurfaceMessage(
        cacheSlot: UInt16,
        surfaceID: UInt16,
        points: [RDPGFXPoint16]
    ) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(cacheSlot)
        payload.appendLittleEndianUInt16(surfaceID)
        payload.appendLittleEndianUInt16(UInt16(points.count))
        for point in points {
            payload.appendLittleEndianUInt16(UInt16(bitPattern: point.x))
            payload.appendLittleEndianUInt16(UInt16(bitPattern: point.y))
        }
        return graphicsMessage(commandID: RDPGFXCommandID.cacheToSurface, payload: payload)
    }

    private static func surfaceToSurfaceMessage(
        sourceSurfaceID: UInt16,
        destinationSurfaceID: UInt16,
        sourceRect: RDPGFXRect16,
        destinationPoint: RDPGFXPoint16? = nil
    ) -> Data {
        let point = destinationPoint ?? RDPGFXPoint16(x: Int16(sourceRect.left), y: Int16(sourceRect.top))
        var payload = Data()
        payload.appendLittleEndianUInt16(sourceSurfaceID)
        payload.appendLittleEndianUInt16(destinationSurfaceID)
        payload.append(rectangleData(sourceRect))
        payload.appendLittleEndianUInt16(1)
        payload.appendLittleEndianUInt16(UInt16(bitPattern: point.x))
        payload.appendLittleEndianUInt16(UInt16(bitPattern: point.y))
        return graphicsMessage(commandID: RDPGFXCommandID.surfaceToSurface, payload: payload)
    }

    private static func evictCacheEntryMessage(cacheSlot: UInt16) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(cacheSlot)
        return graphicsMessage(commandID: RDPGFXCommandID.evictCacheEntry, payload: payload)
    }

    private static func endFrameMessage(frameID: UInt32 = MockKRDPConstants.frameID) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt32(frameID)
        return graphicsMessage(commandID: RDPGFXCommandID.endFrame, payload: payload)
    }

    private static func zgfxMultipart(_ data: Data) -> Data {
        let firstCount = data.count / 2
        let first = Data(data.prefix(firstCount))
        let second = data.dropFirst(firstCount)
        var encoded = Data([0xE1])
        encoded.appendLittleEndianUInt16(2)
        encoded.appendLittleEndianUInt32(UInt32(data.count))
        encoded.appendLittleEndianUInt32(UInt32(first.count + 1))
        encoded.appendUInt8(0x04)
        encoded.append(first)
        encoded.appendLittleEndianUInt32(UInt32(second.count + 1))
        encoded.appendUInt8(0x04)
        encoded.append(second)
        return encoded
    }

    /// An AVC420 update: a keyframe (SPS, PPS and an IDR slice) or a P slice.
    private static func avc420BitmapStream(
        regions: [RDPGFXRect16] = [RDPGFXRect16(left: 0, top: 0, right: MockKRDPConstants.width, bottom: MockKRDPConstants.height)],
        isKeyframe: Bool = true
    ) -> Data {
        var data = Data()
        data.appendLittleEndianUInt32(UInt32(regions.count))
        for region in regions {
            data.append(rectangleData(region))
        }
        for _ in regions {
            data.appendUInt8(24)
            data.appendUInt8(90)
        }
        data.append(isKeyframe ? Data([
            0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x1F,
            0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C, 0x80,
            0x00, 0x00, 0x01, 0x65, 0x88,
        ]) : Data([0x00, 0x00, 0x00, 0x01, 0x41, 0x9A]))
        return data
    }
}

private extension Data {
    mutating func appendLicenseUnicodeString(_ value: String) {
        var bytes = Data()
        for codeUnit in value.utf16 {
            bytes.appendLittleEndianUInt16(codeUnit)
        }
        bytes.appendLittleEndianUInt16(0)
        appendLittleEndianUInt32(UInt32(bytes.count))
        append(bytes)
    }

    mutating func appendLicenseBlob(type: UInt16, payload: Data) {
        appendLittleEndianUInt16(type)
        appendLittleEndianUInt16(UInt16(payload.count))
        append(payload)
    }

    func containsNTLMChannelBindings(_ expectedValue: Data) -> Bool {
        var offset = 0
        while offset + 4 <= count {
            let avID = UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
            let length = Int(UInt16(self[offset + 2]) | UInt16(self[offset + 3]) << 8)
            offset += 4
            guard length <= count - offset else {
                return false
            }
            if avID == 0 {
                return false
            }
            if avID == 10,
               length == expectedValue.count,
               self[offset ..< offset + length].elementsEqual(expectedValue)
            {
                return true
            }
            offset += length
        }
        return false
    }
}

private extension ByteCursor {
    mutating func readLicenseBlob() throws -> (type: UInt16, data: Data) {
        let type = try readLittleEndianUInt16()
        let length = try Int(readLittleEndianUInt16())
        return (type, try readData(count: length))
    }
}

enum MockKRDPTLS {
    static func configuration(keyEnciphermentOnly: Bool = false) throws -> TLSConfiguration {
        let certificates = try keyEnciphermentOnly
            ? NIOSSLCertificate.fromPEMBytes(Array(keyEnciphermentOnlyCertificatePEM.utf8))
            : certificates()
        let privateKey = try NIOSSLPrivateKey(bytes: Array(privateKeyPEM.utf8), format: .pem)
        return TLSConfiguration.makeServerConfiguration(
            certificateChain: certificates.map { .certificate($0) },
            privateKey: .privateKey(privateKey)
        )
    }

    static func subjectPublicKey() throws -> Data {
        guard let certificate = try certificates().first else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return try RDPCredSSPCertificate.subjectPublicKey(
            fromCertificateDER: Data(certificate.toDERBytes())
        )
    }

    static func ntlmChannelBindingsHash() throws -> Data {
        guard let certificate = try certificates().first else {
            throw MockKRDPServerError.invalidClientPDU
        }
        return try RDPCredSSPCertificate.ntlmChannelBindingsHash(
            fromCertificateDER: Data(certificate.toDERBytes())
        )
    }

    static func rdpX509CertificateChain() throws -> Data {
        guard let certificate = try certificates().first else {
            throw MockKRDPServerError.invalidClientPDU
        }
        let certificateDER = Data(try certificate.toDERBytes())
        var chain = Data()
        chain.appendLittleEndianUInt32(2)
        chain.appendLittleEndianUInt32(UInt32(certificateDER.count))
        chain.append(certificateDER)
        chain.appendLittleEndianUInt32(UInt32(certificateDER.count))
        chain.append(certificateDER)
        chain.append(Data(repeating: 0, count: 16))
        var serverCertificate = Data()
        serverCertificate.appendLittleEndianUInt32(2)
        serverCertificate.append(chain)
        return serverCertificate
    }

    private static func certificates() throws -> [NIOSSLCertificate] {
        try NIOSSLCertificate.fromPEMBytes(Array(certificatePEM.utf8))
    }

    private static let certificatePEM = """
    -----BEGIN CERTIFICATE-----
    MIIDCTCCAfGgAwIBAgIUGA9DmuFCuF0rfQNVE8yBMUrixMkwDQYJKoZIhvcNAQEL
    BQAwFDESMBAGA1UEAwwJbG9jYWxob3N0MB4XDTI2MDYxMTA1MTcyMVoXDTM2MDYw
    ODA1MTcyMVowFDESMBAGA1UEAwwJbG9jYWxob3N0MIIBIjANBgkqhkiG9w0BAQEF
    AAOCAQ8AMIIBCgKCAQEAnzHzi0fY39RU7w2DrelHL+V2nQSPPiI8J4vJYvrkre5d
    xW92Tb2yOnW9qP3u3JMUx9UzS/YkLiRS0+d1npGdumO5Ui+Mm4jKt2BJIIc5LdSl
    dOS8DsbZe6TrZhlftgFgquqaMTi0Oc8gNrjHq7qoTyG0FayTQqFEMDYLkDlKPQyY
    8e0bldfF32SBWozPYzSv15QEjXRQByl5R0GDKP0p7dXvD+aLCrMBbqPqVH69Wv1D
    2q9fTK0lvTbiZIyi8+LU3hn+qa1FOJ55lNGeMnu8FQNA890tCik+HwvZVJ/wsUf7
    /oe7ppNudkozLEC97ebncgefMmMm7r4b6cxBX9rkKwIDAQABo1MwUTAdBgNVHQ4E
    FgQUieHycV/Z8lC3N4/QjGUYCw2CwJUwHwYDVR0jBBgwFoAUieHycV/Z8lC3N4/Q
    jGUYCw2CwJUwDwYDVR0TAQH/BAUwAwEB/zANBgkqhkiG9w0BAQsFAAOCAQEAMy/P
    BO5JpSoD0uHRfgkYwxGrqNPbcesAXyHtc0V3LprE9jatnpa7auKwC58wb0ZJakeN
    cu85YGpvhCJUr/X4eWnh77BOAPt3jrUwwq5Oy4kFjetcZiXHj0CYKRKCuBimx7vT
    /xjkifCTGcFkEf+EmJCWsA1Sdcdb++8xtGdwr9rjBkbJ0HmsYfsR20sOW8f+Odju
    GA/NBc4FjB1RHCmPb42tTxUx7FSjrABRfy1AERKnjvSwZoVEQXHY/K66rrsdmBWt
    z4YuDi9E2uHN4IxRSxVPCkjku9nzah0MjPfcRsnLQjfqnOSYe8sCrIEj+29xXyQS
    8wewUI+W+BPAKEpB8w==
    -----END CERTIFICATE-----
    """

    /// The same key, with key usage keyEncipherment and dataEncipherment only.
    private static let keyEnciphermentOnlyCertificatePEM = """
    -----BEGIN CERTIFICATE-----
    MIIC+DCCAeCgAwIBAgIUD/ogfkeIVwd1Q0mCLMdCsq4kZGYwDQYJKoZIhvcNAQEL
    BQAwFDESMBAGA1UEAwwJbG9jYWxob3N0MB4XDTI2MTAyOTA1MjA0MloXDTM2MTAy
    NjA1MjA0MlowFDESMBAGA1UEAwwJbG9jYWxob3N0MIIBIjANBgkqhkiG9w0BAQEF
    AAOCAQ8AMIIBCgKCAQEAnzHzi0fY39RU7w2DrelHL+V2nQSPPiI8J4vJYvrkre5d
    xW92Tb2yOnW9qP3u3JMUx9UzS/YkLiRS0+d1npGdumO5Ui+Mm4jKt2BJIIc5LdSl
    dOS8DsbZe6TrZhlftgFgquqaMTi0Oc8gNrjHq7qoTyG0FayTQqFEMDYLkDlKPQyY
    8e0bldfF32SBWozPYzSv15QEjXRQByl5R0GDKP0p7dXvD+aLCrMBbqPqVH69Wv1D
    2q9fTK0lvTbiZIyi8+LU3hn+qa1FOJ55lNGeMnu8FQNA890tCik+HwvZVJ/wsUf7
    /oe7ppNudkozLEC97ebncgefMmMm7r4b6cxBX9rkKwIDAQABo0IwQDAdBgNVHQ4E
    FgQUieHycV/Z8lC3N4/QjGUYCw2CwJUwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8B
    Af8EBAMCBDAwDQYJKoZIhvcNAQELBQADggEBAF6+pltc7jmeNxw4w632A1UQQRBF
    ShXLaEwtF5959LeNV7KY22cwQLTJ4Oe+4Vm58UwfMcsc/pZKKV91VdiVyFHmBXpQ
    sQ5LbxvudJ8abNeyBnYQY7oKnCjeOpfKIuBLvJBE0ydXYx2zvT8TPBPYKu9FZHOm
    KpKDlUYUIb39TTs2pBeCk0678owjET4/lbS6EG0LCcchfAjCBLbvfSkxCO20PMRQ
    7qC/IAlcdRwzd7iIxqwKwUnFVfVkB1iqdKqJ2cdKzii3Az2N51dsfLifdm9IQBYa
    EYyhZYr/cmaAsY4IJDNSLavKi+N3iqTtdEKYelnJxo2eHfltD6jJzB2i3sk=
    -----END CERTIFICATE-----
    """

    private static let privateKeyPEM = """
    -----BEGIN PRIVATE KEY-----
    MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCfMfOLR9jf1FTv
    DYOt6Ucv5XadBI8+Ijwni8li+uSt7l3Fb3ZNvbI6db2o/e7ckxTH1TNL9iQuJFLT
    53WekZ26Y7lSL4ybiMq3YEkghzkt1KV05LwOxtl7pOtmGV+2AWCq6poxOLQ5zyA2
    uMeruqhPIbQVrJNCoUQwNguQOUo9DJjx7RuV18XfZIFajM9jNK/XlASNdFAHKXlH
    QYMo/Snt1e8P5osKswFuo+pUfr1a/UPar19MrSW9NuJkjKLz4tTeGf6prUU4nnmU
    0Z4ye7wVA0Dz3S0KKT4fC9lUn/CxR/v+h7umk252SjMsQL3t5udyB58yYybuvhvp
    zEFf2uQrAgMBAAECggEABflegpD2q/R27EwQiS7Vug/QmYHgGKlsontJDaRzf0d2
    6cx0a+RwUzTmu8T6LF+xcIv14D+wPRil3Xsawd5rEeFhXs39mjsFVUf3icRchyjE
    vZQPFQR6iUmEf/deme265/V+RdYzHtXabdNI9iilQ+fBSOyKAv60S8h4OwUhxEd5
    wzwTLS21/vtY/AiFxRzjzr/fWMiQz6rYNHfRPKmgxyQLpNZ9Kvr061lDzir3/Ymo
    YpDunwvw+WhveiCPsfhJI+IourB3mZ41BPz1CN4XfNhRmqQYCMSMdsqIwUj8ziaT
    77xSVKbg9JlyFyFFevUcKtd70MEgcWQMUbM65vN9KQKBgQDXEk1jcPTWNJwm/j7I
    jko/i9b8p/nS+jlSd2mTW/wECk7p3WzBbuZTdA1TFjA1fgedQ4L/jBbESPuzF7KL
    XOvo6D3rCmZbhFqZ6d7XxQYsf0F4ExQ31/6JkP5e+u9llZTmF0VyDQsuKjRF+OvE
    ciDkco8R/YCxqa6x+5sUi7r6TQKBgQC9fYEdlcYbFYCDZR7aQanJNK836vvKSD42
    P0fIB6m/3NJSJyheDh6WoX0NQfkzpJRFk2SgNRGJzgTB57FeoNBARt+SoNa3Bimo
    6qzIRx62ZX/+knUIQkgjhYR1ehaq4g5XzTWfiiA48LcHRG10npUTgv6H5N2rkmkm
    LEbjXREkVwKBgBD02XMgob0Nss4EN5D6XvI5pT6QQ8sVfVV6IrHCi9EJuwUHNx7d
    Dn2/5ZkKY8yj3hfRDc/2DIl3M5kAIkyIi/T18oPIcx9+BOKjpLUgTIdPlSrRXkO0
    3NWdv+BfKma4719gsFH4o0wFec+We4gmc19vhMYnVXEsbqCLtMNe7OP1AoGBAKih
    EdAUQ3JC1lUYHja5DLGkEvI+ScigNczsz6JxP10g1IKLml7pTcta9wBfX7fXlKO+
    IWR5FZx/HLi6yZuenPU2nSvNuoayE0zhWtX4hJppBVi1WTT6V1xVK6Wn+pgkCAOW
    +Ut7DmXdwePTv1xy69OrVXv17lcLOkvgR016uxCNAoGANnPk41YIAc+apqvt7rZG
    mIil2And447Dff+ytXrsDPUtg2Ryb1G04DiKraFntQKXCDhVAZ85qWNFFJ+/0mA6
    fucv0LtJojVaqV9V//doxF1zOMo1AMDH/R+u+s7r7c0mdOp2WEUNtB6HeZDWfl4n
    ep2QGCMax2Iz/CIb9ZuH3hI=
    -----END PRIVATE KEY-----
    """
}
