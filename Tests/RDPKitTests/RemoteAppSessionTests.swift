import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
@testable import RDPKit
import Testing

private let railChannelID: UInt16 = 1010

/// A connection with a rail channel, as one is once its channels are joined, and what it sends
/// and tells the app.
private final class RemoteAppHarness {
    let embedded = EmbeddedChannel()
    let connection: RDPClientConnection
    let events = Locked<[RDPRemoteAppEvent]>([])
    let sessions = Locked<[RDPRemoteAppSession]>([])

    init(
        configure: (inout RDPConnectionConfiguration) -> Void = { _ in },
        onReady: @escaping @Sendable (RDPRemoteAppSession) -> Void = { _ in }
    ) throws {
        try embedded.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
        let reader = RDPTransportReader(onWireReceive: nil, transcript: nil)
        try embedded.pipeline.syncOperations.addHandler(reader)
        var configuration = RDPConnectionConfiguration(
            host: "example.invalid",
            graphicsFrameCaptureLimit: nil,
            remoteApp: RDPRemoteApp(program: "||App")
        )
        configure(&configuration)
        let events = events
        let sessions = sessions
        let callbacks = RDPSessionCallbacks(
            onRemoteAppReady: { session in
                sessions.withLock { $0.append(session) }
                onReady(session)
            },
            onRemoteAppEvent: { event in events.withLock { $0.append(event) } }
        )
        connection = RDPClientConnection(configuration: configuration, callbacks: callbacks)
        connection.transport = RDPTransport(
            channel: embedded,
            reader: NIOLoopBound(reader, eventLoop: embedded.eventLoop),
            timeoutSeconds: 5,
            callbacks: callbacks
        )
        connection.userChannelID = 1007
        connection.staticChannelNames = [railChannelID: "rail"]
        connection.remoteApp?.channelID = railChannelID
        connection.remoteApp?.serverCapabilities = RDPRemoteAppCapabilities(
            supportLevel: 0xFF,
            windowSupportLevel: 2,
            iconCacheSize: .maximum
        )
        connection.stage = .graphics
    }

    deinit {
        _ = try? embedded.finish()
    }

    var session: RDPRemoteAppSession? {
        sessions.value.first
    }

    var warnings: [String] {
        connection.report.warnings.map(\.message)
    }

    /// The rail PDUs sent since the last call, each reassembled from its chunks.
    func sentPDUs() throws -> [Data] {
        embedded.embeddedEventLoop.run()
        var pdus: [Data] = []
        var partial = Data()
        while var buffer: ByteBuffer = try embedded.readOutbound() {
            let request = try mcsSendDataRequest(fromTPKT: Data(buffer.readBytes(length: buffer.readableBytes) ?? []))
            #expect(request.channelID == railChannelID)
            let chunk = try RDPStaticVirtualChannelPDU.parse(
                fromUserData: request.userData,
                maximumChunkByteCount: RDPStaticVirtualChannelPDU.maximumPayloadByteCount
            )
            #expect(chunk.flags & RDPStaticVirtualChannelFlags.showProtocol != 0)
            partial += chunk.payload
            if chunk.flags & RDPStaticVirtualChannelFlags.last != 0 {
                #expect(Int(chunk.totalLength) == partial.count)
                pdus.append(partial)
                partial = Data()
            }
        }
        return pdus
    }

    func sentOrderTypes() throws -> [UInt16] {
        try sentPDUs().map { $0.littleEndianUInt16(at: 0) }
    }

    func receive(_ hex: String) throws {
        try connection.handleRemoteApp(hexData(hex))
    }

    /// The server's answer to launching `program`.
    func receiveLaunchResult(_ code: UInt16, program: String = "||App", systemError: UInt32 = 0) throws {
        let program = utf16LittleEndian(program)
        var body = Data()
        body.appendLittleEndianUInt16(8)
        body.appendLittleEndianUInt16(code)
        body.appendLittleEndianUInt32(systemError)
        body.appendLittleEndianUInt16(0)
        body.appendLittleEndianUInt16(UInt16(program.count))
        try connection.handleRemoteApp(RDPRemoteAppClientPDU.encoded(RDPRemoteAppOrderType.executeResult, body + program))
    }

    /// A fast-path Orders update's data.
    func receiveOrders(_ hexes: String...) throws {
        var data = Data()
        data.appendLittleEndianUInt16(UInt16(hexes.count))
        for hex in hexes {
            data += hexData(hex)
        }
        try connection.handleDrawingOrders(data, isSlowPath: false)
    }

    func takeEvents() -> [RDPRemoteAppEvent] {
        events.withLock { events in
            defer { events = [] }
            return events
        }
    }
}

private let handshake = "05 00 08 00 71 17 00 00"
private let enhancedHandshake = "13 00 0c 00 f4 65 00 00 7f 00 00 00"
private let synchronizationBegan = "2e 07 00 0a 00 00 04"
private let synchronizationCompleted = "2e 07 00 04 00 00 04"
/// Window 1, new and shown; window 2, new and hidden.
private let shownWindow = "2e 0c 00 10 00 00 11 01 00 00 00 05"
private let hiddenWindow = "2e 0c 00 10 00 00 11 02 00 00 00 00"

/// The order types of what the client sends on a handshake, before a launch.
private let startOrderTypes: [UInt16] = [0x05, 0x0B, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03]

// MARK: Starting

