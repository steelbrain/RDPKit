import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSL
import NIOWebSocket
@testable import RDPKit
import Testing

/// A fast-path pointer update that hides the pointer, a message on its own.
private let message = Data([0x00, 0x05, 0x05, 0x00, 0x00])

/// A connection past its TLS handshake, whose client event loop a test can hold while the
/// server acts, so that everything the server did is there when the client's next work runs.
private struct EstablishedConnection {
    let client: RDPClientConnection
    let transport: RDPTransport
    let server: Channel
    private let serverGroup: MultiThreadedEventLoopGroup

    init(route: TransportRoute, callbacks: RDPSessionCallbacks = RDPSessionCallbacks()) throws {
        // Not the client's event loop, which the test holds.
        serverGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        (client, server) = try route.negotiate(callbacks: callbacks, serverGroup: serverGroup)
        transport = try #require(client.transport)
        _ = try transport.startTLS(serverHostname: nil)
    }

    func shutDown() {
        client.transport?.close()
        serverGroup.shutdownGracefully { _ in }
    }

    /// Holds the client's event loop while `serverActs` runs on the server's, then runs
    /// `clientActs` on the client's before it looks at the socket again.
    func whileClientWaits(
        serverActs: @escaping @Sendable (Channel) throws -> Void,
        clientActs: @escaping @Sendable (Channel) -> Void = { _ in }
    ) throws {
        let isHolding = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let channel = transport.channel
        channel.eventLoop.execute {
            isHolding.signal()
            release.wait()
            clientActs(channel)
        }
        isHolding.wait()
        defer { release.signal() }
        let server = server
        try server.eventLoop.submit { try serverActs(server) }.wait()
        // What the server sent has crossed the loopback interface.
        usleep(50_000)
    }

    /// What ends the connection, after any messages before it.
    func end() -> (messageCount: Int, error: Error?) {
        var count = 0
        while true {
            do {
                _ = try transport.receive(timeout: .seconds(10))
                count += 1
            } catch {
                return (count, error)
            }
        }
    }
}

/// Closes the server's socket at once, below its TLS and WebSocket handlers, with a FIN or a reset.
private func closeSocket(_ channel: Channel, resetting: Bool) {
    KRdpCapture.endConnection(channel, resetting ? .reset : .close)
}

/// Sends the close_notify of the server's own TLS, which is inside the gateway's over a WebSocket.
private func endServerTLS(_ channel: Channel) throws {
    // Closing from the handler after it reaches that TLS handler first.
    try channel.pipeline.syncOperations.context(handlerType: TLSSelectingHandler.self).close(promise: nil)
}

private func send(_ channel: Channel) {
    channel.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
}

private func isClose(_ error: Error?) -> Bool {
    error.map(isConnectionClose) ?? false
}

/// A dropped connection is reported lost, not closed by the server, whether the event loop reads
/// the socket error or a write finds the connection gone first: SwiftNIO then closes the channel
/// without passing an error on.
@Test(arguments: TransportRoute.allCases, [true, false])
func aDroppedConnectionIsReportedLost(route: TransportRoute, isFoundByAWrite: Bool) throws {
    let connection = try EstablishedConnection(route: route)
    defer { connection.shutDown() }
    try connection.whileClientWaits { closeSocket($0, resetting: true) } clientActs: { channel in
        if isFoundByAWrite {
            send(channel)
        }
    }

    #expect(connection.end().error is IOError)
}

/// So is one that a write below the reader finds dropped, such as the answer to a gateway's ping,
/// and no message that came before the ping is lost: the last may be the server's reason for
/// ending the session.
@Test func aPongThatFindsTheConnectionDroppedReportsItLost() throws {
    let connection = try EstablishedConnection(route: .webSocket)
    defer { connection.shutDown() }
    try connection.whileClientWaits { server in
        let tunnel = try server.pipeline.syncOperations.context(handlerType: TestServerWebSocketTunnelBridge.self)
        server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
        tunnel.writeAndFlush(NIOAny(WebSocketFrame(fin: true, opcode: .ping, data: ByteBuffer(string: "ping"))), promise: nil)
        closeSocket(server, resetting: true)
    }

    let end = connection.end()
    #expect(end.messageCount == 1)
    #expect(end.error is IOError)
}

