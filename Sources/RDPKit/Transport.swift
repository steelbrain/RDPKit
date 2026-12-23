import Darwin
import Foundation
@preconcurrency import NIOCore
import NIOHTTP1
import NIOPosix
@preconcurrency import NIOSSL
import NIOTLS
import NIOWebSocket

/// How the inbound byte stream is split into messages.
enum RDPTransportFraming: Equatable, Sendable {
    /// TPKT-framed X.224 or fast-path PDUs ([MS-RDPBCGR] 2.2.9.1.2).
    case rdp
    /// One DER-encoded TSRequest ([MS-CSSP] 2.2.1).
    case credSSP
    /// The 4-byte Early User Authorization Result PDU ([MS-RDPBCGR] 2.2.10.2).
    case earlyUserAuthorizationResult
    /// One RDSTLS Capabilities or Authentication Response PDU, whose type sets its length.
    case rdSTLS
    /// The answer to the CredSSP credentials: the next layer's messages, unless
    /// the server rejects them with a TSRequest errorCode ([MS-CSSP] 2.2.1, 3.1.5).
    /// Neither a TPKT, a fast-path header nor an EUA result starts with its 0x30 tag.
    indirect case credSSPResult(then: RDPTransportFraming)
}

enum RDPTransportPacketFraming {
    /// The length of the TPKT or fast-path PDU at the start of the stream, or
    /// nil until enough of its header has arrived.
    static func packetLength(
        readableByteCount: Int,
        byteAt: (Int) -> UInt8
    ) throws -> Int? {
        guard readableByteCount >= 2 else {
            return nil
        }

        if byteAt(0) == TPKT.version {
            guard readableByteCount >= 4 else {
                return nil
            }
            guard byteAt(1) == 0 else {
                throw RDPConnectionError.receive("received invalid TPKT reserved byte \(byteAt(1))", failure: .protocolViolation)
            }
            let length = Int(byteAt(2)) << 8 | Int(byteAt(3))
            guard length >= 4 else {
                throw RDPConnectionError.receive("received invalid TPKT length \(length)", failure: .protocolViolation)
            }
            return length
        }

        // fpOutputHeader action MUST be FASTPATH_OUTPUT_ACTION_FASTPATH (0).
        guard byteAt(0) & 0x03 == 0 else {
            throw RDPConnectionError.receive("received invalid Fast-Path action \(byteAt(0) & 0x03)", failure: .protocolViolation)
        }
        let firstLengthByte = byteAt(1)
        let length: Int
        if firstLengthByte & 0x80 == 0 {
            length = Int(firstLengthByte)
        } else {
            guard readableByteCount >= 3 else {
                return nil
            }
            length = Int(firstLengthByte & 0x7F) << 8 | Int(byteAt(2))
        }
        guard length >= 3 else {
            throw RDPConnectionError.receive("received invalid Fast-Path length \(length)", failure: .protocolViolation)
        }
        return length
    }

    /// The length of the DER TSRequest at the start of the stream. TSRequests
    /// carry a few kilobytes of NTLM data, so larger lengths are rejected rather
    /// than buffered.
    static func credSSPMessageLength(readableByteCount: Int, byteAt: (Int) -> UInt8) throws -> Int? {
        guard readableByteCount >= 2 else {
            return nil
        }
        guard byteAt(0) == 0x30 else {
            throw RDPConnectionError.receive(
                "received invalid CredSSP ASN.1 tag 0x\(String(format: "%02x", byteAt(0)))",
                failure: .protocolViolation
            )
        }
        let firstLengthByte = byteAt(1)
        if firstLengthByte & 0x80 == 0 {
            return 2 + Int(firstLengthByte)
        }
        let lengthByteCount = Int(firstLengthByte & 0x7F)
        guard (1 ... 2).contains(lengthByteCount) else {
            throw RDPConnectionError.receive("received invalid CredSSP ASN.1 length", failure: .protocolViolation)
        }
        guard readableByteCount >= 2 + lengthByteCount else {
            return nil
        }
        var payloadLength = 0
        for index in 0 ..< lengthByteCount {
            payloadLength = payloadLength << 8 | Int(byteAt(2 + index))
        }
        return 2 + lengthByteCount + payloadLength
    }
}

enum RDPTransportError: Error {
    case closed
    case timedOut
}

/// Whether a connection error is the peer closing the connection: a TCP
/// close, or one without TLS close_notify, as RDP servers commonly do.
/// Anything else (a reset, a TLS error, a keepalive timeout, a WebSocket gateway that reports
/// an error or goes away) is a lost connection.
func isConnectionClose(_ error: Error) -> Bool {
    switch error {
    case RDPTransportError.closed, NIOSSLError.uncleanShutdown:
        true
    default:
        false
    }
}

/// Whether an error says that the network went away, or that a WebSocket gateway failed, rather
/// than what the server did: of the socket errors a server can cause only a reset, which a
/// write that comes after it can meet as EPIPE.
func isNetworkLoss(_ error: Error) -> Bool {
    switch error {
    case let error as IOError:
        error.errnoCode != ECONNRESET && error.errnoCode != EPIPE
    default:
        error is RDPWebSocketCloseError
    }
}

/// A short reason for a network error, such as "Connection reset by peer".
func connectionErrorDescription(_ error: Error) -> String {
    switch error {
    case let error as IOError:
        String(cString: strerror(error.errnoCode))
    case let error as SocketAddressError.UnknownHost:
        error.errorDescription
    default:
        String(describing: error)
    }
}

