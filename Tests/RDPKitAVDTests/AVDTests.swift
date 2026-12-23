import Foundation
import RDPKit
import RDPKitAVD
import Testing

// MARK: - Claims challenge parsing (ported from IronRDP)

@Test func parsesClaimsChallengeHeader() throws {
    let header = "Claims:Authority=https://login.windows.net/4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a;Client=a85cf173-4192-42f8-81fa-777a763e6e2c;Redirect=https://www.wvd.microsoft.com/webclient;Resource=https://www.wvd.microsoft.com;Site=501413"
    let challenge = try #require(RDPAVDClaimsChallenge.parse(header))
    #expect(challenge.authority == "https://login.windows.net/4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a")
    #expect(challenge.clientID == "a85cf173-4192-42f8-81fa-777a763e6e2c")
    #expect(challenge.resource == "https://www.wvd.microsoft.com")
    #expect(challenge.siteID == "501413")

    // Case-insensitive prefix and keys.
    let lower = try #require(RDPAVDClaimsChallenge.parse("  claims:authority=https://login.microsoftonline.com/common;client=abc;resource=https://example.com  "))
    #expect(lower.authority == "https://login.microsoftonline.com/common")
    #expect(lower.clientID == "abc")
    #expect(lower.resource == "https://example.com")
    #expect(lower.siteID == nil)

    // Non-Claims scheme returns nil.
    #expect(RDPAVDClaimsChallenge.parse("Bearer realm=\"example\"") == nil)
}

// MARK: - OAuth authority normalization & allowlist (ported from IronRDP)

@Test func normalizesOAuthAuthorityAndEnforcesMicrosoftAllowlist() throws {
    #expect(
        try RDPAVDProtocol.normalizeOAuthAuthority("https://login.windows.net/4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a/")
            == "https://login.microsoftonline.com/4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a"
    )
    #expect(
        try RDPAVDProtocol.normalizeOAuthAuthority("https://login.windows.net/")
            == "https://login.microsoftonline.com/common"
    )
    #expect(
        try RDPAVDProtocol.normalizeOAuthAuthority("https://login.microsoftonline.us/tenant-id")
            == "https://login.microsoftonline.us/tenant-id"
    )

    #expect(throws: RDPAVDError.untrustedOAuthAuthority("login.microsoftonline.com.evil.example")) {
        _ = try RDPAVDProtocol.normalizeOAuthAuthority("https://login.microsoftonline.com.evil.example/common")
    }
    #expect(throws: RDPAVDError.self) {
        _ = try RDPAVDProtocol.normalizeOAuthAuthority("http://login.microsoftonline.com/common")
    }
}

// MARK: - Certificate container & auth blob decoding (ported from IronRDP)

@Test func decodesRedirectedServerCertAndAuthBlobRoundTrip() throws {
    let certDER = Data([0x30, 0x82, 0x01, 0x0A, 0x02, 0x82, 0x01, 0x01, 0x00, 0xAB, 0xCD, 0xEF])
    let outerCertB64 = encodeRedirectedServerCert(certDER: certDER, prependOtherElement: false)
    #expect(RDPAVDProtocol.decodeRedirectedServerCert(outerCertB64) == certDER)

    // Container with a non-certificate element before the DER certificate element.
    let multiElementCertB64 = encodeRedirectedServerCert(certDER: certDER, prependOtherElement: true)
    #expect(RDPAVDProtocol.decodeRedirectedServerCert(multiElementCertB64) == certDER)

    // Nested UTF-16LE base64 auth blob.
    let cookie = Data("broker-auth-cookie-bytes".utf8)
    let innerCookieB64 = cookie.base64EncodedString()
    var cookieUTF16 = Data()
    for unit in innerCookieB64.utf16 {
        cookieUTF16.append(UInt8(unit & 0xFF))
        cookieUTF16.append(UInt8(unit >> 8))
    }
    let outerCookieB64 = cookieUTF16.base64EncodedString()
    #expect(RDPAVDProtocol.decodeRedirectedAuthBlob(outerCookieB64) == cookie)
}

