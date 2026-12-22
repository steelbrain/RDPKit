import Darwin
@preconcurrency import NIOCore

/// The handler next to the socket, which every write passes, those of the TLS and WebSocket
/// handlers too. It keeps how the connection broke for `RDPTransportReader`: SwiftNIO closes a
/// channel whose write failed without telling its handlers why.
final class RDPSocketMonitor: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny

    /// The socket error a read or a write met first.
    private(set) var failure: IOError?
    /// Whether the server had closed its end before a write.
    private(set) var isClosedByServer = false
    private(set) var isFlushing = false

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let promise = promise ?? context.eventLoop.makePromise()
        promise.futureResult.assumeIsolated().whenFailure { error in
            self.failure = self.failure ?? error as? IOError
        }
        context.write(data, promise: promise)
    }

    func flush(context: ChannelHandlerContext) {
        readSocketState(of: context.channel)
        let wasFlushing = isFlushing
        isFlushing = true
        context.flush()
        isFlushing = wasFlushing
    }

    /// TLS hands on what it decrypted once a round of reads completes, which SwiftNIO does not
    /// say of a round that ends in an error: without it the server's last messages, read just
    /// before a reset, would be lost.
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failure = failure ?? error as? IOError
        context.fireChannelReadComplete()
        context.fireErrorCaught(error)
    }

    /// Asks the socket before it is written to, as a write to a broken one fails with EPIPE
    /// whatever broke it, and SwiftNIO has closed it by the time that is known. Two answers
    /// come out of that: the error itself, a reset or a timeout, and whether the server closed
    /// its end first, when a server resets the connection for what still arrives and the next
    /// write fails too. A close and that reset both arriving between two looks, for data sent
    /// before the close was here, still read as a reset, as they do to a read.
    private func readSocketState(of channel: Channel) {
        guard failure == nil, !isClosedByServer else {
            return
        }
        if let error = try? channel.syncOptions?.getOption(.socketOption(.so_error)), error != 0 {
            failure = IOError(errnoCode: error, reason: "write")
        }
        (channel as? SocketOptionProvider)?.getTCPConnectionInfo().assumeIsolated().whenSuccess { info in
            // TCPS_CLOSE_WAIT in netinet/tcp_fsm.h, which the Darwin module does not import.
            self.isClosedByServer = info.tcpi_state == 5
        }
    }
}
