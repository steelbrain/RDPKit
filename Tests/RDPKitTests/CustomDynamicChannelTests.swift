import Foundation
import NIOCore
import NIOEmbedded
@testable import RDPKit
import Testing

@Test func customDynamicChannelSessionEncodesSingleAndFragmentedDataAndClose() throws {
    let channel = try makeActiveEmbeddedChannel()
    defer { _ = try? channel.finish() }

    let session = RDPDynamicChannelSession(
        channelName: "rdpty::v1",
        channelID: 42,
        userChannelID: 1007,
        staticChannelID: 1005,
        channel: channel
    )
    #expect(!session.isEnded)

    // Small payload fits in one DYNVC_DATA PDU.
    #expect(session.send(Data("hello".utf8)))
    let firstPacket = try readAllOutbound(from: channel)
    #expect(firstPacket.count == 1)
    let firstDVC = try extractStaticChannelPayload(fromTPKT: firstPacket[0], expectedChannelID: 1005)
    let parsedFirst = try #require(try RDPDynamicVirtualChannelDataPDU.parseIfPresent(from: firstDVC))
    #expect(parsedFirst.channelID == 42)
    #expect(parsedFirst.payload == Data("hello".utf8))

    // Large payload (> 1600 bytes) fragments across DataFirst + Data PDUs.
    let largePayload = Data((0 ..< 4_000).map { UInt8($0 & 0xFF) })
    #expect(session.send(largePayload))
    let fragmentedPackets = try readAllOutbound(from: channel)
    #expect(fragmentedPackets.count == 3)
    var reassembled = Data()
    for (index, packet) in fragmentedPackets.enumerated() {
        let dvc = try extractStaticChannelPayload(fromTPKT: packet, expectedChannelID: 1005)
        if index == 0 {
            let first = try #require(try RDPDynamicVirtualChannelDataFirstPDU.parseIfPresent(from: dvc))
            #expect(first.channelID == 42)
            #expect(first.totalLength == 4_000)
            reassembled.append(first.payload)
        } else {
            let next = try #require(try RDPDynamicVirtualChannelDataPDU.parseIfPresent(from: dvc))
            #expect(next.channelID == 42)
            reassembled.append(next.payload)
        }
    }
    #expect(reassembled == largePayload)

    // Client-initiated close sends one DYNVC_CLOSE PDU after what was sent before it, and blocks
    // further sends/closes.
    #expect(session.send(Data("bye".utf8)))
    #expect(session.close())
    #expect(session.isEnded)
    #expect(!session.close())
    #expect(!session.send(Data("after-close".utf8)))

    let closePackets = try readAllOutbound(from: channel)
    try #require(closePackets.count == 2)
    let byeDVC = try extractStaticChannelPayload(fromTPKT: closePackets[0], expectedChannelID: 1005)
    #expect(try RDPDynamicVirtualChannelDataPDU.parseIfPresent(from: byeDVC)?.payload == Data("bye".utf8))
    let closeDVC = try extractStaticChannelPayload(fromTPKT: closePackets[1], expectedChannelID: 1005)
    let parsedClose = try #require(try RDPDynamicVirtualChannelClosePDU.parseIfPresent(from: closeDVC))
    #expect(parsedClose.channelID == 42)
    // Subsequent server close ack does not re-transition state.
    #expect(!session.markClosedByServer())
}

@Test func customDynamicChannelSessionMarkClosedByServerPreventsWritesAndClientClose() throws {
    let channel = try makeActiveEmbeddedChannel()
    defer { _ = try? channel.finish() }

    let session = RDPDynamicChannelSession(
        channelName: "rdpty::v1",
        channelID: 7,
        userChannelID: 1007,
        staticChannelID: 1005,
        channel: channel
    )
    #expect(session.markClosedByServer())
    #expect(session.isEnded)
    #expect(!session.markClosedByServer())
    #expect(!session.close())
    #expect(!session.send(Data([1, 2, 3])))
    #expect(try readAllOutbound(from: channel).isEmpty)
}

