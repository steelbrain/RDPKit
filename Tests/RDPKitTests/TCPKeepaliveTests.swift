import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSL
@testable import RDPKit
import Testing

/// How the connection gets to the server, which decides the handlers a socket error passes.
enum TransportRoute: CaseIterable, Sendable {
    case direct
    /// Inside a wss:// gateway's TLS.
    case webSocket

    /// Connects as a session does, up to the X.224 Connection Confirm, and hands over the
    /// server's end of the connection too.
    func negotiate(
        keepalive: RDPTCPKeepalive = RDPTCPKeepalive(),
        serverGroup: EventLoopGroup
    ) throws -> (client: RDPClientConnection, server: Channel) {
        let tls = try NIOSSLContext(configuration: MockKRDPTLS.configuration())
        let accepted = serverGroup.next().makePromise(of: Channel.self)
        var configuration = RDPConnectionConfiguration(host: "127.0.0.1")
        configuration.tcpKeepalive = keepalive
        let server: Channel
        switch self {
        case .direct:
            server = try ServerBootstrap(group: serverGroup)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(TLSSelectingHandler(tls: tls))
                        accepted.succeed(channel)
                    }
                }
                .bind(host: "127.0.0.1", port: 0)
                .wait()
            configuration.port = try UInt16(#require(server.localAddress?.port))
        case .webSocket:
            server = try startTestWebSocketServer(
                group: serverGroup,
                outerTLS: tls,
                onRequestHead: { _ in },
                onUpgrade: { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(TestServerWebSocketTunnelBridge())
                        try channel.pipeline.syncOperations.addHandler(TLSSelectingHandler(tls: tls))
                        accepted.succeed(channel)
                    }
                }
            )
            let port = try #require(server.localAddress?.port)
            configuration.webSocketTransport = try RDPWebSocketTransportConfiguration(
                url: #require(URL(string: "wss://127.0.0.1:\(port)/")),
                verifiesGatewayTLS: false
            )
        }
        defer { server.close(promise: nil) }
        let connection = RDPClientConnection(configuration: configuration, callbacks: RDPSessionCallbacks())
        #expect(try connection.negotiate())
        return try (connection, accepted.futureResult.wait())
    }
}

/// Answers the X.224 Connection Request by selecting PROTOCOL_SSL ([MS-RDPBCGR] 2.2.1.2), then
/// takes the TLS handshake.
private final class TLSSelectingHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let tls: NIOSSLContext
    private var hasAnswered = false

    init(tls: NIOSSLContext) {
        self.tls = tls
    }

    func channelRead(context: ChannelHandlerContext, data _: NIOAny) {
        guard !hasAnswered else {
            return
        }
        hasAnswered = true
        context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: [
            0x03, 0x00, 0x00, 0x13, 0x0E, 0xD0, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x00, 0x08, 0x00, 0x01, 0x00, 0x00, 0x00,
        ])), promise: nil)
        do {
            try context.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls), position: .before(self))
        } catch {
            context.fireErrorCaught(error)
        }
    }
}

/// SO_KEEPALIVE, TCP_KEEPALIVE, TCP_KEEPINTVL, TCP_KEEPCNT and TCP_RXT_CONNDROPTIME as the socket has them.
private func keepaliveOptions(of transport: RDPTransport) throws -> [CInt] {
    let isOn = try transport.channel.getOption(.socketOption(.so_keepalive)).wait() != 0
    return try [isOn ? 1 : 0] + [TCP_KEEPALIVE, TCP_KEEPINTVL, TCP_KEEPCNT, TCP_RXT_CONNDROPTIME].map {
        try transport.channel.getOption(.tcpOption(.init(rawValue: $0))).wait()
    }
}

/// A session's socket takes its configuration's values. One the kernel would refuse, wrap around
/// or read as its own default goes in as the nearest it takes, so it never fails the connect.
@Test(arguments: TransportRoute.allCases, [
    (RDPTCPKeepalive(), [1, 30, 10, 3, 0]),
    (
        RDPTCPKeepalive(idleSeconds: 10, intervalSeconds: 4, probeCount: 3, unacknowledgedDataTimeoutSeconds: 15),
        [1, 10, 4, 3, 15]
    ),
    (
        RDPTCPKeepalive(idleSeconds: 0, intervalSeconds: -1, probeCount: 0, unacknowledgedDataTimeoutSeconds: 0),
        [1, 1, 1, 1, 1]
    ),
    (
        RDPTCPKeepalive(idleSeconds: .max, intervalSeconds: .max, probeCount: .max, unacknowledgedDataTimeoutSeconds: .max),
        [1, 32_767, 32_767, 127, 32_767]
    ),
] as [(RDPTCPKeepalive, [CInt])])
func connectionSetsItsConfigurationsKeepaliveOptions(route: TransportRoute, values: (keepalive: RDPTCPKeepalive, options: [CInt])) throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer { group.shutdownGracefully { _ in } }
    let (client, _) = try route.negotiate(keepalive: values.keepalive, serverGroup: group)

    #expect(try keepaliveOptions(of: #require(client.transport)) == values.options)
}

/// A Server Redirection's reconnect keeps the configured values.
@Test func aServerRedirectionKeepsTheKeepalive() throws {
    var configuration = RDPConnectionConfiguration(host: "server.example")
    configuration.tcpKeepalive = RDPTCPKeepalive(idleSeconds: 10, unacknowledgedDataTimeoutSeconds: 15)
    var redirection = RDPServerRedirectionPDU(channelID: 1003, sessionID: 7, flags: [.loadBalanceInfo])
    redirection.loadBalanceInfo = Data("Cookie: msts=1\r\n".utf8)

    #expect(configuration.redirected(by: redirection)?.tcpKeepalive == configuration.tcpKeepalive)
}

/// A dropped connection is reported lost, not closed by the server, whether the event loop reads
/// the socket error or a write finds the connection gone first: SwiftNIO then closes the channel
/// without passing an error on.
@Test(arguments: TransportRoute.allCases, [true, false])
func aDroppedConnectionIsReportedLost(route: TransportRoute, isFoundByAWrite: Bool) throws {
    // Not the client's event loop, which the test holds.
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer { group.shutdownGracefully { _ in } }
    let (client, server) = try route.negotiate(serverGroup: group)
    let transport = try #require(client.transport)
    _ = try transport.startTLS(serverHostname: nil)

    let isHolding = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let channel = transport.channel
    channel.eventLoop.execute {
        isHolding.signal()
        release.wait()
        if isFoundByAWrite {
            channel.writeAndFlush(ByteBuffer(bytes: [0x00, 0x05, 0x05, 0x00, 0x00]), promise: nil)
        }
    }
    isHolding.wait()
    try server.eventLoop.submit { KRdpCapture.endConnection(server, .reset) }.wait()
    try server.closeFuture.wait()
    usleep(50_000)
    release.signal()

    #expect(throws: IOError.self) {
        try transport.receive(timeout: .seconds(10))
    }
}