/// The one inbound handler of a connection. It splits the stream according to
/// the current framing, queues complete messages for the connection thread, and
/// stops reading from the socket while that queue is full, or while more of the
/// client's bytes wait for the socket than its write buffer water mark allows.
final class RDPTransportReader: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    static let pauseReadingMessageCount = 64
    static let resumeReadingMessageCount = 16
    /// The water mark of a connection's write buffer: past `high` bytes the socket has not
    /// taken the channel is not writable, and the reader stops reading until fewer than `low`
    /// are left. Channel sessions answer the server without waiting for the socket, as cliprdr
    /// does a Format List, rdpdr a request for a device it does not have, and rdpsnd a Wave,
    /// so a server that sends and stops reading would otherwise make the client queue their
    /// replies without bound; TCP now holds the server back. `high` leaves 16 MiB above both
    /// channel reply budgets, which wait at 32 MiB each, so replies within them do not stop
    /// the graphics coming in.
    static let outboundWaterMark = NIOCore.ChannelOptions.Types.WriteBufferWaterMark(
        low: 2 * RDPPendingByteBudget.defaultLimit,
        high: 2 * RDPPendingByteBudget.defaultLimit + 16 * 1_024 * 1_024
    )

    var framing = RDPTransportFraming.rdp
    /// The transcript layer server messages are recorded under; nil records nothing.
    var recordedLayer: RDPWireLayer? = .x224
    private let socket: RDPSocketMonitor
    /// Whether a WebSocket gateway relays the connection, so its end is the gateway's to tell.
    private let isThroughGateway: Bool
    private var onWireReceive: RDPWireReceiveHandler?
    private var transcript: RDPWireTranscript?
    private var context: ChannelHandlerContext?
    private var received: ByteBuffer?
    private var messages = CircularBuffer<Data>()
    private var waiter: EventLoopPromise<Data>?
    private var handshake: EventLoopPromise<Void>?
    private(set) var failure: Error?
    /// Whether the connection ended or is about to: a gateway can take a while to close it.
    var isEnding: Bool {
        failure != nil || isCloseAnnounced
    }
    /// Whether the connection ended, or for now stands, partway through a message.
    private(set) var hasPartialMessage = false
    private var isTLSEstablished = false
    /// Whether the connection is being closed as it should: the server sent a TLS close_notify,
    /// or its gateway a WebSocket close frame that says so.
    private var isCloseAnnounced = false
    /// The first bytes the server sent, at most `firstReceivedByteLimit`.
    private(set) var firstReceivedBytes = Data()
    private static let firstReceivedByteLimit = 16
    private var readPending = false
    /// Whether `wake` came while nothing waited, so the next wait ends at once.
    private var isWoken = false
    /// The certificate chain the server presented in the TLS handshake, leaf first.
    var presentedCertificates: [NIOSSLCertificate] = []

    /// `socket` is the handler next to the socket on the same channel.
    init(
        socket: RDPSocketMonitor = RDPSocketMonitor(),
        isThroughGateway: Bool = false,
        onWireReceive: RDPWireReceiveHandler?,
        transcript: RDPWireTranscript?
    ) {
        self.socket = socket
        self.isThroughGateway = isThroughGateway
        self.onWireReceive = onWireReceive
        self.transcript = transcript
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        fail(RDPTransportError.closed)
        self.context = nil
    }

    /// Messages that arrive from now on are neither counted nor recorded: the
    /// connection is closing and its `run` may already have returned.
    func stopReporting() {
        onWireReceive = nil
        transcript = nil
    }

    func setFraming(_ framing: RDPTransportFraming) {
        self.framing = framing
        parseReceivedMessages()
    }

    /// Whether the server sent bytes no receive has taken yet: queued messages or part of one.
    var hasBufferedInput: Bool {
        !messages.isEmpty || (received?.readableBytes ?? 0) > 0
    }

    func next(_ promise: EventLoopPromise<Data>) {
        if let message = messages.popFirst() {
            promise.succeed(message)
            resumeReadingIfNeeded()
        } else if let failure {
            promise.fail(failure)
        } else if isWoken {
            isWoken = false
            promise.succeed(Data())
        } else {
            waiter = promise
        }
    }

    /// Ends the session loop's wait with an empty message, which no server message is, so it
    /// runs work another thread queued for it; with no wait, the next one ends at once. Only
    /// the session loop's receive expects it: what calls this exists only once that loop runs.
    func wake() {
        if let waiter {
            self.waiter = nil
            waiter.succeed(Data())
        } else {
            isWoken = true
        }
    }

    /// Fails `promise` if it still waits; queued and later messages are kept.
    /// A timeout that fires after its receive completed leaves the next one alone.
    func abandon(_ promise: EventLoopPromise<Data>, error: Error) {
        guard let waiter, waiter.futureResult === promise.futureResult else {
            return
        }
        self.waiter = nil
        waiter.fail(error)
    }

    func awaitHandshake(_ promise: EventLoopPromise<Void>) {
        if let failure {
            promise.fail(failure)
        } else {
            handshake = promise
        }
    }

    func read(context: ChannelHandlerContext) {
        // SwiftNIO asks during a flush, or once a write met a broken socket, to take what the
        // socket still holds before closing it: at most its receive buffer, with the server's
        // reason for ending the session at the end of it.
        if messages.count >= Self.pauseReadingMessageCount || !context.channel.isWritable,
           !socket.isLastChanceToRead(from: context.channel) {
            readPending = true
        } else {
            context.read()
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        resumeReadingIfNeeded()
        context.fireChannelWritabilityChanged()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        let missingFirstByteCount = Self.firstReceivedByteLimit - firstReceivedBytes.count
        if missingFirstByteCount > 0, let first = bytes.getBytes(
            at: bytes.readerIndex,
            length: min(missingFirstByteCount, bytes.readableBytes)
        ) {
            firstReceivedBytes += first
        }
        if received == nil {
            received = bytes
        } else {
            received?.writeBuffer(&bytes)
        }
        parseReceivedMessages()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case TLSUserEvent.handshakeCompleted:
            isTLSEstablished = true
            handshake?.succeed(())
            handshake = nil
        case TLSUserEvent.shutdownCompleted, is RDPWebSocketNormalClosure:
            isCloseAnnounced = true
        default:
            break
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        // NIOSSL reports an error first when TLS ends without a close_notify. It answers one
        // before it says that TLS is shut down, and an answer that finds the socket broken makes
        // the channel inactive at once.
        if isTLSEstablished {
            isCloseAnnounced = true
        }
        fail(connectionEnd(RDPTransportError.closed))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(connectionEnd(error))
        context.close(promise: nil)
    }

    /// How the connection ended, given the error the pipeline reports for it. Once the server
    /// closes it, what follows, such as a reset for data it no longer reads, is part of that
    /// close; and after a failed write the pipeline reports a close, or a TLS handshake cut
    /// short, where the socket's own error tells what happened.
    private func connectionEnd(_ error: Error) -> Error {
        if isCloseAnnounced {
            return RDPTransportError.closed
        }
        // The gateway's account of what went wrong, which a reset may have followed.
        if error is RDPWebSocketCloseError {
            return error
        }
        let end: Error = if socket.isClosedByServer {
            error is IOError ? RDPTransportError.closed : error
        } else {
            socket.failure ?? error
        }
        // The other end of the socket is the gateway's, and what became of the server is unknown.
        return isThroughGateway && isConnectionClose(end) ? RDPWebSocketCloseError.noCloseFrame : end
    }

    private func parseReceivedMessages() {
        while failure == nil, let length = nextMessageLength(), let message = received?.readBytes(length: length) {
            let data = Data(message)
            if case .credSSPResult = framing {
                failWithCredSSPResult(data)
                return
            }
            onWireReceive?(RDPWireReceiveSample(byteCount: data.count, receivedAt: Date()))
            if let recordedLayer {
                transcript?.record(direction: .serverToClient, layer: recordedLayer, bytes: data, capturePayload: true)
            }
            if let waiter {
                self.waiter = nil
                waiter.succeed(data)
            } else {
                messages.append(data)
            }
        }
        hasPartialMessage = failure == nil && received.map { $0.readableBytes > 0 } == true
        if received?.readableBytes == 0 {
            received = nil
        } else if let readerIndex = received?.readerIndex, readerIndex >= 64 * 1024 {
            received?.discardReadBytes()
        }
    }

    private func nextMessageLength() -> Int? {
        guard let received else {
            return nil
        }
        let readable = received.readableBytes
        let byteAt: (Int) -> UInt8 = { received.getInteger(at: received.readerIndex + $0) ?? 0 }
        if case let .credSSPResult(next) = framing, readable > 0, byteAt(0) != 0x30 {
            framing = next
        }
        do {
            let length: Int? = switch framing {
            case .rdp:
                try RDPTransportPacketFraming.packetLength(readableByteCount: readable, byteAt: byteAt)
            case .credSSP, .credSSPResult:
                try RDPTransportPacketFraming.credSSPMessageLength(readableByteCount: readable, byteAt: byteAt)
            case .earlyUserAuthorizationResult:
                4
            case .rdSTLS:
                try RDPRDSTLS.serverPDULength(readableByteCount: readable, byteAt: byteAt)
            }
            guard let length, readable >= length else {
                return nil
            }
            return length
        } catch {
            fail(error)
            context?.close(promise: nil)
            return nil
        }
    }

    private func failWithCredSSPResult(_ message: Data) {
        let errorCode = (try? RDPCredSSPTSRequest.parse(message))?.errorCode
        fail(errorCode.map { RDPCredSSPError.serverError($0) }
            ?? RDPConnectionError.protocolViolation("server answered the CredSSP credentials with a TSRequest"))
        context?.close(promise: nil)
    }

    private func resumeReadingIfNeeded() {
        guard readPending, messages.count <= Self.resumeReadingMessageCount, let context, context.channel.isWritable else {
            return
        }
        readPending = false
        context.read()
    }

    private func fail(_ error: Error) {
        guard failure == nil else {
            return
        }
        failure = error
        received = nil
        waiter?.fail(error)
        waiter = nil
        handshake?.fail(error)
        handshake = nil
    }
}

