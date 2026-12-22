import Foundation

/// An HTTP header field sent on a WebSocket upgrade request.
public struct RDPHTTPHeader: Equatable, Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// Connects to the RDP server through a WebSocket tunnel carrying raw RDP bytes
/// from X.224 onward (such as an Azure Virtual Desktop gateway), instead of
/// direct TCP to `host`:`port`.
public struct RDPWebSocketTransportConfiguration: Equatable, Sendable {
    public var url: URL
    /// Additional HTTP headers sent on the WebSocket upgrade request.
    public var headers: [RDPHTTPHeader]
    /// When `true` (the default), verifies a `wss://` gateway's certificate
    /// against the system trust store. Ignored for `ws://`.
    public var verifiesGatewayTLS: Bool

    public init(
        url: URL,
        headers: [RDPHTTPHeader] = [],
        verifiesGatewayTLS: Bool = true
    ) {
        self.url = url
        self.headers = headers
        self.verifiesGatewayTLS = verifiesGatewayTLS
    }
}

/// When a connection's TLS handshake offers only TLS 1.2 RSA key exchange cipher suites, which
/// need only the keyEncipherment a server's certificate may limit itself to. RSA key exchange
/// has no forward secrecy: whoever later gets the server's private key can read a recorded
/// session.
public enum RDPLegacyRSAKeyExchange: String, Equatable, Sendable {
    /// Never: a certificate that refuses ECDHE ends the connection with
    /// ``RDPConnectionFailure/tlsKeyUsageIncorrect``.
    case never
    /// After a certificate refused ECDHE: the run connects again once, offering only RSA key
    /// exchange for the rest of it, Server Redirections included. The handshake failed before
    /// any credential was sent. A Server Redirection's target that refuses ECDHE ends the run
    /// with ``RDPConnectionFailure/tlsKeyUsageIncorrect`` instead: the application did not
    /// choose that server. ``RDPConnectionReport/usedLegacyRSAKeyExchange`` says when it was used.
    case fallback
    /// From the start.
    case always
}

