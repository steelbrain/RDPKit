import Foundation

/// A program to run as a RemoteApp: the server sends its windows, each with its own place, title
/// and icon, in place of a desktop ([MS-RDPERP]). Set as
/// ``RDPConnectionConfiguration/remoteApp`` it makes the session a RemoteApp session and starts
/// with it; ``RDPRemoteAppSession/launch(_:)`` starts more.
public struct RDPRemoteApp: Equatable, Sendable {
    /// The program's path on the server, or `||` and the alias it is published under, such as
    /// `||WordPad`: 1 to 260 UTF-16 code units. A server commonly runs only what an
    /// administrator published.
    public var program: String
    /// At most 8,000 UTF-16 code units; Windows Vista and Windows Server 2008 R2 take 260
    /// ([MS-RDPERP] note 13).
    public var arguments: String
    /// At most 260 UTF-16 code units; empty leaves it to the server.
    public var workingDirectory: String
    /// Whether the server expands environment variables in ``arguments``. The Microsoft client
    /// asks for it by default, as in the Client Execute PDU [MS-RDPERP] 4.3.1 shows.
    public var expandsArguments: Bool
    /// Whether the server expands environment variables in ``workingDirectory``.
    public var expandsWorkingDirectory: Bool
    /// Whether ``program`` is a file to open with the program the server has for its type.
    public var isFile: Bool
    /// Whether the server translates ``program`` from a path on this device to one on the
    /// server, as for a file on a shared drive. Only sent when ``isFile`` is set.
    public var translatesFile: Bool
    /// Whether ``program`` is an Application User Model ID. The server ignores it when ``isFile``
    /// is set.
    public var isApplicationUserModelID: Bool

    public init(
        program: String,
        arguments: String = "",
        workingDirectory: String = "",
        expandsArguments: Bool = true,
        expandsWorkingDirectory: Bool = false,
        isFile: Bool = false,
        translatesFile: Bool = false,
        isApplicationUserModelID: Bool = false
    ) {
        self.program = program
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.expandsArguments = expandsArguments
        self.expandsWorkingDirectory = expandsWorkingDirectory
        self.isFile = isFile
        self.translatesFile = translatesFile
        self.isApplicationUserModelID = isApplicationUserModelID
    }

    /// The Client Execute PDU's body ([MS-RDPERP] 2.2.2.3.1).
    func encodedExecuteBody() throws -> Data {
        let program = Data(utf16LittleEndian: program)
        let workingDirectory = Data(utf16LittleEndian: workingDirectory)
        let arguments = Data(utf16LittleEndian: arguments)
        guard !program.isEmpty else {
            throw RDPRemoteAppLaunchError.emptyProgram
        }
        for (field, data, maximum) in [
            ("program", program, 520),
            ("workingDirectory", workingDirectory, 520),
            ("arguments", arguments, 16_000),
        ] where data.count > maximum {
            throw RDPRemoteAppLaunchError.tooLong(field: field, byteCount: data.count, maximumByteCount: maximum)
        }

        var flags: UInt16 = 0
        flags |= expandsWorkingDirectory ? 0x0001 : 0
        flags |= isFile && translatesFile ? 0x0002 : 0
        flags |= isFile ? 0x0004 : 0
        flags |= expandsArguments ? 0x0008 : 0
        flags |= isApplicationUserModelID ? 0x0010 : 0
        var body = Data()
        body.appendLittleEndianUInt16(flags)
        body.appendLittleEndianUInt16(UInt16(program.count))
        body.appendLittleEndianUInt16(UInt16(workingDirectory.count))
        body.appendLittleEndianUInt16(UInt16(arguments.count))
        body.append(program)
        body.append(workingDirectory)
        body.append(arguments)
        return body
    }
}

/// When a session launches ``RDPConnectionConfiguration/remoteApp``.
///
/// The server keeps the session of a user who disconnects, and a new connection commonly joins it:
/// its windows are then sent again, and launching can add another instance beside them. Windows
/// Server 2025 answers a launch of the program and arguments that the session was started with as a
/// success and mostly starts no other instance (observed live); it does for other arguments, for
/// ``RDPRemoteAppSession/launch(_:)``, and after it refused the first launch as locked.
///
/// xrdp starts its RemoteApp side only for a launch. With anything but ``always`` it shows its
/// desktop and never becomes ready, so the session ends with ``RDPConnectionFailure/timedOut``.
public enum RDPRemoteAppLaunchCondition: Sendable {
    /// Once the server is ready. With an ``RDPConnectionConfiguration/autoReconnectCookie``, which
    /// joins the session it is for, this is ``ifNoWindowIsOpen``.
    case always
    /// Only when the session joined has no window or notification icon to see. A server that does
    /// not say when it has sent them all has ``RDPConnectionConfiguration/timeoutSeconds``.
    case ifNoWindowIsOpen
    /// Not at all: the program and its strings are not looked at. The app launches what it wants
    /// with ``RDPRemoteAppSession/launch(_:)``.
    case never
}