@Test func decodesRedirectedAuthBlobRawBytesFallback() {
    let rawCookie = Data([0xFF, 0x00, 0xFE, 0x01, 0x80])
    let outerB64 = rawCookie.base64EncodedString()
    #expect(RDPAVDProtocol.decodeRedirectedAuthBlob(outerB64) == rawCookie)
    #expect(RDPAVDProtocol.decodeRedirectedAuthBlob("") == nil)
    #expect(RDPAVDProtocol.decodeRedirectedServerCert("") == nil)
}

// MARK: - https -> wss URL conversion

@Test func convertsGatewayLocationToWebSocketURL() throws {
    let wss = try RDPAVDProtocol.webSocketURL(
        from: "https://rdgateway-r1.wvd.microsoft.com/api/arm/v2/connections/ws?token=abc%2B123"
    )
    #expect(wss.scheme == "wss")
    #expect(wss.host == "rdgateway-r1.wvd.microsoft.com")
    #expect(wss.path == "/api/arm/v2/connections/ws")
    #expect(wss.query == "token=abc%2B123")

    let ws = try RDPAVDProtocol.webSocketURL(from: "http://127.0.0.1:8443/ws")
    #expect(ws.scheme == "ws")
    #expect(ws.port == 8443)

    #expect(throws: RDPAVDError.self) {
        _ = try RDPAVDProtocol.webSocketURL(from: "ftp://example.com/ws")
    }
}

// MARK: - .rdp subset parser

@Test func parsesAVDAndPlainRDPFiles() throws {
    let avdText = """
    full address:s:sessionhost.wvd.microsoft.com:3389
    gatewayhostname:s:afdfp-rdgateway-r1.wvd.microsoft.com
    gatewayusagemethod:i:1
    gatewaybrokeringtype:i:1
    loadbalanceinfo:s:tsv://MS Terminal Services Plugin.1.Pool
    aadtenantid:s:4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a
    armpath:s:/subscriptions/sub-1/resourceGroups/rg/providers/Microsoft.DesktopVirtualization/applicationgroups/ag
    wvd endpoint pool:s:pool-guid-123
    remoteapplicationprogram:s:||Desktop
    """
    let props = RDPFileProperties(parsing: avdText)
    #expect(props.isAVDBrokered)
    #expect(props.serverAddress?.host == "sessionhost.wvd.microsoft.com")
    #expect(props.serverAddress?.port == 3389)
    #expect(props.gatewayHostname == "afdfp-rdgateway-r1.wvd.microsoft.com")
    #expect(props.loadBalanceInfo == "tsv://MS Terminal Services Plugin.1.Pool")
    #expect(props.aadTenantID == "4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a")
    #expect(props.armPath == "/subscriptions/sub-1/resourceGroups/rg/providers/Microsoft.DesktopVirtualization/applicationgroups/ag")
    #expect(props.wvdEndpointPool == "pool-guid-123")
    #expect(props.remoteApplicationProgram == "||Desktop")

    // UTF-16LE with BOM
    let utf16File = "full address:s:desktop.example.com:3390\r\n"
    let utf16Data = try Data([0xFF, 0xFE]) + #require(utf16File.data(using: .utf16LittleEndian))
    let decoded = try #require(RDPFileProperties.decodeText(from: utf16Data))
    let plain = RDPFileProperties(parsing: decoded)
    #expect(!plain.isAVDBrokered)
    #expect(plain.serverAddress?.host == "desktop.example.com")
    #expect(plain.serverAddress?.port == 3390)
}

// MARK: - RemoteApp properties

