import Foundation
import NIOCore
import NIOEmbedded
@testable import RDPKit
import Testing

/// A connection that gets its desktop's pictures as bitmap updates, without RDPGFX.
private final class BitmapSession {
    let embedded = EmbeddedChannel()
    let connection: RDPClientConnection
    let frames = Locked<[RDPGraphicsFrameSnapshot]>([])
    let display: RDPDisplayControlSession

    init(connectLayout: RDPMonitorLayout) throws {
        try embedded.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
        let reader = RDPTransportReader(onWireReceive: nil, transcript: nil)
        try embedded.pipeline.syncOperations.addHandler(reader)
        let frames = frames
        let callbacks = RDPSessionCallbacks(onGraphicsFrame: { frame in frames.withLock { $0.append(frame) } })
        connection = RDPClientConnection(
            configuration: RDPConnectionConfiguration(
                host: "example.invalid",
                graphicsFrameCaptureLimit: nil,
                monitorLayout: connectLayout
            ),
            callbacks: callbacks
        )
        connection.transport = RDPTransport(
            channel: embedded,
            reader: NIOLoopBound(reader, eventLoop: embedded.eventLoop),
            timeoutSeconds: 5,
            callbacks: callbacks
        )
        connection.userChannelID = 1_007
        connection.ioChannelID = 1_003
        connection.licensingComplete = true
        connection.displayLayouts = RDPDisplayLayoutRecord(connectLayout: connectLayout)
        display = RDPDisplayControlSession(
            dynamicChannelID: 2,
            capabilities: RDPDisplayControlCapabilities(maxNumMonitors: 16, maxMonitorAreaFactorA: 8_192, maxMonitorAreaFactorB: 8_192),
            userChannelID: 1_007,
            staticChannelID: 1_004,
            channel: embedded,
            layouts: connection.displayLayouts
        )
    }

    deinit {
        _ = try? embedded.finish()
    }

    /// The server's first or next activation, on a desktop of `layout`'s size.
    func activate(_ layout: RDPMonitorLayout) throws {
        try connection.dispatch(xrdpDemandActive(width: UInt16(layout.desktopWidth), height: UInt16(layout.desktopHeight)))
    }

    func resetGraphics(width: UInt32, height: UInt32, definitions: Data) throws {
        var payload = Data()
        payload.appendLittleEndianUInt32(width)
        payload.appendLittleEndianUInt32(height)
        payload += definitions
        payload += Data(count: 332 - payload.count)
        let compositor = connection.graphicsCompositor ?? RDPGFXSurfaceCompositor()
        connection.graphicsCompositor = compositor
        let message = graphicsMessage(commandID: RDPGFXCommandID.resetGraphics, payload: payload)
        try connection.handleGraphicsMessage(hexData("e0 04") + message, packet: Data())
    }

    /// The frame that a bitmap update makes.
    func picture() throws -> RDPGraphicsFrameSnapshot {
        frames.withLock { $0 = [] }
        // A fast-path Bitmap Update ([MS-RDPBCGR] 2.2.9.1.2.1.2) of one pixel of 32 bits.
        try connection.dispatch(hexData("""
        00 1f 01 1a 00 01 00 01 00 00 00 00 00 00 00 00 00 01 00 01 00 20 00 00 00 04 00 ff ff ff ff
        """))
        return try #require(frames.value.first)
    }

    var server: RDPServerLayout {
        RDPServerLayout(
            monitors: display.serverMonitors,
            monitorLayoutIssues: display.serverMonitorLayoutIssues,
            graphicsResetCount: display.graphicsResetCount
        )
    }
}

private func monitor(_ left: UInt16, _ top: UInt16, _ width: UInt16, _ height: UInt16, isPrimary: Bool = false, index: Int) -> RDPRemoteMonitor {
    RDPRemoteMonitor(
        rect: RDPFrameRect(left: left, top: top, right: left + width, bottom: top + height),
        isPrimary: isPrimary,
        index: index
    )
}

