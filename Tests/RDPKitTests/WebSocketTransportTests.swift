import Foundation
@preconcurrency import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOPosix
@preconcurrency import NIOSSL
import NIOWebSocket
@testable import RDPKit
import Testing

@Test func webSocketTransportRoundTripsBytesAnswersPingAndClosesOnCloseFrame() throws {
    let recordedHeaders = Locked<[(String, String)]>([])
    let recordedURI = Locked<String?>(nil)
    let sawPong = Locked(false)
    let pongPayload = Data("ping-body".utf8)
    let requestTPKT = X224ConnectionRequest(negotiationRequest: RDPNegotiationRequest(requestedProtocols: [.tls])).encodedTPKT()
    let confirmTPKT = TPKT.wrap(Data([0x02, 0xD0, 0x00, 0x00, 0x00, 0x00, 0x00]))

    let server = try startTestWebSocketServer(
        outerTLS: nil,
        onRequestHead: { head in
            recordedURI.withLock { $0 = head.uri }
            recordedHeaders.withLock { $0 = head.headers.map { ($0.name.lowercased(), $0.value) } }
        },
        onUpgrade: { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(TestWebSocketEchoServerHandler(
                    pingPayload: pongPayload,
                    expectedClientBytes: requestTPKT,
                    replyBytes: confirmTPKT,
                    onPong: { payload in
                        if payload == pongPayload {
                            sawPong.withLock { $0 = true }
                        }
                    }
                ))
            }
        }
    )
    defer { server.close(promise: nil) }

    let port = try #require(server.localAddress?.port)
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/rdp/ws?token=abc%20123"))
    let wsConfig = RDPWebSocketTransportConfiguration(
        url: url,
        headers: [
            RDPHTTPHeader(name: "RDG-Auth-Scheme", value: "CONNID"),
            RDPHTTPHeader(name: "X-Custom-Header", value: "rdpkit-test"),
        ]
    )

    let transport = try RDPTransport.connectWebSocket(
        wsConfig,
        timeoutSeconds: 10,
        callbacks: RDPSessionCallbacks()
    )
    defer { transport.close() }

    #expect(recordedURI.value == "/rdp/ws?token=abc%20123")
    let headers = recordedHeaders.value
    #expect(headers.contains { $0.0 == "rdg-auth-scheme" && $0.1 == "CONNID" })
    #expect(headers.contains { $0.0 == "x-custom-header" && $0.1 == "rdpkit-test" })

    try transport.send(requestTPKT)
    let received = try transport.receive(timeout: .seconds(5))
    #expect(received == confirmTPKT)
    #expect(sawPong.value)

    // The server sends a close frame right after delivering confirmTPKT; the next receive sees EOF.
    #expect(throws: RDPTransportError.closed) {
        _ = try transport.receive(timeout: .seconds(5))
    }
}