/// The properties of a RemoteApp's file, as Remote Desktop Services writes them, make the program
/// to start. The server expands environment variables unless the file says otherwise.
@Test func rdpFileNamesItsRemoteApp() {
    let file = """
    full address:s:server.example.com
    remoteapplicationmode:i:1
    remoteapplicationname:s:WordPad (Contoso)
    remoteapplicationprogram:s:||WordPad
    remoteapplicationcmdline:s:"%TEMP%\\a b.rtf" /name:value
    alternate shell:s:||WordPad
    shell working directory:s:%USERPROFILE%\\Texts
    """
    let properties = RDPFileProperties(parsing: file)
    #expect(properties.remoteApplicationName == "WordPad (Contoso)")
    #expect(properties.remoteApp == RDPRemoteApp(
        program: "||WordPad",
        arguments: #""%TEMP%\a b.rtf" /name:value"#,
        workingDirectory: #"%USERPROFILE%\Texts"#,
        expandsArguments: true,
        expandsWorkingDirectory: true
    ))

    let locallyExpanded = RDPFileProperties(parsing: file + """

    remoteapplicationexpandcmdline:i:0
    remoteapplicationexpandworkingdir:i:0
    """)
    #expect(locallyExpanded.remoteApp?.expandsArguments == false)
    #expect(locallyExpanded.remoteApp?.expandsWorkingDirectory == false)

    // With nothing but the program, what `RDPRemoteApp` sends by default.
    let bare = RDPFileProperties(parsing: "remoteapplicationmode:i:1\nremoteapplicationprogram:s:||WordPad")
    #expect(bare.remoteApp == RDPRemoteApp(program: "||WordPad"))
}

/// A file for the program to open, as one double-clicked on the client, is its last argument, in
/// quotes when it has a space.
@Test func rdpFileNamesTheFileItsRemoteAppOpens() {
    func arguments(_ lines: String) -> String? {
        RDPFileProperties(parsing: "remoteapplicationmode:i:1\nremoteapplicationprogram:s:||WordPad\n" + lines).remoteApp?.arguments
    }
    let file = #"remoteapplicationfile:s:\\tsclient\C\My Texts\a.rtf"#
    #expect(RDPFileProperties(parsing: file).remoteApplicationFile == #"\\tsclient\C\My Texts\a.rtf"#)
    #expect(arguments(file) == #""\\tsclient\C\My Texts\a.rtf""#)
    #expect(arguments(file + "\nremoteapplicationcmdline:s:/p") == #"/p "\\tsclient\C\My Texts\a.rtf""#)
    #expect(arguments(#"remoteapplicationfile:s:C:\a.rtf"#) == #"C:\a.rtf"#)
    #expect(arguments(#"remoteapplicationfile:s:"C:\My Texts\a.rtf""#) == #""C:\My Texts\a.rtf""#)
    #expect(arguments("remoteapplicationfile:s:") == "")
}

/// Azure Virtual Desktop names a published desktop as it does a program, so only the mode says
/// which it is.
@Test(arguments: [
    "remoteapplicationprogram:s:||Desktop",
    "remoteapplicationmode:i:0\nremoteapplicationprogram:s:||WordPad",
    "remoteapplicationmode:i:1",
    "remoteapplicationmode:i:1\nremoteapplicationprogram:s:",
])
func rdpFileOfADesktopNamesNoRemoteApp(file: String) {
    #expect(RDPFileProperties(parsing: file).remoteApp == nil)
}

/// Only an app that says it shows a RemoteApp's windows gets a session without a desktop.
@Test func plainRdpFileStartsItsRemoteAppOnRequest() async throws {
    let file = """
    full address:s:server.example.com
    remoteapplicationmode:i:1
    remoteapplicationprogram:s:||WordPad
    """
    func configuration(startsRemoteApp: Bool) async throws -> RDPConnectionConfiguration {
        try await RDPAVDConnection.prepare(
            rdpFileText: file,
            username: "user",
            password: "secret",
            desktopWidth: 1280,
            desktopHeight: 720,
            startsRemoteApp: startsRemoteApp,
            tokenProvider: { _ in "" }
        ).configuration
    }

    #expect(try await configuration(startsRemoteApp: true).remoteApp == RDPRemoteApp(program: "||WordPad"))
    #expect(try await configuration(startsRemoteApp: false).remoteApp == nil)
}