/// What xrdp 0.10.1 at 24 bits per pixel and Windows Server 2025 without RDPGFX do: a Demand Active
/// and right after it a Monitor Layout PDU, at the start and for a Display Control layout.
@Test func framesWithoutRDPGFXCarryTheMonitorsTheServerNamed() throws {
    let left = try layoutWithMonitor(left: -800, top: 0)
    let session = try BitmapSession(connectLayout: left)
    try session.activate(left)
    try session.connection.dispatch(monitorLayoutPDU(left))
    let beside = [monitor(800, 0, 1_280, 800, isPrimary: true, index: 0), monitor(0, 0, 800, 600, index: 1)]
    let frame = try session.picture()
    #expect(frame.monitors == beside)
    // Below the smaller monitor is nothing.
    #expect(frame.monitorLayoutIssues == .uncoveredOutput)
    #expect(frame.graphicsOutputRect == nil)
    #expect(frame.graphicsResetCount == 0)
    #expect(RDPFrameMetadata(frame).monitors == beside)
    #expect(session.server == RDPServerLayout(frame))
    #expect(session.connection.displayLayouts.keyframeRequestLayout() == left)

    // The server lays out what Display Control asks for: until it says so, all stays as it was.
    let above = try layoutWithMonitor(left: 0, top: -600)
    #expect(try session.display.send(above))
    try session.activate(above)
    #expect(session.server == RDPServerLayout(frame))
    #expect(session.display.isLastSentLayoutPending)
    try session.connection.dispatch(monitorLayoutPDU(above))
    #expect(!session.display.isLastSentLayoutPending)
    let stacked = [monitor(0, 600, 1_280, 800, isPrimary: true, index: 0), monitor(0, 0, 800, 600, index: 1)]
    #expect(session.server == RDPServerLayout(monitors: stacked, monitorLayoutIssues: .uncoveredOutput, graphicsResetCount: 0))
    #expect(try RDPServerLayout(session.picture()) == session.server)

    // Activated once more with that desktop, it is still taken for the layout last sent.
    try session.activate(above)
    #expect(session.connection.displayLayouts.primaryMonitorRect == stacked[0].rect)
}

/// A desktop whose monitors no PDU names is not taken for the layout asked for: a server that knows
/// no Client Monitor Data makes one monitor of its size.
@Test func monitorsAreNotGuessedFromTheDesktopsSize() throws {
    let left = try layoutWithMonitor(left: -800, top: 0)
    let session = try BitmapSession(connectLayout: left)
    try session.activate(left)
    #expect(try session.picture().monitors.isEmpty)
    #expect(session.display.serverMonitors.isEmpty)

    // Nor do monitors stay on a desktop laid out anew. Its size still answers the layout.
    try session.connection.dispatch(monitorLayoutPDU(left))
    #expect(try session.picture().monitors.count == 2)
    let above = try layoutWithMonitor(left: 0, top: -600)
    #expect(try session.display.send(above))
    #expect(try session.display.send(.singlePrimary(width: 1_024, height: 768)))
    try session.activate(above)
    // A list of none names none.
    try session.connection.dispatch(monitorLayoutPDU(definitions: Data(count: 4)))
    #expect(session.display.serverMonitors.count == 2)
    let frame = try session.picture()
    #expect(frame.monitors.isEmpty)
    #expect(frame.monitorLayoutIssues.isEmpty)
    #expect(session.display.serverMonitors.isEmpty)
    // The later layout is unanswered, by the next picture too.
    #expect(session.display.isLastSentLayoutPending)
    _ = try session.picture()
    #expect(session.display.isLastSentLayoutPending)
    // One the server passes over is answered with the next.
    #expect(try session.display.send(left))
    try session.activate(left)
    _ = try session.picture()
    #expect(!session.display.isLastSentLayoutPending)
}

/// The PDU answers the layout it lays out and those before it, and the Demand Active and the picture
/// around it answer no other.
@Test func aMonitorLayoutPDUAnswersOneLayout() throws {
    let layouts = try [
        layoutWithMonitor(left: -800, top: 0),
        layoutWithMonitor(left: 0, top: -600),
        layoutWithMonitor(left: -800, top: -600),
    ]
    let session = try BitmapSession(connectLayout: layouts[0])
    try session.activate(layouts[0])
    try session.connection.dispatch(monitorLayoutPDU(layouts[0]))
    _ = try session.picture()
    // Windows Server 2025 passes over the first, whose monitors only touch at a corner.
    for layout in [layouts[2], layouts[1], layouts[0]] {
        #expect(try session.display.send(layout))
    }
    try session.activate(layouts[1])
    try session.connection.dispatch(monitorLayoutPDU(layouts[1]))
    _ = try session.picture()
    #expect(session.display.isLastSentLayoutPending)
    try session.activate(layouts[0])
    try session.connection.dispatch(monitorLayoutPDU(layouts[0]))
    #expect(!session.display.isLastSentLayoutPending)
}