@Test func webSocketTransportPlacesInnerTLSAfterFrameHandlerInsideWSS() throws {
    let outerTLS = try NIOSSLContext(configuration: MockKRDPTLS.configuration())
    let innerTLS = try NIOSSLContext(configuration: MockKRDPTLS.configuration(keyEnciphermentOnly: true))

    let requestTPKT = X224ConnectionRequest(negotiationRequest: RDPNegotiationRequest(requestedProtocols: [.tls])).encodedTPKT()
    let confirmTPKT = TPKT.wrap(Data([0x02, 0xD0, 0x00, 0x00, 0x00, 0x00, 0x00]))
    let postTLSClientTPKT = TPKT.wrap(Data([0x02, 0xF0, 0x80, 0xAA, 0xBB]))
    let postTLSServerTPKT = TPKT.wrap(Data([0x02, 0xF0, 0x80, 0xCC, 0xDD]))

    let server = try startTestWebSocketServer(
        outerTLS: outerTLS,
        onRequestHead: { _ in },
        onUpgrade: { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(TestServerWebSocketTunnelBridge())
                try channel.pipeline.syncOperations.addHandler(TestInnerTLSServerHandler(
                    innerTLS: innerTLS,
                    expectedPlaintextRequest: requestTPKT,
                    plaintextReply: confirmTPKT,
                    expectedEncryptedRequest: postTLSClientTPKT,
                    encryptedReply: postTLSServerTPKT
                ))
            }
        }
    )
    defer { server.close(promise: nil) }

    let port = try #require(server.localAddress?.port)
    let url = try #require(URL(string: "wss://127.0.0.1:\(port)/rdp"))
    let wsConfig = RDPWebSocketTransportConfiguration(
        url: url,
        headers: [],
        verifiesGatewayTLS: false
    )

    let transport = try RDPTransport.connectWebSocket(
        wsConfig,
        timeoutSeconds: 10,
        callbacks: RDPSessionCallbacks()
    )
    defer { transport.close() }

    // Pre-inner-TLS exchange (X.224) travels over the wss:// tunnel.
    try transport.send(requestTPKT)
    #expect(try transport.receive(timeout: .seconds(5)) == confirmTPKT)

    // Start inner TLS inside the WebSocket tunnel (using RSA key exchange for the keyEnciphermentOnly cert).
    let tlsResult = try transport.startTLS(serverHostname: nil, legacyRSAKeyExchange: true)
    #expect(!tlsResult.certificates.isEmpty)

    // Verify pipeline ordering: outer TLS -> ... -> RDPWebSocketFrameHandler -> inner TLS -> RDPTransportReader.
    let channel = transport.channel
    let debugDesc: String = try channel.eventLoop.submit {
        String(reflecting: channel.pipeline)
    }.wait()
    let frameRange = try #require(debugDesc.range(of: "RDPWebSocketFrameHandler"))
    let readerRange = try #require(debugDesc.range(of: "RDPTransportReader"))
    let firstSSLRange = try #require(debugDesc.range(of: "NIOSSLClientHandler"))
    let lastSSLRange = try #require(debugDesc.range(of: "NIOSSLClientHandler", options: .backwards))
    #expect(firstSSLRange.lowerBound < frameRange.lowerBound)
    #expect(frameRange.lowerBound < lastSSLRange.lowerBound)
    #expect(lastSSLRange.lowerBound < readerRange.lowerBound)

    // Post-inner-TLS exchange travels end to end encrypted inside the WebSocket tunnel.
    try transport.send(postTLSClientTPKT)
    #expect(try transport.receive(timeout: .seconds(5)) == postTLSServerTPKT)
}

// An IPv6 literal is bracketed in the URL, not in what the client connects to.
@Test(arguments: [("127.0.0.1", "127.0.0.1"), ("::1", "[::1]")])
func webSocketTransportRejectsNon101UpgradeResponse(bindHost: String, urlHost: String) throws {
    let server = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                try channel.pipeline.syncOperations.addHandler(RejectUpgradeHTTPHandler())
            }
        }
        .bind(host: bindHost, port: 0)
        .wait()
    defer { server.close(promise: nil) }

    let port = try #require(server.localAddress?.port)
    let url = try #require(URL(string: "ws://\(urlHost):\(port)/rdp"))
    let wsConfig = RDPWebSocketTransportConfiguration(url: url)

    #expect {
        _ = try RDPTransport.connectWebSocket(wsConfig, timeoutSeconds: 10, callbacks: RDPSessionCallbacks())
    } throws: { error in
        String(describing: error).contains("401")
    }
}

@Test func webSocketTransportDoesNotRetryRejectedHTTPUpgrade() throws {
    let requestCount = Locked(0)
    let server = try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                try channel.pipeline.syncOperations.addHandler(RejectUpgradeHTTPHandler {
                    requestCount.withLock { $0 += 1 }
                })
            }
        }
        .bind(host: "127.0.0.1", port: 0)
        .wait()
    defer { server.close(promise: nil) }

    let port = try #require(server.localAddress?.port)
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/rdp"))
    var config = RDPConnectionConfiguration(
        host: "127.0.0.1",
        port: UInt16(port),
        timeoutSeconds: 10,
        webSocketTransport: RDPWebSocketTransportConfiguration(url: url)
    )
    config.connectAttempts = 3
    config.connectRetryDelay = 0.01

    let report = RDPSessionClient().run(configuration: config)
    #expect(requestCount.value == 1)
    #expect(report.status == "failure")
    #expect(report.failure == .protocolViolation)
    #expect(report.error?.contains("401") == true)
}

