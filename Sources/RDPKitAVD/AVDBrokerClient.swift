import Foundation
import RDPKit

/// Injectable HTTP transport for the AVD orchestration broker, defaulting to an ephemeral `URLSession`.
public struct RDPAVDHTTPClient: Sendable {
    public typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let handler: Handler

    public init(_ handler: @escaping Handler) {
        self.handler = handler
    }

    public static let urlSession = RDPAVDHTTPClient { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RDPAVDError.invalidResponse("non-HTTP response from AVD orchestration gateway")
        }
        return (data, httpResponse)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await handler(request)
    }
}

/// CamelCase JSON request body posted to `/api/arm/v2/connections` or `/api/v2/connections`.
public struct RDPAVDOrchestrationRequest: Encodable, Equatable, Sendable {
    public var application: String?
    public var loadBalanceInfo: String?
    public var ssoLogonToken: String?
    public var protocolConfig: String

    public init(
        application: String?,
        loadBalanceInfo: String?,
        ssoLogonToken: String? = nil,
        protocolConfig: String = RDPAVDBrokerClient.protocolConfigJSON
    ) {
        self.application = application
        self.loadBalanceInfo = loadBalanceInfo
        self.ssoLogonToken = ssoLogonToken
        self.protocolConfig = protocolConfig
    }

    private enum CodingKeys: String, CodingKey {
        case application
        case loadBalanceInfo
        case ssoLogonToken
        case protocolConfig
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // Encode optionals explicitly as null when nil, matching IronRDP/FreeRDP.
        try container.encode(application, forKey: .application)
        try container.encode(loadBalanceInfo, forKey: .loadBalanceInfo)
        try container.encode(ssoLogonToken, forKey: .ssoLogonToken)
        try container.encode(protocolConfig, forKey: .protocolConfig)
    }
}

/// CamelCase JSON response returned by the AVD orchestration broker.
public struct RDPAVDOrchestrationResponse: Decodable, Equatable, Sendable {
    public var gatewayLocation: String
    public var gatewayLoadBalancerToken: String?
    public var redirectedServerName: String?
    public var redirectedServerCert: String?
    public var redirectedAuthBlob: String?
    public var redirectedAuthGuid: String?
    public var redirectedUsername: String?
    public var logonCertEnabled: Bool?
    public var deviceId: String?
    public var deviceTenantId: String?
    public var udpPort: UInt16?
    public var shortpathIpAddress: String?

    public init(
        gatewayLocation: String,
        gatewayLoadBalancerToken: String? = nil,
        redirectedServerName: String? = nil,
        redirectedServerCert: String? = nil,
        redirectedAuthBlob: String? = nil,
        redirectedAuthGuid: String? = nil,
        redirectedUsername: String? = nil,
        logonCertEnabled: Bool? = nil,
        deviceId: String? = nil,
        deviceTenantId: String? = nil,
        udpPort: UInt16? = nil,
        shortpathIpAddress: String? = nil
    ) {
        self.gatewayLocation = gatewayLocation
        self.gatewayLoadBalancerToken = gatewayLoadBalancerToken
        self.redirectedServerName = redirectedServerName
        self.redirectedServerCert = redirectedServerCert
        self.redirectedAuthBlob = redirectedAuthBlob
        self.redirectedAuthGuid = redirectedAuthGuid
        self.redirectedUsername = redirectedUsername
        self.logonCertEnabled = logonCertEnabled
        self.deviceId = deviceId
        self.deviceTenantId = deviceTenantId
        self.udpPort = udpPort
        self.shortpathIpAddress = shortpathIpAddress
    }
}

/// Result of a successful AVD orchestration round-trip.
public struct RDPAVDBrokerResult: Equatable, Sendable {
    public var webSocketURL: URL
    public var webSocketHeaders: [RDPHTTPHeader]
    public var correlationID: String
    public var redirectedServerName: String?
    public var redirectedServerCertDER: Data?
    public var redirectedServerCertSHA256: String?
    public var redirectedPasswordCookie: Data?
    public var redirectedAuthGuid: String?
    public var redirectedUsername: String?
    public var response: RDPAVDOrchestrationResponse
}

