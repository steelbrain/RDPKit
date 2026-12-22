@preconcurrency import NIOCore

/// The handler next to the socket, which every write passes, those of the TLS and WebSocket
/// handlers too. It keeps how the connection broke for `RDPTransportReader`: SwiftNIO closes a
/// channel whose write failed without telling its handlers why.
final class RDPSocketMonitor: ChannelOutboundHandler {
    typealias OutboundIn = NIOAny

    /// The socket error a write met first.
    private(set) var failure: IOError?

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let promise = promise ?? context.eventLoop.makePromise()
        promise.futureResult.assumeIsolated().whenFailure { error in
            self.failure = self.failure ?? error as? IOError
        }
        context.write(data, promise: promise)
    }
}
