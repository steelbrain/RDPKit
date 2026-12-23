import Foundation
@testable import RDPKit
import Testing

// The rail channel's PDUs ([MS-RDPERP] 2.2.2). "Capture" is a network capture in its section 4.

@Test func remoteAppLaunchMatchesTheSpecCapture() throws {
    let app = RDPRemoteApp(program: "||iexplore", arguments: "www.bing.com", workingDirectory: "f:\\windows\\system32")
    // 4.3.1
    let expected = hexData("""
    01 00 5e 00 08 00 14 00 26 00 18 00 7c 00 7c 00
    69 00 65 00 78 00 70 00 6c 00 6f 00 72 00 65 00
    66 00 3a 00 5c 00 77 00 69 00 6e 00 64 00 6f 00
    77 00 73 00 5c 00 73 00 79 00 73 00 74 00 65 00
    6d 00 33 00 32 00 77 00 77 00 77 00 2e 00 62 00
    69 00 6e 00 67 00 2e 00 63 00 6f 00 6d 00
    """)
    #expect(try RDPRemoteAppClientPDU.encoded(RDPRemoteAppOrderType.execute, app.encodedExecuteBody()) == expected)
}

@Test func remoteAppLaunchFlags() throws {
    func flags(_ change: (inout RDPRemoteApp) -> Void) throws -> UInt16 {
        var app = RDPRemoteApp(program: "a", expandsArguments: false)
        change(&app)
        return try app.encodedExecuteBody().littleEndianUInt16(at: 0)
    }
    #expect(try flags { _ in } == 0)
    #expect(try flags { $0.expandsWorkingDirectory = true } == 0x0001)
    #expect(try flags { $0.isFile = true } == 0x0004)
    #expect(try flags { $0.expandsArguments = true } == 0x0008)
    #expect(try flags { $0.isApplicationUserModelID = true } == 0x0010)
    // TRANSLATE_FILES must not go without FILE.
    #expect(try flags { $0.translatesFile = true } == 0)
    #expect(try flags {
        $0.isFile = true
        $0.translatesFile = true
    } == 0x0006)
}

@Test func remoteAppLaunchRefusesStringsThatDoNotFit() throws {
    #expect(throws: RDPRemoteAppLaunchError.emptyProgram) { try RDPRemoteApp(program: "").encodedExecuteBody() }
    let longest = RDPRemoteApp(
        program: String(repeating: "p", count: 260),
        arguments: String(repeating: "a", count: 8_000),
        workingDirectory: String(repeating: "w", count: 260)
    )
    #expect(try longest.encodedExecuteBody().count == 8 + 520 + 520 + 16_000)
    var app = longest
    app.program += "p"
    #expect(throws: RDPRemoteAppLaunchError.tooLong(field: "program", byteCount: 522, maximumByteCount: 520)) {
        try app.encodedExecuteBody()
    }
    app = longest
    app.workingDirectory += "w"
    #expect(throws: RDPRemoteAppLaunchError.tooLong(field: "workingDirectory", byteCount: 522, maximumByteCount: 520)) {
        try app.encodedExecuteBody()
    }
    app = longest
    app.arguments += "a"
    #expect(throws: RDPRemoteAppLaunchError.tooLong(field: "arguments", byteCount: 16_002, maximumByteCount: 16_000)) {
        try app.encodedExecuteBody()
    }
}