/// What a connection still sends when this side ends the session.
struct RDPDisconnectDuties {
    /// True from joining the MCS domain until `disconnect` sends the ultimatum.
    var owesUltimatum = false
    /// The latest input session, whose events may still wait behind an Alt.
    var inputSession: RDPInputSession?
}

/// A TCP connection to the server, owned by the connection thread. Reads are
/// delivered by `RDPTransportReader` on the event loop; this side blocks on them.
final class RDPTransport {
    let channel: Channel
    let timeoutSeconds: Int
    /// The transcript layer client messages are recorded under; nil records nothing.
    private var recordedLayer: RDPWireLayer? = .x224
    private let reader: NIOLoopBound<RDPTransportReader>
    private let callbacks: RDPSessionCallbacks
    private let cancellationRegistration: RDPConnectionCancellationRegistration?
    private let disconnectDuties: NIOLoopBoundBox<RDPDisconnectDuties>

    init(
        channel: Channel,
        reader: NIOLoopBound<RDPTransportReader>,
        timeoutSeconds: Int,
        callbacks: RDPSessionCallbacks
    ) {
        self.channel = channel
        self.reader = reader
        self.timeoutSeconds = timeoutSeconds
        self.callbacks = callbacks
        let disconnectDuties = NIOLoopBoundBox.makeBoxSendingValue(RDPDisconnectDuties(), eventLoop: channel.eventLoop)
        self.disconnectDuties = disconnectDuties
        cancellationRegistration = callbacks.cancellation?.register {
            Self.disconnect(channel, duties: disconnectDuties)
        }
    }

    deinit {
        cancellationRegistration?.cancel()
        channel.close(promise: nil)
    }

    /// The first bytes the server sent, at most 16, such as another protocol's greeting.
    func firstReceivedBytes() -> Data {
        let reader = reader
        return (try? channel.eventLoop.submit { reader.value.firstReceivedBytes }.wait()) ?? Data()
    }