@Test func remoteAppHandshakeIsAnsweredAndTheProgramLaunched() throws {
    let harness = try RemoteAppHarness(configure: { configuration in
        configuration.desktopWidth = 1_440
        configuration.desktopHeight = 900
        configuration.remoteAppFeatures = .localMoveSize
    })
    try harness.receive(handshake)
    #expect(try harness.sentPDUs() == [
        hexData("05 00 08 00 ce 0e 00 00"),
        hexData("0b 00 08 00 b5 00 00 00"),
        hexData("03 00 09 00 25 00 00 00 01"),
        hexData("03 00 09 00 0b 10 00 00 00"),
        hexData("03 00 09 00 45 00 00 00 00"),
        hexData("03 00 09 00 21 00 00 00 00"),
        hexData("03 00 12 00 43 00 00 00 7e 00 00 00 02 00 00 00 00 00"),
        hexData("03 00 10 00 2f 00 00 00 00 00 00 00 a0 05 84 03"),
        hexData("01 00 16 00 08 00 0a 00 00 00 00 00 7c 00 7c 00 41 00 70 00 70 00"),
    ])
    let session = try #require(harness.session)
    #expect(!session.isEnhanced)
    #expect(!session.isEnded)
    #expect(harness.connection.report.rdpRemoteAppEnhanced == false)
    #expect(harness.connection.report.rdpRemoteAppServerBuild == 6_001)

    try harness.receiveLaunchResult(0)
    let result = RDPRemoteAppLaunchResult(program: "||App", code: .success)
    #expect(harness.takeEvents() == [.launchCompleted(result)])
    #expect(harness.connection.report.rdpRemoteAppLaunchResults == [result])
    #expect(harness.warnings.isEmpty)
}

@Test func whatTheAppSendsWhenReadyGoesBeforeTheLaunch() throws {
    let harness = try RemoteAppHarness(onReady: { session in
        session.send(.workArea(RDPFrameRect(left: 0, top: 25, right: 1_280, bottom: 700)))
    })
    try harness.receive(enhancedHandshake)
    #expect(harness.session?.isEnhanced == true)
    let pdus = try harness.sentPDUs()
    #expect(pdus.map { $0.littleEndianUInt16(at: 0) } == startOrderTypes + [0x03, 0x01])
    #expect(pdus[pdus.count - 2] == hexData("03 00 10 00 2f 00 00 00 00 00 19 00 00 05 bc 02"))
}

@Test func nothingButTheHandshakeCountsBeforeIt() throws {
    let harness = try RemoteAppHarness()
    try harness.receiveLaunchResult(3)
    try harness.receive("16 00 08 00 01 00 00 00")
    #expect(harness.takeEvents().isEmpty)
    #expect(harness.warnings == Array(repeating: "server sent a PDU before its handshake", count: 2))
    #expect(try harness.sentPDUs().isEmpty)
    // Windowing orders do not go by the channel, and count from the start.
    try harness.receiveOrders(shownWindow)
    #expect(harness.takeEvents().count == 1)
    try harness.receive(handshake)
    #expect(harness.sessions.value.count == 1)
}

/// xrdp sends its handshake anew for every launch (rail_startup in chansrv/rail.c).
@Test func serverStartingOverKeepsTheSessionAndLaunchesNothingAgain() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    let session = try #require(harness.session)
    #expect(session.send(.workArea(RDPFrameRect(left: 0, top: 0, right: 640, bottom: 480))))
    #expect(try harness.sentOrderTypes() == startOrderTypes + [0x01, 0x03])
    try harness.receiveOrders(shownWindow)

    try harness.receive(handshake)
    let pdus = try harness.sentPDUs()
    #expect(pdus.map { $0.littleEndianUInt16(at: 0) } == startOrderTypes)
    // Each parameter as it was last sent.
    #expect(pdus.last == hexData("03 00 10 00 2f 00 00 00 00 00 00 00 80 02 e0 01"))
    #expect(harness.sessions.value.count == 1)
    #expect(harness.connection.remoteApp?.model.windows.count == 1)
}

// MARK: Launching

@Test func failedLaunchWithNoWindowEndsTheSession() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    let result = RDPRemoteAppLaunchResult(program: "||App", code: .fileNotFound, systemError: 2)
    let error = #expect(throws: RDPConnectionError.self) { try harness.receiveLaunchResult(5, systemError: 2) }
    #expect(error?.failure == .remoteAppLaunch(result: result))
    #expect(error?.description
        == "server could not launch the RemoteApp ||App: RAIL_EXEC_E_FILE_NOT_FOUND, Win32 error 2")
    #expect(harness.takeEvents() == [.launchCompleted(result)])
}

@Test func failedLaunchBesideOtherWindowsGoesOn() throws {
    // The windows of a session reconnected to can still be on their way.
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    try harness.receiveOrders(synchronizationBegan)
    try harness.receiveLaunchResult(3)
    try harness.receiveOrders(shownWindow)
    try harness.receiveOrders(synchronizationCompleted)
    // Once that window closes, the session is the server's to end.
    try harness.receiveOrders("2e 0b 00 00 00 00 21 01 00 00 00", synchronizationBegan, synchronizationCompleted)

    let empty = try RemoteAppHarness()
    try empty.receive(handshake)
    try empty.receiveOrders(synchronizationBegan, hiddenWindow)
    try empty.receiveLaunchResult(3)
    #expect(throws: RDPConnectionError.self) { try empty.receiveOrders(synchronizationCompleted) }
}