// MARK: - Broker request headers, body, and full orchestration fixture

@Test func brokerSendsExpectedHeadersBodyAndBuildsAVDConfiguration() async throws {
    let certDER = Data([0x30, 0x82, 0x01, 0x0A, 0x01, 0x02, 0x03, 0x04])
    let expectedSHA256 = RDPAVDProtocol.certificateSHA256Fingerprint(of: certDER)
    let authCookie = Data("avd-password-cookie".utf8)
    let avdRDP = """
    full address:s:placeholder.wvd.microsoft.com
    gatewayhostname:s:rdgateway.wvd.microsoft.com
    gatewayusagemethod:i:1
    gatewaybrokeringtype:i:1
    loadbalanceinfo:s:tsv://MS Terminal Services Plugin.1.MyPool
    aadtenantid:s:4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a
    armpath:s:/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DesktopVirtualization/applicationgroups/ag
    wvd endpoint pool:s:my-pool-id
    """

    final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var requests: [URLRequest] = []
        var tokenRequests: [RDPAVDTokenRequest] = []
    }
    let recorder = Recorder()

    let brokerRespJSON = """
    {
      "gatewayLocation": "https://gw-node-1.wvd.microsoft.com/api/arm/v2/ws?session=42",
      "gatewayLoadBalancerToken": "ARRAffinity=abc123",
      "redirectedServerName": "avd-host-01.corp.example",
      "redirectedServerCert": "\(encodeRedirectedServerCert(certDER: certDER, prependOtherElement: false))",
      "redirectedAuthBlob": "\(encodeUTF16Base64(authCookie))",
      "redirectedAuthGuid": "00112233-4455-6677-8899-aabbccddeeff",
      "redirectedUsername": "alice@corp.example"
    }
    """

    let httpClient = RDPAVDHTTPClient { request in
        let attempt = recorder.lock.withLock { () -> Int in
            recorder.requests.append(request)
            return recorder.requests.count
        }
        let url = try #require(request.url)
        if attempt == 1 {
            let resp = try #require(HTTPURLResponse(
                url: url,
                statusCode: 401,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "WWW-Authenticate": "Claims:Authority=https://login.windows.net/4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a;Client=a85cf173-4192-42f8-81fa-777a763e6e2c;Resource=https://www.wvd.microsoft.com;Site=501413"
                ]
            ))
            return (Data(), resp)
        }
        let resp = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
        return (Data(brokerRespJSON.utf8), resp)
    }

    let prepared = try await RDPAVDConnection.prepare(
        rdpFileText: avdRDP,
        username: "alice@corp.example",
        password: "secret-password",
        desktopWidth: 1440,
        desktopHeight: 900,
        clientName: "Regi",
        broker: RDPAVDBrokerClient(httpClient: httpClient),
        tokenProvider: { request in
            recorder.lock.withLock { recorder.tokenRequests.append(request) }
            return "entra-access-token-1"
        }
    )

    // Verify both broker requests.
    let requests = recorder.lock.withLock { recorder.requests }
    #expect(requests.count == 2)
    let first = requests[0]
    let second = requests[1]
    #expect(first.url?.absoluteString == "https://rdgateway.wvd.microsoft.com/api/arm/v2/connections")
    #expect(first.httpMethod == "POST")
    #expect(first.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(first.value(forHTTPHeaderField: "Accept") == "application/json")
    #expect(first.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(first.value(forHTTPHeaderField: "User-Agent") == RDPAVDBrokerClient.userAgent)
    #expect(first.value(forHTTPHeaderField: "X-MS-User-Agent") == RDPAVDBrokerClient.userAgent)
    #expect(first.value(forHTTPHeaderField: "RDG-Client-Generation") == RDPAVDBrokerClient.rdgClientGeneration)
    #expect(first.value(forHTTPHeaderField: "x-ms-ClientCapabilities") == "ContextualAccess")
    #expect(first.value(forHTTPHeaderField: "x-ms-tenant-id") == "4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a")
    #expect(first.value(forHTTPHeaderField: "ms-wvd-activity-hint") == "ms-wvd-hp:my-pool-id")
    let expectedArmPathB64 = Data("/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DesktopVirtualization/applicationgroups/ag".utf8).base64EncodedString()
    #expect(first.value(forHTTPHeaderField: "x-ms-opsarmpath64") == expectedArmPathB64)
    let corrID = try #require(first.value(forHTTPHeaderField: "x-ms-correlation-id"))
    #expect(second.value(forHTTPHeaderField: "x-ms-correlation-id") == corrID)
    #expect(second.value(forHTTPHeaderField: "Authorization") == "Bearer entra-access-token-1")

    // Verify camelCase JSON body.
    let bodyData = try #require(first.httpBody)
    let bodyObj = try #require(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
    #expect(bodyObj["loadBalanceInfo"] as? String == "tsv://MS Terminal Services Plugin.1.MyPool")
    #expect(bodyObj["protocolConfig"] as? String == RDPAVDBrokerClient.protocolConfigJSON)
    #expect(bodyObj.keys.contains("application"))
    #expect(bodyObj.keys.contains("ssoLogonToken"))

    // Verify token request.
    let tokenReqs = recorder.lock.withLock { recorder.tokenRequests }
    #expect(tokenReqs.count == 1)
    #expect(tokenReqs[0].authority == "https://login.microsoftonline.com/4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a")
    #expect(tokenReqs[0].clientID == "a85cf173-4192-42f8-81fa-777a763e6e2c")
    #expect(tokenReqs[0].scope == "https://www.wvd.microsoft.com/.default offline_access openid profile")
    #expect(tokenReqs[0].claims == RDPAVDBrokerClient.cp1Claims)

    // Verify resulting RDPConnectionConfiguration.
    #expect(prepared.isAVDBrokered)
    #expect(prepared.configuration.host == "avd-host-01.corp.example")
    #expect(prepared.configuration.port == 3389)
    #expect(prepared.configuration.credentials == RDPCredentials(username: "alice@corp.example", password: "secret-password"))
    #expect(prepared.configuration.redirectionPasswordCookie == authCookie)
    #expect(prepared.configuration.redirectionSessionID == nil)
    #expect(prepared.configuration.redirectionRoutingToken == nil)
    #expect(prepared.configuration.earlyUserAuthorizationEnabled == true)
    #expect(prepared.configuration.clientName == "Regi")
    // Only the application's certificate handler checks the pin, so the warnings stay.
    #expect(!prepared.configuration.hideCertificateWarnings)
    #expect(prepared.expectedCertificateSHA256 == expectedSHA256)

    // Verify WebSocket transport URL & headers.
    let ws = try #require(prepared.configuration.webSocketTransport)
    #expect(ws.url.absoluteString == "wss://gw-node-1.wvd.microsoft.com/api/arm/v2/ws?session=42")
    let headerMap = Dictionary(uniqueKeysWithValues: ws.headers.map { ($0.name, $0.value) })
    #expect(headerMap["RDG-Connection-Id"] == "{\(corrID)}")
    #expect(headerMap["RDG-Correlation-Id"] == "{\(corrID)}")
    #expect(headerMap["RDG-Auth-Scheme"] == "CONNID")
    #expect(headerMap["RDG-Client-Generation"] == RDPAVDBrokerClient.rdgClientGeneration)
    #expect(headerMap["Cookie"] == "ARRAffinity=abc123")
    #expect(headerMap["x-ms-correlation-id"] == corrID)
    #expect(headerMap["ms-wvd-activity-hint"] == "ms-wvd-hp:my-pool-id")
    #expect(headerMap["x-ms-tenant-id"] == "4c5a5ec1-9ac5-4612-9b4c-6bed178bb65a")
    #expect(headerMap["x-ms-opsarmpath64"] == expectedArmPathB64)
    #expect(headerMap["User-Agent"] == RDPAVDBrokerClient.userAgent)
    #expect(headerMap["X-MS-User-Agent"] == RDPAVDBrokerClient.userAgent)

    // Verify certificate pinning handler accepts matching cert and rejects wrong cert.
    let cancel1 = RDPConnectionCancellation()
    let certHandler1 = prepared.makeCertificateHandler(cancellation: cancel1)
    certHandler1(RDPServerCertificateInfo(trusted: false, sha256: expectedSHA256, warnings: [], host: "avd-host-01.corp.example"))
    #expect(!cancel1.isCancelled)

    let cancel2 = RDPConnectionCancellation()
    final class RejectedBox: @unchecked Sendable {
        let lock = NSLock()
        var error: RDPAVDError?
    }
    let rejected = RejectedBox()
    let certHandler2 = prepared.makeCertificateHandler(cancellation: cancel2) { err in
        rejected.lock.withLock { rejected.error = err }
    }
    certHandler2(RDPServerCertificateInfo(trusted: false, sha256: "00:11:22", warnings: [], host: "avd-host-01.corp.example"))
    #expect(cancel2.isCancelled)
    #expect(rejected.lock.withLock { rejected.error } == .certificatePinMismatch(expected: expectedSHA256, actual: "00:11:22"))
}

