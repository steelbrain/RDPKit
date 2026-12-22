import Foundation
import RDPKit

/// A ready-to-connect RDP configuration produced from a `.rdp` file, along with the
/// server-redirection handler and dynamically updated session-host certificate pin
/// (for AVD sessions).
public struct RDPAVDPreparedConnection: Sendable {
    /// Leaves `hideCertificateWarnings` off: only the application's `makeCertificateHandler`
    /// checks the session host's self-signed certificate, against the broker's pin.
    public var configuration: RDPConnectionConfiguration
    public var isAVDBrokered: Bool
    /// Pass to ``RDPSessionClient/run`` or ``RDPSessionClient/connect`` as `onServerRedirection`
    /// so Server Redirection PDUs re-broker through the AVD gateway and refresh the certificate pin.
    /// `nil` for plain (non-AVD) `.rdp` files.
    public var onServerRedirection: RDPServerRedirectionHandler?
    private let pinnedCertificateSHA256Box: PinnedCertificateBox

    init(
        configuration: RDPConnectionConfiguration,
        isAVDBrokered: Bool,
        onServerRedirection: RDPServerRedirectionHandler?,
        pinnedCertificateSHA256Box: PinnedCertificateBox
    ) {
        self.configuration = configuration
        self.isAVDBrokered = isAVDBrokered
        self.onServerRedirection = onServerRedirection
        self.pinnedCertificateSHA256Box = pinnedCertificateSHA256Box
    }

    /// The expected lowercase colon-separated SHA-256 fingerprint of the session host's leaf
    /// certificate, updated automatically if a Server Redirection PDU re-brokers to a new host.
    public var expectedCertificateSHA256: String? {
        pinnedCertificateSHA256Box.value
    }

    /// Checks a presented TLS certificate against the broker's pinned certificate, returning a
    /// mismatch error if a pin is active and does not match, or `nil` when accepted.
    public func certificatePinMismatch(for certificate: RDPServerCertificateInfo) -> RDPAVDError? {
        guard let expected = pinnedCertificateSHA256Box.value else {
            return nil
        }
        let actual = certificate.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard actual == expected else {
            return .certificatePinMismatch(expected: expected, actual: certificate.sha256)
        }
        return nil
    }

    /// Builds an `onCertificate` handler for `RDPSessionClient.run` that enforces the broker's
    /// certificate pin before any credentials are sent, cancelling `cancellation` on mismatch.
    public func makeCertificateHandler(
        cancellation: RDPConnectionCancellation,
        onRejected: (@Sendable (RDPAVDError) -> Void)? = nil
    ) -> RDPServerCertificateHandler {
        let pinBox = pinnedCertificateSHA256Box
        return { certificate in
            guard let expected = pinBox.value else {
                return
            }
            let actual = certificate.sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if actual != expected {
                let error = RDPAVDError.certificatePinMismatch(expected: expected, actual: certificate.sha256)
                onRejected?(error)
                cancellation.cancel()
            }
        }
    }
}

