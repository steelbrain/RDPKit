import Foundation

/// orderType of the PDUs on the rail channel ([MS-RDPERP] 2.2.2.1).
enum RDPRemoteAppOrderType {
    static let execute: UInt16 = 0x0001
    static let activate: UInt16 = 0x0002
    static let systemParameter: UInt16 = 0x0003
    static let systemCommand: UInt16 = 0x0004
    static let handshake: UInt16 = 0x0005
    static let notifyEvent: UInt16 = 0x0006
    static let windowMove: UInt16 = 0x0008
    static let localMoveSize: UInt16 = 0x0009
    static let minMaxInfo: UInt16 = 0x000A
    static let clientStatus: UInt16 = 0x000B
    static let systemMenu: UInt16 = 0x000C
    static let languageBarInfo: UInt16 = 0x000D
    static let applicationIDRequest: UInt16 = 0x000E
    static let applicationIDResponse: UInt16 = 0x000F
    static let taskbarInfo: UInt16 = 0x0010
    static let languageProfileInfo: UInt16 = 0x0011
    static let compartmentInfo: UInt16 = 0x0012
    static let handshakeEx: UInt16 = 0x0013
    static let zOrderSync: UInt16 = 0x0014
    static let cloak: UInt16 = 0x0015
    static let powerDisplayRequest: UInt16 = 0x0016
    static let snapArrange: UInt16 = 0x0017
    static let applicationIDResponseEx: UInt16 = 0x0018
    static let textScaleInfo: UInt16 = 0x0019
    static let caretBlinkInfo: UInt16 = 0x001A
    static let executeResult: UInt16 = 0x0080
}

/// railHandshakeFlags ([MS-RDPERP] 2.2.2.2.3): what the server takes beyond the first version of
/// the protocol. A plain Handshake PDU has none.
struct RDPRemoteAppHandshakeFlags: OptionSet, Sendable {
    let rawValue: UInt32

    static let enhanced = RDPRemoteAppHandshakeFlags(rawValue: 0x0000_0001)
    static let extendedParameters = RDPRemoteAppHandshakeFlags(rawValue: 0x0000_0002)
    static let snapArrange = RDPRemoteAppHandshakeFlags(rawValue: 0x0000_0004)
    static let textScale = RDPRemoteAppHandshakeFlags(rawValue: 0x0000_0008)
    static let caretBlink = RDPRemoteAppHandshakeFlags(rawValue: 0x0000_0010)
    static let extendedParameters2 = RDPRemoteAppHandshakeFlags(rawValue: 0x0000_0020)
    static let extendedParameters3 = RDPRemoteAppHandshakeFlags(rawValue: 0x0000_0040)
}

/// A message from the server on the rail channel ([MS-RDPERP] 2.2.2).
enum RDPRemoteAppServerPDU: Equatable, Sendable {
    /// Handshake, or HandshakeEx with its flags.
    case handshake(buildNumber: UInt32, flags: RDPRemoteAppHandshakeFlags)
    case launchResult(RDPRemoteAppLaunchResult)
    case screenSaver(isEnabled: Bool)
    case screenSaverLock(isEnabled: Bool)
    case sizeLimits(windowID: UInt32, RDPRemoteAppWindow.SizeLimits)
    case moveSize(isStart: Bool, RDPRemoteAppMoveSize)
    case applicationID(windowID: UInt32, applicationID: String, processID: UInt32?, processImageName: String?)
    case zOrderMarker(windowID: UInt32)
    case cloak(windowID: UInt32, isCloaked: Bool)
    case displayRequired(Bool)
    /// Tabs of the Windows taskbar and the language bar, which this client has no use for; the
    /// server sends the language PDUs only to a client that announces them.
    case unused(orderType: UInt16)
    case unknown(orderType: UInt16)

    /// The largest string a PDU carries in UTF-16 bytes, such as a path (MAX_PATH).
    private static let maximumStringByteCount = 520