public struct RDPConnectionConfiguration: Sendable, Equatable {
    public var host: String
    public var port: UInt16
    public var credentials: RDPCredentials?
    public var timeoutSeconds: Int
    /// How many times to try the TCP connect, ``connectRetryDelay`` seconds apart, while it
    /// fails before the server answers: the host or its network cannot be reached, it does not
    /// answer in time, or it fails without a category. 1, the default, tries once. On Apple
    /// platforms the first connection into the local network can fail as unreachable while the
    /// system asks the user to allow local network access, which a later try gets past. A
    /// refused connection, one the system does not permit, or a host name that does not
    /// resolve fails at once. Nothing has gone to the server when a TCP connect fails, so a
    /// Server Redirection's target is tried the same way. ``RDPConnectionReport/connectAttempt``
    /// says which try is under way, and ``RDPConnectionReport/nextConnectAttemptDate`` when the
    /// next one starts.
    public var connectAttempts = 1
    /// The seconds between connect attempts; see ``connectAttempts``.
    public var connectRetryDelay: TimeInterval = 1
    /// When a connection whose other end went silent is given up: after 60 seconds by default.
    public var tcpKeepalive = RDPTCPKeepalive()
    public var hideCertificateWarnings: Bool
    public var graphicsFrameCaptureLimit: Int?
    public var desktopWidth: UInt16
    public var desktopHeight: UInt16
    /// The scale the session starts at, in the Client Core Data ([MS-RDPBCGR] 2.2.1.3.2):
    /// desktopScaleFactor is clamped to 100-500 and deviceScaleFactor rounded to 100, 140
    /// or 180. Display Control can change it later.
    public var scaleFactors: RDPDisplayScaleFactors
    /// The desktop's physical size, sent with the scale factors; nil, or a size servers
    /// ignore (under 10 mm or over 10,000 mm), sends none.
    public var physicalSize: RDPDisplayPhysicalSize?
    /// The monitors the session starts with; nil starts one of desktopWidth x desktopHeight.
    /// They go in Client Monitor Data and Client Monitor Extended Data ([MS-RDPBCGR] 2.2.1.3.6,
    /// 2.2.1.3.10), and the desktop is their bounding box, up to the 32,766 pixels each way
    /// Client Monitor Data allows: Windows 11 and gnome-remote-desktop 51 start one of three
    /// 3840x2160 monitors at 11520x2160 (observed live). A server that does not accept extended
    /// client data blocks gets neither, and the session starts as without a layout. A layout
    /// whose monitors form separate groups is dropped, as Windows 11 makes one monitor of their
    /// bounding box; Display Control can ask for it once the session runs.
    public var monitorLayout: RDPMonitorLayout?
    /// Asks the server for its Monitor Layout PDU ([MS-RDPBCGR] 2.2.12.1) with no
    /// ``monitorLayout``, which asks for it anyway, by setting RNS_UD_CS_SUPPORT_MONITOR_LAYOUT_PDU
    /// in the Client Core Data. ``RDPConnectionReport/rdpMonitorLayout`` then holds the
    /// monitors the server sends. Windows 11 and gnome-remote-desktop 51 send the desktop they
    /// make; KRdp 6.8.1 sends the one the client asked for, 1280x720, while streaming a
    /// 3840x2400 monitor (observed live), so with RDPGFX a frame's
    /// ``RDPGraphicsFrameSnapshot/monitors`` are the ones to trust. Without RDPGFX frames carry the
    /// PDU's, so set this in an app that asks for several monitors through Display Control alone:
    /// xrdp 0.10.1 makes them for any client, but names them only to one that asked for the PDU.
    /// A ``remoteApp`` session always asks for it, as its windows' places count from the primary
    /// monitor.
    public var receivesServerMonitorLayout: Bool
    /// Asks the server for a keyframe after video fails to decode, which Windows 11 and
    /// gnome-remote-desktop send no other way: once the frame handler throws
    /// `RDPGraphicsFrameNotPresented` for a video frame, as
    /// ``RDPFrameDecodeCompletion/requirePresented()`` does, the session sends
    /// ``RDPDisplayControlSession/requestKeyframe()``'s layout, which keeps the desktop as it
    /// is, once Display Control is handed out. At most one every 3 seconds, and for each surface
    /// 3 until its video decodes again; ``RDPConnectionReport/rdpKeyframeRequestCount`` counts
    /// them all. Turn it off to ask in the app instead.
    public var recoversVideoWithLayoutResend: Bool
    /// Joins cliprdr. Joining sends the Format List [MS-RDPECLIP] 1.3.2.1 requires at startup, of
    /// what the client has published, empty until it publishes; Windows 11 takes that as the
    /// client's copy and empties the server's clipboard (observed live; gnome-remote-desktop 51
    /// keeps it). A client that must leave the server's clipboard alone, and can wait for a
    /// reconnect to share, keeps this off; `RDPClipboardSession.fetchesRemoteCopies` controls
    /// only what the client fetches.
    public var clipboardEnabled: Bool
    /// What `RDPClipboardSession.fetchesRemoteCopies` starts as, in each clipboard session a
    /// connection makes, a redirected one's too. Off, no copy of the server's is fetched until
    /// the client turns fetching on, which fetches the last copy announced meanwhile unless the
    /// client has published since: a client with sharing off fetches nothing, and one that
    /// decides on another thread, such as the main one, loses no copy that comes in between.
    public var clipboardFetchesRemoteCopies: Bool
    public var audioPlaybackEnabled: Bool
    public var earlyUserAuthorizationEnabled: Bool
    public var graphicsCapabilityProfile: RDPGraphicsCapabilityProfile
    public var storedClientLicense: RDPStoredClientLicense?
    /// An earlier session's ``RDPConnectionReport/rdpAutoReconnectCookie``, which asks the
    /// server to reconnect to that session ([MS-RDPBCGR] 5.5). It does not replace the
    /// credentials CredSSP needs.
    public var autoReconnectCookie: RDPAutoReconnectCookie?
    public var keyboardLayout: RDPKeyboardLayout
    public var keyboardType: RDPKeyboardType
    /// An OEM-dependent value; 0 for most keyboards.
    public var keyboardSubType: UInt32
    public var keyboardFunctionKeyCount: UInt32
    /// When TLS offers only RSA key exchange; `.never` by default. Some servers' RSA
    /// certificates allow keyEncipherment but not the digitalSignature that ECDHE key exchange
    /// needs, and the handshake with them fails with `KEY_USAGE_BIT_INCORRECT`.
    public var legacyRSAKeyExchange: RDPLegacyRSAKeyExchange
    /// Accepts a server that answers Network Level Authentication with CredSSP version 2, 3
    /// or 4. Those versions prove the TLS key by sealing the certificate's raw public key
    /// ([MS-CSSP] 3.1.5), so whoever presented the certificate gets data of its choosing
    /// sealed with the session key: the encryption oracle of CVE-2018-0886. Windows clients
    /// refuse those versions by default since the May 2018 update; servers without the March
    /// 2018 CredSSP update, such as an unpatched Windows 7 or Windows Server 2008 R2, still
    /// answer with them. Connect with this off. When a run fails with
    /// ``RDPConnectionFailure/legacyCredSSPVersion(version:)``, which happens before any
    /// credential is sent, ask the user, and connect again with it on only if they agree.
    /// It covers only the server connected to: a Server Redirection's target that answers
    /// below version 5 is refused with that failure, the report's
    /// ``RDPConnectionReport/redirectionDepth`` above 0, as the user never agreed to it.
    public var legacyCredSSP: Bool
    /// Local folders the server sees as drives. Sharing one joins the rdpsnd channel too.
    public var sharedDrives: [RDPSharedDrive]
    /// The name servers show for this client, in session lists, for per-device licensing
    /// and as the NTLM workstation of a Network Level Authentication logon: at most 15
    /// characters ([MS-RDPBCGR] 2.2.1.3.2). Control characters are dropped and a longer
    /// name is cut; with nothing left it is "RDPKIT".
    public var clientName: String
    /// When set, connects through a WebSocket tunnel carrying raw RDP bytes instead of direct TCP.
    public var webSocketTransport: RDPWebSocketTransportConfiguration?
    /// Additional Dynamic Virtual Channel names ([MS-RDPEDYC]) to accept when the server sends
    /// a DYNVC_CREATE_REQ. Traffic on these channels is delivered through `onDynamicChannelOpen`,
    /// `onDynamicChannelData`, and `onDynamicChannelClose` on ``RDPSessionClient``. Built-in
    /// channels (RDPGFX, DisplayControl, Audio) are always handled by RDPKit directly.
    public var customDynamicChannels: Set<String>
    /// Makes the session a RemoteApp session that starts this program: the server sends the
    /// program's windows in place of a desktop ([MS-RDPERP]), which `onRemoteAppEvent` describes.
    /// Nil, the default, asks for a desktop.
    ///
    /// The session ends with ``RDPConnectionFailure/remoteAppNotSupported`` on a server that runs
    /// no RemoteApps. The server has 30 seconds, or ``timeoutSeconds`` when that is longer, to
    /// start its side once the session activates, and again once the user has logged on; in
    /// between, with a picture shown, it has as long as the user takes at its logon screen or its
    /// other dialogs.
    ///
    /// A program the server cannot start ends the session with
    /// ``RDPConnectionFailure/remoteAppLaunch(result:)``, unless there is something else to see or
    /// the app has launched another program. While the server is at its logon or secure desktop,
    /// where it starts none, the launch waits; if it refuses one for another reason that can pass,
    /// RDPKit tries again for the same 30 seconds.
    ///
    /// A live session then goes on until the server or the app ends it. Nothing tells that a
    /// program has ended. Windows Server 2025 ends the session about 20 seconds after its last
    /// window has closed, and as long after it was locked with no program open; with Weston and xrdp
    /// it stays open (all observed live). Watch ``RDPRemoteAppEvent/windowDeleted(id:)`` and
    /// ``RDPRemoteAppEvent/notificationIconDeleted(id:)``, and disconnect a while after the last
    /// window to see and the last notification icon are gone. Hidden windows are none to see, nor
    /// are those of no width or height, which Windows always has.
    ///
    /// Weston answers every launch as a success and xrdp answers none, so a program that did not
    /// start shows only in that no window comes. xrdp starts its RemoteApp side only once it is sent
    /// a launch, which RDPKit does when its session's clipboard or sound speaks: an xrdp that allows
    /// neither channel shows its desktop instead, with no error.
    ///
    /// A run with a ``graphicsFrameCaptureLimit`` counts and records the frames that come while
    /// there is a window or notification icon to see. The first of them has as long as the server
    /// has to start its side, and as long again from then on.
    public var remoteApp: RDPRemoteApp?
    /// When ``remoteApp`` is launched; ``RDPRemoteAppLaunchCondition/always`` by default.
    public var remoteAppLaunchCondition: RDPRemoteAppLaunchCondition = .always
    /// What the app does itself with a RemoteApp session's windows; none by default.
    public var remoteAppFeatures: RDPRemoteAppFeatures = []
    /// How long the server has to start its side: Microsoft's client-side handshake timer is 30
    /// seconds ([MS-RDPERP] 3.1.2, note 28). Tests shorten it.
    var remoteAppStartSeconds = 30
    public var redirectionRoutingToken: Data?
    public var redirectionSessionID: UInt32?
    public var redirectionPasswordCookie: Data?
    /// Set after a Server Redirection that names a user or domain when no credentials are
    /// configured, such as on a server without Network Level Authentication where the user
    /// signed in at its logon screen: the Client Info PDU sends ``redirectionPasswordCookie``
    /// with this user name and domain. Its password is empty, and CredSSP never uses it.
    public var redirectionUser: RDPCredentials?
    /// Set after a Server Redirection whose password is PK-encrypted: the reconnect offers
    /// RDSTLS beside TLS and CredSSP, and authenticates with these when the target selects it.
    public var redirectionRDSTLSCredentials: RDPRDSTLSPasswordCredentials?
    public var redirectionDepth: Int
    /// Set once a Server Redirection named the host to connect to, rather than only a routing
    /// token for the configured one.
    public var redirectionNamedHost = false
    /// Set when the run connects again after the server's licensing failed with the stored
    /// license: neither `storedClientLicense` nor the provider's is presented.
    var omitsStoredClientLicense = false
    /// Set when the run connects again after the server's certificate refused ECDHE, with
    /// `legacyRSAKeyExchange` at `.fallback`.
    var fellBackToRSAKeyExchange = false