@Test func failedLaunchOfAnotherProgramIsOnlyAnEvent() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    _ = try harness.sentPDUs()
    let session = try #require(harness.session)
    #expect(try session.launch(RDPRemoteApp(program: "||Other")))
    #expect(try harness.sentOrderTypes() == [0x01])
    #expect(throws: RDPRemoteAppLaunchError.emptyProgram) { try session.launch(RDPRemoteApp(program: "")) }
    try harness.receiveLaunchResult(3, program: "||Other")
    #expect(harness.takeEvents() == [.launchCompleted(.init(program: "||Other", code: .notInAllowlist))])
}

@Test func launchIsTriedAgainOnceTheServerWatchesADesktop() throws {
    for code: UInt16 in [1, 7] {
        let harness = try RemoteAppHarness()
        try harness.receive(handshake)
        _ = try harness.sentPDUs()
        try harness.receiveLaunchResult(code)
        #expect(try harness.sentPDUs().isEmpty)
        try harness.receiveOrders("2e 07 00 02 00 00 04")
        #expect(try harness.sentOrderTypes() == [0x01])
        // Once is enough until the server says no again.
        try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
        #expect(try harness.sentPDUs().isEmpty)
        try harness.receiveLaunchResult(code)
        try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
        #expect(try harness.sentOrderTypes() == [0x01])
        try harness.receiveLaunchResult(0)
        try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
        #expect(try harness.sentPDUs().isEmpty)
    }
}

private func reconnectingHarness() throws -> RemoteAppHarness {
    let harness = try RemoteAppHarness(configure: { configuration in
        configuration.autoReconnectCookie = RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 16))
    })
    try harness.receive(handshake)
    let pdus = try harness.sentPDUs()
    #expect(pdus.map { $0.littleEndianUInt16(at: 0) } == startOrderTypes)
    // TS_RAIL_CLIENTSTATUS_AUTORECONNECT
    #expect(pdus[1] == hexData("0b 00 08 00 b6 00 00 00"))
    return harness
}

@Test func reconnectLaunchesOnlyWhenTheServerHasNoWindow() throws {
    let harness = try reconnectingHarness()
    try harness.receiveOrders(synchronizationBegan, shownWindow, synchronizationCompleted)
    #expect(try harness.sentPDUs().isEmpty)
    #expect(harness.connection.remoteApp?.deadline == nil)
    // Nor later, when that window has closed and the server synchronizes again.
    try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
    #expect(try harness.sentPDUs().isEmpty)

    let gone = try reconnectingHarness()
    try gone.receiveOrders(synchronizationBegan, hiddenWindow, synchronizationCompleted)
    #expect(try gone.sentOrderTypes() == [0x01])

    // The windows can come before the handshake.
    let early = try RemoteAppHarness(configure: { configuration in
        configuration.autoReconnectCookie = RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 16))
    })
    try early.receiveOrders(synchronizationBegan, synchronizationCompleted)
    try early.receive(handshake)
    #expect(try early.sentOrderTypes() == startOrderTypes + [0x01])

    // A server that does not synchronize gets the launch at the deadline.
    let silent = try reconnectingHarness()
    #expect(silent.connection.remoteApp?.deadline != nil)
    try silent.connection.handleRemoteAppDeadline(now: .distantFuture)
    #expect(try silent.sentOrderTypes() == [0x01])
    #expect(silent.connection.remoteApp?.deadline == nil)
}

// MARK: xrdp and Weston, with what xrdp 0.10.1 and Weston in WSL sent

/// Its orderLength does not count the header.
private let xrdpHandshake = "05 00 04 00 01 00 00 00"
private let westonHandshake = "13 00 0c 00 00 00 00 00 07 00 00 00"

/// Before its handshake, and with capability sets like xrdp's or an old Windows's.
private func earlyLaunchHarness() throws -> RemoteAppHarness {
    let harness = try RemoteAppHarness()
    harness.connection.remoteApp?.serverCapabilities?.supportLevel = 0x03
    harness.connection.awaitRemoteAppHandshake()
    return harness
}

@Test func xrdpGetsTheLaunchBeforeItsHandshakeAndOnlyOnce() throws {
    let harness = try earlyLaunchHarness()
    let state = try #require(harness.connection.remoteApp)
    let launchTime = try #require(state.earlyLaunchTime)
    #expect(state.nextDeadline == launchTime)
    // Not at once: another server sends its handshake.
    try harness.connection.handleRemoteAppDeadline(now: launchTime - .milliseconds(1))
    #expect(try harness.sentPDUs().isEmpty)

    let launch = hexData("01 00 16 00 08 00 0a 00 00 00 00 00") + utf16LittleEndian("||App")
    try harness.connection.handleRemoteAppDeadline(now: launchTime)
    #expect(try harness.sentPDUs() == [launch])
    // xrdp dropped it: its session was not there yet.
    let secondTime = try #require(harness.connection.remoteApp?.earlyLaunchTime)
    #expect(secondTime - .now() > .seconds(8))
    try harness.connection.handleRemoteAppDeadline(now: secondTime)
    #expect(try harness.sentPDUs() == [launch])
    #expect(harness.session == nil)

    try harness.receive(xrdpHandshake)
    #expect(try harness.sentOrderTypes() == startOrderTypes)
    #expect(harness.session != nil)
    #expect(harness.connection.remoteApp?.nextDeadline == nil)
    try harness.connection.handleRemoteAppDeadline(now: .distantFuture)
    // It sends another for each launch after that.
    try harness.receive(xrdpHandshake)
    #expect(try harness.sentOrderTypes() == startOrderTypes)
    #expect(harness.sessions.value.count == 1)
    #expect(harness.warnings.isEmpty)
}

