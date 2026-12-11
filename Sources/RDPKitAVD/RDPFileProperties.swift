import Foundation

/// Subset of `.rdp` / `.rdpw` file properties used for direct and Azure Virtual Desktop connections.
/// Lines follow the `name:type:value` format.
public struct RDPFileProperties: Equatable, Sendable {
    public var fullAddress: String?
    public var gatewayHostname: String?
    public var loadBalanceInfo: String?
    public var aadTenantID: String?
    public var armPath: String?
    public var wvdEndpointPool: String?
    public var remoteApplicationProgram: String?
    public var gatewayBrokeringType: Int?
    public var gatewayUsageMethod: Int?
    public var username: String?
    public var rawProperties: [String: String]

    public init(parsing text: String) {
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        var parsed: [String: String] = [:]
        for line in cleaned.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else {
                continue
            }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty else {
                continue
            }
            let value = parts[2].trimmingCharacters(in: .whitespaces)
            parsed[name] = value
        }

        self.rawProperties = parsed
        self.fullAddress = Self.nonEmpty(parsed["full address"])
        self.gatewayHostname = Self.nonEmpty(parsed["gatewayhostname"])
        self.loadBalanceInfo = Self.nonEmpty(parsed["loadbalanceinfo"])
        self.aadTenantID = Self.nonEmpty(parsed["aadtenantid"])
        self.armPath = Self.nonEmpty(parsed["armpath"])
        self.wvdEndpointPool = Self.nonEmpty(parsed["wvd endpoint pool"])
        self.remoteApplicationProgram = Self.nonEmpty(parsed["remoteapplicationprogram"])
        self.gatewayBrokeringType = parsed["gatewaybrokeringtype"].flatMap(Int.init)
        self.gatewayUsageMethod = parsed["gatewayusagemethod"].flatMap(Int.init)
        self.username = Self.nonEmpty(parsed["username"])
    }

    /// Decodes `.rdp` / `.rdpw` file bytes (UTF-16 with BOM, or UTF-8 with optional BOM).
    public static func decodeText(from data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    /// Host and port parsed from `full address` (defaulting to port 3389 when omitted).
    public var serverAddress: (host: String, port: UInt16)? {
        guard let fullAddress, !fullAddress.isEmpty else {
            return nil
        }
        if fullAddress.hasPrefix("["), let closeBracket = fullAddress.firstIndex(of: "]") {
            let host = String(fullAddress[fullAddress.index(after: fullAddress.startIndex) ..< closeBracket])
            guard !host.isEmpty else {
                return nil
            }
            let afterBracket = fullAddress.index(after: closeBracket)
            if afterBracket < fullAddress.endIndex, fullAddress[afterBracket] == ":" {
                let portString = fullAddress[fullAddress.index(after: afterBracket)...]
                guard let port = UInt16(portString) else {
                    return nil
                }
                return (host, port)
            }
            return (host, 3389)
        }
        if let colon = fullAddress.lastIndex(of: ":"),
           fullAddress.firstIndex(of: ":") == colon,
           let port = UInt16(fullAddress[fullAddress.index(after: colon)...])
        {
            let host = String(fullAddress[..<colon])
            return host.isEmpty ? nil : (host, port)
        }
        return (fullAddress, 3389)
    }

    /// Whether this file configures Azure Virtual Desktop brokering (`gatewaybrokeringtype:i:1`
    /// with a `gatewayhostname` and gateway usage not disabled).
    public var isAVDBrokered: Bool {
        gatewayBrokeringType == 1
            && gatewayHostname != nil
            && gatewayUsageMethod != 0
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else {
            return nil
        }
        return value
    }
}