    /// Connects with Happy Eyeballs over every resolved address, bounded by
    /// `timeoutSeconds` and cancellable while it runs.
    static func connect(
        host: String,
        port: UInt16,
        timeoutSeconds: Int,
        keepalive: RDPTCPKeepalive = RDPTCPKeepalive(),
        callbacks: RDPSessionCallbacks
    ) throws -> RDPTransport {
        try callbacks.throwIfCancelled()
        let eventLoop = MultiThreadedEventLoopGroup.singleton.next()
        let onWireReceive = callbacks.onWireReceive
        let transcript = callbacks.wireTranscript
        let connected = ClientBootstrap(group: eventLoop)
            .connectTimeout(.seconds(Int64(timeoutSeconds)))
            .tcpKeepalive(keepalive)
            .channelOption(.writeBufferWaterMark, value: RDPTransportReader.outboundWaterMark)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let socket = RDPSocketMonitor()
                    try channel.pipeline.syncOperations.addHandlers([
                        socket,
                        RDPTransportReader(socket: socket, onWireReceive: onWireReceive, transcript: transcript),
                    ])
                }
            }
            .connect(host: host, port: Int(port))

        let result = eventLoop.makePromise(of: Channel.self)
        connected.cascade(to: result)
        let cancel: @Sendable () -> Void = {
            result.fail(RDPConnectionError.cancelled)
            connected.whenSuccess { $0.close(promise: nil) }
        }
        let registration = callbacks.cancellation?.register(cancel)
        defer { registration?.cancel() }

        let channel: Channel
        do {
            channel = try wait(for: result.futureResult, callbacks: callbacks, onCancel: cancel)
        } catch let error as RDPConnectionError {
            throw error
        } catch ChannelError.connectTimeout {
            throw RDPConnectionError.connect(RDPSocketError(errno: ETIMEDOUT), "timed out after \(timeoutSeconds) seconds")
        } catch let error as NIOConnectionError {
            if error.connectionErrors.isEmpty, let dnsError = error.dnsAError ?? error.dnsAAAAError {
                throw RDPConnectionError.addressResolution(connectionErrorDescription(dnsError))
            }
            let last = error.connectionErrors.last?.error
            throw RDPConnectionError.connect(
                RDPSocketError(errno: (last as? IOError)?.errnoCode),
                last.map(connectionErrorDescription) ?? String(describing: error)
            )
        } catch {
            throw RDPConnectionError.connect(
                RDPSocketError(errno: (error as? IOError)?.errnoCode),
                connectionErrorDescription(error)
            )
        }
        let reader: NIOLoopBound<RDPTransportReader>
        do {
            reader = try eventLoop.submit {
                try NIOLoopBound(channel.pipeline.syncOperations.handler(type: RDPTransportReader.self), eventLoop: eventLoop)
            }.wait()
        } catch {
            // Only closing empties the pipeline: the server dropped the connection as it accepted it.
            throw RDPConnectionError(.connectionClosed, description: "connect failed: the server closed the connection")
        }
        return RDPTransport(channel: channel, reader: reader, timeoutSeconds: timeoutSeconds, callbacks: callbacks)
    }

    /// Connects through a WebSocket tunnel carrying raw RDP bytes from X.224 onward.
    /// The pipeline is: TCP -> outer TLS (for `wss://`) -> WebSocket codec ->
    /// `RDPWebSocketFrameHandler` -> `RDPTransportReader`. When `startTLS` runs for the
    /// inner RDP TLS handshake, it inserts its `NIOSSLClientHandler` right before
    /// `RDPTransportReader` (after `RDPWebSocketFrameHandler`).
    static func connectWebSocket(
        _ config: RDPWebSocketTransportConfiguration,
        timeoutSeconds: Int,
        keepalive: RDPTCPKeepalive = RDPTCPKeepalive(),
        callbacks: RDPSessionCallbacks
    ) throws -> RDPTransport {
        try callbacks.throwIfCancelled()
        guard let components = URLComponents(url: config.url, resolvingAgainstBaseURL: false) else {
            throw RDPConnectionError.invalidConfiguration("invalid WebSocket URL: \(config.url.absoluteString)")
        }
        let scheme = components.scheme?.lowercased()
        let useTLS: Bool
        let defaultPort: Int
        switch scheme {
        case "wss":
            useTLS = true
            defaultPort = 443
        case "ws":
            useTLS = false
            defaultPort = 80
        default:
            throw RDPConnectionError.invalidConfiguration("WebSocket transport requires a ws:// or wss:// URL")
        }
        // Keeps an IPv6 literal's brackets, which the Host header needs and connect and SNI do not.
        guard let formattedHost = components.host, !formattedHost.isEmpty else {
            throw RDPConnectionError.invalidConfiguration("WebSocket transport URL has no host")
        }
        let gatewayHost = formattedHost.hasPrefix("[") ? String(formattedHost.dropFirst().dropLast()) : formattedHost
        let gatewayPort = components.port ?? defaultPort
        let encodedPath = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let requestURI = components.percentEncodedQuery.map { "\(encodedPath)?\($0)" } ?? encodedPath
        let hostHeader = gatewayPort == defaultPort ? formattedHost : "\(formattedHost):\(gatewayPort)"

        let outerSSLContext: NIOSSLContext?
        if useTLS {
            var tlsConfig = TLSConfiguration.makeClientConfiguration()
            tlsConfig.certificateVerification = config.verifiesGatewayTLS ? .fullVerification : .none
            tlsConfig.shutdownTimeout = .seconds(1)
            do {
                outerSSLContext = try NIOSSLContext(configuration: tlsConfig)
            } catch {
                throw RDPConnectionError.tls("failed to configure gateway TLS: \(error)")
            }
        } else {
            outerSSLContext = nil
        }

        let eventLoop = MultiThreadedEventLoopGroup.singleton.next()
        let onWireReceive = callbacks.onWireReceive
        let transcript = callbacks.wireTranscript
        let headers = config.headers
        let upgradePromise = eventLoop.makePromise(of: (Channel, NIOLoopBound<RDPTransportReader>).self)

        let connected = ClientBootstrap(group: eventLoop)
            .connectTimeout(.seconds(Int64(timeoutSeconds)))
            .channelOption(.tcpOption(.tcp_nodelay), value: 1)
            .tcpKeepalive(keepalive)
            .channelOption(.writeBufferWaterMark, value: RDPTransportReader.outboundWaterMark)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let socket = NIOLoopBound(RDPSocketMonitor(), eventLoop: channel.eventLoop)
                    try channel.pipeline.syncOperations.addHandler(socket.value)
                    if let outerSSLContext {
                        let sslHandler = try NIOSSLClientHandler(
                            context: outerSSLContext,
                            serverHostname: sniHostname(for: gatewayHost)
                        )
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                    }
                    let requestEncoder = HTTPRequestEncoder()
                    let responseDecoder = ByteToMessageHandler(
                        HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes)
                    )
                    let headerValidator = NIOHTTPRequestHeadersValidator()
                    let handshakeHandler = RDPWebSocketHandshakeHandler(
                        requestURI: requestURI,
                        hostHeader: hostHeader,
                        headers: headers,
                        upgradePromise: upgradePromise
                    )
                    let upgrader = NIOWebSocketClientUpgrader(
                        maxFrameSize: RDPWebSocketFrameHandler.maximumFrameSize,
                        automaticErrorHandling: true
                    ) { channel, _ in
                        channel.eventLoop.makeCompletedFuture {
                            let frameHandler = RDPWebSocketFrameHandler()
                            let reader = RDPTransportReader(
                                socket: socket.value,
                                isThroughGateway: true,
                                onWireReceive: onWireReceive,
                                transcript: transcript
                            )
                            try channel.pipeline.syncOperations.addHandler(frameHandler)
                            try channel.pipeline.syncOperations.addHandler(reader)
                            let boundReader = NIOLoopBound(reader, eventLoop: channel.eventLoop)
                            // Complete on the next event-loop tick so NIOHTTPClientUpgradeHandler
                            // finishes removing itself and replaying any buffered bytes first.
                            channel.eventLoop.execute {
                                upgradePromise.succeed((channel, boundReader))
                            }
                        }
                    }
                    let httpHandlers: [RemovableChannelHandler] = [
                        requestEncoder,
                        responseDecoder,
                        headerValidator,
                        handshakeHandler,
                    ]
                    let upgradeHandler = NIOHTTPClientUpgradeHandler(
                        upgraders: [upgrader],
                        httpHandlers: httpHandlers,
                        upgradeCompletionHandler: { _ in }
                    )
                    try channel.pipeline.syncOperations.addHandlers([
                        requestEncoder,
                        responseDecoder,
                        headerValidator,
                        upgradeHandler,
                        handshakeHandler,
                    ])
                }
            }
            .connect(host: gatewayHost, port: gatewayPort)

        connected.whenFailure { error in
            upgradePromise.fail(error)
        }

        let timeoutTask = eventLoop.scheduleTask(in: .seconds(Int64(timeoutSeconds))) {
            upgradePromise.fail(RDPConnectionError.connect(
                RDPSocketError(errno: ETIMEDOUT),
                "timed out after \(timeoutSeconds) seconds"
            ))
            connected.whenSuccess { $0.close(promise: nil) }
        }
        upgradePromise.futureResult.whenComplete { _ in
            timeoutTask.cancel()
        }

        let cancel: @Sendable () -> Void = {
            upgradePromise.fail(RDPConnectionError.cancelled)
            connected.whenSuccess { $0.close(promise: nil) }
        }
        let registration = callbacks.cancellation?.register(cancel)
        defer { registration?.cancel() }

        let (channel, reader): (Channel, NIOLoopBound<RDPTransportReader>)
        do {
            (channel, reader) = try wait(for: upgradePromise.futureResult, callbacks: callbacks, onCancel: cancel)
        } catch let error as RDPConnectionError {
            connected.whenSuccess { $0.close(promise: nil) }
            throw error
        } catch ChannelError.connectTimeout {
            connected.whenSuccess { $0.close(promise: nil) }
            throw RDPConnectionError.connect(RDPSocketError(errno: ETIMEDOUT), "timed out after \(timeoutSeconds) seconds")
        } catch let error as NIOConnectionError {
            connected.whenSuccess { $0.close(promise: nil) }
            if error.connectionErrors.isEmpty, let dnsError = error.dnsAError ?? error.dnsAAAAError {
                throw RDPConnectionError.addressResolution(connectionErrorDescription(dnsError))
            }
            let last = error.connectionErrors.last?.error
            throw RDPConnectionError.connect(
                RDPSocketError(errno: (last as? IOError)?.errnoCode),
                last.map(connectionErrorDescription) ?? String(describing: error)
            )
        } catch RDPTransportError.closed {
            connected.whenSuccess { $0.close(promise: nil) }
            throw RDPConnectionError(
                .connectionClosed,
                description: "connect failed: the gateway closed the connection before WebSocket upgrade completed"
            )
        } catch let error as NIOSSLError {
            connected.whenSuccess { $0.close(promise: nil) }
            throw RDPConnectionError.tls("gateway TLS failed: \(error)")
        } catch {
            connected.whenSuccess { $0.close(promise: nil) }
            if error is BoringSSLError {
                throw RDPConnectionError.tls("gateway TLS failed: \(error)")
            }
            throw RDPConnectionError.connect(
                RDPSocketError(errno: (error as? IOError)?.errnoCode),
                connectionErrorDescription(error)
            )
        }

        return RDPTransport(channel: channel, reader: reader, timeoutSeconds: timeoutSeconds, callbacks: callbacks)
    }

    /// Closes the connection. Once this returns, messages still arriving reach
    /// neither `onWireReceive` nor the wire transcript.
    func close() {
        channel.close(promise: nil)
        let reader = reader
        if channel.eventLoop.inEventLoop {
            reader.value.stopReporting()
        } else {
            try? channel.eventLoop.submit {
                reader.value.stopReporting()
            }.wait()
        }
    }

    /// The TLS 1.2 RSA key exchange suites BoringSSL offers, AEAD first.
    static let rsaKeyExchangeCipherSuites: [NIOTLSCipher] = [
        .TLS_RSA_WITH_AES_256_GCM_SHA384,
        .TLS_RSA_WITH_AES_128_GCM_SHA256,
        .TLS_RSA_WITH_AES_256_CBC_SHA,
        .TLS_RSA_WITH_AES_128_CBC_SHA,
    ]

    /// From now on `disconnect` sends the Disconnect Provider Ultimatum.
    func noteJoinedDomain() {
        let disconnectDuties = disconnectDuties
        channel.eventLoop.execute {
            disconnectDuties.value.owesUltimatum = true
        }
    }

    /// From now on `disconnect` sends what still waits in `session`.
    func noteInputSession(_ session: RDPInputSession) {
        let disconnectDuties = disconnectDuties
        channel.eventLoop.execute {
            disconnectDuties.value.inputSession = session
        }
    }

    /// Ends the session from this side: input still waiting behind an Alt and,
    /// once the MCS domain is joined, the Disconnect Provider Ultimatum with
    /// rn-user-requested go out before the connection closes
    /// ([MS-RDPBCGR] 1.3.1.4.1, 3.1.5.1.1). Without `sendingUltimatum`, for an end
    /// the user did not ask for, only the input does.
    func disconnect(sendingUltimatum: Bool = true) {
        Self.disconnect(channel, duties: disconnectDuties, sendingUltimatum: sendingUltimatum)
    }

    private static func disconnect(
        _ channel: Channel,
        duties: NIOLoopBoundBox<RDPDisconnectDuties>,
        sendingUltimatum: Bool = true
    ) {
        channel.eventLoop.execute {
            duties.value.inputSession?.sendWaitingEventsBeforeDisconnect()
            duties.value.inputSession = nil
            if sendingUltimatum, duties.value.owesUltimatum {
                let packet = MCSDisconnectProviderUltimatumPDU.userRequested.encodedTPKT()
                channel.writeAndFlush(channel.allocator.buffer(bytes: packet), promise: nil)
            }
            duties.value.owesUltimatum = false
            channel.close(promise: nil)
        }
    }

    /// Waits for `future`, polling `shouldCancel` about once a second. An
    /// `RDPConnectionCancellation` needs no polling: it closes the channel,
    /// which fails the future at once.
    private static func wait<Value: Sendable>(
        for future: EventLoopFuture<Value>,
        callbacks: RDPSessionCallbacks,
        onCancel: () -> Void
    ) throws -> Value {
        if callbacks.shouldCancel != nil {
            let completed = DispatchSemaphore(value: 0)
            future.whenComplete { _ in
                completed.signal()
            }
            while completed.wait(timeout: .now() + 1) == .timedOut {
                if callbacks.isCancelled {
                    onCancel()
                    throw RDPConnectionError.cancelled
                }
            }
        }
        return try future.wait()
    }

    /// Sends one message. Application messages are recorded length-only:
    /// their payload can carry credentials and replay does not need it.
    func send(_ packet: Data) throws {
        if let recordedLayer {
            callbacks.wireTranscript?.record(
                direction: .clientToServer,
                layer: recordedLayer,
                bytes: packet,
                capturePayload: recordedLayer == .x224
            )
        }
        var buffer = channel.allocator.buffer(capacity: packet.count)
        buffer.writeBytes(packet)
        do {
            try Self.wait(for: channel.writeAndFlush(buffer), callbacks: callbacks, onCancel: { disconnect() })
        } catch let error as RDPConnectionError {
            throw error
        } catch {
            try callbacks.throwIfCancelled()
            if let rejection = serverRejection() {
                throw rejection
            }
            // The connection closed, or is closing: receiving reports how, after the
            // messages the server sent first, such as a Set Error Info and its Disconnect
            // Provider Ultimatum (gnome-remote-desktop ends sessions with those).
            guard channel.isActive, !isEnding else {
                return
            }
            throw RDPConnectionError.send(connectionErrorDescription(error))
        }
    }

    /// Why the server ended the connection, when it said so before closing: a
    /// CredSSP server can reject the credentials and close while the client is
    /// already sending the next layer, so that write fails for this reason.
    private func serverRejection() -> Error? {
        let reader = reader
        let failure = (try? channel.eventLoop.submit { reader.value.failure }.wait()) ?? nil
        return failure is RDPCredSSPError || failure is RDPConnectionError ? failure : nil
    }

    private var isEnding: Bool {
        let reader = reader
        return (try? channel.eventLoop.submit { reader.value.isEnding }.wait()) ?? true
    }

    /// Switches how inbound bytes are split; bytes already buffered are
    /// re-split, so call this before the peer can send in the new format.
    func setFraming(_ framing: RDPTransportFraming) throws {
        let reader = reader
        try channel.eventLoop.submit {
            reader.value.setFraming(framing)
        }.wait()
    }

    /// Whether the last message the server began is incomplete, for good once the connection ended.
    var hasPartialMessage: Bool {
        let reader = reader
        return (try? channel.eventLoop.submit { reader.value.hasPartialMessage }.wait()) ?? false
    }

    func setRecordedLayer(_ layer: RDPWireLayer?) throws {
        recordedLayer = layer
        let reader = reader
        try channel.eventLoop.submit {
            reader.value.recordedLayer = layer
        }.wait()
    }

    /// Ends the session loop's current or next wait for a message from any thread, with the
    /// empty message `RDPTransportReader.wake` explains.
    var wake: @Sendable () -> Void {
        let reader = reader
        let eventLoop = channel.eventLoop
        return {
            eventLoop.execute {
                reader.value.wake()
            }
        }
    }

    /// Does what `wake` does, at `deadline`.
    func wake(at deadline: NIODeadline) {
        let reader = reader
        channel.eventLoop.scheduleTask(deadline: deadline) {
            reader.value.wake()
        }
    }

    /// Polls cancellation for a wait on the session thread outside this transport, such as a
    /// clipboard reply waiting for the server to read, or a drive request waiting for the
    /// device redirection I/O queue to make room. Once the connection is cancelled, it
    /// disconnects, as a cancelled send or receive does, and returns true; the closed
    /// connection fails the writes still pending, and the session loop's next receive throws.
    var pollCancellation: @Sendable () -> Bool {
        let channel = channel
        let disconnectDuties = disconnectDuties
        let cancellation = callbacks.cancellation
        let shouldCancel = callbacks.shouldCancel
        return {
            guard cancellation?.isCancelled == true || shouldCancel?() == true else {
                return false
            }
            Self.disconnect(channel, duties: disconnectDuties)
            return true
        }
    }

    /// Waits for the next message. A nil `timeout` waits until the connection
    /// closes; `RDPTransportError.timedOut` leaves the connection usable.
    func receive(timeout: TimeAmount?) throws -> Data {
        try callbacks.throwIfCancelled()
        let deadline = timeout.map { NIODeadline.now() + $0 }
        while true {
            // A polled `shouldCancel` is checked at least once a second.
            var slice = deadline
            if callbacks.shouldCancel != nil {
                let poll = NIODeadline.now() + .seconds(1)
                slice = deadline.map { min($0, poll) } ?? poll
            }
            do {
                return try receive(until: slice)
            } catch RDPTransportError.timedOut where slice != deadline {
                if callbacks.isCancelled {
                    disconnect()
                    throw RDPConnectionError.cancelled
                }
                if let deadline, deadline <= .now() {
                    throw RDPTransportError.timedOut
                }
            } catch {
                try callbacks.throwIfCancelled()
                throw error
            }
        }
    }

    private func receive(until deadline: NIODeadline?) throws -> Data {
        let eventLoop = channel.eventLoop
        let reader = reader
        let promise = eventLoop.makePromise(of: Data.self)
        eventLoop.execute {
            reader.value.next(promise)
            // Scheduled once the wait exists: a deadline already past when the loop gets here,
            // behind other tasks, must not fire before it and leave it waiting for good.
            if let deadline {
                let timeout = eventLoop.scheduleTask(deadline: deadline) {
                    reader.value.abandon(promise, error: RDPTransportError.timedOut)
                }
                promise.futureResult.whenComplete { _ in
                    timeout.cancel()
                }
            }
        }
        return try promise.futureResult.wait()
    }

    /// Starts TLS on the open connection and returns the certificate chain the
    /// server presented and the negotiated version once the handshake completes.
    /// The handshake accepts any certificate; the caller evaluates the chain.
    func startTLS(
        serverHostname: String?,
        legacyRSAKeyExchange: Bool = false
    ) throws -> (certificates: [NIOSSLCertificate], version: TLSVersion?) {
        var configuration = TLSConfiguration.makeClientConfiguration()
        // Verification runs, so the callback below sees the presented chain,
        // but the callback replaces all of BoringSSL's checks.
        configuration.certificateVerification = .noHostnameVerification
        // Windows RDP can issue RSA certificates without digitalSignature,
        // which BoringSSL rejects on the TLS 1.3 certificate path.
        configuration.maximumTLSVersion = .tlsv12
        if legacyRSAKeyExchange {
            // In TLS 1.2 only ECDHE needs digitalSignature; RSA key exchange needs keyEncipherment.
            configuration.cipherSuiteValues = Self.rsaKeyExchangeCipherSuites
        }
        configuration.shutdownTimeout = .seconds(1)
        let context = try NIOSSLContext(configuration: configuration)

        let channel = channel
        let reader = reader
        let timeoutSeconds = timeoutSeconds
        let handshake = channel.eventLoop.makePromise(of: Void.self)
        let tls = NIOLoopBoundBox.makeEmptyBox(valueType: NIOSSLClientHandler.self, eventLoop: channel.eventLoop)
        channel.eventLoop.execute {
            // Nothing comes between the X.224 Connection Confirm and the TLS handshake the
            // client starts ([MS-RDPBCGR] 3.2.5.3.2). Bytes already here came in plaintext:
            // received after the handshake, they would pass as messages TLS protected.
            guard !reader.value.hasBufferedInput else {
                handshake.fail(RDPConnectionError.protocolViolation(
                    "server sent data after the X.224 Connection Confirm, before the TLS handshake"
                ))
                channel.close(promise: nil)
                return
            }
            do {
                let handler = try NIOSSLClientHandler(context: context, serverHostname: serverHostname) { chain, verified in
                    reader.value.presentedCertificates = chain
                    verified.succeed(.certificateVerified)
                }
                // Place directly before RDPTransportReader: on direct TCP that is the front of
                // the pipeline; on a WebSocket tunnel it sits right after RDPWebSocketFrameHandler
                // so the inner RDP TLS runs end to end inside the tunnel rather than wrapping
                // the outer gateway TLS.
                try channel.pipeline.syncOperations.addHandler(handler, position: .before(reader.value))
                tls.value = handler
                reader.value.awaitHandshake(handshake)
            } catch {
                // A channel the server already closed refuses the handler.
                handshake.fail(reader.value.failure ?? error)
            }
        }
        let timeout = channel.eventLoop.scheduleTask(in: .seconds(Int64(timeoutSeconds))) {
            handshake.fail(RDPConnectionError.tls("TLS handshake timed out after \(timeoutSeconds) seconds", failure: .timedOut))
            channel.close(promise: nil)
        }
        handshake.futureResult.whenComplete { _ in
            timeout.cancel()
        }
        do {
            try Self.wait(for: handshake.futureResult, callbacks: callbacks, onCancel: { disconnect() })
        } catch let error as RDPConnectionError {
            throw error
        } catch RDPTransportError.closed {
            try callbacks.throwIfCancelled()
            throw RDPConnectionError.tls("connection closed before the TLS handshake completed", failure: .connectionClosed)
        } catch {
            try callbacks.throwIfCancelled()
            // NIOSSL keeps BoringSSL's error codes private, so the reason is matched by name.
            if !legacyRSAKeyExchange, String(describing: error).contains("KEY_USAGE_BIT_INCORRECT") {
                throw RDPConnectionError.tls(
                    "the server's certificate does not allow ECDHE key exchange (KEY_USAGE_BIT_INCORRECT); "
                        + "legacyRSAKeyExchange .fallback or .always allows RSA key exchange",
                    failure: .tlsKeyUsageIncorrect
                )
            }
            if isNetworkLoss(error) {
                throw RDPConnectionError.tls(
                    "connection lost during the TLS handshake: \(connectionErrorDescription(error))",
                    failure: .connectionLost
                )
            }
            throw RDPConnectionError.tls(String(describing: error))
        }

        // The handler, not a pipeline lookup: a server that closes right after
        // the handshake has already emptied the pipeline.
        return try channel.eventLoop.submit {
            (reader.value.presentedCertificates, tls.value?.tlsVersion)
        }.wait()
    }
}