    /// `payload` is one reassembled channel message: TS_RAIL_PDU_HEADER, whose orderLength counts
    /// itself ([MS-RDPERP] 2.2.2.1), and the body. xrdp's handshake leaves the header out of it
    /// (`05 00 04 00 01 00 00 00` from 0.10.1; rail_send_init in chansrv/rail.c).
    static func parse(_ payload: Data) throws -> RDPRemoteAppServerPDU {
        var header = ByteCursor(payload)
        let orderType = try header.readLittleEndianUInt16()
        let orderLength = try Int(header.readLittleEndianUInt16())
        guard orderLength >= 4 else {
            throw RDPDecodeError.invalidRemoteAppPDU
        }
        let leavesOutHeader = orderLength == header.remaining
        var body = try ByteCursor(header.readData(count: leavesOutHeader ? orderLength : orderLength - 4))
        switch orderType {
        case RDPRemoteAppOrderType.handshake:
            return try .handshake(buildNumber: body.readLittleEndianUInt32(), flags: [])
        case RDPRemoteAppOrderType.handshakeEx:
            return try .handshake(
                buildNumber: body.readLittleEndianUInt32(),
                flags: RDPRemoteAppHandshakeFlags(rawValue: body.readLittleEndianUInt32())
            )
        case RDPRemoteAppOrderType.executeResult:
            return try .launchResult(parseLaunchResult(&body))
        case RDPRemoteAppOrderType.systemParameter:
            let parameter = try body.readLittleEndianUInt32()
            let isEnabled = try body.readUInt8() != 0
            return switch parameter {
            case 0x0000_0011: .screenSaver(isEnabled: isEnabled)
            case 0x0000_0077: .screenSaverLock(isEnabled: isEnabled)
            default: throw RDPDecodeError.invalidRemoteAppPDU
            }
        case RDPRemoteAppOrderType.minMaxInfo:
            return try .sizeLimits(windowID: body.readLittleEndianUInt32(), parseSizeLimits(&body))
        case RDPRemoteAppOrderType.localMoveSize:
            return try parseMoveSize(&body)
        case RDPRemoteAppOrderType.applicationIDResponse:
            // The field is 520 bytes in 2.2.2.8.1, but 512 in the capture in 4.5.7, whose
            // orderLength agrees; so it is whatever the PDU still holds.
            return try .applicationID(
                windowID: body.readLittleEndianUInt32(),
                applicationID: string(body.readRemainingData()),
                processID: nil,
                processImageName: nil
            )
        case RDPRemoteAppOrderType.applicationIDResponseEx:
            // 2.2.2.8.2: two strings of the same size with the process ID between them.
            let windowID = try body.readLittleEndianUInt32()
            let stringByteCount = (body.remaining - 4) / 2
            return try .applicationID(
                windowID: windowID,
                applicationID: string(body.readData(count: stringByteCount)),
                processID: body.readLittleEndianUInt32(),
                processImageName: string(body.readData(count: stringByteCount))
            )
        case RDPRemoteAppOrderType.zOrderSync:
            return try .zOrderMarker(windowID: body.readLittleEndianUInt32())
        case RDPRemoteAppOrderType.cloak:
            return try .cloak(windowID: body.readLittleEndianUInt32(), isCloaked: body.readUInt8() != 0)
        case RDPRemoteAppOrderType.powerDisplayRequest:
            return try .displayRequired(body.readLittleEndianUInt32() != 0)
        case RDPRemoteAppOrderType.taskbarInfo, RDPRemoteAppOrderType.languageBarInfo,
             RDPRemoteAppOrderType.languageProfileInfo, RDPRemoteAppOrderType.compartmentInfo:
            return .unused(orderType: orderType)
        default:
            return .unknown(orderType: orderType)
        }
    }

    /// 2.2.2.3.2.
    private static func parseLaunchResult(_ body: inout ByteCursor) throws -> RDPRemoteAppLaunchResult {
        _ = try body.readLittleEndianUInt16()
        let code = try RDPRemoteAppLaunchCode(rawValue: body.readLittleEndianUInt16())
        let systemError = try body.readLittleEndianUInt32()
        _ = try body.readLittleEndianUInt16()
        let programByteCount = try Int(body.readLittleEndianUInt16())
        return try RDPRemoteAppLaunchResult(
            program: string(body.readData(count: programByteCount), canHaveTerminator: true),
            code: code,
            systemError: systemError
        )
    }