    /// Whether TLS offers only RSA key exchange.
    var offersOnlyRSAKeyExchange: Bool {
        legacyRSAKeyExchange == .always || fellBackToRSAKeyExchange
    }

    public init(
        host: String,
        port: UInt16 = 3389,
        credentials: RDPCredentials? = nil,
        timeoutSeconds: Int = 10,
        hideCertificateWarnings: Bool = false,
        graphicsFrameCaptureLimit: Int? = 1,
        desktopWidth: UInt16 = 1280,
        desktopHeight: UInt16 = 720,
        scaleFactors: RDPDisplayScaleFactors = RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100),
        physicalSize: RDPDisplayPhysicalSize? = nil,
        monitorLayout: RDPMonitorLayout? = nil,
        receivesServerMonitorLayout: Bool = false,
        recoversVideoWithLayoutResend: Bool = true,
        clipboardEnabled: Bool = true,
        clipboardFetchesRemoteCopies: Bool = true,
        audioPlaybackEnabled: Bool = false,
        earlyUserAuthorizationEnabled: Bool = false,
        graphicsCapabilityProfile: RDPGraphicsCapabilityProfile = .automatic,
        storedClientLicense: RDPStoredClientLicense? = nil,
        autoReconnectCookie: RDPAutoReconnectCookie? = nil,
        keyboardLayout: RDPKeyboardLayout = .unitedStates,
        keyboardType: RDPKeyboardType = .ibmEnhanced,
        keyboardSubType: UInt32 = 0,
        keyboardFunctionKeyCount: UInt32 = 12,
        legacyRSAKeyExchange: RDPLegacyRSAKeyExchange = .never,
        legacyCredSSP: Bool = false,
        sharedDrives: [RDPSharedDrive] = [],
        clientName: String = "RDPKIT",
        webSocketTransport: RDPWebSocketTransportConfiguration? = nil,
        customDynamicChannels: Set<String> = [],
        remoteApp: RDPRemoteApp? = nil
    ) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        self.credentials = credentials
        self.timeoutSeconds = max(1, timeoutSeconds)
        self.hideCertificateWarnings = hideCertificateWarnings
        self.graphicsFrameCaptureLimit = graphicsFrameCaptureLimit.map { min(120, max(1, $0)) }
        (self.desktopWidth, self.desktopHeight) = Self.validDesktopSize(width: desktopWidth, height: desktopHeight)
        self.scaleFactors = scaleFactors.clamped
        self.physicalSize = physicalSize?.isValid == true ? physicalSize : nil
        self.monitorLayout = Self.validMonitorLayout(monitorLayout)
        self.receivesServerMonitorLayout = receivesServerMonitorLayout
        self.recoversVideoWithLayoutResend = recoversVideoWithLayoutResend
        self.clipboardEnabled = clipboardEnabled
        self.clipboardFetchesRemoteCopies = clipboardFetchesRemoteCopies
        self.audioPlaybackEnabled = audioPlaybackEnabled
        self.earlyUserAuthorizationEnabled = earlyUserAuthorizationEnabled
        self.graphicsCapabilityProfile = graphicsCapabilityProfile
        self.storedClientLicense = storedClientLicense
        self.autoReconnectCookie = autoReconnectCookie
        self.keyboardLayout = keyboardLayout
        self.keyboardType = keyboardType
        self.keyboardSubType = keyboardSubType
        self.keyboardFunctionKeyCount = keyboardFunctionKeyCount
        self.legacyRSAKeyExchange = legacyRSAKeyExchange
        self.legacyCredSSP = legacyCredSSP
        self.sharedDrives = sharedDrives
        self.clientName = Self.validClientName(clientName)
        self.webSocketTransport = webSocketTransport
        self.customDynamicChannels = customDynamicChannels
        self.remoteApp = remoteApp
        self.redirectionRoutingToken = nil
        self.redirectionSessionID = nil
        self.redirectionPasswordCookie = nil
        self.redirectionUser = nil
        self.redirectionRDSTLSCredentials = nil
        self.redirectionDepth = 0
    }

    public init(
        target: RDPConnectionTarget,
        credentials: RDPCredentials? = nil,
        timeoutSeconds: Int = 10,
        hideCertificateWarnings: Bool = false,
        graphicsFrameCaptureLimit: Int? = 1,
        desktopSize: RDPDesktopSize,
        scaleFactors: RDPDisplayScaleFactors = RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100),
        physicalSize: RDPDisplayPhysicalSize? = nil,
        monitorLayout: RDPMonitorLayout? = nil,
        receivesServerMonitorLayout: Bool = false,
        recoversVideoWithLayoutResend: Bool = true,
        clipboardEnabled: Bool = true,
        clipboardFetchesRemoteCopies: Bool = true,
        audioPlaybackEnabled: Bool = false,
        earlyUserAuthorizationEnabled: Bool = false,
        graphicsCapabilityProfile: RDPGraphicsCapabilityProfile = .automatic,
        storedClientLicense: RDPStoredClientLicense? = nil,
        autoReconnectCookie: RDPAutoReconnectCookie? = nil,
        keyboardLayout: RDPKeyboardLayout = .unitedStates,
        keyboardType: RDPKeyboardType = .ibmEnhanced,
        keyboardSubType: UInt32 = 0,
        keyboardFunctionKeyCount: UInt32 = 12,
        legacyRSAKeyExchange: RDPLegacyRSAKeyExchange = .never,
        legacyCredSSP: Bool = false,
        sharedDrives: [RDPSharedDrive] = [],
        clientName: String = "RDPKIT",
        webSocketTransport: RDPWebSocketTransportConfiguration? = nil,
        customDynamicChannels: Set<String> = [],
        remoteApp: RDPRemoteApp? = nil
    ) {
        self.init(
            host: target.host,
            port: target.port,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            hideCertificateWarnings: hideCertificateWarnings,
            graphicsFrameCaptureLimit: graphicsFrameCaptureLimit,
            desktopWidth: desktopSize.width,
            desktopHeight: desktopSize.height,
            scaleFactors: scaleFactors,
            physicalSize: physicalSize,
            monitorLayout: monitorLayout,
            receivesServerMonitorLayout: receivesServerMonitorLayout,
            recoversVideoWithLayoutResend: recoversVideoWithLayoutResend,
            clipboardEnabled: clipboardEnabled,
            clipboardFetchesRemoteCopies: clipboardFetchesRemoteCopies,
            audioPlaybackEnabled: audioPlaybackEnabled,
            earlyUserAuthorizationEnabled: earlyUserAuthorizationEnabled,
            graphicsCapabilityProfile: graphicsCapabilityProfile,
            storedClientLicense: storedClientLicense,
            autoReconnectCookie: autoReconnectCookie,
            keyboardLayout: keyboardLayout,
            keyboardType: keyboardType,
            keyboardSubType: keyboardSubType,
            keyboardFunctionKeyCount: keyboardFunctionKeyCount,
            legacyRSAKeyExchange: legacyRSAKeyExchange,
            legacyCredSSP: legacyCredSSP,
            sharedDrives: sharedDrives,
            clientName: clientName,
            webSocketTransport: webSocketTransport,
            customDynamicChannels: customDynamicChannels,
            remoteApp: remoteApp
        )
    }

    public var identity: RDPConnectionIdentity {
        RDPConnectionIdentity(
            host: host,
            port: port,
            username: credentials?.username ?? "",
            domain: credentials?.domain
        )
    }

    public var displayName: String {
        identity.displayName
    }

    /// `name` without control characters or surrounding spaces, cut between characters to
    /// the 15 UTF-16 code units Client Core Data holds before its terminator; "RDPKIT" when
    /// nothing is left.
    static func validClientName(_ name: String) -> String {
        let characters = name.filter { character in
            !character.unicodeScalars.contains { $0.properties.generalCategory == .control }
        }
        var valid = ""
        for character in characters.trimmingCharacters(in: .whitespaces) {
            guard valid.utf16.count + character.utf16.count <= 15 else {
                break
            }
            valid.append(character)
        }
        valid = valid.trimmingCharacters(in: .whitespaces)
        return valid.isEmpty ? "RDPKIT" : valid
    }

    /// The size clamped to 640-8192 x 480-8192, as the initializer clamps desktopWidth and
    /// desktopHeight.
    static func validDesktopSize(width: UInt16, height: UInt16) -> (width: UInt16, height: UInt16) {
        (min(8192, max(640, width)), min(8192, max(480, height)))
    }

    /// `layout` when its monitors form one group. [MS-RDPBCGR] 2.2.1.3.6 does not rule out
    /// separate groups, but given them Windows 11 starts one monitor of their bounding box, and
    /// with the automatic graphics profile confirms RDPGFX with AVC_DISABLED and AVC_THINCLIENT
    /// together, which [MS-RDPEGFX] 2.2.3.6 forbids, so without AVC. Monitors touching only at
    /// a corner start as sent (observed live).
    static func validMonitorLayout(_ layout: RDPMonitorLayout?) -> RDPMonitorLayout? {
        guard let layout, layout.formsOneGroup else {
            return nil
        }
        return layout
    }

    /// The monitor layout to send at connect: none to a server that does not accept extended
    /// client data blocks ([MS-RDPBCGR] 2.2.1.3), and none that the initializer would drop,
    /// since it can be set after it.
    func connectionMonitorLayout(extendedClientDataSupported: Bool) -> RDPMonitorLayout? {
        extendedClientDataSupported ? Self.validMonitorLayout(monitorLayout) : nil
    }

    /// The keyboard the server assumes, as `RDPMacKeyboardLayout.current()` gives it: the
    /// layout, type and subtype together.
    public var keyboard: RDPKeyboard {
        get {
            RDPKeyboard(layout: keyboardLayout, type: keyboardType, subType: keyboardSubType)
        }
        set {
            keyboardLayout = newValue.layout
            keyboardType = newValue.type
            keyboardSubType = newValue.subType
        }
    }

    var clientKeyboard: RDPClientKeyboard {
        RDPClientKeyboard(
            layout: keyboardLayout,
            type: keyboardType,
            subType: keyboardSubType,
            functionKeyCount: keyboardFunctionKeyCount
        )
    }

    var staticVirtualChannels: [RDPStaticVirtualChannel] {
        var channels: [RDPStaticVirtualChannel] = [.drdynvc]
        if clipboardEnabled {
            channels.append(.cliprdr)
        }
        if audioPlaybackEnabled || !sharedDrives.isEmpty {
            channels.append(.rdpdr)
            // Windows 11 sends nothing on rdpdr unless rdpsnd is joined too (FreeRDP joins
            // a "fake" rdpsnd for drives). With audio off, RDPKit answers nothing on it.
            channels.append(.rdpsnd)
        } else if remoteApp != nil {
            // Beside the clipboard, which can be off here or on the server, one of the two channels
            // that tell when xrdp can be sent a launch.
            channels.append(.rdpsnd)
        }
        if remoteApp != nil {
            channels.append(.rail)
        }
        return channels
    }

    var negotiationRequest: RDPNegotiationRequest {
        var protocols: RDPSecurityProtocols = earlyUserAuthorizationEnabled
            ? [.tls, .credSSP, .credSSPWithEarlyUserAuth]
            : [.tls, .credSSP]
        // After a redirection with RDSTLS credentials, FreeRDP 3.32 asks for RDSTLS and,
        // when the target refuses it, connects again for CredSSP (nego_attempt_rdstls).
        // Offering both does that in one connection: a FreeRDP-based server with RDSTLS
        // security on selects it when it is offered (rdp_server_accept_nego), and
        // gnome-remote-desktop's handover daemon has it on (grd-session-rdp.c).
        if redirectionRDSTLSCredentials != nil {
            protocols.insert(.rdSTLS)
        }
        return RDPNegotiationRequest(requestedProtocols: protocols)
    }

    /// The credentials the Client Info PDU carries: the configured ones or, with none, the
    /// user a Server Redirection named for its password cookie.
    var clientInfoCredentials: RDPCredentials? {
        credentials ?? (redirectionPasswordCookie == nil ? nil : redirectionUser)
    }

    var connectionRequest: X224ConnectionRequest {
        X224ConnectionRequest(routingToken: redirectionRoutingToken, negotiationRequest: negotiationRequest)
    }

    var target: String {
        "\(host):\(port)"
    }
}