@Test func brokerUsesNonARMPathWhenArmPathAbsentAndRebrokersOnRedirection() async throws {
    let cert1 = Data([0x30, 0x01, 0x01, 0x01])
    let cert2 = Data([0x30, 0x02, 0x02, 0x02])
    let avdRDP = """
    full address:s:initial.wvd.microsoft.com
    gatewayhostname:s:rdgateway.wvd.microsoft.com
    gatewayusagemethod:i:1
    gatewaybrokeringtype:i:1
    loadbalanceinfo:s:initial-lbi
    remoteapplicationmode:i:1
    remoteapplicationprogram:s:||WordPad
    """

    final class State: @unchecked Sendable {
        let lock = NSLock()
        var urls: [String] = []
        var lbis: [String?] = []
        var applications: [String?] = []
    }
    let state = State()

    let httpClient = RDPAVDHTTPClient { request in
        let call = state.lock.withLock { () -> Int in
            state.urls.append(request.url?.absoluteString ?? "")
            if let body = request.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            {
                state.lbis.append(obj["loadBalanceInfo"] as? String)
                state.applications.append(obj["application"] as? String)
            }
            return state.urls.count
        }
        let url = try #require(request.url)
        if call % 2 == 1 {
            let resp = try #require(HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil))
            return (Data(), resp)
        }
        let isSecondHop = call > 2
        let json = """
        {
          "gatewayLocation": "https://gw-\(isSecondHop ? "2" : "1").wvd.microsoft.com/ws",
          "redirectedServerName": "host-\(isSecondHop ? "2" : "1").corp.example",
          "redirectedServerCert": "\(encodeRedirectedServerCert(certDER: isSecondHop ? cert2 : cert1, prependOtherElement: false))"
        }
        """
        let resp = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
        return (Data(json.utf8), resp)
    }

    let prepared = try await RDPAVDConnection.prepare(
        rdpFileText: avdRDP,
        username: "bob",
        password: "pw",
        desktopWidth: 1280,
        desktopHeight: 720,
        startsRemoteApp: true,
        broker: RDPAVDBrokerClient(httpClient: httpClient),
        tokenProvider: { _ in "tok" }
    )

    #expect(prepared.configuration.remoteApp == RDPRemoteApp(program: "||WordPad"))
    #expect(state.lock.withLock { state.urls.first } == "https://rdgateway.wvd.microsoft.com/api/v2/connections")
    #expect(prepared.expectedCertificateSHA256 == RDPAVDProtocol.certificateSHA256Fingerprint(of: cert1))

    // Simulate a Server Redirection PDU on a blocking thread (as RDPSessionClient does).
    let handler = try #require(prepared.onServerRedirection)
    let pdu = RDPServerRedirection(
        sessionID: 9,
        targetHost: "ignored-direct-target.local",
        loadBalanceInfo: Data("Cookie: msts=redirected-lbi\r\n".utf8)
    )
    var configuration = prepared.configuration
    configuration.tcpKeepalive = RDPTCPKeepalive(idleSeconds: 10, unacknowledgedDataTimeoutSeconds: 15)
    let nextConfig = try await Task.detached { [configuration] in
        try handler(configuration, pdu)
    }.value
    let redirected = try #require(nextConfig)

    #expect(redirected.host == "host-2.corp.example")
    #expect(redirected.port == 3389)
    #expect(redirected.webSocketTransport?.url.absoluteString == "wss://gw-2.wvd.microsoft.com/ws")
    #expect(redirected.redirectionSessionID == 9)
    #expect(redirected.redirectionDepth == 1)
    #expect(redirected.tcpKeepalive == configuration.tcpKeepalive)
    #expect(redirected.remoteApp == RDPRemoteApp(program: "||WordPad"))
    #expect(state.lock.withLock { state.applications } == Array(repeating: "||WordPad", count: 4))
    #expect(!redirected.hideCertificateWarnings)
    #expect(prepared.expectedCertificateSHA256 == RDPAVDProtocol.certificateSHA256Fingerprint(of: cert2))
    #expect(state.lock.withLock { state.lbis.last ?? nil } == "Cookie: msts=redirected-lbi")
}