    /// 2.2.2.7.1.
    private static func parseSizeLimits(_ body: inout ByteCursor) throws -> RDPRemoteAppWindow.SizeLimits {
        let maximizedSize = try parseSignedSize(&body)
        let maximizedOrigin = try parsePoint(&body)
        return try RDPRemoteAppWindow.SizeLimits(
            maximizedOrigin: maximizedOrigin,
            maximizedSize: maximizedSize,
            minimumSize: parseSignedSize(&body),
            maximumSize: parseSignedSize(&body)
        )
    }

    /// 2.2.2.7.2 and 2.2.2.7.3.
    private static func parseMoveSize(_ body: inout ByteCursor) throws -> RDPRemoteAppServerPDU {
        let windowID = try body.readLittleEndianUInt32()
        let isStart = try body.readLittleEndianUInt16() != 0
        guard let kind = try RDPRemoteAppMoveSize.Kind(rawValue: body.readLittleEndianUInt16()) else {
            throw RDPDecodeError.invalidRemoteAppPDU
        }
        return try .moveSize(
            isStart: isStart,
            RDPRemoteAppMoveSize(windowID: windowID, kind: kind, position: parsePoint(&body))
        )
    }

    private static func parsePoint(_ body: inout ByteCursor) throws -> RDPRemoteAppPoint {
        try RDPRemoteAppPoint(
            x: Int32(Int16(bitPattern: body.readLittleEndianUInt16())),
            y: Int32(Int16(bitPattern: body.readLittleEndianUInt16()))
        )
    }

    /// A size sent as signed 16-bit numbers; a negative one means nothing and reads as 0.
    private static func parseSignedSize(_ body: inout ByteCursor) throws -> RDPRemoteAppSize {
        let size = try parsePoint(&body)
        return RDPRemoteAppSize(width: UInt32(max(0, size.x)), height: UInt32(max(0, size.y)))
    }

    /// The string up to its terminator, if it has one: Weston ends the program in its launch result
    /// with one, though [MS-RDPERP] 2.2.2.3.2 has none.
    private static func string(_ data: Data, canHaveTerminator: Bool = false) throws -> String {
        guard data.count <= maximumStringByteCount + (canHaveTerminator ? 2 : 0) else {
            throw RDPDecodeError.invalidRemoteAppPDU
        }
        let string = String(utf16LittleEndian: data)
        return String(string.prefix { $0 != "\0" })
    }
}

/// The PDUs the client sends on the rail channel ([MS-RDPERP] 2.2.2).
enum RDPRemoteAppClientPDU {
    /// TS_RAIL_PDU_HEADER and `body`, whose largest is an Execute PDU's of about 17,000 bytes.
    static func encoded(_ orderType: UInt16, _ body: Data) -> Data {
        var data = Data()
        data.appendLittleEndianUInt16(orderType)
        data.appendLittleEndianUInt16(UInt16(body.count + 4))
        data.append(body)
        return data
    }

    /// 2.2.2.2.1. Servers do not act on the build number ([MS-RDPERP] note 29).
    static func handshake(buildNumber: UInt32) -> Data {
        encoded(RDPRemoteAppOrderType.handshake, uint32(buildNumber))
    }

    /// 2.2.2.2.2.
    static func clientStatus(features: RDPRemoteAppFeatures, isAutoReconnecting: Bool) -> Data {
        // TS_RAIL_CLIENTSTATUS_ZORDER_SYNC, _WINDOW_RESIZE_MARGIN_SUPPORTED,
        // _HIGH_DPI_ICONS_SUPPORTED and _POWER_DISPLAY_REQUEST_SUPPORTED, which RDPKit handles or
        // which only bring an event.
        var flags: UInt32 = 0x0000_0004 | 0x0000_0010 | 0x0000_0020 | 0x0000_0080
        flags |= features.intersection([.localMoveSize, .appBars, .windowCloaking]).rawValue
        flags |= isAutoReconnecting ? 0x0000_0002 : 0
        return encoded(RDPRemoteAppOrderType.clientStatus, uint32(flags))
    }