@Test func xrdpGetsTheLaunchOnceItsSessionSpeaks() throws {
    let harness = try earlyLaunchHarness()
    /// The clipboard's Monitor Ready PDU.
    func receiveClipboardData() throws {
        let packet = mcsSendDataIndication(
            channelID: 1004,
            userData: RDPStaticVirtualChannelPDU(payload: hexData("01 00 00 00 00 00 00 00")).encodedUserData()
        )
        try harness.connection.handleStaticChannel(.parse(fromTPKT: packet), name: "cliprdr", packet: packet)
    }
    try receiveClipboardData()
    let launchTime = try #require(harness.connection.remoteApp?.earlyLaunchTime)
    #expect(launchTime <= .now())
    try harness.connection.handleRemoteAppDeadline()
    #expect(try harness.sentOrderTypes() == [0x01])
    // That one got there, so there is no other, however long the handshake takes.
    #expect(harness.connection.remoteApp?.earlyLaunchTime == nil)
    try receiveClipboardData()
    #expect(harness.connection.remoteApp?.earlyLaunchTime == nil)
    try harness.receive(xrdpHandshake)
    #expect(try harness.sentOrderTypes() == startOrderTypes)

    // The session came up after a launch: its handshake gets the time to follow.
    let slow = try earlyLaunchHarness()
    try slow.connection.handleRemoteAppDeadline(now: #require(slow.connection.remoteApp?.earlyLaunchTime))
    slow.connection.noteServerSessionRuns()
    let lastTime = try #require(slow.connection.remoteApp?.earlyLaunchTime)
    #expect(lastTime - .now() > .seconds(2) && lastTime - .now() < .seconds(4))
    try slow.connection.handleRemoteAppDeadline(now: lastTime)
    #expect(try slow.sentOrderTypes() == [0x01, 0x01])
    #expect(slow.connection.remoteApp?.earlyLaunchTime == nil)

    // A server that sends its handshake by itself is only waited for.
    let windows = try RemoteAppHarness()
    windows.connection.awaitRemoteAppHandshake()
    windows.connection.noteServerSessionRuns()
    #expect(windows.connection.remoteApp?.earlyLaunchTime == nil)
}

@Test func xrdpThatSendsItsHandshakeFirstGetsTheLaunchAfterIt() throws {
    let harness = try earlyLaunchHarness()
    try harness.receive(xrdpHandshake)
    #expect(try harness.sentOrderTypes() == startOrderTypes + [0x01])
}

@Test func oldWindowsGetsTheLaunchItCountsAfterItsHandshake() throws {
    // Slow to log on, it was sent launches it must ignore ([MS-RDPERP] 3.1.5.2).
    let harness = try earlyLaunchHarness()
    let launchTime = try #require(harness.connection.remoteApp?.earlyLaunchTime)
    try harness.connection.handleRemoteAppDeadline(now: launchTime)
    #expect(try harness.sentOrderTypes() == [0x01])
    try harness.receive("05 00 08 00 b1 1d 00 00")
    #expect(try harness.sentOrderTypes() == startOrderTypes + [0x01])
}

@Test func serverWithHandshakeExGetsNoEarlyLaunch() throws {
    let harness = try RemoteAppHarness()
    harness.connection.remoteApp?.serverCapabilities?.supportLevel = 0x9D
    harness.connection.awaitRemoteAppHandshake()
    #expect(harness.connection.remoteApp?.earlyLaunchTime == nil)
    #expect(throws: RDPConnectionError.self) {
        try harness.connection.handleRemoteAppDeadline(now: .distantFuture)
    }
    #expect(try harness.sentPDUs().isEmpty)
}

@Test func sessionLoopLaunchesEarlyWhileItWaitsForTheServer() throws {
    let harness = try earlyLaunchHarness()
    harness.connection.remoteApp?.earlyLaunchTime = .now()
    try harness.connection.receiveAndDispatch()
    #expect(try harness.sentOrderTypes() == [0x01])
}

@Test func westonIsNotWaitedForAndItsLaunchResultIsUnderstood() throws {
    let harness = try RemoteAppHarness(configure: { $0.remoteApp = RDPRemoteApp(program: "/usr/bin/xterm") })
    harness.connection.remoteApp?.serverCapabilities?.supportLevel = 0x9D
    // The synchronization has begun, and does not end before a window opens.
    try harness.receiveOrders(synchronizationBegan)
    try harness.receive(westonHandshake)
    #expect(try harness.sentOrderTypes() == startOrderTypes + [0x01])
    #expect(harness.session?.isEnhanced == true)
    _ = harness.takeEvents()
    // The program ends with a NUL.
    try harness.receive("""
    80 00 2e 00 00 00 00 00 00 00 00 00 00 00 1e 00
    2f 00 75 00 73 00 72 00 2f 00 62 00 69 00 6e 00 2f 00 78 00 74 00 65 00 72 00 6d 00 00 00
    """)
    #expect(harness.takeEvents() == [.launchCompleted(.init(program: "/usr/bin/xterm", code: .success))])
    guard case .done = harness.connection.remoteApp?.launch else {
        Issue.record("the result is not matched with the launch")
        return
    }
}

@Test func failedLaunchDoesNotWaitForeverForTheSynchronizationToEnd() throws {
    let harness = try RemoteAppHarness()
    try harness.receiveOrders(synchronizationBegan)
    try harness.receive(handshake)
    try harness.receiveLaunchResult(5)
    #expect(harness.connection.remoteApp?.deadline != nil)
    let error = #expect(throws: RDPConnectionError.self) {
        try harness.connection.handleRemoteAppDeadline(now: .distantFuture)
    }
    #expect(error?.failure == .remoteAppLaunch(result: .init(program: "||App", code: .fileNotFound)))
}