/// A server that closed the connection resets it for what the client still sends, so the next
/// write fails like one on a dropped connection. It is the server's close all the same.
@Test func sendingAfterTheServerClosedIsStillItsClose() throws {
    let connection = try EstablishedConnection(route: .direct)
    defer { connection.shutDown() }
    try connection.whileClientWaits { closeSocket($0, resetting: false) } clientActs: { channel in
        send(channel)
        usleep(50_000)
        send(channel)
    }

    let error = connection.end().error
    #expect(isClose(error), "\(String(describing: error))")
}

/// Messages the server sent before it ended the connection are not lost when a write finds it
/// ended while the reader takes nothing more from the socket, its queue full: the last of them
/// can say why the session ended.
@Test(arguments: TransportRoute.allCases, [true, false])
func aFailedWriteLosesNoMessageFromTheSocket(route: TransportRoute, resetting: Bool) throws {
    let received = DispatchSemaphore(value: 0)
    var callbacks = RDPSessionCallbacks()
    callbacks.onWireReceive = { _ in received.signal() }
    let connection = try EstablishedConnection(route: route, callbacks: callbacks)
    defer { connection.shutDown() }
    // The Connection Confirm's.
    received.wait()
    let queued = RDPTransportReader.pauseReadingMessageCount
    let server = connection.server
    server.writeAndFlush(ByteBuffer(bytes: (0 ..< queued).flatMap { _ in message }), promise: nil)
    for _ in 0 ..< queued {
        received.wait()
    }

    try connection.whileClientWaits { server in
        server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
        closeSocket(server, resetting: resetting)
    } clientActs: { channel in
        send(channel)
        usleep(50_000)
        send(channel)
    }

    #expect(connection.end().messageCount == queued + 1)
}

/// Nor are they lost when the write is SwiftNIO's own, of what waited for room in the socket,
/// which passes no handler: the reader hears of it only as it is about to stop reading.
@Test func aDelayedWriteThatFailsLosesNoMessageFromTheSocket() throws {
    let queued = RDPTransportReader.pauseReadingMessageCount
    let received = DispatchSemaphore(value: 0)
    let isFillingQueue = DispatchSemaphore(value: 0)
    let fillQueue = DispatchSemaphore(value: 0)
    let count = Locked(0)
    var callbacks = RDPSessionCallbacks()
    callbacks.onWireReceive = { _ in
        let isLast = count.withLock { count in
            count += 1
            // The Connection Confirm came first.
            return count == queued + 1
        }
        if isLast {
            isFillingQueue.signal()
            fillQueue.wait()
        }
        received.signal()
    }
    let connection = try EstablishedConnection(route: .direct, callbacks: callbacks)
    defer { connection.shutDown() }
    received.wait()
    let server = connection.server
    server.writeAndFlush(ByteBuffer(bytes: (1 ..< queued).flatMap { _ in message }), promise: nil)
    for _ in 1 ..< queued {
        received.wait()
    }
    // More than the sockets hold, for a server that does not read it.
    try server.setOption(.autoRead, value: false).wait()
    connection.transport.channel.writeAndFlush(ByteBuffer(repeating: 0, count: 16 * 1_024 * 1_024), promise: nil)
    usleep(300_000)

    // The message that fills the queue and the room to write come together, so SwiftNIO writes
    // next once the reader took the message, and the server's end comes in between.
    try connection.whileClientWaits { server in
        server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
        for _ in 0 ..< 200 {
            server.read()
        }
    }
    isFillingQueue.wait()
    try server.eventLoop.submit {
        server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
        closeSocket(server, resetting: true)
    }.wait()
    usleep(100_000)
    fillQueue.signal()

    #expect(connection.end().messageCount == queued + 1)
}

/// How a connection ends that began to with a close_notify or a normal close frame: the server's
/// close_notify, then nothing more than what the names say, or only what the gateway sends.
enum ConnectionClosing: CaseIterable, Sendable {
    case fin
    case reset
    case closeFrame
    case closeFrameAndTLS
    case closeFrameAndFIN
    case tlsAndFIN
    case tlsAndReset
    case onlyCloseFrameAndReset
    case onlyCloseFrameWithoutCodeAndReset

    var needsGateway: Bool {
        self != .fin && self != .reset
    }