@Test func webSocketFrameHandlerIgnoresFragmentedTextContinuations() throws {
    let channel = EmbeddedChannel(handler: RDPWebSocketFrameHandler())
    defer { _ = try? channel.finish() }

    func buffer(_ bytes: [UInt8]) -> ByteBuffer {
        var buf = channel.allocator.buffer(capacity: bytes.count)
        buf.writeBytes(bytes)
        return buf
    }

    // Fragmented text message: both initial frame and continuation must be ignored.
    try channel.writeInbound(WebSocketFrame(fin: false, opcode: .text, data: buffer([0x41, 0x42])))
    try channel.writeInbound(WebSocketFrame(fin: true, opcode: .continuation, data: buffer([0x43, 0x44])))
    #expect(try channel.readInbound(as: ByteBuffer.self) == nil)

    // Fragmented binary message with an interleaved ping: binary parts forward, ping gets ponged.
    try channel.writeInbound(WebSocketFrame(fin: false, opcode: .binary, data: buffer([0x03, 0x00])))
    try channel.writeInbound(WebSocketFrame(fin: true, opcode: .ping, data: buffer([0x70, 0x69])))
    try channel.writeInbound(WebSocketFrame(fin: true, opcode: .continuation, data: buffer([0x00, 0x0B])))

    let firstChunk = try #require(try channel.readInbound(as: ByteBuffer.self))
    let secondChunk = try #require(try channel.readInbound(as: ByteBuffer.self))
    #expect(firstChunk.getBytes(at: firstChunk.readerIndex, length: firstChunk.readableBytes) == [0x03, 0x00])
    #expect(secondChunk.getBytes(at: secondChunk.readerIndex, length: secondChunk.readableBytes) == [0x00, 0x0B])

    let pong = try #require(try channel.readOutbound(as: WebSocketFrame.self))
    #expect(pong.opcode == .pong)
    #expect(pong.maskKey != nil)
    #expect(pong.data.getBytes(at: pong.data.readerIndex, length: pong.data.readableBytes) == [0x70, 0x69])
}

/// Only the latest ping that came with a round of reads is answered, as RFC 6455 5.5.3 allows,
/// and none once the gateway sent its close frame (5.5.2).
@Test(arguments: [false, true])
func webSocketFrameHandlerAnswersTheLatestPing(isClosing: Bool) throws {
    let channel = EmbeddedChannel(handler: RDPWebSocketFrameHandler())
    defer { _ = try? channel.finish() }

    for payload in ["1", "2", "3"] {
        channel.pipeline.fireChannelRead(WebSocketFrame(fin: true, opcode: .ping, data: ByteBuffer(string: payload)))
    }
    if isClosing {
        channel.pipeline.fireChannelRead(WebSocketFrame(fin: true, opcode: .connectionClose, data: ByteBuffer()))
    }
    channel.pipeline.fireChannelReadComplete()

    let answer = try #require(try channel.readOutbound(as: WebSocketFrame.self))
    #expect(answer.opcode == (isClosing ? .connectionClose : .pong))
    #expect(String(buffer: answer.data) == (isClosing ? "" : "3"))
    #expect(try channel.readOutbound(as: WebSocketFrame.self) == nil)
}

// MARK: - Local NIO WebSocket test server helpers

func startTestWebSocketServer(
    group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton,
    outerTLS: NIOSSLContext?,
    onRequestHead: @escaping @Sendable (HTTPRequestHead) -> Void,
    onUpgrade: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
) throws -> Channel {
    try ServerBootstrap(group: group)
        .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                if let outerTLS {
                    try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: outerTLS))
                }
                let upgrader = NIOWebSocketServerUpgrader(
                    maxFrameSize: 16 * 1_024 * 1_024,
                    shouldUpgrade: { channel, head in
                        onRequestHead(head)
                        return channel.eventLoop.makeSucceededFuture(HTTPHeaders())
                    },
                    upgradePipelineHandler: { channel, _ in
                        onUpgrade(channel)
                    }
                )
                try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in })
                )
            }
        }
        .bind(host: "127.0.0.1", port: 0)
        .wait()
}

private final class TestWebSocketEchoServerHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let pingPayload: Data
    private let expectedClientBytes: Data
    private let replyBytes: Data
    private let onPong: @Sendable (Data) -> Void
    private var received = Data()
    private var sentPing = false

    init(
        pingPayload: Data,
        expectedClientBytes: Data,
        replyBytes: Data,
        onPong: @escaping @Sendable (Data) -> Void
    ) {
        self.pingPayload = pingPayload
        self.expectedClientBytes = expectedClientBytes
        self.replyBytes = replyBytes
        self.onPong = onPong
    }

    func handlerAdded(context: ChannelHandlerContext) {
        guard !sentPing else { return }
        sentPing = true
        var buffer = context.channel.allocator.buffer(capacity: pingPayload.count)
        buffer.writeBytes(pingPayload)
        context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .ping, data: buffer)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .pong:
            var payload = frame.unmaskedData
            let bytes = payload.readBytes(length: payload.readableBytes) ?? []
            onPong(Data(bytes))
        case .binary:
            var payload = frame.unmaskedData
            if let bytes = payload.readBytes(length: payload.readableBytes) {
                received.append(contentsOf: bytes)
            }
            if received == expectedClientBytes {
                var replyBuf = context.channel.allocator.buffer(capacity: replyBytes.count)
                replyBuf.writeBytes(replyBytes)
                context.write(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .binary, data: replyBuf)), promise: nil)
                var closeBuf = context.channel.allocator.buffer(capacity: 2)
                closeBuf.writeInteger(UInt16(1000))
                context.writeAndFlush(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .connectionClose, data: closeBuf)), promise: nil)
            }
        default:
            break
        }
    }
}

final class TestServerWebSocketTunnelBridge: ChannelDuplexHandler {
    typealias InboundIn = WebSocketFrame
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = WebSocketFrame

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if frame.opcode == .binary || frame.opcode == .continuation {
            let payload = frame.unmaskedData
            if payload.readableBytes > 0 {
                context.fireChannelRead(wrapInboundOut(payload))
            }
        }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(WebSocketFrame(fin: true, opcode: .binary, data: buffer)), promise: promise)
    }
}

private final class TestInnerTLSServerHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let innerTLS: NIOSSLContext
    private let expectedPlaintextRequest: Data
    private let plaintextReply: Data
    private let expectedEncryptedRequest: Data
    private let encryptedReply: Data
    private var upgradedInnerTLS = false
    private var buffer = Data()

    init(
        innerTLS: NIOSSLContext,
        expectedPlaintextRequest: Data,
        plaintextReply: Data,
        expectedEncryptedRequest: Data,
        encryptedReply: Data
    ) {
        self.innerTLS = innerTLS
        self.expectedPlaintextRequest = expectedPlaintextRequest
        self.plaintextReply = plaintextReply
        self.expectedEncryptedRequest = expectedEncryptedRequest
        self.encryptedReply = encryptedReply
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        if let chunk = bytes.readBytes(length: bytes.readableBytes) {
            buffer.append(contentsOf: chunk)
        }
        if !upgradedInnerTLS, buffer == expectedPlaintextRequest {
            buffer.removeAll()
            upgradedInnerTLS = true
            var reply = context.channel.allocator.buffer(capacity: plaintextReply.count)
            reply.writeBytes(plaintextReply)
            let channel = context.channel
            let innerTLS = self.innerTLS
            let handler = NIOLoopBound(self, eventLoop: context.eventLoop)
            context.writeAndFlush(wrapOutboundOut(reply)).whenSuccess {
                try? channel.pipeline.syncOperations.addHandler(
                    NIOSSLServerHandler(context: innerTLS),
                    position: .before(handler.value)
                )
            }
        } else if upgradedInnerTLS, buffer == expectedEncryptedRequest {
            buffer.removeAll()
            var reply = context.channel.allocator.buffer(capacity: encryptedReply.count)
            reply.writeBytes(encryptedReply)
            context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
        }
    }
}

private final class RejectUpgradeHTTPHandler: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let onRequest: (@Sendable () -> Void)?

    init(onRequest: (@Sendable () -> Void)? = nil) {
        self.onRequest = onRequest
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .end = unwrapInboundIn(data) {
            onRequest?()
            let head = HTTPResponseHead(version: .http1_1, status: .unauthorized, headers: HTTPHeaders([("Content-Length", "0")]))
            let channel = context.channel
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
                channel.close(promise: nil)
            }
        }
    }
}