/// Sends the HTTP/1.1 WebSocket upgrade request once the TCP/TLS connection is active,
/// and fails `upgradePromise` if the gateway rejects the upgrade or drops the connection.
private final class RDPWebSocketHandshakeHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let requestURI: String
    private let hostHeader: String
    private let headers: [RDPHTTPHeader]
    private let upgradePromise: EventLoopPromise<(Channel, NIOLoopBound<RDPTransportReader>)>
    private var sentRequest = false

    init(
        requestURI: String,
        hostHeader: String,
        headers: [RDPHTTPHeader],
        upgradePromise: EventLoopPromise<(Channel, NIOLoopBound<RDPTransportReader>)>
    ) {
        self.requestURI = requestURI
        self.hostHeader = hostHeader
        self.headers = headers
        self.upgradePromise = upgradePromise
    }

    func channelActive(context: ChannelHandlerContext) {
        sendUpgradeRequestIfNeeded(context: context)
        context.fireChannelActive()
    }

    func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive {
            sendUpgradeRequestIfNeeded(context: context)
        }
    }

    private func sendUpgradeRequestIfNeeded(context: ChannelHandlerContext) {
        guard !sentRequest else {
            return
        }
        sentRequest = true

        var httpHeaders = HTTPHeaders()
        let hasHostHeader = headers.contains { $0.name.caseInsensitiveCompare("Host") == .orderedSame }
        if !hasHostHeader {
            httpHeaders.add(name: "Host", value: hostHeader)
        }
        for header in headers {
            httpHeaders.add(name: header.name, value: header.value)
        }

        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: requestURI, headers: httpHeaders)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Only reached when NIOHTTPClientUpgradeHandler declined to upgrade (non-101 or invalid accept).
        let part = unwrapInboundIn(data)
        if case let .head(response) = part {
            upgradePromise.fail(RDPConnectionError.protocolViolation(
                "WebSocket upgrade rejected with HTTP \(response.status.code) \(response.status.reasonPhrase)"
            ))
            context.close(promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        upgradePromise.fail(RDPTransportError.closed)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        upgradePromise.fail(error)
        context.close(promise: nil)
    }
}

