import Foundation
import NIOCore
@testable import RDPKit
import Testing

private let arcRandomBits = Data((1 ... 16).map { UInt8($0 * 11) })

/// ARC_CS_PRIVATE_PACKET ([MS-RDPBCGR] 2.2.4.3). The SecurityVerifier was computed apart,
/// with Python's hmac module and `openssl mac`: HMAC-MD5 keyed with the ArcRandomBits
/// 0b 16 21 … b0 over 32 zero bytes, the client random under TLS and CredSSP.
@Test func autoReconnectCookieSignsTheClientRandomWithItsRandomBits() throws {
    let cookie = try #require(RDPAutoReconnectCookie(logonID: 0x1234_5678, arcRandomBits: arcRandomBits))

    #expect(arcRandomBits == hexData("0b 16 21 2c 37 42 4d 58 63 6e 79 84 8f 9a a5 b0"))
    #expect(cookie.securityVerifier == hexData("84 72 b7 1e 6b 17 b1 61 1a a0 55 6a 57 c3 48 42"))
    #expect(cookie.clientPacket == hexData("""
        1c 00 00 00 01 00 00 00 78 56 34 12
        84 72 b7 1e 6b 17 b1 61 1a a0 55 6a 57 c3 48 42
        """))
}

@Test func autoReconnectCookieNeedsSixteenRandomBytes() {
    #expect(RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 15)) == nil)
    #expect(RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 17)) == nil)
    #expect(RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 16))?.arcRandomBits == Data(count: 16))
}

/// cbAutoReconnectCookie, then the cookie, end the Extended Info Packet
/// ([MS-RDPBCGR] 2.2.1.11.1.1.1); without a cookie the length is 0.
@Test func clientInfoEndsWithTheAutoReconnectCookie() throws {
    let cookie = try #require(RDPAutoReconnectCookie(logonID: 0x1234_5678, arcRandomBits: arcRandomBits))
    let credentials = RDPCredentials(username: "rdp-user", domain: "LAB", password: "secret")
    let without = try RDPClientInfoPDU(credentials: credentials).encodedPDUData()
    let with = try RDPClientInfoPDU(credentials: credentials, autoReconnectCookie: cookie).encodedPDUData()

    #expect(without.suffix(2) == Data([0x00, 0x00]))
    #expect(with.prefix(without.count - 2) == without.prefix(without.count - 2))
    #expect(with.suffix(30) == hexData("1c 00") + cookie.clientPacket)
}

/// The cookie lets whoever holds it into the session, so logs and encoded reports
/// keep only its logon ID.
@Test func autoReconnectCookieLeavesItsRandomBitsOutOfDescriptionsAndEncoding() throws {
    let cookie = try #require(RDPAutoReconnectCookie(logonID: 7, arcRandomBits: arcRandomBits))
    let configuration = RDPConnectionConfiguration(host: "example.test", autoReconnectCookie: cookie)
    var report = RDPSessionClient().dryRun(configuration: configuration)
    report.rdpAutoReconnectCookie = cookie
    var dumped = ""
    dump(configuration, to: &dumped)
    dump(report, to: &dumped)
    let json = try String(decoding: JSONEncoder().encode(report), as: UTF8.self)

    #expect(configuration.autoReconnectCookie == cookie)
    for text in [String(describing: cookie), String(reflecting: cookie), String(describing: configuration), dumped, json] {
        #expect(!text.contains(arcRandomBits.base64EncodedString()))
        #expect(!text.contains(arcRandomBits.rdpHexString))
        #expect(!text.contains("11, 22, 33"))
    }
    #expect(json.contains(#""rdpAutoReconnectCookie":{"logonID":7}"#))
}

/// The server may send a new cookie at any time; the report keeps the latest
/// ([MS-RDPBCGR] 5.5).
@Test func reportKeepsTheLatestAutoReconnectCookie() throws {
    let first = try #require(RDPAutoReconnectCookie(logonID: 2, arcRandomBits: arcRandomBits))
    let latest = try #require(RDPAutoReconnectCookie(logonID: 3, arcRandomBits: Data(arcRandomBits.reversed())))
    let run = try KRdpCapture.run(
        appending: [
            saveSessionInfo(with: first),
            saveSessionInfo(with: latest),
            KRdpCapture.emptyGraphicsFrame(id: 1),
        ],
        frameCaptureLimit: 2
    )

    #expect(run.report.error == nil)
    #expect(run.report.rdpAutoReconnectCookie == latest)
}

/// The kernel giving up on a silent server ends a live session as a lost connection, not as
/// the server's close, and the report keeps the cookie to reconnect with ([MS-RDPBCGR] 5.5).
/// This is only about what becomes of the error once the event loop read it;
/// `aDroppedConnectionIsReportedLost` has a write meet the broken socket first.
@Test func aSilentServerEndsALiveSessionAsALostConnection() throws {
    let cookie = try #require(RDPAutoReconnectCookie(logonID: 2, arcRandomBits: arcRandomBits))
    let clientChannel = Locked<Channel?>(nil)
    let run = try KRdpCapture.run(
        appending: [saveSessionInfo(with: cookie), KRdpCapture.emptyGraphicsFrame(id: 0x5EED_0001)],
        frameCaptureLimit: nil,
        onTrailingClientPacket: { _, packet in
            if packet.containsSubsequence(KRdpCapture.frameAcknowledgeHeader), packet.containsSubsequence(Data([0x01, 0x00, 0xED, 0x5E])) {
                clientChannel.value?.pipeline.fireErrorCaught(IOError(errnoCode: ETIMEDOUT, reason: "read"))
            }
        },
        onInputReady: { input in
            clientChannel.withLock { $0 = Mirror(reflecting: input).descendant("channel") as? Channel }
        }
    )

    #expect(run.report.rdpGraphicsFirstFrame != nil)
    #expect(run.report.failure == .connectionLost)
    #expect(run.report.error == "receive failed: connection lost: Operation timed out")
    #expect(run.report.rdpAutoReconnectCookie == cookie)
}

/// The report says when the server notified a logon, and what logon error it sent, as it
/// sent them ([MS-RDPBCGR] 2.2.10.1.1).
@Test func reportRecordsLogonNotificationsAndErrors() throws {
    var plainNotify = Data()
    plainNotify.appendLittleEndianUInt32(0x0000_0002) // INFOTYPE_LOGON_PLAINNOTIFY
    plainNotify.append(Data(repeating: 0, count: 576))
    var logonErrors = Data()
    logonErrors.appendLittleEndianUInt32(0x0000_0003) // INFOTYPE_LOGON_EXTENDED_INF
    logonErrors.appendLittleEndianUInt16(18) // Length
    logonErrors.appendLittleEndianUInt32(0x0000_0002) // LOGON_EX_LOGONERRORS
    logonErrors.appendLittleEndianUInt32(8) // cbFieldData
    logonErrors.appendLittleEndianUInt32(0xFFFF_FFFF) // ERROR_CODE_ACCESS_DENIED
    logonErrors.appendLittleEndianUInt32(0) // LOGON_FAILED_BAD_PASSWORD
    logonErrors.append(Data(repeating: 0, count: 570)) // Pad
    let cookie = try #require(RDPAutoReconnectCookie(logonID: 2, arcRandomBits: arcRandomBits))

    let beforeLogon = try KRdpCapture.run(appending: [
        KRdpCapture.ioPacket(KRdpCapture.shareData(pduType2: 0x26, payload: logonErrors)),
        // An auto-reconnect cookie is no logon notification.
        saveSessionInfo(with: cookie),
        KRdpCapture.emptyGraphicsFrame(id: 1),
    ], frameCaptureLimit: 2).report
    #expect(beforeLogon.error == nil)
    #expect(beforeLogon.rdpLogonNotification == nil)
    #expect(beforeLogon.rdpLogonErrorInfo == RDPLogonErrorInfo(
        errorNotificationType: 0xFFFF_FFFF,
        errorNotificationData: 0
    ))

    let afterLogon = try KRdpCapture.run(appending: [
        KRdpCapture.ioPacket(KRdpCapture.shareData(pduType2: 0x26, payload: plainNotify)),
        KRdpCapture.emptyGraphicsFrame(id: 1),
    ], frameCaptureLimit: 2).report
    #expect(afterLogon.error == nil)
    #expect(afterLogon.rdpLogonNotification == .plainNotify)
    #expect(afterLogon.rdpLogonErrorInfo == nil)
}

/// A Save Session Info PDU with only an ARC_SC_PRIVATE_PACKET ([MS-RDPBCGR] 2.2.10.1.1.4).
private func saveSessionInfo(with cookie: RDPAutoReconnectCookie) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt32(0x0000_0003) // INFOTYPE_LOGON_EXTENDED_INF
    payload.appendLittleEndianUInt16(38) // Length
    payload.appendLittleEndianUInt32(0x0000_0001) // LOGON_EX_AUTORECONNECTCOOKIE
    payload.appendLittleEndianUInt32(28) // cbFieldData
    payload.appendLittleEndianUInt32(28) // cbLen
    payload.appendLittleEndianUInt32(1) // Version
    payload.appendLittleEndianUInt32(cookie.logonID)
    payload.append(cookie.arcRandomBits)
    payload.append(Data(repeating: 0, count: 570)) // Pad
    return KRdpCapture.ioPacket(KRdpCapture.shareData(pduType2: 0x26, payload: payload))
}