@Test func plainRDPFileReturnsDirectTCPConfigurationAndMissingAddressFails() async throws {
    let plainRDP = "full address:s:10.0.0.5:3391\nscreen mode id:i:2\n"
    let prepared = try await RDPAVDConnection.prepare(
        rdpFileText: plainRDP,
        username: "alice",
        password: "pw",
        desktopWidth: 1024,
        desktopHeight: 768,
        tokenProvider: { _ in
            Issue.record("plain .rdp must not call tokenProvider")
            return ""
        }
    )
    #expect(!prepared.isAVDBrokered)
    #expect(prepared.configuration.host == "10.0.0.5")
    #expect(prepared.configuration.port == 3391)
    #expect(prepared.configuration.webSocketTransport == nil)
    #expect(prepared.onServerRedirection == nil)
    #expect(prepared.expectedCertificateSHA256 == nil)

    do {
        _ = try await RDPAVDConnection.prepare(
            rdpFileText: "screen mode id:i:1\n",
            username: "alice",
            password: "pw",
            desktopWidth: 800,
            desktopHeight: 600,
            tokenProvider: { _ in "" }
        )
        Issue.record("expected missingServerAddress error")
    } catch let error as RDPAVDError {
        #expect(error == .missingServerAddress)
        #expect((error.errorDescription ?? "").contains("server address"))
    }
}