    fileprivate func close(_ server: Channel) throws {
        if self != .onlyCloseFrameAndReset, self != .onlyCloseFrameWithoutCodeAndReset {
            try endServerTLS(server)
        }
        if needsGateway {
            let tunnel = try server.pipeline.syncOperations.context(handlerType: TestServerWebSocketTunnelBridge.self)
            let closeFrames: [Self] = [
                .closeFrame, .closeFrameAndTLS, .closeFrameAndFIN, .onlyCloseFrameAndReset, .onlyCloseFrameWithoutCodeAndReset,
            ]
            if closeFrames.contains(self) {
                let code = self == .onlyCloseFrameWithoutCodeAndReset ? ByteBuffer() : ByteBuffer(integer: UInt16(1000))
                tunnel.writeAndFlush(NIOAny(WebSocketFrame(fin: true, opcode: .connectionClose, data: code)), promise: nil)
            }
            if !closeFrames.contains(self) || self == .closeFrameAndTLS {
                tunnel.close(promise: nil)
            }
        }
        switch self {
        case .closeFrame, .closeFrameAndTLS:
            break
        case .fin, .closeFrameAndFIN, .tlsAndFIN:
            closeSocket(server, resetting: false)
        case .reset, .tlsAndReset, .onlyCloseFrameAndReset, .onlyCloseFrameWithoutCodeAndReset:
            closeSocket(server, resetting: true)
        }
    }
}

/// A server that ends its TLS with a close_notify closed the session, and so did a gateway with
/// a normal close frame, whatever becomes of the connection after it: closed or
/// reset at once, which a write can find first.
@Test(arguments: TransportRoute.allCases.flatMap { route in
    ConnectionClosing.allCases.filter { route == .webSocket || !$0.needsGateway }.map { (route, $0) }
}, [true, false])
func aCloseNotifyOrCloseFrameIsTheServersClose(over: (route: TransportRoute, closing: ConnectionClosing), clientSends: Bool) throws {
    let connection = try EstablishedConnection(route: over.route)
    defer { connection.shutDown() }
    try connection.whileClientWaits { server in
        server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
        try over.closing.close(server)
    } clientActs: { channel in
        if clientSends {
            send(channel)
        }
    }

    let end = connection.end()
    #expect(end.messageCount == 1)
    #expect(isClose(end.error), "\(String(describing: end.error))")
}

/// How a WebSocket gateway goes away without a word of the server's.
enum GatewayLoss: CaseIterable, Sendable {
    case fin
    /// With a close_notify that ends the gateway's own TLS.
    case tlsAndFIN
    case tlsAndReset
}

/// A gateway says with a close frame that it closes the connection as it should, so one that
/// goes away without, as when it crashes or restarts, lost it: a live session did not end well.
@Test(arguments: GatewayLoss.allCases, [0, 1, 2])
func aGatewayThatGoesAwayWithoutACloseFrameLostTheConnection(loss: GatewayLoss, clientSendCount: Int) throws {
    let connection = try EstablishedConnection(route: .webSocket)
    defer { connection.shutDown() }
    try connection.whileClientWaits { server in
        server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
        if loss != .fin {
            try server.pipeline.syncOperations.context(handlerType: TestServerWebSocketTunnelBridge.self).close(promise: nil)
        }
        closeSocket(server, resetting: loss == .tlsAndReset)
    } clientActs: { channel in
        for _ in 0 ..< clientSendCount {
            send(channel)
            usleep(50_000)
        }
    }

    let end = connection.end()
    #expect(end.messageCount == 1)
    let error = try #require(end.error)
    #expect(!isConnectionClose(error))
    if loss != .tlsAndReset {
        #expect(connectionErrorDescription(error) == "the WebSocket gateway closed the connection without a close frame")
    }
}

/// Gives what the client sent in a round of reads the time to be answered before the next round.
private final class AnswerAwaiter: ChannelInboundHandler {
    typealias InboundIn = NIOAny

    func channelReadComplete(context: ChannelHandlerContext) {
        context.fireChannelReadComplete()
        usleep(50_000)
    }
}