@Test func remoteAppClientPDUsMatchTheSpecCaptures() {
    // 4.2.2, whose flags are TS_RAIL_CLIENTSTATUS_ALLOWLOCALMOVESIZE alone.
    #expect(RDPRemoteAppClientPDU.encoded(RDPRemoteAppOrderType.clientStatus, hexData("01 00 00 00"))
        == hexData("0b 00 08 00 01 00 00 00"))
    // 4.4.1
    #expect(RDPRemoteAppSystemParameter.highContrast(isOn: false, colorScheme: "").encoded()
        == hexData("03 00 12 00 43 00 00 00 7e 00 00 00 02 00 00 00 00 00"))
    // 4.5.1
    #expect(RDPRemoteAppClientPDU.windowFlag(RDPRemoteAppOrderType.activate, windowID: 0x0001_014E, true)
        == hexData("02 00 09 00 4e 01 01 00 01"))
    // 4.5.2
    #expect(RDPRemoteAppClientPDU.systemMenu(windowID: 0x0009_0122, x: -92, y: 586)
        == hexData("0c 00 0c 00 22 01 09 00 a4 ff 4a 02"))
    // 4.5.3
    #expect(RDPRemoteAppClientPDU.systemCommand(
        windowID: 0x0002_0052,
        command: RDPRemoteAppSession.WindowCommand.minimize.rawValue
    ) == hexData("04 00 0a 00 52 00 02 00 20 f0"))
    // 4.5.4
    #expect(RDPRemoteAppClientPDU.notifyEvent(
        iconID: .init(windowID: 0x0002_01AA, iconID: 2),
        message: RDPRemoteAppSession.NotificationIconEvent.rightButtonDown.rawValue
    ) == hexData("06 00 10 00 aa 01 02 00 02 00 00 00 04 02 00 00"))
    // 4.5.6
    #expect(RDPRemoteAppClientPDU.applicationIDRequest(windowID: 0x0002_0052)
        == hexData("0e 00 08 00 52 00 02 00"))
    // 4.6.1
    #expect(RDPRemoteAppClientPDU.windowMove(
        RDPRemoteAppOrderType.windowMove,
        windowID: 0x0002_0020,
        edges: [777, 256, 1_499, 392]
    ) == hexData("08 00 10 00 20 00 02 00 09 03 00 01 db 05 88 01"))
}

@Test func remoteAppClientStatusAnnouncesWhatTheAppHandles() {
    func flags(_ features: RDPRemoteAppFeatures, isAutoReconnecting: Bool = false) -> UInt32 {
        RDPRemoteAppClientPDU.clientStatus(features: features, isAutoReconnecting: isAutoReconnecting)
            .littleEndianUInt32(at: 4)
    }
    // Z-order sync, resize margins, high-DPI icons and display requests.
    #expect(flags([]) == 0x0000_00B4)
    #expect(flags(.localMoveSize) == 0x0000_00B5)
    #expect(flags(.appBars) == 0x0000_00F4)
    #expect(flags(.windowCloaking) == 0x0000_02B4)
    #expect(flags([], isAutoReconnecting: true) == 0x0000_00B6)
    #expect(flags(RDPRemoteAppFeatures(rawValue: .max)) == 0x0000_02F5)
}

@Test func remoteAppSystemParameterBodies() {
    let rect = RDPFrameRect(left: 0, top: 25, right: 1_280, bottom: 720)
    let encodings: [(RDPRemoteAppSystemParameter, String)] = [
        (.workArea(rect), "03 00 10 00 2f 00 00 00 00 00 19 00 00 05 d0 02"),
        (.displayChange(rect), "03 00 10 00 01 f0 00 00 00 00 19 00 00 05 d0 02"),
        (.taskbarPosition(rect), "03 00 10 00 00 f0 00 00 00 00 19 00 00 05 d0 02"),
        (.dragsFullWindows(true), "03 00 09 00 25 00 00 00 01"),
        (.showsKeyboardCues(false), "03 00 09 00 0b 10 00 00 00"),
        (.prefersKeyboard(true), "03 00 09 00 45 00 00 00 01"),
        (.swapsMouseButtons(true), "03 00 09 00 21 00 00 00 01"),
        (.highContrast(isOn: true, colorScheme: "Hi"), "03 00 16 00 43 00 00 00 7f 00 00 00 06 00 00 00 04 00 48 00 69 00"),
        (.caretWidth(0), "03 00 0c 00 07 20 00 00 01 00 00 00"),
        (.showsAnimations(false), "03 00 09 00 02 f0 00 00 00"),
        (.showsTransparency(true), "03 00 09 00 03 f0 00 00 01"),
        (.hidesScrollBars(true), "03 00 09 00 04 f0 00 00 01"),
        (.messageDuration(5), "03 00 0c 00 05 f0 00 00 05 00 00 00"),
        (.systemUsesLightTheme(false), "03 00 0c 00 10 f0 00 00 00 00 00 00"),
        (.appsUseLightTheme(true), "03 00 0c 00 11 f0 00 00 01 00 00 00"),
    ]
    for (parameter, hex) in encodings {
        #expect(parameter.encoded() == hexData(hex), "\(parameter)")
    }
    #expect(RDPRemoteAppSystemParameter.highContrast(isOn: true, colorScheme: String(repeating: "x", count: 261)).encoded() == nil)
}