@Test func ownMovesReachTheAppFromTheSessionThreadAndBeforeWhatTheServerMakesOfThem() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    try harness.receiveOrders(shownWindow)
    _ = harness.takeEvents()
    var window = try #require(harness.connection.remoteApp?.model.windows[1])
    let session = try #require(harness.session)
    #expect(session.moveWindow(window, to: .init(x: 400, y: 352), size: .init(width: 480, height: 320)))
    #expect(harness.takeEvents().isEmpty)
    try harness.connection.deliverPendingRemoteAppMoves()
    window.origin = .init(x: 400, y: 352)
    window.size = .init(width: 480, height: 320)
    window.visibleRegion = [.init(left: 0, top: 0, right: 480, bottom: 320)]
    #expect(harness.takeEvents() == [.windowUpdated(window)])
    try harness.connection.deliverPendingRemoteAppMoves()
    #expect(harness.takeEvents().isEmpty)

    // The server's answer is here already: at 0,25, not 0,0.
    #expect(session.moveWindow(window, to: .init(x: 0, y: 0), size: window.size))
    try harness.receiveOrders("2e 13 00 00 08 00 01 01 00 00 00 00 00 00 00 19 00 00 00")
    var refused = window
    refused.origin = .init(x: 0, y: 0)
    window.origin = .init(x: 0, y: 25)
    #expect(harness.takeEvents() == [.windowUpdated(refused), .windowUpdated(window)])
}

/// The window model takes the moves over in the order they went out in. Sent and noted one after
/// the other, some were out of place.
@Test func movesFromManyThreadsKeepTheOrderTheyWereSentIn() throws {
    final class Sink: ChannelOutboundHandler, @unchecked Sendable {
        typealias OutboundIn = ByteBuffer
        let leftEdges = Locked<[Int16]>([])

        func write(context _: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
            let packet = Data(unwrapOutboundIn(data).readableBytesView)
            leftEdges.withLock { $0.append(Int16(bitPattern: packet.littleEndianUInt16(at: packet.count - 8))) }
            promise?.succeed()
        }
    }
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    defer { try? group.syncShutdownGracefully() }
    let server = try ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).wait()
    let sink = Sink()
    let channel = try ClientBootstrap(group: group)
        .channelInitializer { $0.pipeline.addHandler(sink) }
        .connect(to: #require(server.localAddress))
        .wait()
    let session = RDPRemoteAppSession(
        flags: [],
        serverSupportsCloaking: false,
        userChannelID: 1007,
        staticChannelID: railChannelID,
        channel: channel,
        chunkSize: RDPStaticVirtualChannelChunkSize(),
        connectionContext: RDPConnectionContext(redirectionDepth: 0, credentialsVerifiedBeforeActivation: true),
        pendingMoveHandler: {}
    )
    let window = RDPRemoteAppWindow(id: 1)
    let threads = DispatchGroup()
    for thread in 0 ..< 8 {
        threads.enter()
        Thread.detachNewThread {
            for index in 0 ..< 4_000 {
                session.moveWindow(window, to: .init(x: Int32(thread * 4_000 + index), y: 0), size: .init(width: 1, height: 1))
            }
            threads.leave()
        }
    }
    threads.wait()
    try channel.eventLoop.submit {}.wait()
    #expect(session.takePendingMoves().map { Int16($0.origin.x) } == sink.leftEdges.value)
    #expect(sink.leftEdges.value.count == 32_000)
    try channel.close().wait()
    try server.close().wait()
}

// MARK: The handshake's deadline

@Test func missingHandshakeEndsTheSession() throws {
    let harness = try RemoteAppHarness(configure: { $0.timeoutSeconds = 5 })
    harness.connection.awaitRemoteAppHandshake()
    let deadline = try #require(harness.connection.remoteApp?.deadline)
    #expect(deadline - .now() > .seconds(25))
    let error = #expect(throws: RDPConnectionError.self) { try harness.connection.handleRemoteAppDeadline(now: .distantFuture) }
    #expect(error?.failure == .timedOut)
    #expect(error?.description == "server did not start RemoteApp: no handshake on the rail channel within 30 seconds")
    // The session loop looks at it whatever else the session waits for.
    let running = try RemoteAppHarness()
    running.connection.remoteApp?.deadline = .now() - .seconds(1)
    #expect(throws: RDPConnectionError.self) { try running.connection.receiveAndDispatch() }

    let slow = try RemoteAppHarness(configure: { $0.timeoutSeconds = 90 })
    slow.connection.awaitRemoteAppHandshake()
    #expect(try #require(slow.connection.remoteApp?.deadline) - .now() > .seconds(80))
    try slow.receive(handshake)
    #expect(slow.connection.remoteApp?.deadline == nil)
    // A logon notification after the handshake starts no wait.
    slow.connection.awaitRemoteAppHandshake()
    #expect(slow.connection.remoteApp?.deadline == nil)
}

