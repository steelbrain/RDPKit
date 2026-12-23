import Foundation
import RDPKit

/// Subset of `.rdp` / `.rdpw` file properties used for direct and Azure Virtual Desktop connections.
/// Lines follow the `name:type:value` format.
public struct RDPFileProperties: Equatable, Sendable {
    public var fullAddress: String?
    public var gatewayHostname: String?
    public var loadBalanceInfo: String?
    public var aadTenantID: String?
    public var armPath: String?
    public var wvdEndpointPool: String?
    /// The published program's alias, such as `||WordPad`, or its path. Azure Virtual Desktop names
    /// its published desktops here too.
    public var remoteApplicationProgram: String?
    /// Whether the file is for a RemoteApp session (`remoteapplicationmode:i:1`). Microsoft
    /// documents 1 as the default, but a file for a desktop can leave the property out, so
    /// without it this is false.
    public var remoteApplicationMode: Bool
    /// The program's name to show, such as while it starts.
    public var remoteApplicationName: String?
    /// The arguments to start the program with (`remoteapplicationcmdline`).
    public var remoteApplicationCommandLine: String?
    /// The file the program is to open, as a path in the remote session (`remoteapplicationfile`),
    /// such as `\\tsclient\Texts\a.rtf` for one on a drive this device shares. `remoteApp` passes
    /// it as the last argument.
    public var remoteApplicationFile: String?
    /// Whether the server expands environment variables in the arguments, as it does without the
    /// property; otherwise this device would, and has none of Windows' variables.
    public var remoteApplicationExpandsCommandLine: Bool
    /// The same for the working directory.
    public var remoteApplicationExpandsWorkingDirectory: Bool
    /// The program's working directory on the server (`shell working directory`).
    public var shellWorkingDirectory: String?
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
        self.remoteApplicationMode = parsed["remoteapplicationmode"].flatMap(Int.init) == 1
        self.remoteApplicationName = Self.nonEmpty(parsed["remoteapplicationname"])
        self.remoteApplicationCommandLine = Self.nonEmpty(parsed["remoteapplicationcmdline"])
        self.remoteApplicationFile = Self.nonEmpty(parsed["remoteapplicationfile"])
        self.remoteApplicationExpandsCommandLine = parsed["remoteapplicationexpandcmdline"].flatMap(Int.init) != 0
        self.remoteApplicationExpandsWorkingDirectory = parsed["remoteapplicationexpandworkingdir"].flatMap(Int.init) != 0
        self.shellWorkingDirectory = Self.nonEmpty(parsed["shell working directory"])
        self.gatewayBrokeringType = parsed["gatewaybrokeringtype"].flatMap(Int.init)
        self.gatewayUsageMethod = parsed["gatewayusagemethod"].flatMap(Int.init)
        self.username = Self.nonEmpty(parsed["username"])
    }

    /// The program the file starts as a RemoteApp, for `RDPConnectionConfiguration.remoteApp`; nil
    /// for a desktop's file.
    public var remoteApp: RDPRemoteApp? {
        guard remoteApplicationMode, let remoteApplicationProgram else {
            return nil
        }
        return RDPRemoteApp(
            program: remoteApplicationProgram,
            arguments: [remoteApplicationCommandLine, remoteApplicationFile.map(Self.argument)]
                .compactMap(\.self)
                .joined(separator: " "),
            workingDirectory: shellWorkingDirectory ?? "",
            expandsArguments: remoteApplicationExpandsCommandLine,
            expandsWorkingDirectory: shellWorkingDirectory != nil && remoteApplicationExpandsWorkingDirectory
        )
    }

    /// `path` as one argument: in quotes, which a Windows path cannot contain, when it has a space.
    private static func argument(_ path: String) -> String {
        path.contains(" ") && path.contains("\"") == false ? "\"\(path)\"" : path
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