/// Turns a `.rdp` file, Windows credentials, desktop size, and Entra token provider into a
/// configured `RDPConnectionConfiguration` (brokered over WebSocket for AVD, or direct TCP
/// for plain `.rdp` files).
public enum RDPAVDConnection {
    /// Prepares a connection configuration from `.rdp` text.
    ///
    /// - For AVD-brokered `.rdp` files (`gatewaybrokeringtype:i:1` with `gatewayhostname`):
    ///   runs the AVD orchestration broker, configures the WebSocket transport, sets host to
    ///   `redirectedServerName:3389`, attaches the decoded password cookie for Client Info,
    ///   keeps `redirectionSessionID` as `nil`, records the broker's pinned certificate SHA-256,
    ///   and builds an `onServerRedirection` handler that re-brokers on Server Redirection PDUs.
    /// - For plain `.rdp` files: returns a direct TCP configuration to `full address`.
    ///
    /// With `startsRemoteApp`, a file for a RemoteApp (`RDPFileProperties.remoteApp`) sets the
    /// configuration's `remoteApp`, so the session shows the program's windows and no desktop.
    /// Pass it only in an app that shows them. Without it such a file connects as any other.
    public static func prepare(
        rdpFileText: String,
        username: String,
        password: String,
        desktopWidth: UInt16,
        desktopHeight: UInt16,
        clientName: String = "RDPKIT",
        timeoutSeconds: Int = 30,
        clipboardEnabled: Bool = true,
        earlyUserAuthorizationEnabled: Bool = true,
        autoReconnectCookie: RDPAutoReconnectCookie? = nil,
        startsRemoteApp: Bool = false,
        broker: RDPAVDBrokerClient = RDPAVDBrokerClient(),
        tokenProvider: @escaping RDPAVDTokenProvider
    ) async throws -> RDPAVDPreparedConnection {
        let properties = RDPFileProperties(parsing: rdpFileText)
        let remoteApp = startsRemoteApp ? properties.remoteApp : nil
        let effectiveUsername = username.isEmpty ? (properties.username ?? "") : username
        let pinBox = PinnedCertificateBox(nil)

        guard properties.isAVDBrokered else {
            guard let address = properties.serverAddress else {
                throw RDPAVDError.missingServerAddress
            }
            let credentials: RDPCredentials? = effectiveUsername.isEmpty && password.isEmpty
                ? nil
                : RDPCredentials(username: effectiveUsername, password: password)
            let config = RDPConnectionConfiguration(
                host: address.host,
                port: address.port,
                credentials: credentials,
                timeoutSeconds: timeoutSeconds,
                hideCertificateWarnings: false,
                graphicsFrameCaptureLimit: nil,
                desktopWidth: desktopWidth,
                desktopHeight: desktopHeight,
                clipboardEnabled: clipboardEnabled,
                earlyUserAuthorizationEnabled: earlyUserAuthorizationEnabled,
                autoReconnectCookie: autoReconnectCookie,
                clientName: clientName,
                remoteApp: remoteApp
            )
            return RDPAVDPreparedConnection(
                configuration: config,
                isAVDBrokered: false,
                onServerRedirection: nil,
                pinnedCertificateSHA256Box: pinBox
            )
        }

        let initialResult = try await broker.orchestrate(
            properties: properties,
            loadBalanceInfoOverride: nil,
            usernameHint: effectiveUsername,
            tokenProvider: tokenProvider
        )
        pinBox.value = initialResult.redirectedServerCertSHA256

        let fallbackHost = properties.serverAddress?.host
        guard let targetHost = initialResult.redirectedServerName ?? fallbackHost, !targetHost.isEmpty else {
            throw RDPAVDError.missingServerAddress
        }

        let resolvedUsername = initialResult.redirectedUsername ?? effectiveUsername
        let credentials = RDPCredentials(username: resolvedUsername, password: password)

        let redirectHandler = makeRedirectionHandler(
            properties: properties,
            password: password,
            broker: broker,
            tokenProvider: tokenProvider,
            pinBox: pinBox
        )

        var config = RDPConnectionConfiguration(
            host: targetHost,
            port: 3389,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            graphicsFrameCaptureLimit: nil,
            desktopWidth: desktopWidth,
            desktopHeight: desktopHeight,
            clipboardEnabled: clipboardEnabled,
            earlyUserAuthorizationEnabled: earlyUserAuthorizationEnabled,
            autoReconnectCookie: autoReconnectCookie,
            clientName: clientName,
            webSocketTransport: RDPWebSocketTransportConfiguration(
                url: initialResult.webSocketURL,
                headers: initialResult.webSocketHeaders,
                verifiesGatewayTLS: true
            ),
            remoteApp: remoteApp
        )
        config.redirectionSessionID = nil
        config.redirectionPasswordCookie = initialResult.redirectedPasswordCookie
        config.redirectionRoutingToken = nil
        config.redirectionNamedHost = true

        return RDPAVDPreparedConnection(
            configuration: config,
            isAVDBrokered: true,
            onServerRedirection: redirectHandler,
            pinnedCertificateSHA256Box: pinBox
        )
    }

