import Darwin
import NIOCore
import NIOPosix

/// When a TCP connection is given up because its other end went silent: a dropped VPN, a lost
/// Wi-Fi network or a server without power sends neither FIN nor RST. The session then ends with
/// ``RDPConnectionFailure/connectionLost``, as after a reset. Through a WebSocket gateway the
/// other end is the gateway.
///
/// The connection is given up `idleSeconds` + `intervalSeconds` x `probeCount` seconds, 60 by
/// default, after the last packet from the other end. That holds while data the client sent
/// waits for its acknowledgement too: unlike Linux, the system goes on probing then (macOS 27,
/// live, 2026-12-22). Such data can end the connection sooner, after
/// `unacknowledgedDataTimeoutSeconds` or once TCP has retransmitted it 12 times, which takes
/// longer the longer the round trip: 18 seconds and up on a local network.
///
/// Values below 1 count as 1, and those above 32,767 seconds or 127 probes as that. For
/// `unacknowledgedDataTimeoutSeconds`, 0 or less means no limit, as nil does.
public struct RDPTCPKeepalive: Equatable, Sendable {
    /// The seconds without a packet from the other end before the first probe (TCP_KEEPALIVE).
    public var idleSeconds: Int
    /// The seconds between probes (TCP_KEEPINTVL).
    public var intervalSeconds: Int
    /// How many probes go unanswered before the connection is given up (TCP_KEEPCNT).
    public var probeCount: Int
    /// The seconds data may go unacknowledged, from its first retransmission on
    /// (TCP_RXT_CONNDROPTIME); nil leaves it to the limits above. The system checks as each
    /// retransmission comes due, at growing intervals, so it can take up to about twice as
    /// long: 15 took 16 to 20 seconds on a local network.
    ///
    /// Set it for an app that would rather reconnect than wait. The probes give up only a
    /// connection on which nothing arrives, as every packet from the other end starts their
    /// count again. When only the client's packets were lost, the default values took 120 to
    /// 165 seconds. And in an outage of 40 seconds, the other end answered a probe at 50 but
    /// sent the data it had waiting only at 79, when its own next retransmission came due.
    public var unacknowledgedDataTimeoutSeconds: Int?

    public init(
        idleSeconds: Int = 30,
        intervalSeconds: Int = 10,
        probeCount: Int = 3,
        unacknowledgedDataTimeoutSeconds: Int? = nil
    ) {
        self.idleSeconds = idleSeconds
        self.intervalSeconds = intervalSeconds
        self.probeCount = probeCount
        self.unacknowledgedDataTimeoutSeconds = unacknowledgedDataTimeoutSeconds
    }
}

extension ClientBootstrap {
    /// Turns TCP keepalive on with `keepalive`'s values, each moved into the range the kernel
    /// takes as given. XNU fails setsockopt, and with it the connect, for a negative time or one
    /// past UInt32.max milliseconds; takes 0 for its own default, 2 hours of idle time; and wraps
    /// a TCP_RXT_CONNDROPTIME past that around. The bounds are Linux's, whose longest probing
    /// also fits in UInt32 milliseconds, as XNU adds it up.
    func tcpKeepalive(_ keepalive: RDPTCPKeepalive) -> ClientBootstrap {
        func seconds(_ value: Int) -> CInt {
            CInt(min(32_767, max(1, value)))
        }
        let bootstrap = channelOption(.socketOption(.so_keepalive), value: 1)
            .channelOption(.tcpOption(.init(rawValue: TCP_KEEPALIVE)), value: seconds(keepalive.idleSeconds))
            .channelOption(.tcpOption(.init(rawValue: TCP_KEEPINTVL)), value: seconds(keepalive.intervalSeconds))
            .channelOption(.tcpOption(.init(rawValue: TCP_KEEPCNT)), value: CInt(min(127, max(1, keepalive.probeCount))))
        guard let timeout = keepalive.unacknowledgedDataTimeoutSeconds, timeout > 0 else {
            return bootstrap
        }
        return bootstrap.channelOption(.tcpOption(.init(rawValue: TCP_RXT_CONNDROPTIME)), value: seconds(timeout))
    }
}