@Test func clientConnectionAcceptsConfiguredCustomDynamicChannelsAndHandlesLifecycle() throws {
    let embedded = try makeActiveEmbeddedChannel()
    defer { _ = try? embedded.finish() }
    let readerHandler = RDPTransportReader(onWireReceive: nil, transcript: nil)
    try embedded.pipeline.syncOperations.addHandler(readerHandler)
    let boundReader = NIOLoopBound(readerHandler, eventLoop: embedded.eventLoop)

    let opened = Locked<[(String, UInt32)]>([])
    let openedSessions = Locked<[UInt32: RDPDynamicChannelSession]>([:])
    let received = Locked<[(UInt32, Data)]>([])
    let closed = Locked<[UInt32]>([])

    let config = RDPConnectionConfiguration(
        host: "example.invalid",
        customDynamicChannels: ["rdpty::v1"]
    )
    let callbacks = RDPSessionCallbacks(
        onDynamicChannelOpen: { session in
            opened.withLock { $0.append((session.channelName, session.channelID)) }
            openedSessions.withLock { $0[session.channelID] = session }
        },
        onDynamicChannelData: { session, data in
            received.withLock { $0.append((session.channelID, data)) }
        },
        onDynamicChannelClose: { session in
            closed.withLock { $0.append(session.channelID) }
        }
    )
    let transport = RDPTransport(channel: embedded, reader: boundReader, timeoutSeconds: 5, callbacks: callbacks)
    let connection = RDPClientConnection(configuration: config, callbacks: callbacks)
    connection.transport = transport
    connection.userChannelID = 1007
    connection.drdynvcChannelID = 1005

    // 1. Unconfigured channel name is rejected with E_NOTIMPL and does not invoke open callback.
    try connection.handleDynamicChannelPDU(makeCreateRequestPDU(channelID: 1, name: "unknown::v1"), packet: Data())
    let rejectPackets = try readAllOutbound(from: embedded)
    #expect(rejectPackets.count == 1)
    let rejectDVC = try extractStaticChannelPayload(fromTPKT: rejectPackets[0], expectedChannelID: 1005)
    #expect(rejectDVC == RDPDynamicVirtualChannelCreateResponse(
        channelID: 1,
        creationStatus: Int32(bitPattern: 0x8000_4001)
    ).encoded())
    #expect(opened.value.isEmpty)

    // 2. Two concurrent configured channels with the same name are both accepted and kept separate.
    try connection.handleDynamicChannelPDU(makeCreateRequestPDU(channelID: 10, name: "rdpty::v1"), packet: Data())
    try connection.handleDynamicChannelPDU(makeCreateRequestPDU(channelID: 11, name: "rdpty::v1"), packet: Data())
    let acceptPackets = try readAllOutbound(from: embedded)
    #expect(acceptPackets.count == 2)
    #expect(try extractStaticChannelPayload(fromTPKT: acceptPackets[0], expectedChannelID: 1005)
        == RDPDynamicVirtualChannelCreateResponse(channelID: 10, creationStatus: 0).encoded())
    #expect(try extractStaticChannelPayload(fromTPKT: acceptPackets[1], expectedChannelID: 1005)
        == RDPDynamicVirtualChannelCreateResponse(channelID: 11, creationStatus: 0).encoded())
    #expect(opened.value.count == 2)
    #expect(opened.value[0] == ("rdpty::v1", 10))
    #expect(opened.value[1] == ("rdpty::v1", 11))

    // 3. Reassembled multi-fragment data on channel 10 and single-chunk data on channel 11.
    let bigMessage = Data(repeating: 0xAB, count: 2_500)
    for pdu in RDPDynamicVirtualChannelDataPacketizer(channelID: 10, payload: bigMessage).encodedPDUs() {
        try connection.handleDynamicChannelPDU(pdu, packet: Data())
    }
    try connection.handleDynamicChannelPDU(
        RDPDynamicVirtualChannelDataPDU(channelID: 11, payload: Data("ping".utf8)).encoded(),
        packet: Data()
    )
    let receivedItems = received.value
    try #require(receivedItems.count == 2)
    #expect(receivedItems[0].0 == 10 && receivedItems[0].1 == bigMessage)
    #expect(receivedItems[1].0 == 11 && receivedItems[1].1 == Data("ping".utf8))

    // 4. Server-initiated close on channel 10 fires onDynamicChannelClose and echoes DYNVC_CLOSE.
    try connection.handleDynamicChannelPDU(RDPDynamicVirtualChannelClosePDU(channelID: 10).encoded(), packet: Data())
    #expect(closed.value == [10])
    #expect(openedSessions.value[10]?.isEnded == true)
    let echoPackets = try readAllOutbound(from: embedded)
    #expect(echoPackets.count == 1)
    #expect(try extractStaticChannelPayload(fromTPKT: echoPackets[0], expectedChannelID: 1005)
        == RDPDynamicVirtualChannelClosePDU(channelID: 10).encoded())

    // 5. Client-initiated close on channel 11 sends DYNVC_CLOSE; server's reply does not echo or fire onClose.
    let session11 = try #require(openedSessions.value[11])
    #expect(session11.close())
    let clientClosePackets = try readAllOutbound(from: embedded)
    #expect(clientClosePackets.count == 1)
    #expect(try extractStaticChannelPayload(fromTPKT: clientClosePackets[0], expectedChannelID: 1005)
        == RDPDynamicVirtualChannelClosePDU(channelID: 11).encoded())

    try connection.handleDynamicChannelPDU(RDPDynamicVirtualChannelClosePDU(channelID: 11).encoded(), packet: Data())
    #expect(closed.value == [10])
    #expect(try readAllOutbound(from: embedded).isEmpty)

    // 6. Disconnect closes any remaining open custom channels and notifies onDynamicChannelClose.
    try connection.handleDynamicChannelPDU(makeCreateRequestPDU(channelID: 12, name: "rdpty::v1"), packet: Data())
    _ = try readAllOutbound(from: embedded)
    connection.closeCustomDynamicChannelsForDisconnect()
    #expect(closed.value == [10, 12])
    #expect(openedSessions.value[12]?.isEnded == true)
}