/// A gateway may close its socket right after the server's close_notify, with no close frame and
/// no close_notify of its own. The client's answers then have the connection reset, which the
/// next read meets.
@Test func aResetForTheAnswerToACloseNotifyIsPartOfTheClose() throws {
    let connection = try EstablishedConnection(route: .webSocket)
    defer { connection.shutDown() }
    let channel = connection.transport.channel
    try channel.eventLoop.submit {
        try channel.pipeline.syncOperations.addHandler(AnswerAwaiter(), position: .first)
    }.wait()
    try connection.whileClientWaits { server in
        try endServerTLS(server)
        closeSocket(server, resetting: false)
    }

    let error = connection.end().error
    #expect(isClose(error), "\(String(describing: error))")
}

/// Has each read fill its buffer, so that a round of reads goes on until the socket is empty or
/// its connection broken.
private struct OneByteAllocator: RecvByteBufferAllocator {
    func buffer(allocator: ByteBufferAllocator) -> ByteBuffer {
        allocator.buffer(capacity: 1)
    }

    /// Whether the next buffer may be larger, which keeps SwiftNIO from reusing a larger one it has.
    func record(actualReadBytes _: Int) -> Bool {
        true
    }
}

/// Messages read just before a reset are handed on, even when the reset ends the round of reads
/// that brought them: TLS holds what it decrypted until a round completes.
@Test(arguments: TransportRoute.allCases)
func aResetLosesNoMessageReadBeforeIt(route: TransportRoute) throws {
    let connection = try EstablishedConnection(route: route)
    defer { connection.shutDown() }
    let channel = connection.transport.channel
    try channel.setOption(.recvAllocator, value: OneByteAllocator()).wait()
    try channel.setOption(.maxMessagesPerRead, value: 1_000_000).wait()
    // The next read still takes a buffer that SwiftNIO has left from before.
    connection.server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
    _ = try connection.transport.receive(timeout: .seconds(10))
    try connection.whileClientWaits { server in
        server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
        closeSocket(server, resetting: true)
    }

    let end = connection.end()
    #expect(end.messageCount == 1)
    #expect((end.error as? IOError)?.errnoCode == ECONNRESET, "\(String(describing: end.error))")
}

/// A WebSocket close frame with a code other than 1000 (normal closure, RFC 6455 7.4.1) says
/// what went wrong at the gateway, so the connection is lost, with the code and the reason in
/// the error, and nothing the reason could forge a log line or reorder text with. A write that
/// then finds the connection reset by the gateway changes none of that.
@Test(arguments: [
    (nil, "", nil),
    (1000, "bye", nil),
    (1001, "", "the WebSocket gateway closed the connection with code 1001"),
    (1011, "backend\r\ngone\u{202E}", "the WebSocket gateway closed the connection with code 1011: backendgone"),
    (4001, String(repeating: "x", count: 123), "the WebSocket gateway closed the connection with code 4001: "
        + String(repeating: "x", count: 100)),
] as [(UInt16?, String, String?)], [false, true])
func aWebSocketCloseFrameWithAnErrorCodeIsReportedLost(
    frame: (code: UInt16?, reason: String, description: String?),
    gatewayResets: Bool
) throws {
    let connection = try EstablishedConnection(route: .webSocket)
    defer { connection.shutDown() }
    // Sent together, so the message is still inside the client's TLS handler as the frame comes.
    try connection.whileClientWaits { server in
        server.writeAndFlush(ByteBuffer(bytes: message), promise: nil)
        var data = ByteBuffer()
        if let code = frame.code {
            data.writeInteger(code)
            data.writeString(frame.reason)
        }
        let tunnel = try server.pipeline.syncOperations.context(handlerType: TestServerWebSocketTunnelBridge.self)
        tunnel.writeAndFlush(NIOAny(WebSocketFrame(fin: true, opcode: .connectionClose, data: data)), promise: nil)
        if gatewayResets {
            closeSocket(server, resetting: true)
        }
    } clientActs: { channel in
        if gatewayResets {
            send(channel)
        }
    }

    let end = connection.end()
    #expect(end.messageCount == 1)
    #expect(isClose(end.error) == (frame.description == nil), "\(String(describing: end.error))")
    if let description = frame.description {
        #expect(end.error.map(connectionErrorDescription) == description)
    }
}

/// What the server or its gateway says to end the connection, each before it closes its socket.
enum CloseAnnouncement: CaseIterable, Sendable {
    case closeNotify
    case closeFrame
    case errorCloseFrame
}