    private static func makeRedirectionHandler(
        properties: RDPFileProperties,
        password: String,
        broker: RDPAVDBrokerClient,
        tokenProvider: @escaping RDPAVDTokenProvider,
        pinBox: PinnedCertificateBox
    ) -> RDPServerRedirectionHandler {
        { current, redirection in
            guard !redirection.noRedirect else {
                return nil
            }
            let loadBalanceInfoOverride = redirection.loadBalanceInfo.flatMap(decodeLoadBalanceInfoString)
            let usernameHint = redirection.username ?? current.credentials?.username ?? properties.username

            let brokerResult = try runBlocking {
                try await broker.orchestrate(
                    properties: properties,
                    loadBalanceInfoOverride: loadBalanceInfoOverride,
                    usernameHint: usernameHint,
                    tokenProvider: tokenProvider
                )
            }

            // Update the pinned certificate: prefer the new broker response's cert, then the
            // redirection PDU's targetCertificate container, then keep the prior hop's pin.
            let pduCertSHA256 = redirection.targetCertificate
                .flatMap(RDPAVDProtocol.extractCertificateDER(fromContainer:))
                .map(RDPAVDProtocol.certificateSHA256Fingerprint(of:))
            if let nextPin = brokerResult.redirectedServerCertSHA256 ?? pduCertSHA256 {
                pinBox.value = nextPin
            }

            var next = current
            next.host = brokerResult.redirectedServerName ?? redirection.targetHost ?? current.host
            next.port = 3389
            next.webSocketTransport = RDPWebSocketTransportConfiguration(
                url: brokerResult.webSocketURL,
                headers: brokerResult.webSocketHeaders,
                verifiesGatewayTLS: true
            )
            next.redirectionRoutingToken = nil
            // Never request session 0 (admin session); leave nil when PDU sessionID is 0.
            next.redirectionSessionID = redirection.sessionID == 0 ? nil : redirection.sessionID
            next.redirectionPasswordCookie = brokerResult.redirectedPasswordCookie ?? redirection.passwordCookie
            next.redirectionNamedHost = true
            next.redirectionDepth = current.redirectionDepth + 1

            let nextUsername = brokerResult.redirectedUsername ?? redirection.username ?? current.credentials?.username
            if let nextUsername {
                next.credentials = RDPCredentials(
                    username: nextUsername,
                    domain: redirection.domain ?? current.credentials?.domain,
                    password: password
                )
            }
            return next
        }
    }

    private static func decodeLoadBalanceInfoString(_ data: Data) -> String? {
        var bytes = data
        while let last = bytes.last, last == 0x00 || last == 0x0A || last == 0x0D {
            bytes.removeLast()
        }
        guard !bytes.isEmpty, let text = String(data: bytes, encoding: .utf8) else {
            return nil
        }
        return text
    }
}

final class PinnedCertificateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String?

    init(_ value: String?) {
        storage = value
    }

    var value: String? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class BlockingResultBox<Value>: @unchecked Sendable {
    var result: Result<Value, Error>?
}

/// Bridges an async call onto the synchronous connection thread of `RDPSessionClient.run`.
/// Must only be called from a dedicated blocking thread, never the main thread or Swift concurrency pool.
private func runBlocking<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
    let box = BlockingResultBox<T>()
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        do {
            box.result = .success(try await work())
        } catch {
            box.result = .failure(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    guard let result = box.result else {
        throw RDPAVDError.invalidResponse("redirect re-brokering completed without a result")
    }
    return try result.get()
}