@Test func userAtTheLogonScreenHasAllTheTimeTheyNeed() throws {
    // Without Network Level Authentication, and with the server's screen shown.
    let harness = try RemoteAppHarness()
    harness.connection.selectedProtocols = .tls
    harness.connection.hasPresentedFrame = true
    harness.connection.awaitRemoteAppHandshake()
    try harness.connection.handleRemoteAppDeadline(now: .distantFuture)
    #expect(harness.connection.remoteApp?.deadline == nil)
    // They are in: now the server has to start.
    harness.connection.report.rdpLogonNotification = .plainNotify
    harness.connection.awaitRemoteAppHandshake()
    #expect(throws: RDPConnectionError.self) { try harness.connection.handleRemoteAppDeadline(now: .distantFuture) }

    let verified = try RemoteAppHarness()
    verified.connection.selectedProtocols = .credSSP
    verified.connection.hasPresentedFrame = true
    verified.connection.awaitRemoteAppHandshake()
    #expect(throws: RDPConnectionError.self) { try verified.connection.handleRemoteAppDeadline(now: .distantFuture) }
}

@Test func liveRemoteAppSessionHasNoFirstFrameDeadline() throws {
    let harness = try RemoteAppHarness()
    harness.connection.startPhase(awaitingFrame: true)
    #expect(harness.connection.phaseDeadline == nil)
    harness.connection.startPhase()
    #expect(harness.connection.phaseDeadline != nil)
    // A run that captures frames still waits for each.
    let capture = try RemoteAppHarness(configure: { $0.graphicsFrameCaptureLimit = 1 })
    capture.connection.startPhase(awaitingFrame: true)
    #expect(capture.connection.phaseDeadline != nil)
    let desktop = try RemoteAppHarness(configure: { $0.remoteApp = nil })
    desktop.connection.startPhase(awaitingFrame: true)
    #expect(desktop.connection.phaseDeadline != nil)
}

// MARK: Server PDUs and orders

@Test func serverPDUsReachTheApp() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    try harness.receiveOrders(shownWindow)
    _ = harness.takeEvents()
    var window = RDPRemoteAppWindow(id: 1)
    window.showState = .normal

    try harness.receive("0a 00 18 00 01 00 00 00 48 06 b8 04 00 00 00 00 70 00 1b 00 4c 06 bc 04")
    window.sizeLimits = RDPRemoteAppWindow.SizeLimits(
        maximizedOrigin: .init(x: 0, y: 0),
        maximizedSize: .init(width: 1_608, height: 1_208),
        minimumSize: .init(width: 112, height: 27),
        maximumSize: .init(width: 1_612, height: 1_212)
    )
    #expect(harness.takeEvents() == [.windowUpdated(window)])
    try harness.receive("09 00 10 00 01 00 00 00 01 00 09 00 05 00 06 00")
    try harness.receive("09 00 10 00 01 00 00 00 00 00 09 00 64 00 c8 00")
    try harness.receive("09 00 10 00 63 00 00 00 01 00 09 00 05 00 06 00") // no such window
    #expect(harness.takeEvents() == [
        .moveSizeBegan(RDPRemoteAppMoveSize(windowID: 1, kind: .move, position: .init(x: 5, y: 6))),
        .moveSizeEnded(RDPRemoteAppMoveSize(windowID: 1, kind: .move, position: .init(x: 100, y: 200))),
    ])
    try harness.receive("15 00 09 00 01 00 00 00 01")
    window.isCloaked = true
    #expect(harness.takeEvents() == [.windowUpdated(window)])
    try harness.receive("0f 00 0c 00 01 00 00 00 41 00 00 00")
    window.applicationID = "A"
    #expect(harness.takeEvents() == [.windowUpdated(window)])
    try harness.receive("16 00 08 00 01 00 00 00")
    try harness.receive("03 00 09 00 11 00 00 00 00")
    try harness.receive("03 00 09 00 77 00 00 00 01")
    try harness.receive("10 00 10 00 01 00 00 00 01 00 00 00 00 00 00 00") // taskbar tabs
    try harness.receive("14 00 08 00 01 00 00 00")
    #expect(harness.takeEvents() == [
        .displayRequiredChanged(true),
        .screenSaverChanged(isEnabled: false),
        .screenSaverLockChanged(isEnabled: true),
        .windowDeleted(id: 1),
    ])
    #expect(harness.warnings.isEmpty)
}

@Test func malformedAndUnknownPDUsAreWarnings() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    try harness.receive("09 00 10 00 01")
    try harness.receive("99 00 04 00")
    #expect(harness.connection.report.warnings == [
        RDPConnectionWarning(code: "virtual-channel-error", message: "rail: truncated input: needed 12 bytes, had 1"),
        RDPConnectionWarning(code: "remote-app-error", message: "server sent an unknown PDU, orderType 0x99"),
    ])
}

@Test func malformedOrdersCostOnlyThemselves() throws {
    let harness = try RemoteAppHarness()
    // A window whose title is past the end of the order, then a good one.
    try harness.receiveOrders("2e 0d 00 04 00 00 11 07 00 00 00 08 00", shownWindow)
    #expect(harness.takeEvents().count == 1)
    // Then a primary order, which ends the update.
    try harness.receiveOrders(hiddenWindow, "09 00 00 00", "2e 0b 00 00 00 00 21 01 00 00 00")
    #expect(harness.takeEvents().count == 1)
    #expect(harness.connection.remoteApp?.model.windows.count == 2)
    #expect(harness.warnings == [
        "window order: truncated input: needed 8 bytes, had 0",
        "dropped the rest of an Orders update: invalid RDP drawing order",
    ])
    // An update too short for its count.
    try harness.connection.handleDrawingOrders(Data([1]), isSlowPath: false)
    #expect(harness.warnings.count == 3)
    // A notification icon whose picture is not cached, but for the picture.
    try harness.receiveOrders("2e 12 00 00 00 00 92 01 00 00 00 02 00 00 00 03 00 01")
    #expect(harness.warnings.last
        == "notification icon without its picture: a RemoteApp window order names an icon that is not in the cache")
    #expect(harness.takeEvents().count == 1)
}