    /// 2.2.2.6.1, also 2.2.2.12.1: a window and a flag.
    static func windowFlag(_ orderType: UInt16, windowID: UInt32, _ flag: Bool) -> Data {
        encoded(orderType, uint32(windowID) + [flag ? 1 : 0])
    }

    /// 2.2.2.6.2.
    static func systemMenu(windowID: UInt32, x: Int16, y: Int16) -> Data {
        encoded(RDPRemoteAppOrderType.systemMenu, uint32(windowID) + int16s(x, y))
    }

    /// 2.2.2.6.3.
    static func systemCommand(windowID: UInt32, command: UInt16) -> Data {
        encoded(RDPRemoteAppOrderType.systemCommand, uint32(windowID) + int16s(Int16(bitPattern: command)))
    }

    /// 2.2.2.6.4.
    static func notifyEvent(iconID: RDPRemoteAppNotificationIcon.ID, message: UInt32) -> Data {
        encoded(
            RDPRemoteAppOrderType.notifyEvent,
            uint32(iconID.windowID) + uint32(iconID.iconID) + uint32(message)
        )
    }

    /// 2.2.2.6.5.
    static func applicationIDRequest(windowID: UInt32) -> Data {
        encoded(RDPRemoteAppOrderType.applicationIDRequest, uint32(windowID))
    }

    /// 2.2.2.7.4 and 2.2.2.7.5, which differ in the order type.
    static func windowMove(_ orderType: UInt16, windowID: UInt32, edges: [Int16]) -> Data {
        encoded(orderType, edges.reduce(into: uint32(windowID)) { $0.append(int16s($1)) })
    }

    static func uint32(_ value: UInt32) -> Data {
        var data = Data()
        data.appendLittleEndianUInt32(value)
        return data
    }

    private static func int16s(_ values: Int16...) -> Data {
        values.reduce(into: Data()) { $0.appendLittleEndianUInt16(UInt16(bitPattern: $1)) }
    }
}

/// A setting of this device the server applies to the remote session's programs
/// ([MS-RDPERP] 2.2.2.4.1).
public enum RDPRemoteAppSystemParameter: Equatable, Sendable {
    /// The part of a monitor windows may cover when maximized, in pixels from the primary monitor's
    /// top left: the screen without the menu bar and the Dock. RDPKit sends the whole primary
    /// monitor at the start, and again whenever its size changes, until the app sends a work area of
    /// its own. RDPKit then sends only the app's, again to a server that starts over, so the app has to
    /// send a new one after each change of the desktop: once the server has made the change, as it can
    /// leave out one that its monitor does not hold.
    case workArea(RDPFrameRect)
    /// The desktop's new size, after the display changed.
    case displayChange(RDPFrameRect)
    /// Where this device's taskbar, such as the Dock, is.
    case taskbarPosition(RDPFrameRect)
    /// Whether windows show their content while dragged. RDPKit sends true at the start.
    case dragsFullWindows(Bool)
    /// Whether menus always underline their access keys. RDPKit sends false at the start.
    case showsKeyboardCues(Bool)
    /// Whether the user prefers the keyboard over the mouse. RDPKit sends false at the start.
    case prefersKeyboard(Bool)
    /// Whether the left and right mouse buttons swap. RDPKit sends false at the start: the
    /// buttons an app sends have already been swapped.
    case swapsMouseButtons(Bool)
    /// High contrast, and the Windows name of its color scheme, or an empty one. RDPKit sends it
    /// off at the start.
    case highContrast(isOn: Bool, colorScheme: String)
    /// The width of the text cursor in pixels, at least 1. Needs a server from Windows 10 on.
    case caretWidth(UInt32)
    /// Whether controls animate, off to reduce motion. Like the next three, it needs a server
    /// that takes the second set of extended parameters.
    case showsAnimations(Bool)
    /// Whether windows are translucent, off to reduce transparency.
    case showsTransparency(Bool)
    case hidesScrollBars(Bool)
    /// How long messages stay, in seconds.
    case messageDuration(UInt32)
    /// Whether the system's own surfaces are light or dark. Like the next one, it needs Windows
    /// 11 24H2 or Windows Server 2025 ([MS-RDPERP] notes 16 and 17).
    case systemUsesLightTheme(Bool)
    case appsUseLightTheme(Bool)

