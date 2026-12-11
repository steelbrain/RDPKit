import CryptoKit
import Foundation

/// A Microsoft Entra / OAuth2 token request raised by the AVD orchestration broker.
public struct RDPAVDTokenRequest: Equatable, Sendable {
    /// Normalized HTTPS Microsoft Entra authority URL (for example `https://login.microsoftonline.com/<tenant>`).
    public var authority: String
    public var clientID: String
    public var scope: String
    public var claims: String?
    /// Optional Proof-of-Possession `req_cnf` parameter (unused for AD-joined CredSSP sessions).
    public var reqCnf: String?
    public var siteID: String?
    public var usernameHint: String?

    public init(
        authority: String,
        clientID: String,
        scope: String,
        claims: String? = nil,
        reqCnf: String? = nil,
        siteID: String? = nil,
        usernameHint: String? = nil
    ) {
        self.authority = authority
        self.clientID = clientID
        self.scope = scope
        self.claims = claims
        self.reqCnf = reqCnf
        self.siteID = siteID
        self.usernameHint = usernameHint
    }
}

/// Async closure that acquires a bearer access token for an AVD orchestration request.
public typealias RDPAVDTokenProvider = @Sendable (RDPAVDTokenRequest) async throws -> String

/// Errors produced while parsing `.rdp` properties, brokering with AVD, or verifying the pinned certificate.
public enum RDPAVDError: Error, LocalizedError, Equatable, Sendable {
    case missingServerAddress
    case missingGatewayHostname
    case invalidOAuthAuthority(String)
    case untrustedOAuthAuthority(String)
    case invalidGatewayURL(String)
    case httpError(statusCode: Int, body: String)
    case invalidResponse(String)
    case tokenUnavailable(String)
    case certificatePinMismatch(expected: String, actual: String?)

    public var errorDescription: String? {
        switch self {
        case .missingServerAddress:
            return "The .rdp file has no server address."
        case .missingGatewayHostname:
            return "The .rdp file has no gateway hostname."
        case let .invalidOAuthAuthority(authority):
            return "Invalid AVD OAuth2 authority URL: \(authority)"
        case let .untrustedOAuthAuthority(host):
            return "Untrusted AVD OAuth2 authority host: \(host)"
        case let .invalidGatewayURL(url):
            return "Invalid AVD gateway URL: \(url)"
        case let .httpError(statusCode, body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "AVD orchestration returned HTTP \(statusCode)."
            }
            return "AVD orchestration returned HTTP \(statusCode): \(trimmed)"
        case let .invalidResponse(detail):
            return "Invalid AVD orchestration response: \(detail)"
        case let .tokenUnavailable(detail):
            return detail
        case let .certificatePinMismatch(expected, actual):
            return "Session host certificate fingerprint (\(actual ?? "none")) does not match the AVD broker's pinned certificate (\(expected))."
        }
    }
}

/// Parsed `WWW-Authenticate: Claims:Authority=...;Client=...;Resource=...;Site=...` challenge
/// returned by an AVD orchestration gateway (RFC 7235 section 4.1).
public struct RDPAVDClaimsChallenge: Equatable, Sendable {
    public var authority: String?
    public var clientID: String?
    public var resource: String?
    public var siteID: String?

    public init(
        authority: String? = nil,
        clientID: String? = nil,
        resource: String? = nil,
        siteID: String? = nil
    ) {
        self.authority = authority
        self.clientID = clientID
        self.resource = resource
        self.siteID = siteID
    }

    public static func parse(_ headerValue: String) -> RDPAVDClaimsChallenge? {
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "claims:"
        guard trimmed.count >= prefix.count,
              trimmed.prefix(prefix.count).lowercased() == prefix
        else {
            return nil
        }
        let rest = trimmed.dropFirst(prefix.count)
        var challenge = RDPAVDClaimsChallenge()
        for part in rest.split(separator: ";") {
            guard let eq = part.firstIndex(of: "=") else {
                continue
            }
            let key = part[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "authority":
                challenge.authority = value
            case "client":
                challenge.clientID = value
            case "resource":
                challenge.resource = value
            case "site":
                challenge.siteID = value
            default:
                break
            }
        }
        return challenge
    }
}