@Test func ordersAreIgnoredWithoutRemoteApp() throws {
    let harness = try RemoteAppHarness(configure: { $0.remoteApp = nil })
    try harness.receiveOrders("09 00 00 00", shownWindow)
    try harness.receive(handshake)
    #expect(harness.takeEvents().isEmpty)
    #expect(harness.warnings.isEmpty)
    #expect(try harness.sentPDUs().isEmpty)
}

@Test func windowsAreDeletedWhenTheRunGoesOnElsewhere() throws {
    let harness = try RemoteAppHarness()
    try harness.receiveOrders(shownWindow, hiddenWindow)
    _ = harness.takeEvents()
    harness.connection.deleteRemoteAppWindows()
    #expect(harness.takeEvents() == [.windowDeleted(id: 1), .windowDeleted(id: 2)])
}

// MARK: The session

@Test func sessionSendsWhatTheServerSupports() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(enhancedHandshake)
    _ = try harness.sentPDUs()
    let session = try #require(harness.session)
    var window = RDPRemoteAppWindow(id: 0x0002_0020)
    window.resizeMargins = .init(left: 7, top: 0, right: 7, bottom: 7)

    #expect(session.setActive(false, window: 1))
    #expect(session.perform(.close, onWindow: 1))
    #expect(session.showSystemMenu(ofWindow: 1, at: .init(x: 100_000, y: -1)))
    #expect(session.moveWindow(window, to: .init(x: 100, y: 200), size: .init(width: 300, height: 400)))
    #expect(session.moveWindow(window, to: .init(x: 0, y: 0), size: .init(width: .max, height: 1), isSnapped: true))
    #expect(session.send(.leftButtonUp, to: .init(windowID: 1, iconID: 2)))
    #expect(session.requestApplicationID(ofWindow: 1))
    #expect(session.setCloaked(true, window: 1))
    #expect(session.send(.appsUseLightTheme(false)))
    #expect(session.sendTextScale(percent: 1_000))
    #expect(session.sendCaretBlink(milliseconds: nil))
    #expect(!session.send(.highContrast(isOn: true, colorScheme: String(repeating: "x", count: 300))))
    #expect(try harness.sentPDUs() == [
        hexData("02 00 09 00 01 00 00 00 00"),
        hexData("04 00 0a 00 01 00 00 00 60 f0"),
        hexData("0c 00 0c 00 01 00 00 00 ff 7f ff ff"),
        hexData("08 00 10 00 20 00 02 00 5d 00 c8 00 97 01 5f 02"),
        hexData("17 00 10 00 20 00 02 00 f9 ff 00 00 ff 7f 08 00"),
        hexData("06 00 10 00 01 00 00 00 02 00 00 00 02 02 00 00"),
        hexData("0e 00 08 00 01 00 00 00"),
        hexData("15 00 09 00 01 00 00 00 01"),
        hexData("03 00 0c 00 11 f0 00 00 00 00 00 00"),
        hexData("19 00 08 00 e1 00 00 00"),
        hexData("1a 00 08 00 ff ff ff ff"),
    ])
}

/// Each HandshakeEx flag ([MS-RDPERP] 2.2.2.2.3) allows its own PDUs alone.
@Test func handshakeFlagsAllowEachTheirOwn() throws {
    let allowed: [(flag: String, sent: [String])] = [
        ("02", ["caretWidth"]),
        ("08", ["textScale"]),
        ("10", ["caretBlink"]),
        ("20", ["animations"]),
        ("40", ["lightTheme"]),
    ]
    for (flag, sent) in allowed {
        let harness = try RemoteAppHarness()
        try harness.receive("13 00 0c 00 f4 65 00 00 \(flag) 00 00 00")
        let session = try #require(harness.session)
        let results = [
            ("caretWidth", session.send(.caretWidth(2))),
            ("textScale", session.sendTextScale(percent: 150)),
            ("caretBlink", session.sendCaretBlink(milliseconds: 500)),
            ("animations", session.send(.showsAnimations(true))),
            ("lightTheme", session.send(.appsUseLightTheme(true))),
        ]
        #expect(results.filter(\.1).map(\.0) == sent, "0x\(flag)")
    }
}

@Test func sessionSendsNothingAnOlderServerDoesNotKnow() throws {
    let harness = try RemoteAppHarness()
    harness.connection.remoteApp?.serverCapabilities?.supportLevel = 0x03
    try harness.receive(handshake)
    _ = try harness.sentPDUs()
    let session = try #require(harness.session)
    #expect(!session.setCloaked(true, window: 1))
    #expect(!session.sendTextScale(percent: 150))
    #expect(!session.sendCaretBlink(milliseconds: 500))
    #expect(!session.send(.caretWidth(2)))
    #expect(!session.send(.showsAnimations(true)))
    #expect(!session.send(.systemUsesLightTheme(true)))
    #expect(try harness.sentPDUs().isEmpty)
    // A snapped window just moves.
    #expect(session.moveWindow(
        RDPRemoteAppWindow(id: 1),
        to: .init(x: 0, y: 0),
        size: .init(width: 1, height: 1),
        isSnapped: true
    ))
    #expect(try harness.sentOrderTypes() == [0x08])
}