private func makeActiveEmbeddedChannel() throws -> EmbeddedChannel {
    let channel = EmbeddedChannel()
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
    return channel
}

private func makeCreateRequestPDU(channelID: UInt32, name: String) -> Data {
    var data = Data()
    data.appendUInt8(RDPDynamicVirtualChannelHeader(
        channelIDLength: dynamicVirtualChannelIDLengthCode(channelID),
        command: .create
    ).encodedByte)
    data.appendDynamicVirtualChannelID(channelID)
    data.append(Data(name.utf8))
    data.appendUInt8(0)
    return data
}

private func readAllOutbound(from channel: EmbeddedChannel) throws -> [Data] {
    channel.embeddedEventLoop.run()
    var packets: [Data] = []
    while let buffer: ByteBuffer = try channel.readOutbound() {
        if let bytes = buffer.getBytes(at: buffer.readerIndex, length: buffer.readableBytes) {
            packets.append(Data(bytes))
        }
    }
    return packets
}

private func extractStaticChannelPayload(fromTPKT tpkt: Data, expectedChannelID: UInt16) throws -> Data {
    let x224Data = try X224DataTPDU.unwrap(tpkt)
    var cursor = ByteCursor(x224Data)
    let header = try cursor.readUInt8()
    #expect(header == 0x64) // MCS Send Data Request
    _ = try cursor.readBigEndianUInt16() // initiator offset
    let channelID = try cursor.readBigEndianUInt16()
    #expect(channelID == expectedChannelID)
    _ = try cursor.readUInt8() // priority/segmentation
    let lenFirst = try cursor.readUInt8()
    let payloadLength: Int = if lenFirst & 0x80 != 0 {
        Int(((UInt16(lenFirst & 0x7F) << 8) | UInt16(try cursor.readUInt8())))
    } else {
        Int(lenFirst)
    }
    let userData = try cursor.readData(count: payloadLength)
    let chunk = try RDPStaticVirtualChannelPDU.parse(
        fromUserData: userData,
        maximumChunkByteCount: RDPStaticVirtualChannelPDU.maximumPayloadByteCount
    )
    return chunk.payload
}