/// Talks to the Azure Virtual Desktop orchestration endpoint (`POST /api/arm/v2/connections`
/// or `/api/v2/connections`): unauthenticated probe -> `WWW-Authenticate: Claims:...` ->
/// Entra token acquisition -> authenticated retry -> WebSocket + session host parameters.
public struct RDPAVDBrokerClient: Sendable {
    public static let userAgent = "com.microsoft.rdc.windows.msrdc.x64/1.2.5716.0 (WINDOWS; 10.0.26100.0)"
    public static let rdgClientGeneration = "Win32#1.2=7"
    public static let defaultClientID = "a85cf173-4192-42f8-81fa-777a763e6e2c"
    public static let defaultResource = "https://www.wvd.microsoft.com"
    public static let cp1Claims = #"{"access_token":{"xms_cc":{"values":["cp1"]}}}"#
    public static let protocolConfigJSON = #"{"ProtocolConfigVersion":1,"ClientType":"com.microsoft.rdc.windows.msrdc.x64","ClientVersion":"1.2.5716.0","TransportCapabilities":{"RDPLegacy":{"ProtocolVersion":"524305","SmilesVersion":"3","TurnCloningMode":2,"RendezvousMode":4},"NanoTransportStackPrototype":{"SupportedVersion":1,"SelectedVersion":1,"EnableDtlsPinning":false}},"SecurityCapabilities":{"SupportedAuthenticationProtocols":["CredSSP","RDSTLS","RDSAAD","StandardTLS"],"AuthOverConnectionControl":true,"RedirectedAuthentication":false}}"#

    public var httpClient: RDPAVDHTTPClient

    public init(httpClient: RDPAVDHTTPClient = .urlSession) {
        self.httpClient = httpClient
    }

    /// Builds the orchestration POST request (used for both the initial unauthenticated probe
    /// and the bearer-authenticated retry).
    public static func buildOrchestrationRequest(
        properties: RDPFileProperties,
        loadBalanceInfoOverride: String? = nil,
        ssoLogonToken: String? = nil,
        correlationID: String,
        bearerToken: String?
    ) throws -> URLRequest {
        guard let gatewayHostname = properties.gatewayHostname, !gatewayHostname.isEmpty else {
            throw RDPAVDError.missingGatewayHostname
        }
        let path = properties.armPath != nil ? "/api/arm/v2/connections" : "/api/v2/connections"
        guard let url = URL(string: "https://\(gatewayHostname)\(path)") else {
            throw RDPAVDError.invalidGatewayURL("https://\(gatewayHostname)\(path)")
        }

        let loadBalanceInfo = loadBalanceInfoOverride ?? properties.loadBalanceInfo
        let body = RDPAVDOrchestrationRequest(
            application: properties.remoteApplicationProgram,
            loadBalanceInfo: loadBalanceInfo,
            ssoLogonToken: ssoLogonToken,
            protocolConfig: Self.protocolConfigJSON
        )

        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.userAgent, forHTTPHeaderField: "X-MS-User-Agent")
        request.setValue(correlationID, forHTTPHeaderField: "x-ms-correlation-id")
        request.setValue(Self.rdgClientGeneration, forHTTPHeaderField: "RDG-Client-Generation")
        request.setValue("ContextualAccess", forHTTPHeaderField: "x-ms-ClientCapabilities")
        if let tenantID = properties.aadTenantID {
            request.setValue(tenantID, forHTTPHeaderField: "x-ms-tenant-id")
        }
        if let pool = properties.wvdEndpointPool {
            request.setValue("ms-wvd-hp:\(pool)", forHTTPHeaderField: "ms-wvd-activity-hint")
        }
        if let armPath = properties.armPath {
            let armPathB64 = Data(armPath.utf8).base64EncodedString()
            request.setValue(armPathB64, forHTTPHeaderField: "x-ms-opsarmpath64")
        }
        if let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Builds the HTTP headers sent on the AVD WebSocket upgrade request.
    public static func buildWebSocketHeaders(
        correlationID: String,
        loadBalancerCookie: String?,
        properties: RDPFileProperties
    ) -> [RDPHTTPHeader] {
        let bracketedCorrelationID = "{\(correlationID)}"
        var headers: [RDPHTTPHeader] = [
            RDPHTTPHeader(name: "RDG-Connection-Id", value: bracketedCorrelationID),
            RDPHTTPHeader(name: "RDG-Correlation-Id", value: bracketedCorrelationID),
            RDPHTTPHeader(name: "RDG-Auth-Scheme", value: "CONNID"),
            RDPHTTPHeader(name: "RDG-Client-Generation", value: Self.rdgClientGeneration),
        ]
        if let cookie = loadBalancerCookie, !cookie.isEmpty {
            headers.append(RDPHTTPHeader(name: "Cookie", value: cookie))
        }
        headers.append(RDPHTTPHeader(name: "x-ms-correlation-id", value: correlationID))
        if let pool = properties.wvdEndpointPool {
            headers.append(RDPHTTPHeader(name: "ms-wvd-activity-hint", value: "ms-wvd-hp:\(pool)"))
        }
        if let tenantID = properties.aadTenantID {
            headers.append(RDPHTTPHeader(name: "x-ms-tenant-id", value: tenantID))
        }
        if let armPath = properties.armPath {
            headers.append(RDPHTTPHeader(
                name: "x-ms-opsarmpath64",
                value: Data(armPath.utf8).base64EncodedString()
            ))
        }
        headers.append(RDPHTTPHeader(name: "User-Agent", value: Self.userAgent))
        headers.append(RDPHTTPHeader(name: "X-MS-User-Agent", value: Self.userAgent))
        return headers
    }