/// Pure decoding, normalization, and URL helpers for the AVD brokering protocol.
public enum RDPAVDProtocol {
    /// [MS-RDPBCGR] 2.2.13.1.2.1 Certificate Meta Element type for X.509 certificates.
    public static let elementTypeCertificate: UInt32 = 32
    /// [MS-RDPBCGR] 2.2.13.1.2.1 Certificate Meta Element encoding for ASN.1 DER.
    public static let encodingTypeASN1DER: UInt32 = 1

    private static let trustedOAuthHosts: Set<String> = [
        "login.microsoftonline.com",
        "login.windows.net",
        "login.microsoft.com",
        "login.partner.microsoftonline.cn",
        "login.microsoftonline.us",
        "login.usgovcloudapi.net",
    ]

    /// Rewrites legacy `login.windows.net` authorities to `login.microsoftonline.com`, strips
    /// trailing slashes, requires HTTPS, and enforces Microsoft's login host allowlist so
    /// refresh/access tokens are never sent to untrusted hosts.
    public static func normalizeOAuthAuthority(_ authority: String) throws -> String {
        var trimmed = authority.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }

        let lower = trimmed.lowercased()
        let rewritten: String
        if lower.hasPrefix("https://login.windows.net/") {
            let suffix = trimmed.dropFirst("https://login.windows.net/".count)
            rewritten = "https://login.microsoftonline.com/\(suffix)"
        } else if lower == "https://login.windows.net" {
            rewritten = "https://login.microsoftonline.com/common"
        } else {
            rewritten = trimmed
        }

