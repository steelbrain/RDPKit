import Foundation
@preconcurrency import NIOCore

/// A server-opened custom Dynamic Virtual Channel ([MS-RDPEDYC]) accepted via
/// ``RDPConnectionConfiguration/customDynamicChannels``.
///
/// Thread-safe: ``send(_:)``, ``close()``, and ``isEnded`` may be called from any thread.
public final class RDPDynamicChannelSession: @unchecked Sendable {
    private enum LifecycleState {
        case open
        case closedByClient
        case closedByServer
    }

    public let channelName: String
    public let channelID: UInt32
    /// The connection this channel belongs to.
    public let connectionContext: RDPConnectionContext

    private let userChannelID: UInt16
    private let staticChannelID: UInt16
    private let channel: Channel
    private let lock = NSLock()
    private var state: LifecycleState = .open

    package init(
        channelName: String,
        channelID: UInt32,
        userChannelID: UInt16,
        staticChannelID: UInt16,
        channel: Channel,
        connectionContext: RDPConnectionContext = RDPConnectionContext()
    ) {
        self.channelName = channelName
        self.channelID = channelID
        self.connectionContext = connectionContext
        self.userChannelID = userChannelID
        self.staticChannelID = staticChannelID
        self.channel = channel
    }

    /// Whether this channel sends nothing more: the client called ``close()``, the server
    /// closed the channel, or the RDP connection ended. Read from any thread.
    public var isEnded: Bool {
        lock.withLock { state != .open } || !channel.isActive
    }

    /// Sends `payload` on this dynamic virtual channel, splitting it into DataFirst / Data PDUs
    /// as needed ([MS-RDPEDYC] 2.2.3). Returns `false` once the channel ``isEnded`` or when
    /// `payload` exceeds `UInt32.max` bytes.
    @discardableResult
    public func send(_ payload: Data) -> Bool {
        guard payload.count <= Int(UInt32.max), !isEnded else {
            return false
        }
        let packets = Self.encodedDataPackets(
            payload,
            userChannelID: userChannelID,
            staticChannelID: staticChannelID,
            dynamicChannelID: channelID
        )
        channel.eventLoop.execute {
            // A close() after this send writes its DYNVC_CLOSE after this, so only the server's
            // close, or the connection's end, drops it.
            guard self.lock.withLock({ self.state != .closedByServer }) else {
                return
            }
            for packet in packets {
                var buffer = self.channel.allocator.buffer(capacity: packet.count)
                buffer.writeBytes(packet)
                self.channel.writeAndFlush(buffer, promise: nil)
            }
        }
        return true
    }

    /// Initiates closing this dynamic virtual channel from the client side by sending a
    /// DYNVC_CLOSE PDU ([MS-RDPEDYC] 2.2.4, 3.2.5.2), after the data ``send(_:)`` took before it.
    /// Idempotent; returns `true` the first time the channel transitions from open to closed.
    @discardableResult
    public func close() -> Bool {
        let shouldSend = lock.withLock {
            guard state == .open else {
                return false
            }
            state = .closedByClient
            return true
        }
        guard shouldSend else {
            return false
        }
        let packet = Self.encodedClosePacket(
            userChannelID: userChannelID,
            staticChannelID: staticChannelID,
            dynamicChannelID: channelID
        )
        channel.eventLoop.execute {
            var buffer = self.channel.allocator.buffer(capacity: packet.count)
            buffer.writeBytes(packet)
            self.channel.writeAndFlush(buffer, promise: nil)
        }
        return true
    }

    /// Marks the channel closed due to a server DYNVC_CLOSE or transport disconnect.
    /// Returns `true` when transitioning from open (so the caller echoes DYNVC_CLOSE for a
    /// server close and invokes `onDynamicChannelClose`), or `false` if already closed
    /// (for example, by a client-initiated ``close()``).
    @discardableResult
    func markClosedByServer() -> Bool {
        lock.withLock {
            guard state == .open else {
                return false
            }
            state = .closedByServer
            return true
        }
    }

    static func encodedDataPackets(
        _ payload: Data,
        userChannelID: UInt16,
        staticChannelID: UInt16,
        dynamicChannelID: UInt32
    ) -> [Data] {
        RDPDynamicVirtualChannelDataPacketizer(channelID: dynamicChannelID, payload: payload)
            .encodedPDUs()
            .map {
                RDPStaticVirtualChannelPDU(payload: $0, flags: RDPStaticVirtualChannelFlags.complete)
                    .encodedTPKT(initiator: userChannelID, channelID: staticChannelID)
            }
    }

    static func encodedClosePacket(
        userChannelID: UInt16,
        staticChannelID: UInt16,
        dynamicChannelID: UInt32
    ) -> Data {
        let closePDU = RDPDynamicVirtualChannelClosePDU(channelID: dynamicChannelID).encoded()
        return RDPStaticVirtualChannelPDU(payload: closePDU, flags: RDPStaticVirtualChannelFlags.complete)
            .encodedTPKT(initiator: userChannelID, channelID: staticChannelID)
    }
}