/// The event for a WebSocket gateway's close frame without a status code or with 1000, normal
/// closure (RFC 6455 7.4.1): the server closed its connection, or the gateway did.
struct RDPWebSocketNormalClosure {}

/// A WebSocket gateway closed the tunnel with a status code other than 1000, or without saying
/// anything.
struct RDPWebSocketCloseError: Error, CustomStringConvertible {
    /// The gateway closed its socket, or its TLS, with neither a close frame nor the server's
    /// close_notify before that. Such a close is abnormal (RFC 6455 7.1.5, 1006 in 7.4.1): a
    /// gateway that crashes or restarts makes it.
    static let noCloseFrame = Self(code: nil, reason: "")

    /// nil for no close frame.
    var code: UInt16?
    /// The gateway's text, as it goes into error messages: no control characters, line breaks or
    /// characters that reorder text, and at most 100 characters.
    var reason: String

    init(code: UInt16?, reason: String) {
        self.code = code
        let scalars = reason.unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
        self.reason = String(String(String.UnicodeScalarView(scalars)).prefix(100))
    }

    var description: String {
        guard let code else {
            return "the WebSocket gateway closed the connection without a close frame"
        }
        return "the WebSocket gateway closed the connection with code \(code)" + (reason.isEmpty ? "" : ": \(reason)")
    }
}