/// A picture can come before the PDU, and a layout go out between the Demand Active and either.
@Test func aDemandActiveAnswersOneLayoutSentBeforeIt() throws {
    let left = try layoutWithMonitor(left: -800, top: 0)
    let above = try layoutWithMonitor(left: 0, top: -600)
    let session = try BitmapSession(connectLayout: left)
    try session.activate(left)
    try session.connection.dispatch(monitorLayoutPDU(left))
    #expect(try session.display.send(above))
    #expect(try session.display.send(.singlePrimary(width: 1_024, height: 768)))
    try session.activate(above)
    #expect(try session.picture().monitors.isEmpty)
    #expect(session.display.isLastSentLayoutPending)
    try session.connection.dispatch(monitorLayoutPDU(above))
    #expect(session.display.isLastSentLayoutPending)
    #expect(try session.picture().monitors.count == 2)

    // The second is answered now, and the third by the Demand Active after that.
    for hasPDU in [true, false] {
        try session.activate(.singlePrimary(width: 1_024, height: 768))
        #expect(try session.display.send(left))
        if hasPDU {
            try session.connection.dispatch(monitorLayoutPDU(.singlePrimary(width: 1_024, height: 768)))
        }
        _ = try session.picture()
        #expect(session.display.isLastSentLayoutPending)
        try session.activate(left)
        _ = try session.picture()
        #expect(!session.display.isLastSentLayoutPending)
    }

    // One sent again meanwhile, as for a keyframe, is the same.
    #expect(try session.display.send(above))
    try session.activate(above)
    #expect(try session.display.send(above))
    try session.connection.dispatch(monitorLayoutPDU(above))
    #expect(!session.display.isLastSentLayoutPending)
}

/// The same monitors are in the same places with the same issues, whichever PDU names them.
@Test(arguments: [
    "one monitor": [(0, 0, 1_279, 799, 1)],
    "exclusive edges": [(0, 0, 1_280, 800, 1)],
    "side by side": [(0, 0, 639, 799, 1), (-640, 0, -1, 799, 0)],
    "past the desktop": [(0, 0, 1_279, 799, 1), (1_280, 0, 1_919, 799, 0)],
    "partly past the desktop": [(0, 0, 639, 799, 1), (640, 0, 1_919, 799, 0)],
    "overlapping without a primary": [(0, 0, 639, 799, 0), (600, 0, 1_279, 799, 0)],
    "two primaries and a gap": [(0, 0, 639, 799, 1), (700, 0, 1_279, 799, 1)],
])
func monitorsAreWhereAResetGraphicsPutsThem(name: String, definitions: [(Int32, Int32, Int32, Int32, UInt32)]) throws {
    var data = Data()
    data.appendLittleEndianUInt32(UInt32(definitions.count))
    for (left, top, right, bottom, flags) in definitions {
        data += RDPMonitorDefinition(left: left, top: top, right: right, bottom: bottom, flags: flags).encoded()
    }
    let layout = RDPMonitorLayout.singlePrimary(width: 1_280, height: 800)
    let session = try BitmapSession(connectLayout: layout)
    try session.activate(layout)
    try session.connection.dispatch(monitorLayoutPDU(definitions: data))
    let frame = try session.picture()
    #expect(RDPServerLayout(frame) == session.server)

    let graphics = try BitmapSession(connectLayout: layout)
    try graphics.activate(layout)
    try graphics.resetGraphics(width: 1_280, height: 800, definitions: data)
    #expect(!frame.monitors.isEmpty)
    #expect(frame.monitors == graphics.display.serverMonitors, "\(name)")
    #expect(frame.monitorLayoutIssues == graphics.display.serverMonitorLayoutIssues, "\(name)")
}

/// With RDPGFX the ResetGraphics has the last word: KRdp 6.8.1 names another desktop than it streams
/// in its Monitor Layout PDU, and only a ResetGraphics answers a layout.
@Test func aResetGraphicsOutranksTheMonitorLayoutPDU() throws {
    let left = try layoutWithMonitor(left: -800, top: 0)
    let session = try BitmapSession(connectLayout: left)
    try session.activate(left)
    try session.connection.dispatch(monitorLayoutPDU(left))
    try session.resetGraphics(width: 1_280, height: 800, definitions: monitorDefinitions(.singlePrimary(width: 1_280, height: 800)))
    let streamed = RDPServerLayout(monitors: [monitor(0, 0, 1_280, 800, isPrimary: true, index: 0)], graphicsResetCount: 1)
    #expect(session.server == streamed)
    #expect(try session.display.send(left))
    try session.activate(left)
    try session.connection.dispatch(monitorLayoutPDU(left))
    #expect(session.server == streamed)
    #expect(session.display.isLastSentLayoutPending)
}