@Test func remoteAppServerPDUsParseFromTheSpecCaptures() throws {
    // 4.2.1
    #expect(try RDPRemoteAppServerPDU.parse(hexData("05 00 08 00 71 17 00 00")) == .handshake(buildNumber: 6_001, flags: []))
    // xrdp 0.10.1, whose orderLength does not count the header.
    #expect(try RDPRemoteAppServerPDU.parse(hexData("05 00 04 00 01 00 00 00")) == .handshake(buildNumber: 1, flags: []))
    // 4.3.2
    #expect(try RDPRemoteAppServerPDU.parse(hexData("""
    80 00 24 00 08 00 03 00 15 00 00 00 00 00 14 00
    7c 00 7c 00 57 00 72 00 6f 00 6e 00 67 00 41 00
    70 00 70 00
    """)) == .launchResult(RDPRemoteAppLaunchResult(program: "||WrongApp", code: .notInAllowlist, systemError: 0x15)))
    // 4.5.7, whose string field is 512 bytes where 2.2.2.8.1 says 520.
    let applicationID = utf16LittleEndian("microsoft.windows.notepad")
    let response = hexData("0f 00 08 02 52 00 02 00") + applicationID + Data(count: 512 - applicationID.count)
    #expect(response.count == 520)
    #expect(try RDPRemoteAppServerPDU.parse(response) == .applicationID(
        windowID: 0x0002_0052,
        applicationID: "microsoft.windows.notepad",
        processID: nil,
        processImageName: nil
    ))
    // 4.6.2
    #expect(try RDPRemoteAppServerPDU.parse(hexData("09 00 10 00 94 00 01 00 01 00 08 00 2c 05 e9 03")) == .moveSize(
        isStart: true,
        RDPRemoteAppMoveSize(windowID: 0x0001_0094, kind: .bottomRight, position: .init(x: 1_324, y: 1_001))
    ))
    // 4.6.3
    #expect(try RDPRemoteAppServerPDU.parse(hexData("""
    0a 00 18 00 94 00 01 00 48 06 b8 04 00 00 00 00 70 00 1b 00 4c 06 bc 04
    """)) == .sizeLimits(windowID: 0x0001_0094, RDPRemoteAppWindow.SizeLimits(
        maximizedOrigin: .init(x: 0, y: 0),
        maximizedSize: .init(width: 1_608, height: 1_208),
        minimumSize: .init(width: 112, height: 27),
        maximumSize: .init(width: 1_612, height: 1_212)
    )))
    // 4.7.1
    #expect(try RDPRemoteAppServerPDU.parse(hexData("14 00 08 00 10 05 40 00")) == .zOrderMarker(windowID: 0x0040_0510))
    // 4.8.1
    #expect(try RDPRemoteAppServerPDU.parse(hexData("16 00 08 00 01 00 00 00")) == .displayRequired(true))
}

@Test func remoteAppServerPDUsWithoutACapture() throws {
    #expect(try RDPRemoteAppServerPDU.parse(hexData("13 00 0c 00 f4 65 00 00 45 00 00 00"))
        == .handshake(buildNumber: 26_100, flags: [.enhanced, .snapArrange, .extendedParameters3]))
    #expect(try RDPRemoteAppServerPDU.parse(hexData("03 00 09 00 11 00 00 00 01")) == .screenSaver(isEnabled: true))
    #expect(try RDPRemoteAppServerPDU.parse(hexData("03 00 09 00 77 00 00 00 00")) == .screenSaverLock(isEnabled: false))
    #expect(try RDPRemoteAppServerPDU.parse(hexData("15 00 09 00 52 00 02 00 01"))
        == .cloak(windowID: 0x0002_0052, isCloaked: true))
    #expect(try RDPRemoteAppServerPDU.parse(hexData("09 00 10 00 94 00 01 00 00 00 09 00 f0 ff 20 00")) == .moveSize(
        isStart: false,
        RDPRemoteAppMoveSize(windowID: 0x0001_0094, kind: .move, position: .init(x: -16, y: 32))
    ))
    func field(_ string: String) -> Data {
        let data = utf16LittleEndian(string)
        return data + Data(count: 520 - data.count)
    }
    let extended = hexData("18 00 1c 04 52 00 02 00") + field("App.Id") + hexData("39 05 00 00") + field("notepad.exe")
    #expect(try RDPRemoteAppServerPDU.parse(extended) == .applicationID(
        windowID: 0x0002_0052,
        applicationID: "App.Id",
        processID: 1_337,
        processImageName: "notepad.exe"
    ))
    for orderType: UInt16 in [0x0D, 0x10, 0x11, 0x12] {
        #expect(try RDPRemoteAppServerPDU.parse(RDPRemoteAppClientPDU.encoded(orderType, Data(count: 4)))
            == .unused(orderType: orderType))
    }
    #expect(try RDPRemoteAppServerPDU.parse(hexData("99 00 04 00")) == .unknown(orderType: 0x99))
}

@Test func remoteAppServerPDUsRejectMalformedInput() {
    let malformed = [
        "", // no header
        "05 00 08", // half a header
        "05 00 03 00", // orderLength below the header's own size
        "05 00 08 00 71 17", // orderLength past the data
        "05 00 06 00 71 17", // no whole buildNumber
        "13 00 08 00 f4 65 00 00", // HandshakeEx without flags
        "03 00 09 00 12 00 00 00 01", // not a server parameter
        "09 00 10 00 94 00 01 00 01 00 0c 00 2c 05 e9 03", // not a MoveSizeType
        "80 00 10 00 08 00 03 00 15 00 00 00 00 00 14 00", // ExeOrFileLength past the data
        "18 00 08 00 52 00 02 00", // no strings
        "0a 00 0c 00 94 00 01 00 48 06 b8 04",
    ]
    for hex in malformed {
        #expect(throws: RDPDecodeError.self, "\(hex)") { try RDPRemoteAppServerPDU.parse(hexData(hex)) }
    }
    // A string over MAX_PATH.
    #expect(throws: RDPDecodeError.invalidRemoteAppPDU) {
        try RDPRemoteAppServerPDU.parse(RDPRemoteAppClientPDU.encoded(0x0F, Data(count: 4 + 522)))
    }
    // Weston ends the program in its answer with a terminator, which can come on top of the longest.
    func launchResult(_ programLength: Int) throws -> RDPRemoteAppServerPDU {
        let program = utf16LittleEndian(String(repeating: "p", count: programLength), nullTerminated: true)
        var body = hexData("00 00 00 00 00 00 00 00 00 00")
        body.appendLittleEndianUInt16(UInt16(program.count))
        return try .parse(RDPRemoteAppClientPDU.encoded(0x80, body + program))
    }
    #expect(throws: Never.self) { try launchResult(260) }
    #expect(throws: RDPDecodeError.invalidRemoteAppPDU) { try launchResult(261) }
    // Every prefix of a valid PDU, with the length it says.
    let pdu = hexData("80 00 24 00 08 00 03 00 15 00 00 00 00 00 14 00") + utf16LittleEndian("||WrongApp")
    for count in 0 ..< pdu.count {
        #expect(throws: RDPDecodeError.self) { try RDPRemoteAppServerPDU.parse(pdu.prefix(count)) }
    }
}