        guard let components = URLComponents(string: rewritten),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty
        else {
            throw RDPAVDError.invalidOAuthAuthority(authority)
        }
        guard scheme == "https" else {
            throw RDPAVDError.invalidOAuthAuthority(authority)
        }
        guard trustedOAuthHosts.contains(host.lowercased()) else {
            throw RDPAVDError.untrustedOAuthAuthority(host)
        }
        return rewritten
    }

    /// Formats `<resource>/<suffix>` unless `resource` already ends with `/.default` or `/user_impersonation`.
    public static func scopeWithSuffix(_ resource: String, suffix: String) -> String {
        var trimmed = resource.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.hasSuffix("/.default") || trimmed.hasSuffix("/user_impersonation") {
            return trimmed
        }
        return "\(trimmed)/\(suffix)"
    }

    /// Converts an AVD broker's `gatewayLocation` (`https://...`) into its WebSocket URL (`wss://...`).
    public static func webSocketURL(from gatewayLocation: String) throws -> URL {
        let trimmed = gatewayLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty
        else {
            throw RDPAVDError.invalidGatewayURL(gatewayLocation)
        }
        switch scheme {
        case "https":
            components.scheme = "wss"
        case "http":
            components.scheme = "ws"
        case "wss", "ws":
            break
        default:
            throw RDPAVDError.invalidGatewayURL(gatewayLocation)
        }
        guard let url = components.url else {
            throw RDPAVDError.invalidGatewayURL(gatewayLocation)
        }
        return url
    }

    /// Decodes an AVD `redirectedServerCert` field into a DER-encoded X.509 certificate:
    /// outer base64 -> NUL-terminated UTF-16LE string -> inner base64 -> [MS-RDPBCGR] 2.2.13.1.2.1
    /// target certificate container (`Type: UInt32`, `Encoding: UInt32`, `Size: UInt32`, bytes).
    public static func decodeRedirectedServerCert(_ outerBase64: String) -> Data? {
        guard let utf16Bytes = Data(base64Encoded: outerBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              utf16Bytes.count % 2 == 0,
              let innerBase64 = decodeNullTerminatedUTF16LE(utf16Bytes),
              let containerBytes = Data(base64Encoded: innerBase64.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            return nil
        }
        return extractCertificateDER(fromContainer: containerBytes)
    }

    /// Extracts the first ASN.1 DER X.509 certificate from a [MS-RDPBCGR] 2.2.13.1.2.1 certificate container.
    public static func extractCertificateDER(fromContainer containerBytes: Data) -> Data? {
        let headerSize = 12
        var offset = containerBytes.startIndex
        while containerBytes.distance(from: offset, to: containerBytes.endIndex) >= headerSize {
            let elementType = readLittleEndianUInt32(containerBytes, at: offset)
            let encoding = readLittleEndianUInt32(containerBytes, at: containerBytes.index(offset, offsetBy: 4))
            let elementSize = Int(readLittleEndianUInt32(containerBytes, at: containerBytes.index(offset, offsetBy: 8)))
            offset = containerBytes.index(offset, offsetBy: headerSize)
            guard elementSize >= 0,
                  containerBytes.distance(from: offset, to: containerBytes.endIndex) >= elementSize
            else {
                return nil
            }
            let nextOffset = containerBytes.index(offset, offsetBy: elementSize)
            if elementType == elementTypeCertificate, encoding == encodingTypeASN1DER {
                return Data(containerBytes[offset ..< nextOffset])
            }
            offset = nextOffset
        }
        return nil
    }

    /// Decodes an AVD `redirectedAuthBlob` field into the redirection password cookie bytes.
    /// Unwraps an optional inner UTF-16LE base64 layer when present, falling back to raw decoded bytes.
    public static func decodeRedirectedAuthBlob(_ outerBase64: String) -> Data? {
        guard let decoded = Data(base64Encoded: outerBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              !decoded.isEmpty
        else {
            return nil
        }
        if decoded.count % 2 == 0,
           let innerBase64 = decodeNullTerminatedUTF16LE(decoded),
           !innerBase64.isEmpty,
           let innerBytes = Data(base64Encoded: innerBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
           !innerBytes.isEmpty
        {
            return innerBytes
        }
        return decoded
    }

    /// Colon-separated lowercase SHA-256 fingerprint of DER certificate bytes, matching
    /// `RDPServerCertificateInfo.sha256`.
    public static func certificateSHA256Fingerprint(of derData: Data) -> String {
        SHA256.hash(data: derData)
            .map { String(format: "%02x", $0) }
            .joined(separator: ":")
    }

    private static func decodeNullTerminatedUTF16LE(_ data: Data) -> String? {
        var codeUnits: [UInt16] = []
        codeUnits.reserveCapacity(data.count / 2)
        var index = data.startIndex
        while index < data.endIndex {
            let next = data.index(after: index)
            guard next < data.endIndex else {
                return nil
            }
            let unit = UInt16(data[index]) | (UInt16(data[next]) << 8)
            if unit == 0 {
                break
            }
            codeUnits.append(unit)
            index = data.index(after: next)
        }
        // Validate UTF-16 (reject unpaired surrogates, matching Rust's String::from_utf16).
        var iterator = codeUnits.makeIterator()
        var decoder = UTF16()
        var scalars = String.UnicodeScalarView()
        while true {
            switch decoder.decode(&iterator) {
            case let .scalarValue(scalar):
                scalars.append(scalar)
            case .emptyInput:
                return String(scalars)
            case .error:
                return nil
            }
        }
    }

    private static func readLittleEndianUInt32(_ data: Data, at index: Data.Index) -> UInt32 {
        let b0 = UInt32(data[index])
        let b1 = UInt32(data[data.index(index, offsetBy: 1)])
        let b2 = UInt32(data[data.index(index, offsetBy: 2)])
        let b3 = UInt32(data[data.index(index, offsetBy: 3)])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }
}