@Test func longLaunchGoesOutInChunks() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    _ = try harness.sentPDUs()
    let app = RDPRemoteApp(program: "||App", arguments: String(repeating: "a", count: 8_000))
    #expect(try harness.session?.launch(app) == true)
    let pdus = try harness.sentPDUs()
    #expect(pdus.map(\.count) == [4 + 8 + 10 + 16_000])
}

@Test func sessionEndsWithItsConnection() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    _ = try harness.sentPDUs()
    let session = try #require(harness.session)
    try harness.embedded.close().wait()
    #expect(session.isEnded)
    #expect(try !session.launch(RDPRemoteApp(program: "||App")))
    #expect(!session.setActive(true, window: 1))
    #expect(!session.send(.keyboardSelect, to: .init(windowID: 1, iconID: 2)))
}

// MARK: The connection sequence

@Test func capabilitySetsAnswerTheServers() {
    let windows = RDPRemoteAppCapabilities(
        supportLevel: 0xFF,
        windowSupportLevel: 2,
        iconCacheSize: .init(caches: 3, entries: 12)
    )
    #expect(windows.clientAnswer == RDPRemoteAppCapabilities(
        supportLevel: 0xC5,
        windowSupportLevel: 2,
        iconCacheSize: .init(caches: 3, entries: 12)
    ))
    // Never more icons than the server offers, nor a window level it does not know.
    var old = windows
    old.windowSupportLevel = 1
    old.iconCacheSize = .init(caches: 1, entries: 600)
    #expect(old.clientAnswer?.windowSupportLevel == 1)
    #expect(old.clientAnswer?.iconCacheSize == .init(caches: 1, entries: 12))
    // Weston's window level is 3, one above what [MS-RDPERP] 2.2.1.1.2 has.
    var weston = windows
    weston.supportLevel = 0x9D
    weston.windowSupportLevel = 3
    #expect(weston.clientAnswer == windows.clientAnswer)
    var none = windows
    none.supportLevel = 0xFE
    #expect(none.clientAnswer == nil)
    none = windows
    none.windowSupportLevel = 0
    #expect(none.clientAnswer == nil)
}

@Test func confirmActiveHasTheCapabilitySetsOnlyForRemoteApp() throws {
    let desktop = RDPClientConfirmActivePDU(shareID: 0x0001_03EE)
    var remoteApp = desktop
    remoteApp.remoteApp = RDPRemoteAppCapabilities(
        supportLevel: 0xC5,
        windowSupportLevel: 2,
        iconCacheSize: .init(caches: 3, entries: 12)
    )
    #expect(!desktop.capabilitySets.contains { [0x17, 0x18].contains($0.type) })
    #expect(remoteApp.capabilitySets.dropLast(2).elementsEqual(desktop.capabilitySets))
    #expect(remoteApp.capabilitySets.suffix(2).map(\.name) == ["remote-programs", "window-list"])
    let sets = hexData("17 00 08 00 c5 00 00 00 18 00 0b 00 02 00 00 00 03 0c 00")
    let encoded = remoteApp.encodedPDUData(userChannelID: 1007)
    #expect(encoded.suffix(sets.count) == sets)
    // The rest is the desktop's, but for the lengths and the count that cover the new sets.
    let plain = desktop.encodedPDUData(userChannelID: 1007)
    let changed = plain.indices.filter { plain[$0] != encoded[$0] }
    let capabilityCountOffset = 16 + desktop.sourceDescriptor.count
    #expect(changed.allSatisfy { $0 < 2 || (14 ..< 16).contains($0) || $0 == capabilityCountOffset })
}

@Test func clientInfoAsksForRemoteApp() throws {
    let desktop = try RDPClientInfoPDU(credentials: nil).encodedPDUData()
    let remoteApp = try RDPClientInfoPDU(credentials: nil, requestsRemoteApp: true).encodedPDUData()
    // INFO_RAIL and INFO_HIDEF_RAIL_SUPPORTED, in the flags after the security header and CodePage.
    #expect(remoteApp.littleEndianUInt32(at: 8) == desktop.littleEndianUInt32(at: 8) | 0x0200_8000)
    #expect(desktop.littleEndianUInt32(at: 8) & 0x0200_8000 == 0)
    #expect(desktop.prefix(8) == remoteApp.prefix(8) && desktop.dropFirst(12) == remoteApp.dropFirst(12))
}

@Test func railChannelIsOnlyAskedForWithRemoteApp() {
    var configuration = RDPConnectionConfiguration(host: "example.invalid", audioPlaybackEnabled: true)
    let desktop = configuration.staticVirtualChannels
    #expect(desktop.map(\.name) == ["drdynvc", "cliprdr", "rdpdr", "rdpsnd"])
    configuration.remoteApp = RDPRemoteApp(program: "||App")
    #expect(configuration.staticVirtualChannels.dropLast().elementsEqual(desktop))
    #expect(configuration.staticVirtualChannels.last == RDPStaticVirtualChannel(name: "rail", options: 0xC0A0_0000))
}

@Test func remoteAppThatCannotBeSentIsNotConnectedFor() {
    let configuration = RDPConnectionConfiguration(
        host: "example.invalid",
        remoteApp: RDPRemoteApp(program: "||App", arguments: String(repeating: "a", count: 8_001))
    )
    let report = RDPSessionClient().run(configuration: configuration)
    #expect(report.failure == .invalidConfiguration)
    #expect(report.error == "the RemoteApp arguments is 16002 UTF-16 bytes; maximum is 16000")
    #expect(report.connectAttempt == nil)
}