/// Why an ``RDPRemoteApp`` cannot be sent.
public enum RDPRemoteAppLaunchError: Error, Equatable, CustomStringConvertible, Sendable {
    case emptyProgram
    /// `field` names the ``RDPRemoteApp`` property; the sizes are in UTF-16 bytes.
    case tooLong(field: String, byteCount: Int, maximumByteCount: Int)

    public var description: String {
        switch self {
        case .emptyProgram:
            "the RemoteApp program is empty"
        case let .tooLong(field, byteCount, maximumByteCount):
            "the RemoteApp \(field) is \(byteCount) UTF-16 bytes; maximum is \(maximumByteCount)"
        }
    }
}

/// What the app does with a RemoteApp session's windows beyond showing them. The server leaves
/// each of these to the client once it announces it ([MS-RDPERP] 2.2.2.2.2), so set only what
/// the app handles: with none, the server moves and resizes windows itself.
public struct RDPRemoteAppFeatures: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// The app moves and resizes windows on this device: it acts on
    /// ``RDPRemoteAppEvent/moveSizeBegan(_:)`` and sends the result with
    /// ``RDPRemoteAppSession/moveWindow(_:to:size:isSnapped:)``.
    public static let localMoveSize = RDPRemoteAppFeatures(rawValue: 0x0000_0001)
    /// The app anchors windows whose ``RDPRemoteAppWindow/isAppBar`` is set to a screen edge.
    public static let appBars = RDPRemoteAppFeatures(rawValue: 0x0000_0040)
    /// The app hides windows whose ``RDPRemoteAppWindow/isCloaked`` is set. Without it, the
    /// server deletes a window it cloaks and creates it again later ([MS-RDPERP] 3.3.5.2.9.2).
    public static let windowCloaking = RDPRemoteAppFeatures(rawValue: 0x0000_0200)
}

/// The server's answer to one launch ([MS-RDPERP] 2.2.2.3.2).
public struct RDPRemoteAppLaunchResult: Encodable, Equatable, Sendable {
    /// ``RDPRemoteApp/program`` as the launch sent it.
    public var program: String
    public var code: RDPRemoteAppLaunchCode
    /// The Win32 error behind a failure, such as 2 for a file not found.
    public var systemError: UInt32

    public init(program: String, code: RDPRemoteAppLaunchCode, systemError: UInt32 = 0) {
        self.program = program
        self.code = code
        self.systemError = systemError
    }

    public var succeeded: Bool {
        code == .success
    }
}

/// How a launch ended (ExecResult in [MS-RDPERP] 2.2.2.3.2).
public struct RDPRemoteAppLaunchCode: RawRepresentable, Hashable, Encodable, Sendable, CustomStringConvertible {
    public var rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let success = RDPRemoteAppLaunchCode(rawValue: 0x0000)
    /// The server is not watching the desktop the user is at, such as while its logon or
    /// secure desktop shows.
    public static let hookNotLoaded = RDPRemoteAppLaunchCode(rawValue: 0x0001)
    /// The server could not read the request.
    public static let decodeFailed = RDPRemoteAppLaunchCode(rawValue: 0x0002)
    /// The server's administrator has not published the program.
    public static let notInAllowlist = RDPRemoteAppLaunchCode(rawValue: 0x0003)
    public static let fileNotFound = RDPRemoteAppLaunchCode(rawValue: 0x0005)
    /// The program could not start; ``RDPRemoteAppLaunchResult/systemError`` can say why.
    public static let failed = RDPRemoteAppLaunchCode(rawValue: 0x0006)
    /// The remote session is locked.
    public static let sessionLocked = RDPRemoteAppLaunchCode(rawValue: 0x0007)

    /// The code's name in [MS-RDPERP], for the constants above.
    public var name: String? {
        switch self {
        case .success: "RAIL_EXEC_S_OK"
        case .hookNotLoaded: "RAIL_EXEC_E_HOOK_NOT_LOADED"
        case .decodeFailed: "RAIL_EXEC_E_DECODE_FAILED"
        case .notInAllowlist: "RAIL_EXEC_E_NOT_IN_ALLOWLIST"
        case .fileNotFound: "RAIL_EXEC_E_FILE_NOT_FOUND"
        case .failed: "RAIL_EXEC_E_FAIL"
        case .sessionLocked: "RAIL_EXEC_E_SESSION_LOCKED"
        default: nil
        }
    }

    public var description: String {
        name ?? "0x" + String(rawValue, radix: 16)
    }

    /// The desktop the program starts on is not up yet, so the same launch can succeed later.
    var isTransient: Bool {
        self == .hookNotLoaded || self == .sessionLocked
    }
}