    /// Runs the two-step AVD orchestration flow (unauthenticated challenge probe, Entra token
    /// acquisition, authenticated retry) and decodes the response.
    public func orchestrate(
        properties: RDPFileProperties,
        loadBalanceInfoOverride: String? = nil,
        usernameHint: String? = nil,
        correlationID: String = UUID().uuidString.lowercased(),
        tokenProvider: RDPAVDTokenProvider
    ) async throws -> RDPAVDBrokerResult {
        let probeRequest = try Self.buildOrchestrationRequest(
            properties: properties,
            loadBalanceInfoOverride: loadBalanceInfoOverride,
            correlationID: correlationID,
            bearerToken: nil
        )
        let (_, probeResponse) = try await httpClient.send(probeRequest)

        var challenge = RDPAVDClaimsChallenge()
        if probeResponse.statusCode == 401,
           let wwwAuth = probeResponse.value(forHTTPHeaderField: "WWW-Authenticate"),
           let parsed = Self.parseClaimsChallenge(fromHeader: wwwAuth)
        {
            challenge = parsed
        }

        let rawAuthority: String
        if let challengeAuthority = challenge.authority, !challengeAuthority.isEmpty {
            rawAuthority = challengeAuthority
        } else if let tenantID = properties.aadTenantID {
            rawAuthority = "https://login.windows.net/\(tenantID)"
        } else {
            rawAuthority = "https://login.windows.net/common"
        }
        let authority = try RDPAVDProtocol.normalizeOAuthAuthority(rawAuthority)
        let clientID = challenge.clientID.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultClientID
        let resource = challenge.resource.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultResource
        let scope = "\(RDPAVDProtocol.scopeWithSuffix(resource, suffix: ".default")) offline_access openid profile"

        let tokenRequest = RDPAVDTokenRequest(
            authority: authority,
            clientID: clientID,
            scope: scope,
            claims: Self.cp1Claims,
            siteID: challenge.siteID,
            usernameHint: usernameHint.flatMap { $0.isEmpty ? nil : $0 }
        )
        let accessToken = try await tokenProvider(tokenRequest)
        guard !accessToken.isEmpty else {
            throw RDPAVDError.tokenUnavailable("no Microsoft Entra token for \(scope): sign in again")
        }

        let authRequest = try Self.buildOrchestrationRequest(
            properties: properties,
            loadBalanceInfoOverride: loadBalanceInfoOverride,
            correlationID: correlationID,
            bearerToken: accessToken
        )
        let (responseData, authResponse) = try await httpClient.send(authRequest)
        guard (200 ... 299).contains(authResponse.statusCode) else {
            let bodyText = String(data: responseData, encoding: .utf8) ?? ""
            throw RDPAVDError.httpError(statusCode: authResponse.statusCode, body: bodyText)
        }

        let response: RDPAVDOrchestrationResponse
        do {
            response = try JSONDecoder().decode(RDPAVDOrchestrationResponse.self, from: responseData)
        } catch {
            throw RDPAVDError.invalidResponse("failed to decode JSON: \(error.localizedDescription)")
        }

        let wsURL = try RDPAVDProtocol.webSocketURL(from: response.gatewayLocation)
        let wsHeaders = Self.buildWebSocketHeaders(
            correlationID: correlationID,
            loadBalancerCookie: response.gatewayLoadBalancerToken,
            properties: properties
        )
        let certDER = response.redirectedServerCert.flatMap(RDPAVDProtocol.decodeRedirectedServerCert)
        let certSHA256 = certDER.map(RDPAVDProtocol.certificateSHA256Fingerprint(of:))
        let passwordCookie = response.redirectedAuthBlob.flatMap(RDPAVDProtocol.decodeRedirectedAuthBlob)

        return RDPAVDBrokerResult(
            webSocketURL: wsURL,
            webSocketHeaders: wsHeaders,
            correlationID: correlationID,
            redirectedServerName: response.redirectedServerName.flatMap { $0.isEmpty ? nil : $0 },
            redirectedServerCertDER: certDER,
            redirectedServerCertSHA256: certSHA256,
            redirectedPasswordCookie: passwordCookie,
            redirectedAuthGuid: response.redirectedAuthGuid.flatMap { $0.isEmpty ? nil : $0 },
            redirectedUsername: response.redirectedUsername.flatMap { $0.isEmpty ? nil : $0 },
            response: response
        )
    }

    private static func parseClaimsChallenge(fromHeader header: String) -> RDPAVDClaimsChallenge? {
        if let parsed = RDPAVDClaimsChallenge.parse(header) {
            return parsed
        }
        // Handle comma-separated WWW-Authenticate header values if URLSession coalesced multiple headers.
        for segment in header.split(separator: ",") {
            if let parsed = RDPAVDClaimsChallenge.parse(String(segment)) {
                return parsed
            }
        }
        return nil
    }
}