/// A send that fails while a gateway takes its time to close the connection leaves it to the next
/// receive to report how the session ended, as one does after the close.
@Test(arguments: CloseAnnouncement.allCases)
func aSendThatFailsAsTheConnectionClosesLeavesTheReasonToTheReceive(announcement: CloseAnnouncement) throws {
    let connection = try EstablishedConnection(route: .webSocket)
    defer { connection.shutDown() }
    let server = connection.server
    let release = DispatchSemaphore(value: 0)
    server.eventLoop.execute {
        do {
            let tunnel = try server.pipeline.syncOperations.context(handlerType: TestServerWebSocketTunnelBridge.self)
            switch announcement {
            case .closeNotify:
                try endServerTLS(server)
            case .closeFrame, .errorCloseFrame:
                let code = ByteBuffer(integer: UInt16(announcement == .closeFrame ? 1000 : 1011))
                tunnel.writeAndFlush(NIOAny(WebSocketFrame(fin: true, opcode: .connectionClose, data: code)), promise: nil)
            }
        } catch {
            Issue.record(error)
        }
        // Before the server answers the client's own close.
        release.wait()
    }
    defer { release.signal() }
    let channel = connection.transport.channel
    let deadline = Date(timeIntervalSinceNow: 10)
    while try !channel.eventLoop.submit({
        try channel.pipeline.syncOperations.handler(type: RDPTransportReader.self).isEnding
    }).wait(), Date() < deadline {
        usleep(1000)
    }

    try connection.transport.send(message)

    let error = connection.end().error
    #expect(isClose(error) == (announcement != .errorCloseFrame), "\(String(describing: error))")
    #expect(error is RDPWebSocketCloseError == (announcement == .errorCloseFrame))
}

/// A server that closes halfway through a message did not end the session normally.
@Test func liveSessionClosedHalfwayThroughAMessageFails() throws {
    let run = try KRdpCapture.run(frameCaptureLimit: nil, onTrailingClientPacket: { channel, packet in
        if packet.containsSubsequence(KRdpCapture.frameAcknowledgeHeader) {
            channel.writeAndFlush(ByteBuffer(bytes: message.dropLast()), promise: nil)
            KRdpCapture.endConnection(channel, .close)
        }
    })

    #expect(run.report.rdpGraphicsFirstFrame != nil)
    #expect(run.report.failure == .connectionClosed)
    #expect(run.report.error == "receive failed: connection closed before receiving RDP Graphics Update")
}

/// A network that goes away after the credentials went out says nothing about them, while a
/// reset can be the server's answer: some reject a sign-in only by dropping the connection.
@Test(arguments: [
    (ETIMEDOUT, RDPConnectionFailure.connectionLost),
    (ENETDOWN, .connectionLost),
    (ECONNRESET, .credSSPClosedAfterCredentials),
])
func aNetworkLostAfterTheCredentialsLeavesThemAlone(errno: Int32, failure: RDPConnectionFailure) throws {
    let connection = try EstablishedConnection(route: .direct)
    defer { connection.shutDown() }
    connection.client.awaitsCredentialVerdict = true
    connection.transport.channel.pipeline.fireErrorCaught(IOError(errnoCode: errno, reason: "read"))

    let error = #expect(throws: (any Error).self) {
        try connection.client.receive("Early User Authorization Result")
    }
    #expect(error.map(connection.client.connectionError)?.failure == failure)
}

/// A network that goes away during the TLS handshake is a lost connection. A reset stays a
/// failed handshake, as a server that refuses what the client offers can answer it so.
@Test(arguments: [
    (ETIMEDOUT, RDPConnectionFailure.connectionLost),
    (EHOSTUNREACH, .connectionLost),
    (ECONNRESET, .tls),
])
func aNetworkLostDuringTheTLSHandshakeIsALostConnection(errno: Int32, failure: RDPConnectionFailure) throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer { group.shutdownGracefully { _ in } }
    let (client, _) = try TransportRoute.direct.negotiate(answersTLS: false, serverGroup: group)
    let transport = try #require(client.transport)
    let channel = transport.channel
    channel.eventLoop.scheduleTask(in: .milliseconds(200)) {
        channel.pipeline.fireErrorCaught(IOError(errnoCode: errno, reason: "read"))
    }

    let error = #expect(throws: RDPConnectionError.self) {
        try transport.startTLS(serverHostname: nil)
    }
    #expect(error?.failure == failure)
}