    /// SystemParam, which tells one parameter from another.
    var type: UInt32 {
        switch self {
        case .workArea: 0x0000_002F
        case .displayChange: 0x0000_F001
        case .taskbarPosition: 0x0000_F000
        case .dragsFullWindows: 0x0000_0025
        case .showsKeyboardCues: 0x0000_100B
        case .prefersKeyboard: 0x0000_0045
        case .swapsMouseButtons: 0x0000_0021
        case .highContrast: 0x0000_0043
        case .caretWidth: 0x0000_2007
        case .showsAnimations: 0x0000_F002
        case .showsTransparency: 0x0000_F003
        case .hidesScrollBars: 0x0000_F004
        case .messageDuration: 0x0000_F005
        case .systemUsesLightTheme: 0x0000_F010
        case .appsUseLightTheme: 0x0000_F011
        }
    }

    /// What the server's HandshakeEx must have for it ([MS-RDPERP] 2.2.2.4.1).
    var requiredFlags: RDPRemoteAppHandshakeFlags {
        switch self {
        case .workArea, .displayChange, .taskbarPosition, .dragsFullWindows, .showsKeyboardCues,
             .prefersKeyboard, .swapsMouseButtons, .highContrast:
            []
        case .caretWidth:
            .extendedParameters
        case .showsAnimations, .showsTransparency, .hidesScrollBars, .messageDuration:
            .extendedParameters2
        case .systemUsesLightTheme, .appsUseLightTheme:
            .extendedParameters3
        }
    }

    /// The Client System Parameters Update PDU; nil when a color scheme's name does not fit it.
    func encoded() -> Data? {
        var body = RDPRemoteAppClientPDU.uint32(type)
        switch self {
        case let .workArea(rect), let .displayChange(rect), let .taskbarPosition(rect):
            for edge in [rect.left, rect.top, rect.right, rect.bottom] {
                body.appendLittleEndianUInt16(edge)
            }
        case let .dragsFullWindows(isOn), let .showsKeyboardCues(isOn), let .prefersKeyboard(isOn),
             let .swapsMouseButtons(isOn), let .showsAnimations(isOn), let .showsTransparency(isOn),
             let .hidesScrollBars(isOn):
            body.appendUInt8(isOn ? 1 : 0)
        case let .highContrast(isOn, colorScheme):
            // TS_HIGHCONTRAST (2.2.2.4.2). The flags but the first say the feature is there, with
            // its hot key, as in the capture in 4.4.1. ColorScheme is a UNICODE_STRING, whose own
            // length field ColorSchemeLength counts, as that capture's 2 for an empty name shows.
            let name = Data(utf16LittleEndian: colorScheme)
            guard name.count <= 520 else {
                return nil
            }
            body.appendLittleEndianUInt32(isOn ? 0x7F : 0x7E)
            body.appendLittleEndianUInt32(UInt32(name.count + 2))
            body.appendLittleEndianUInt16(UInt16(name.count))
            body.append(name)
        case let .caretWidth(value):
            body.appendLittleEndianUInt32(max(1, value))
        case let .messageDuration(value):
            body.appendLittleEndianUInt32(value)
        case let .systemUsesLightTheme(isOn), let .appsUseLightTheme(isOn):
            body.appendLittleEndianUInt32(isOn ? 1 : 0)
        }
        return RDPRemoteAppClientPDU.encoded(RDPRemoteAppOrderType.systemParameter, body)
    }
}