/// Bridges a NIO WebSocket frame stream and the raw byte stream RDP (and its inner TLS) expects.
/// Inbound binary and continuation frames forward their bytes directly; pings are answered with
/// masked pongs; a close frame closes the channel, with an `RDPWebSocketNormalClosure` or, when
/// its status code says that something went wrong, an `RDPWebSocketCloseError`. Outbound buffers are sent as
/// masked binary frames per RFC 6455.
final class RDPWebSocketFrameHandler: ChannelDuplexHandler {
    typealias InboundIn = WebSocketFrame
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = WebSocketFrame

    /// Large enough for any RDP or RDPGFX PDU sent inside a single WebSocket binary frame.
    static let maximumFrameSize = 16 * 1_024 * 1_024

    /// What the gateway's close frame carried; the frames after it are ignored.
    private var closePayload: ByteBuffer?
    /// What the gateway's latest ping carried that no pong has answered. Only that one is
    /// answered, as RFC 6455 5.5.3 allows, so pings that come together take no more memory.
    private var unansweredPing: ByteBuffer?
    private var sentClose = false
    private var ignoringFragmentedNonBinary = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard closePayload == nil else {
            return
        }
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .binary:
            ignoringFragmentedNonBinary = false
            let payload = frame.unmaskedData
            if payload.readableBytes > 0 {
                context.fireChannelRead(wrapInboundOut(payload))
            }
        case .continuation:
            guard !ignoringFragmentedNonBinary else {
                if frame.fin {
                    ignoringFragmentedNonBinary = false
                }
                return
            }
            let payload = frame.unmaskedData
            if payload.readableBytes > 0 {
                context.fireChannelRead(wrapInboundOut(payload))
            }
        case .ping:
            unansweredPing = frame.unmaskedData
        case .connectionClose:
            closePayload = frame.unmaskedData
        case .text:
            ignoringFragmentedNonBinary = !frame.fin
        case .pong:
            break
        default:
            break
        }
    }

    /// Answers the gateway only once the round of reads that brought its ping or close frame is
    /// complete: the inner TLS hands on what it decrypted then, such as the server's reason for
    /// ending the session, sent just before. It drops that when the channel closes first, as it
    /// does at once when an answer finds the connection broken.
    func channelReadComplete(context: ChannelHandlerContext) {
        context.fireChannelReadComplete()
        guard var payload = closePayload else {
            answerPing(context: context)
            return
        }
        guard !sentClose else {
            return
        }
        sentClose = true
        let status = payload.readSlice(length: 2)
        if let status, let code = status.getInteger(at: status.readerIndex, as: UInt16.self), code != 1000 {
            context.fireErrorCaught(RDPWebSocketCloseError(code: code, reason: String(buffer: payload)))
        } else {
            // Before the reply, which can find that the gateway has closed its socket since.
            context.fireUserInboundEventTriggered(RDPWebSocketNormalClosure())
        }
        let reply = WebSocketFrame(
            fin: true,
            opcode: .connectionClose,
            maskKey: .random(),
            data: status ?? context.channel.allocator.buffer(capacity: 0)
        )
        context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
        context.close(promise: nil)
    }

    /// A ping that came with the close frame goes unanswered (RFC 6455 5.5.2).
    private func answerPing(context: ChannelHandlerContext) {
        guard let data = unansweredPing else {
            return
        }
        unansweredPing = nil
        let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: data)
        context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
    }

    /// How the gateway's own TLS ends, with a close_notify or without one, says nothing about the
    /// session. The channel goes inactive next, and the server's TLS inside the tunnel, which may
    /// have ended with a close_notify, tells how the session did.
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if case NIOSSLError.uncleanShutdown = error {
            return
        }
        context.fireErrorCaught(error)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.shutdownCompleted = event {
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        let frame = WebSocketFrame(
            fin: true,
            opcode: .binary,
            maskKey: .random(),
            data: buffer
        )
        context.write(wrapOutboundOut(frame), promise: promise)
    }
}