// MARK: - Fixture helpers

private func encodeRedirectedServerCert(certDER: Data, prependOtherElement: Bool) -> String {
    var container = Data()
    if prependOtherElement {
        appendLE32(&container, 99) // non-certificate element type
        appendLE32(&container, 1)
        appendLE32(&container, 3)
        container.append(contentsOf: [0x01, 0x02, 0x03])
    }
    appendLE32(&container, RDPAVDProtocol.elementTypeCertificate)
    appendLE32(&container, RDPAVDProtocol.encodingTypeASN1DER)
    appendLE32(&container, UInt32(certDER.count))
    container.append(certDER)
    return encodeUTF16Base64(container, nullTerminate: true)
}

private func encodeUTF16Base64(_ payload: Data, nullTerminate: Bool = false) -> String {
    let innerB64 = payload.base64EncodedString()
    var utf16 = Data()
    for unit in innerB64.utf16 {
        utf16.append(UInt8(unit & 0xFF))
        utf16.append(UInt8(unit >> 8))
    }
    if nullTerminate {
        utf16.append(contentsOf: [0, 0])
    }
    return utf16.base64EncodedString()
}

private func appendLE32(_ data: inout Data, _ value: UInt32) {
    data.append(UInt8(value & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 24) & 0xFF))
}
