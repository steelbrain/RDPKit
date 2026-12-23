import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
@testable import RDPKit
import Testing

private let railChannelID: UInt16 = 1010

/// A connection with a rail channel, as one is once its channels are joined, and what it sends
/// and tells the app.
final class RemoteAppHarness {
    let embedded = EmbeddedChannel()
    let connection: RDPClientConnection
    let events = Locked<[RDPRemoteAppEvent]>([])
    let sessions = Locked<[RDPRemoteAppSession]>([])

    init(
        configure: (inout RDPConnectionConfiguration) -> Void = { _ in },
        onReady: @escaping @Sendable (RDPRemoteAppSession) -> Void = { _ in },
        onEvent: @escaping @Sendable (RDPRemoteAppEvent) -> Void = { _ in },
        onGraphicsFrame: RDPGraphicsFrameHandler? = nil,
        cancellation: RDPConnectionCancellation? = nil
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
            onGraphicsFrame: onGraphicsFrame,
            onRemoteAppReady: { session in
                sessions.withLock { $0.append(session) }
                onReady(session)
            },
            onRemoteAppEvent: { event in
                events.withLock { $0.append(event) }
                onEvent(event)
            },
            cancellation: cancellation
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

    func discardOutput() throws {
        embedded.embeddedEventLoop.run()
        while try embedded.readOutbound(as: ByteBuffer.self) != nil {}
    }

    func sentOrderTypes() throws -> [UInt16] {
        try sentPDUs().map { $0.littleEndianUInt16(at: 0) }
    }

    /// The time to when the session looks at its RemoteApp part again.
    var wait: TimeAmount? {
        connection.remoteApp?.deadline.map { $0 - .now() }
    }

    func passDeadline() throws {
        if let deadline = connection.remoteApp?.deadline {
            try connection.handleRemoteAppDeadline(now: deadline)
        }
    }

    /// A message of the server's clipboard, sound or drives.
    func receiveChannelData(_ name: String, _ hex: String) throws {
        let packet = mcsSendDataIndication(
            channelID: 1004,
            userData: RDPStaticVirtualChannelPDU(payload: hexData(hex)).encodedUserData()
        )
        try connection.handleStaticChannel(.parse(fromTPKT: packet), name: name, packet: packet)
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
        try receiveOrders(hexes)
    }

    func receiveOrders(_ hexes: [String]) throws {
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
/// Non-Monitored Desktop, as for the logon screen, a locked session or a User Account Control
/// prompt; and the desktop watched again.
private let desktopNotMonitored = "2e 07 00 01 00 00 04"
private let desktopMonitored = "2e 07 00 02 00 00 04"
/// Window 1, new and shown at 64x32; window 2, new and hidden.
private let shownWindow = "2e 14 00 10 04 00 11 01 00 00 00 05 40 00 00 00 20 00 00 00"
private let hiddenWindow = "2e 0c 00 10 00 00 11 02 00 00 00 00"
private let shownWindowDeleted = "2e 0b 00 00 00 00 21 01 00 00 00"
/// Windows of the server's own that Windows Server 2025 sends before any program runs, as the live
/// run decoded them: owner, styles, state, place and size. The first two are shown, at a size of 0x0.
private let windowsServerWindows = [
    "2e 24 00 18 0c 00 11 a2 00 01 00 00 00 00 80 88 00 00 08 05 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00",
    "2e 24 00 18 0c 00 11 2a 00 02 00 00 00 00 80 08 00 00 08 05 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00",
    "2e 24 00 18 0c 00 11 a6 00 01 00 00 00 00 80 80 00 00 08 00 0f 00 00 00 00 00 00 00 f1 04 00 00 04 00 00 00",
]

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
    try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
    _ = harness.takeEvents()
    let result = RDPRemoteAppLaunchResult(program: "||App", code: .fileNotFound, systemError: 2)
    let error = #expect(throws: RDPConnectionError.self) { try harness.receiveLaunchResult(5, systemError: 2) }
    #expect(error?.failure == .remoteAppLaunch(result: result))
    #expect(error?.description
        == "server could not launch the RemoteApp ||App: RAIL_EXEC_E_FILE_NOT_FOUND, Win32 error 2")
    #expect(harness.takeEvents() == [.launchCompleted(result)])
}

@Test func failedLaunchBesideOtherWindowsGoesOn() throws {
    // The windows of a session reconnected to can still be on their way, and Windows Server 2025 can
    // refuse the launch before it says that they are.
    for hasBegun in [true, false] {
        func refused() throws -> RemoteAppHarness {
            let harness = try RemoteAppHarness()
            try harness.receive(handshake)
            if hasBegun {
                try harness.receiveOrders(synchronizationBegan)
            }
            try harness.receiveLaunchResult(3)
            if !hasBegun {
                try harness.receiveOrders(desktopMonitored, synchronizationBegan)
            }
            return harness
        }
        let harness = try refused()
        try harness.receiveOrders(shownWindow)
        try harness.receiveOrders(synchronizationCompleted)
        // Once that window closes, the session is the server's to end.
        try harness.receiveOrders(shownWindowDeleted, synchronizationBegan, synchronizationCompleted)

        let empty = try refused()
        try empty.receiveOrders(hiddenWindow)
        #expect(throws: RDPConnectionError.self) { try empty.receiveOrders(synchronizationCompleted) }
    }
}

@Test func serversOwnWindowsAreNothingToSee() throws {
    let failed = try RemoteAppHarness()
    try failed.receive(handshake)
    try failed.receiveOrders([synchronizationBegan] + windowsServerWindows + [synchronizationCompleted])
    #expect(failed.takeEvents().count == 6)
    #expect(!failed.connection.countsFramesForCapture)
    #expect(throws: RDPConnectionError.self) { try failed.receiveLaunchResult(5) }

    let joinings: [(inout RDPConnectionConfiguration) -> Void] = [
        { $0.autoReconnectCookie = RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 16)) },
        { $0.remoteAppLaunchCondition = .ifNoWindowIsOpen },
    ]
    for configure in joinings {
        let harness = try RemoteAppHarness(configure: configure)
        try harness.receive(handshake)
        try harness.receiveOrders([synchronizationBegan] + windowsServerWindows + [synchronizationCompleted])
        // Nor one that is cloaked, or that its program has not sized yet.
        try harness.receive("15 00 09 00 a6 00 01 00 01")
        try harness.receiveOrders(
            "2e 0c 00 10 00 00 01 a6 00 01 00 05",
            "2e 0c 00 10 00 00 11 05 00 00 00 05",
            "2e 14 00 10 04 00 11 06 00 00 00 05 40 00 00 00 00 00 00 00",
            "2e 14 00 10 04 00 11 07 00 00 00 05 00 00 00 00 20 00 00 00"
        )
        #expect(try harness.sentOrderTypes() == startOrderTypes)
        try harness.passDeadline()
        #expect(try harness.sentOrderTypes() == [0x01])
    }
    // Once it has a size, that window is there.
    let joined = try RemoteAppHarness(configure: joinings[1])
    try joined.receive(handshake)
    try joined.receiveOrders([synchronizationBegan] + windowsServerWindows + ["2e 0c 00 10 00 00 11 05 00 00 00 05"])
    #expect(!joined.connection.countsFramesForCapture)
    try joined.receiveOrders("2e 13 00 00 04 00 01 05 00 00 00 40 00 00 00 20 00 00 00", synchronizationCompleted)
    #expect(joined.connection.countsFramesForCapture)
    #expect(joined.wait == nil)
    #expect(try joined.sentOrderTypes() == startOrderTypes)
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
        try harness.receiveOrders(desktopMonitored)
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

/// An answer that names no program, as one to a request the server could not read may, is the one to
/// the connection's launch, unless the app has launched that itself.
@Test func aRefusalThatNamesNoProgramEndsTheSession() throws {
    let harness = try RemoteAppHarness()
    try harness.receive("05 00 08 00 71 17 00 00")
    try harness.receiveOrders("2e 07 00 0a 00 00 04", "2e 07 00 04 00 00 04")
    let session = try #require(harness.session)
    #expect(try session.launch(RDPRemoteApp(program: "||Other")))
    try harness.receiveLaunchResult(3, program: "||Other")
    guard case .sent = harness.connection.remoteApp?.launch else {
        Issue.record("the refusal of the app's own launch counted as the connection's")
        return
    }
    #expect(throws: RDPConnectionError.self) {
        try harness.receiveLaunchResult(3, program: "")
        for _ in 0 ..< 4 {
            try harness.passDeadline()
        }
    }
}

/// One Orders update can hold tens of thousands of windows' orders: an app that cancels has none of
/// the rest.
@Test func cancellingStopsAnOrdersUpdate() throws {
    let cancellation = RDPConnectionCancellation()
    let harness = try RemoteAppHarness(onEvent: { event in
        if case .windowCreated = event {
            cancellation.cancel()
        }
    }, cancellation: cancellation)
    let orders = (1 ... 3).map { "2e 0b 00 00 00 00 11 0\($0) 00 00 00" }
    #expect(throws: RDPConnectionError.self) { try harness.receiveOrders(orders) }
    let created = harness.takeEvents().filter {
        if case .windowCreated = $0 { true } else { false }
    }
    #expect(created.count == 1)
}

/// A place at the end of what 32 bits hold stays there, counted from the desktop's corner.
@Test func placesAtTheirLimitStayOnTheirSide() {
    let end = RDPRemoteAppPoint(x: .max, y: .min)
    #expect(end + RDPRemoteAppPoint(x: 800, y: -600) == end)
    #expect(end - RDPRemoteAppPoint(x: -800, y: 600) == end)
}

/// The order that the server watches the desktop can come before its refusal, or never: they go by
/// different channels.
@Test func refusedLaunchIsTriedAgainWithoutAnOrderToBringItBack() throws {
    let harness = try RemoteAppHarness(configure: { $0.timeoutSeconds = 5 })
    try harness.receive(handshake)
    _ = try harness.sentPDUs()
    try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
    try harness.receiveLaunchResult(1)
    #expect(try harness.sentPDUs().isEmpty)
    let wait = try #require(harness.wait)
    #expect(wait > .seconds(1) && wait < .seconds(3))
    try harness.passDeadline()
    #expect(try harness.sentOrderTypes() == [0x01])
    try harness.receiveLaunchResult(7)
    try harness.passDeadline()
    #expect(try harness.sentOrderTypes() == [0x01])

    // For 30 seconds at a desktop.
    harness.connection.remoteApp?.refusalStart = .now() - .seconds(31)
    let error = #expect(throws: RDPConnectionError.self) { try harness.receiveLaunchResult(7) }
    #expect(error?.failure == .remoteAppLaunch(result: .init(program: "||App", code: .sessionLocked)))
}

@Test func nothingIsLaunchedWhileTheServerIsAtItsLogonOrSecureDesktop() throws {
    let harness = try RemoteAppHarness()
    try harness.receiveOrders(desktopNotMonitored)
    try harness.receive(handshake)
    #expect(try harness.sentOrderTypes() == startOrderTypes)
    // However long the user takes there.
    #expect(harness.wait == nil)
    try harness.receiveOrders(desktopMonitored)
    #expect(try harness.sentOrderTypes() == [0x01])

    // A refusal from there is no failure, however long ago the first one was.
    harness.connection.remoteApp?.refusalStart = .now() - .seconds(31)
    try harness.receiveOrders(desktopNotMonitored)
    try harness.receiveLaunchResult(1)
    #expect(harness.wait == nil)
    #expect(try harness.sentPDUs().isEmpty)
    try harness.receiveOrders(synchronizationBegan)
    #expect(try harness.sentOrderTypes() == [0x01])
    try harness.receiveLaunchResult(1)
    try harness.passDeadline()
    #expect(try harness.sentOrderTypes() == [0x01])
}

@Test func failedLaunchIsNotJudgedAtADesktopWithoutWindows() throws {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    try harness.receiveOrders(synchronizationBegan, shownWindow, desktopNotMonitored)
    try harness.receiveLaunchResult(3)
    try harness.passDeadline()
    try harness.receiveOrders(synchronizationBegan)
    #expect(harness.wait != nil)
    try harness.receiveOrders(shownWindow, synchronizationCompleted)
    #expect(harness.wait == nil)
}

/// The app asked for another program as the session became ready, or when it heard of the failure.
@Test func refusedProgramDoesNotEndASessionThatRunsAnother() throws {
    let other = RDPRemoteApp(program: "||Other")
    // The other one started before or after the refusal.
    for isOtherFirst in [true, false] {
        let harness = try RemoteAppHarness(onReady: { session in _ = try? session.launch(other) })
        try harness.receive(handshake)
        #expect(try harness.sentOrderTypes() == startOrderTypes + [0x01, 0x01])
        try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
        if isOtherFirst {
            try harness.receiveLaunchResult(0, program: "||Other")
            try harness.receiveLaunchResult(3)
        } else {
            try harness.receiveLaunchResult(3)
            try harness.receiveLaunchResult(0, program: "||Other")
        }
        #expect(harness.wait == nil)
        try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
    }

    // Refused too, there is nothing left, and the error is about the configuration's.
    let harness = try RemoteAppHarness(onReady: { session in _ = try? session.launch(other) })
    try harness.receive(handshake)
    try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
    try harness.receiveLaunchResult(3)
    let error = #expect(throws: RDPConnectionError.self) { try harness.receiveLaunchResult(5, program: "||Other") }
    #expect(error?.failure == .remoteAppLaunch(result: .init(program: "||App", code: .notInAllowlist)))
}

/// A server that took its time to answer the first of two launches has as long for the second.
@Test func lateRefusalWaitsForTheAnswerToTheOtherLaunch() throws {
    let other = RDPRemoteApp(program: "||Other")
    let harness = try RemoteAppHarness(
        configure: { $0.timeoutSeconds = 1 },
        onReady: { session in _ = try? session.launch(other) }
    )
    try harness.receive(handshake)
    try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
    Thread.sleep(forTimeInterval: 1.01)
    try harness.receiveLaunchResult(3)
    #expect(harness.wait != nil)
    try harness.receiveLaunchResult(0, program: "||Other")
    #expect(harness.wait == nil)
}

@Test func refusedProgramEndsASessionWhoseOtherLaunchIsNeverAnswered() throws {
    let harness = try RemoteAppHarness(configure: { $0.timeoutSeconds = 20 })
    try harness.receive(handshake)
    try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
    #expect(try harness.session?.launch(RDPRemoteApp(program: "||Other")) == true)
    try harness.receiveLaunchResult(3)
    // One launched meanwhile has as long as the first.
    Thread.sleep(forTimeInterval: 0.02)
    #expect(try harness.session?.launch(RDPRemoteApp(program: "||Another")) == true)
    try harness.passDeadline()
    #expect(try #require(harness.wait) > .seconds(19))
    let error = #expect(throws: RDPConnectionError.self) { try harness.passDeadline() }
    #expect(error?.failure == .remoteAppLaunch(result: .init(program: "||App", code: .notInAllowlist)))
}

private func reconnectingHarness(configure: (inout RDPConnectionConfiguration) -> Void = { _ in }) throws -> RemoteAppHarness {
    try RemoteAppHarness(configure: { configuration in
        configuration.autoReconnectCookie = RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 16))
        configure(&configuration)
    })
}

@Test func reconnectLaunchesOnlyWhenTheServerHasNoWindow() throws {
    let harness = try reconnectingHarness()
    try harness.receive(handshake)
    let pdus = try harness.sentPDUs()
    #expect(pdus.map { $0.littleEndianUInt16(at: 0) } == startOrderTypes)
    // TS_RAIL_CLIENTSTATUS_AUTORECONNECT
    #expect(pdus[1] == hexData("0b 00 08 00 b6 00 00 00"))
    try harness.receiveOrders(synchronizationBegan, shownWindow, synchronizationCompleted)
    #expect(harness.wait == nil)
    // Nor later, when that window has closed and the server synchronizes again.
    try harness.receiveOrders(shownWindowDeleted, synchronizationBegan, synchronizationCompleted)
    #expect(harness.wait == nil)
    #expect(try harness.sentPDUs().isEmpty)

    let gone = try reconnectingHarness()
    try gone.receive(handshake)
    _ = try gone.sentPDUs()
    try gone.receiveOrders(synchronizationBegan, hiddenWindow, synchronizationCompleted)
    #expect(try gone.sentPDUs().isEmpty)
    #expect(try #require(gone.wait) < .seconds(3))
    try gone.passDeadline()
    #expect(try gone.sentOrderTypes() == [0x01])

    // A server that does not synchronize gets the launch at the deadline.
    let silent = try reconnectingHarness(configure: { $0.timeoutSeconds = 20 })
    try silent.receive(handshake)
    _ = try silent.sentPDUs()
    #expect(try #require(silent.wait) > .seconds(15))
    try silent.passDeadline()
    #expect(try silent.sentOrderTypes() == [0x01])
    #expect(silent.wait == nil)
}

/// As Weston does with the windows of a session joined: hidden at first, and after ARC_COMPLETED.
@Test func reconnectWaitsForWindowsThatFollowTheSynchronization() throws {
    for areWindowsEarly in [true, false] {
        let harness = try reconnectingHarness()
        // Both can come before the handshake.
        try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
        if areWindowsEarly {
            try harness.receiveOrders("2e 0c 00 10 00 00 11 01 00 00 00 00", shownWindow)
            // Closed again already.
            try harness.receiveOrders(shownWindowDeleted)
        }
        try harness.receive(handshake)
        if !areWindowsEarly {
            #expect(try #require(harness.wait) < .seconds(3))
            try harness.receiveOrders("2e 0c 00 10 00 00 11 01 00 00 00 00")
            try harness.receiveOrders(shownWindow)
        }
        // The wait starts again with each, and then is over.
        try harness.passDeadline()
        try harness.passDeadline()
        #expect(try harness.sentOrderTypes() == startOrderTypes)
        #expect(harness.wait == nil)
    }
}

/// A User Account Control prompt or a locked session hides the program's window for a while.
@Test func reconnectAtTheSecureDesktopLaunchesNoSecondInstance() throws {
    let harness = try reconnectingHarness()
    try harness.receive(handshake)
    _ = try harness.sentPDUs()
    try harness.receiveOrders(desktopNotMonitored)
    #expect(harness.wait == nil)
    try harness.receiveLaunchResult(7)
    // The user unlocks: the server watches the desktop again and lists the window.
    try harness.receiveOrders(desktopMonitored)
    #expect(harness.wait != nil)
    try harness.receiveOrders(synchronizationBegan, shownWindow, synchronizationCompleted)
    #expect(harness.wait == nil)
    #expect(try harness.sentPDUs().isEmpty)

    // The window was there before the handshake.
    let early = try reconnectingHarness()
    try early.receiveOrders(synchronizationBegan, shownWindow, synchronizationCompleted)
    try early.receiveOrders(desktopNotMonitored)
    try early.receive(handshake)
    try early.receiveOrders(desktopMonitored)
    try early.receiveOrders(synchronizationBegan, shownWindow, synchronizationCompleted)
    #expect(early.wait == nil)
    #expect(try early.sentOrderTypes() == startOrderTypes)

    // Synchronized without a window, and then at the secure desktop: what was there says nothing
    // about the desktop the server comes back to.
    let empty = try reconnectingHarness()
    try empty.receiveOrders(synchronizationBegan, synchronizationCompleted, desktopNotMonitored)
    try empty.receive(handshake)
    try empty.receiveOrders(desktopMonitored)
    #expect(try #require(empty.wait) > .seconds(5))
    try empty.receiveOrders(synchronizationBegan, synchronizationCompleted)
    #expect(try #require(empty.wait) < .seconds(3))
    // The server starts over, and has not said yet which windows there are.
    try empty.receiveOrders(synchronizationBegan)
    #expect(try #require(empty.wait) > .seconds(5))
}

/// As Windows Server 2025 did in a session without a program: its shell showed a window for a moment
/// before the server left the desktop, and did not have it when the server was back.
@Test func windowGoneWithTheDesktopIsNoneToJoin() throws {
    let harness = try RemoteAppHarness(configure: { $0.remoteAppLaunchCondition = .ifNoWindowIsOpen })
    try harness.receive(handshake)
    try harness.receiveOrders([synchronizationBegan] + windowsServerWindows + [synchronizationCompleted])
    try harness.receiveOrders(
        "2e 14 00 10 04 00 11 74 01 01 00 05 f1 04 00 00 04 00 00 00",
        "2e 0c 00 10 00 00 01 74 01 01 00 00",
        desktopNotMonitored
    )
    #expect(harness.wait == nil)
    try harness.receiveOrders(desktopMonitored)
    try harness.receiveOrders([synchronizationBegan] + windowsServerWindows + [synchronizationCompleted])
    #expect(try harness.sentOrderTypes() == startOrderTypes)
    #expect(try #require(harness.wait) < .seconds(3))
    try harness.passDeadline()
    #expect(try harness.sentOrderTypes() == [0x01])
}

/// One of the shell's own, which Windows Server 2025 shows for a moment before it leaves the desktop.
private let shellWindow = "2e 14 00 10 04 00 11 74 01 01 00 05 f1 04 00 00 04 00 00 00"
private let shellWindowHidden = "2e 0c 00 10 00 00 01 74 01 01 00 00"

@Test func refusedLaunchBesideTheShellsWindowEndsTheSession() throws {
    let list = [synchronizationBegan] + windowsServerWindows + [synchronizationCompleted]
    func refused(_ window: String) throws -> RemoteAppHarness {
        let harness = try RemoteAppHarness()
        try harness.receive(handshake)
        try harness.receiveOrders(list + [window])
        try harness.receiveLaunchResult(5)
        #expect(try #require(harness.wait) < .seconds(3))
        return harness
    }
    let hidden = try refused(shellWindow)
    try hidden.receiveOrders(shellWindowHidden)
    let error = #expect(throws: RDPConnectionError.self) { try hidden.passDeadline() }
    #expect(error?.failure == .remoteAppLaunch(result: .init(program: "||App", code: .fileNotFound)))

    // The server leaves the desktop before it says that the window is gone.
    let left = try refused(shellWindow)
    try left.receiveOrders(desktopNotMonitored)
    #expect(try #require(left.wait) > .seconds(3))
    #expect(throws: RDPConnectionError.self) { try left.receiveOrders(list) }

    // One that stays is the session's own, which the user can close then.
    let joined = try refused(shownWindow)
    try joined.passDeadline()
    #expect(joined.wait == nil)
    try joined.receiveOrders([shownWindowDeleted] + list)
}

/// The wait for the session's windows ends, or a launch is refused, between that window and the server
/// leaving.
@Test func windowAfterTheListSettlesTheLaunchOnlyOnceTheServerStays() throws {
    let list = [synchronizationBegan] + windowsServerWindows + [synchronizationCompleted]
    for (isHidden, isRefused) in [(true, false), (false, false), (true, true)] {
        let harness = try RemoteAppHarness(configure: { $0.remoteAppLaunchCondition = .ifNoWindowIsOpen })
        try harness.receive(handshake)
        try harness.receiveOrders(list)
        if isRefused {
            try harness.passDeadline()
        }
        let deadline = harness.connection.remoteApp?.deadline
        try harness.receiveOrders(shellWindow)
        if isHidden {
            try harness.receiveOrders(shellWindowHidden)
        }
        if let deadline {
            try harness.connection.handleRemoteAppDeadline(now: deadline)
        } else {
            try harness.receiveLaunchResult(7)
        }
        #expect(harness.wait != nil)
        try harness.receiveOrders(desktopNotMonitored)
        #expect(harness.wait == nil)
        try harness.discardOutput()
        try harness.receiveOrders(list)
        try harness.passDeadline()
        #expect(try harness.sentOrderTypes() == [0x01])
    }

    // The server starting its list over settles nothing either, and is a change as well.
    let restarted = try RemoteAppHarness(configure: { $0.remoteAppLaunchCondition = .ifNoWindowIsOpen })
    try restarted.receive(handshake)
    try restarted.receiveOrders(list + [shellWindow])
    let shown = try #require(restarted.connection.remoteApp?.lastShownChange)
    try restarted.receiveOrders(synchronizationBegan)
    #expect(restarted.wait != nil)
    #expect(try #require(restarted.connection.remoteApp?.lastShownChange) > shown)

    // One of the session's own, which the user closes later, and then locks the session.
    let joined = try RemoteAppHarness(configure: { $0.remoteAppLaunchCondition = .ifNoWindowIsOpen })
    try joined.receive(handshake)
    try joined.receiveOrders(list + [shownWindow])
    try joined.passDeadline()
    try joined.passDeadline()
    #expect(joined.wait == nil)
    try joined.receiveOrders([shownWindowDeleted, desktopNotMonitored] + list)
    #expect(joined.wait == nil)
    #expect(try joined.sentOrderTypes() == startOrderTypes)
}

@Test func reconnectRefusedForItsDesktopWaitsForItsWindowsAgain() throws {
    let harness = try reconnectingHarness()
    try harness.receive(handshake)
    try harness.passDeadline()
    #expect(try harness.sentOrderTypes() == startOrderTypes + [0x01])
    try harness.receiveLaunchResult(7)
    #expect(try #require(harness.wait) > .seconds(5))
    try harness.receiveOrders(desktopNotMonitored, desktopMonitored)
    #expect(try harness.sentPDUs().isEmpty)
    try harness.receiveOrders(synchronizationBegan, shownWindow, synchronizationCompleted)
    #expect(harness.wait == nil)
    #expect(try harness.sentPDUs().isEmpty)
}

// MARK: The launch condition

@Test func programIsLaunchedOnlyIntoASessionWithoutWindowsWhenAskedTo() throws {
    let harness = try RemoteAppHarness(configure: { $0.remoteAppLaunchCondition = .ifNoWindowIsOpen })
    try harness.receive(handshake)
    let pdus = try harness.sentPDUs()
    #expect(pdus.map { $0.littleEndianUInt16(at: 0) } == startOrderTypes)
    // The user connects again, which is no TS_RAIL_CLIENTSTATUS_AUTORECONNECT.
    #expect(pdus[1] == hexData("0b 00 08 00 b4 00 00 00"))
    try harness.receiveOrders(synchronizationBegan, shownWindow, synchronizationCompleted)
    #expect(harness.wait == nil)

    let empty = try RemoteAppHarness(configure: { $0.remoteAppLaunchCondition = .ifNoWindowIsOpen })
    try empty.receive(handshake)
    try empty.receiveOrders(synchronizationBegan, synchronizationCompleted)
    try empty.passDeadline()
    #expect(try empty.sentOrderTypes() == startOrderTypes + [0x01])
}

@Test func sessionCanBeJoinedWithoutLaunching() throws {
    for cookie in [nil, RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 16))] {
        let harness = try RemoteAppHarness(configure: { configuration in
            configuration.remoteApp = RDPRemoteApp(program: "")
            configuration.remoteAppLaunchCondition = .never
            configuration.autoReconnectCookie = cookie
        })
        try harness.receive(handshake)
        #expect(harness.wait == nil)
        try harness.receiveOrders(synchronizationBegan, synchronizationCompleted)
        #expect(harness.wait == nil)
        #expect(try harness.sentOrderTypes() == startOrderTypes)
        // The app's own launches are up to it.
        #expect(try harness.session?.launch(RDPRemoteApp(program: "||App")) == true)
        try harness.receiveLaunchResult(3)
        #expect(harness.wait == nil)
        #expect(try harness.sentOrderTypes() == [0x01])
    }
}

// MARK: xrdp and Weston, with what xrdp 0.10.1 and Weston in WSL sent

/// Its orderLength does not count the header.
private let xrdpHandshake = "05 00 04 00 01 00 00 00"
private let westonHandshake = "13 00 0c 00 00 00 00 00 07 00 00 00"

/// Before its handshake, and with xrdp's capability sets, `17 00 08 00 03 00 00 00` and
/// `18 00 0b 00 02 00 00 00 03 0c 00`.
private func xrdpHarness(configure: (inout RDPConnectionConfiguration) -> Void = { _ in }) throws -> RemoteAppHarness {
    let harness = try RemoteAppHarness(configure: configure)
    harness.connection.remoteApp?.serverCapabilities = RDPRemoteAppCapabilities(
        supportLevel: 0x03,
        windowSupportLevel: 2,
        iconCacheSize: .init(caches: 3, entries: 12)
    )
    harness.connection.selectedProtocols = .tls
    harness.connection.awaitRemoteAppHandshake()
    return harness
}

/// The clipboard's Monitor Ready PDU, and the sound's Server Audio Formats and Version PDU with none.
private let clipboardData = "01 00 00 00 00 00 00 00"
private let soundData = "07 00 14 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 06 00 00 00"

@Test func xrdpGetsOneLaunchOnceItsSessionSpeaks() throws {
    for (channel, data) in [("cliprdr", clipboardData), ("rdpsnd", soundData)] {
        let harness = try xrdpHarness()
        // Not before: xrdp drops it while the user signs in.
        try harness.connection.handleRemoteAppDeadline()
        #expect(try harness.sentPDUs().isEmpty)
        try harness.receiveChannelData(channel, data)
        #expect(try harness.sentPDUs() == [
            hexData("01 00 16 00 08 00 0a 00 00 00 00 00") + utf16LittleEndian("||App"),
        ])
        // It got there, however long the handshake takes and whatever comes before it.
        try harness.receiveChannelData("cliprdr", clipboardData)
        try harness.receiveChannelData("rdpsnd", soundData)
        harness.connection.awaitRemoteAppHandshake()
        harness.connection.report.rdpLogonNotification = .plainNotify
        harness.connection.awaitRemoteAppHandshake()
        #expect(try harness.sentPDUs().isEmpty)
        #expect(harness.session == nil)

        try harness.receive(xrdpHandshake)
        #expect(try harness.sentOrderTypes() == startOrderTypes)
        #expect(harness.session != nil)
        #expect(harness.wait == nil)
        // It sends another for each launch after that.
        try harness.receive(xrdpHandshake)
        #expect(try harness.sentOrderTypes() == startOrderTypes)
        #expect(harness.sessions.value.count == 1)
        #expect(harness.warnings.isEmpty)
    }
}

@Test func xrdpThatSendsItsHandshakeFirstGetsTheLaunchAfterIt() throws {
    let harness = try xrdpHarness()
    try harness.receive(xrdpHandshake)
    try harness.receiveChannelData("cliprdr", clipboardData)
    #expect(try harness.sentOrderTypes() == startOrderTypes + [0x01])
}

/// A server that keeps early launches until its handshake would run each.
@Test func launchBeforeTheHandshakeIsTheOnlyOneWhicheverServerItIs() throws {
    let harness = try xrdpHarness()
    try harness.receiveChannelData("cliprdr", clipboardData)
    #expect(try harness.sentOrderTypes() == [0x01])
    try harness.receive("05 00 08 00 b1 1d 00 00")
    #expect(try harness.sentOrderTypes() == startOrderTypes)
}

@Test func onlyAServerLikeXrdpGetsTheLaunchBeforeItsHandshake() throws {
    let others: [(String, (RDPClientConnection) -> Void)] = [
        ("HANDSHAKE_EX", { $0.remoteApp?.serverCapabilities?.supportLevel = 0x9D }),
        ("another support level", { $0.remoteApp?.serverCapabilities?.supportLevel = 0x01 }),
        ("another window level", { $0.remoteApp?.serverCapabilities?.windowSupportLevel = 1 }),
        ("other icon caches", { $0.remoteApp?.serverCapabilities?.iconCacheSize.entries = 32 }),
        ("Network Level Authentication", { $0.selectedProtocols = .credSSP }),
        ("a logon notification", { $0.report.rdpLogonNotification = .plainNotify }),
    ]
    for (name, change) in others {
        let harness = try xrdpHarness()
        change(harness.connection)
        try harness.receiveChannelData("cliprdr", clipboardData)
        try harness.receiveChannelData("rdpsnd", soundData)
        #expect(try harness.sentPDUs().isEmpty, "\(name)")
        try harness.receive(handshake)
        #expect(try harness.sentOrderTypes() == startOrderTypes + [0x01], "\(name)")
    }
    // Drives speak before the user has logged on: a Server Announce Request.
    let harness = try xrdpHarness()
    try harness.receiveChannelData("rdpdr", "72 44 6e 49 01 00 0c 00 03 00 00 00")
    #expect(try harness.sentPDUs().isEmpty)
}

// MARK: Where xrdp counts places from

/// The primary monitor of 1280x800 with one of 800x600 at `left`,`top`.
func layoutWithMonitor(left: Int32, top: Int32) throws -> RDPMonitorLayout {
    try RDPMonitorLayout(monitors: [
        .singlePrimary(width: 1_280, height: 800),
        RDPDisplayControlMonitorLayout(left: left, top: top, width: 800, height: 600),
    ])
}

/// A new window of 480x320, as xrdp sends one: its visible offset is its own, and its one
/// rectangle counts from there.
private func xrdpWindow(_ id: UInt32, x: Int32, y: Int32) -> String {
    var body = Data()
    body.appendLittleEndianUInt32(id)
    body.appendUInt8(5)
    let place = [UInt32(bitPattern: x), UInt32(bitPattern: y)]
    for value in place + [480, 320] + place {
        body.appendLittleEndianUInt32(value)
    }
    body += hexData("01 00 00 00 00 00 e0 01 40 01")
    var order = Data([0x2E])
    order.appendLittleEndianUInt16(UInt16(7 + body.count))
    order.appendLittleEndianUInt32(0x1100_1E10)
    return (order + body).rdpHexString
}

/// A Demand Active with xrdp's RemoteApp capability sets and a desktop of `width` x `height`.
func xrdpDemandActive(width: UInt16, height: UInt16) -> Data {
    var bitmap = hexData("02 00 1c 00 20 00 01 00 01 00 01 00")
    bitmap.appendLittleEndianUInt16(width)
    bitmap.appendLittleEndianUInt16(height)
    bitmap += hexData("00 00 01 00 01 00 00 00 01 00 00 00")
    let sets = bitmap + hexData("17 00 08 00 03 00 00 00 18 00 0b 00 02 00 00 00 03 0c 00")
    var data = Data()
    data.appendLittleEndianUInt16(UInt16(26 + sets.count))
    data += hexData("11 00 ea 03 ea 03 01 00 04 00")
    data.appendLittleEndianUInt16(UInt16(4 + sets.count))
    data += hexData("52 44 50 00 03 00 00 00")
    data += sets
    data.appendLittleEndianUInt32(0)
    return mcsSendDataIndication(channelID: 1_003, userData: data)
}

func monitorDefinitions(_ layout: RDPMonitorLayout) -> Data {
    var data = Data()
    data.appendLittleEndianUInt32(UInt32(layout.monitors.count))
    for monitor in layout.monitors {
        data += RDPMonitorDefinition(monitor).encoded()
    }
    return data
}

func monitorLayoutPDU(_ layout: RDPMonitorLayout) -> Data {
    monitorLayoutPDU(definitions: monitorDefinitions(layout))
}

/// `definitions` starts with their count.
func monitorLayoutPDU(definitions: Data) -> Data {
    mcsSendDataIndication(channelID: 1_003, userData: rdpShareDataPDUData(
        shareID: 0x0001_03EA,
        pduSource: 0,
        pduType2: 0x37,
        payload: definitions
    ))
}

private extension RemoteAppHarness {
    func resetGraphics(_ layout: RDPMonitorLayout, listsMonitors: Bool = true) throws {
        var payload = Data()
        payload.appendLittleEndianUInt32(layout.desktopWidth)
        payload.appendLittleEndianUInt32(layout.desktopHeight)
        payload += listsMonitors ? monitorDefinitions(layout) : Data(count: 4)
        payload += Data(count: 332 - payload.count)
        let message = graphicsMessage(commandID: RDPGFXCommandID.resetGraphics, payload: payload)
        try connection.handleGraphicsMessage(hexData("e0 04") + message, packet: Data())
    }

    /// The widths and heights of the work areas sent since the last call, amid whatever else was.
    func sentWorkAreas() throws -> [[UInt16]] {
        embedded.embeddedEventLoop.run()
        var sizes: [[UInt16]] = []
        while var buffer: ByteBuffer = try embedded.readOutbound() {
            let request = try mcsSendDataRequest(fromTPKT: Data(buffer.readBytes(length: buffer.readableBytes) ?? []))
            let pdu = Data(request.userData.dropFirst(8))
            if request.channelID == railChannelID, pdu.starts(with: hexData("03 00 10 00 2f 00 00 00 00 00 00 00")) {
                sizes.append([pdu.littleEndianUInt16(at: 12), pdu.littleEndianUInt16(at: 14)])
            }
        }
        return sizes
    }
}

/// Activated by xrdp with the desktop of `layout`, which the client asked for at the start.
private func xrdpHarness(layout: RDPMonitorLayout) throws -> RemoteAppHarness {
    let harness = try xrdpHarness(configure: { $0.monitorLayout = layout })
    let connection = harness.connection
    connection.ioChannelID = 1_003
    connection.licensingComplete = true
    connection.displayLayouts = RDPDisplayLayoutRecord(connectLayout: layout)
    try connection.dispatch(xrdpDemandActive(width: UInt16(layout.desktopWidth), height: UInt16(layout.desktopHeight)))
    try harness.discardOutput()
    connection.graphicsCompositor = RDPGFXSurfaceCompositor(
        capabilitySet: connection.configuration.graphicsCapabilityProfile.capabilitySets[0],
        outputWidth: connection.desktopWidth,
        outputHeight: connection.desktopHeight
    )
    return harness
}

@Test func xrdpsPlacesCountFromThePrimaryMonitor() throws {
    // xrdp has the primary monitor at 800,600.
    let harness = try xrdpHarness(layout: layoutWithMonitor(left: -800, top: -600))
    // Left from an earlier connection, a window can come before the handshake that tells it is xrdp.
    try harness.receiveOrders(xrdpWindow(1, x: 1_010, y: 810))
    #expect(harness.takeEvents().places == [.init(x: 1_010, y: 810)])
    try harness.receive(xrdpHandshake)
    #expect(harness.takeEvents().places == [.init(x: 210, y: 210)])
    try harness.receiveOrders(xrdpWindow(2, x: 0, y: 0))
    let created = harness.takeEvents()
    #expect(created.places == [.init(x: -800, y: -600)])
    let window = try #require(created.windows.first)
    #expect(window.visibleRegion == [RDPRemoteAppRect(left: 0, top: 0, right: 480, bottom: 320)])
    // The work area is the primary monitor's, from its corner: xrdp does not read the rectangle.
    #expect(try harness.sentPDUs().contains(hexData("03 00 10 00 2f 00 00 00 00 00 00 00 00 05 20 03")))

    let session = try #require(harness.session)
    // To 100,100 and 580,420 on xrdp's desktop, snapped or not.
    for isSnapped in [false, true] {
        session.moveWindow(window, to: .init(x: -700, y: -500), size: window.size, isSnapped: isSnapped)
        #expect(try harness.sentPDUs() == [hexData("08 00 10 00 02 00 00 00 64 00 64 00 44 02 a4 01")])
    }
    try harness.connection.deliverPendingRemoteAppMoves()
    #expect(harness.takeEvents().places == [.init(x: -700, y: -500)])
    session.showSystemMenu(ofWindow: 2, at: .init(x: -690, y: -480))
    #expect(try harness.sentPDUs() == [hexData("0c 00 0c 00 02 00 00 00 6e 00 78 00")])
}

@Test(arguments: ["ResetGraphics", "Monitor Layout PDU", "Demand Active"])
func xrdpsPlacesFollowItsMonitors(source: String) throws {
    let harness = try xrdpHarness(layout: layoutWithMonitor(left: -800, top: -600))
    let connection = harness.connection
    func layOut(_ layout: RDPMonitorLayout) throws {
        switch source {
        case "ResetGraphics":
            // One monitor need not be listed.
            try harness.resetGraphics(layout, listsMonitors: layout.monitors.count > 1)
        case "Monitor Layout PDU":
            try connection.dispatch(monitorLayoutPDU(layout))
        default:
            // The desktop's size tells which of the layouts asked for it is.
            connection.displayLayouts.noteSent(layout)
            try connection.displayLayouts.noteSent(layoutWithMonitor(left: 1_280, top: 700))
            try connection.dispatch(
                xrdpDemandActive(width: UInt16(layout.desktopWidth), height: UInt16(layout.desktopHeight))
            )
        }
        try harness.discardOutput()
    }
    try harness.receive(xrdpHandshake)
    try harness.receiveOrders(xrdpWindow(1, x: 1_010, y: 810), xrdpWindow(2, x: 0, y: 0))
    let window = try #require(harness.takeEvents().windows.last)
    // A move that the window model gets only after the monitors changed.
    harness.session?.moveWindow(window, to: .init(x: -700, y: -500), size: window.size)
    try harness.discardOutput()

    // The primary monitor goes from 800,600 to 800,0; xrdp leaves the windows where they are.
    try layOut(layoutWithMonitor(left: -800, top: 0))
    #expect(harness.takeEvents().places == [.init(x: 210, y: 810), .init(x: -800, y: 0)])
    try connection.deliverPendingRemoteAppMoves()
    #expect(harness.takeEvents().places == [.init(x: -700, y: 100)])
    harness.session?.moveWindow(window, to: .init(x: 0, y: 0), size: window.size)
    #expect(try harness.sentPDUs() == [hexData("08 00 10 00 02 00 00 00 20 03 00 00 00 05 40 01")])
    try connection.deliverPendingRemoteAppMoves()
    #expect(harness.takeEvents().places == [.init(x: 0, y: 0)])
    if source == "ResetGraphics" {
        // Which has the last word, whatever a later Demand Active's size could mean.
        try connection.dispatch(xrdpDemandActive(width: 2_080, height: 1_400))
        #expect(harness.takeEvents().isEmpty)
        try harness.discardOutput()
    }

    // To one monitor.
    try layOut(.singlePrimary(width: 1_280, height: 800))
    #expect(harness.takeEvents().places == [.init(x: 1_010, y: 810), .init(x: 800, y: 0)])
    try layOut(.singlePrimary(width: 1_440, height: 900))
    #expect(harness.takeEvents().isEmpty)
}

@Test func onlyXrdpsPlacesAreCountedAnew() throws {
    // Windows 7 can offer the same capability sets, with a build of its own.
    let servers: [(String, String, RDPRemoteAppCapabilities)] = [
        ("Windows 7", "05 00 08 00 b1 1d 00 00", .xrdp),
        ("another with build 1", xrdpHandshake, .init(supportLevel: 0x07, windowSupportLevel: 2, iconCacheSize: .init(caches: 3, entries: 12))),
        ("Weston", westonHandshake, .init(supportLevel: 0x9D, windowSupportLevel: 3, iconCacheSize: .init(caches: 3, entries: 12))),
    ]
    for (name, handshake, capabilities) in servers {
        let harness = try xrdpHarness(layout: layoutWithMonitor(left: -800, top: -600))
        harness.connection.remoteApp?.serverCapabilities = capabilities
        try harness.receive(handshake)
        try harness.receiveOrders(xrdpWindow(1, x: -700, y: -500))
        let events = harness.takeEvents()
        #expect(events.places == [.init(x: -700, y: -500)], "\(name)")
        try harness.discardOutput()
        let window = try #require(events.windows.first)
        harness.session?.moveWindow(window, to: .init(x: 0, y: 0), size: window.size)
        #expect(try harness.sentPDUs() == [hexData("08 00 10 00 01 00 00 00 00 00 00 00 e0 01 40 01")], "\(name)")
        try harness.connection.dispatch(monitorLayoutPDU(layoutWithMonitor(left: -800, top: 0)))
        try harness.connection.deliverPendingRemoteAppMoves()
        #expect(harness.takeEvents().places == [.init(x: 0, y: 0)], "\(name)")
    }
}

@Test func workAreaFollowsThePrimaryMonitor() throws {
    let harness = try xrdpHarness(layout: .singlePrimary(width: 1_280, height: 800))
    try harness.receive(westonHandshake)
    #expect(try harness.sentWorkAreas() == [[1_280, 800]])
    // Growing, which needs no more than the one PDU, and again with nothing changed.
    try harness.resetGraphics(.singlePrimary(width: 2_560, height: 1_440))
    #expect(try harness.sentPDUs() == [hexData("03 00 10 00 2f 00 00 00 00 00 00 00 00 0a a0 05")])
    try harness.resetGraphics(.singlePrimary(width: 2_560, height: 1_440))
    #expect(try harness.sentPDUs().isEmpty)
    // Shrinking, to one monitor that the server need not list.
    try harness.resetGraphics(.singlePrimary(width: 1_024, height: 768), listsMonitors: false)
    #expect(try harness.sentWorkAreas() == [[1_024, 768]])
    // Only the primary monitor of several counts, and only its size.
    try harness.resetGraphics(layoutWithMonitor(left: -800, top: 0))
    #expect(try harness.sentWorkAreas() == [[1_280, 800]])
    try harness.resetGraphics(layoutWithMonitor(left: 1_280, top: 100))
    #expect(try harness.sentWorkAreas().isEmpty)

    try harness.resetGraphics(.singlePrimary(width: 1_600, height: 1_000))
    try harness.discardOutput()
    try harness.receive(westonHandshake)
    #expect(try harness.sentWorkAreas() == [[1_600, 1_000]], "to a server that starts over")
}

@Test(arguments: [[1_000, 700], [1_280, 800]] as [[UInt16]])
func workAreaOfTheAppIsLeftToIt(size: [UInt16]) throws {
    let harness = try xrdpHarness(layout: .singlePrimary(width: 1_280, height: 800))
    try harness.receive(westonHandshake)
    // The second is what RDPKit has sent itself.
    let session = try #require(harness.session)
    #expect(session.send(.workArea(RDPFrameRect(left: 0, top: 0, right: size[0], bottom: size[1]))))
    #expect(try harness.sentWorkAreas() == [[1_280, 800], size])
    try harness.resetGraphics(.singlePrimary(width: 2_560, height: 1_440))
    #expect(try harness.sentWorkAreas().isEmpty)
    try harness.receive(westonHandshake)
    #expect(try harness.sentWorkAreas() == [size])
    #expect(session.send(.workArea(RDPFrameRect(left: 0, top: 0, right: 2_560, bottom: 1_400))))
    #expect(try harness.sentWorkAreas() == [[2_560, 1_400]])
}

/// The desktop's size comes with a Demand Active, its monitors right after.
@Test func workAreaWithoutRDPGFXWaitsForTheDesktop() throws {
    let harness = try xrdpHarness(layout: .singlePrimary(width: 1_280, height: 800))
    let connection = harness.connection
    let fontMap = mcsSendDataIndication(channelID: 1_003, userData: rdpShareDataPDUData(
        shareID: 0x0001_03EA,
        pduSource: 0,
        pduType2: 0x28,
        payload: hexData("00 00 00 00 03 00 04 00")
    ))
    try connection.dispatch(fontMap)
    #expect(connection.stage == .graphics)
    try harness.receive(xrdpHandshake)
    #expect(try harness.sentWorkAreas() == [[1_280, 800]])

    func activate(width: UInt16, height: UInt16, _ layout: RDPMonitorLayout?) throws -> [[UInt16]] {
        try connection.dispatch(xrdpDemandActive(width: width, height: height))
        if let layout {
            try connection.dispatch(monitorLayoutPDU(layout))
        }
        #expect(try harness.sentWorkAreas().isEmpty, "before the desktop is active")
        try connection.dispatch(fontMap)
        return try harness.sentWorkAreas()
    }
    let large = try RDPMonitorLayout(monitors: [
        .singlePrimary(width: 2_560, height: 1_440),
        RDPDisplayControlMonitorLayout(left: 2_560, top: 0, width: 800, height: 600),
    ])
    #expect(try activate(width: 3_360, height: 1_440, large) == [[2_560, 1_440]])
    #expect(try activate(width: 3_360, height: 1_440, large).isEmpty)
    #expect(try activate(width: 1_024, height: 768, .singlePrimary(width: 1_024, height: 768)) == [[1_024, 768]])
    // A server that names no monitors has one.
    #expect(try activate(width: 1_600, height: 1_000, nil) == [[1_600, 1_000]])
    // Of an active desktop, the monitors alone.
    try connection.dispatch(monitorLayoutPDU(layoutWithMonitor(left: 1_280, top: 0)))
    #expect(try harness.sentWorkAreas() == [[1_280, 800]])
}

private extension [RDPRemoteAppEvent] {
    /// The windows created or updated.
    var windows: [RDPRemoteAppWindow] {
        compactMap { event in
            switch event {
            case let .windowCreated(window), let .windowUpdated(window): window
            default: nil
            }
        }
    }

    var places: [RDPRemoteAppPoint] {
        windows.map(\.origin)
    }
}

@Test func xrdpIsNotLaunchedOnWhenJoiningASession() throws {
    let configurations: [(inout RDPConnectionConfiguration) -> Void] = [
        { $0.autoReconnectCookie = RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 16)) },
        { $0.remoteAppLaunchCondition = .ifNoWindowIsOpen },
        { $0.remoteAppLaunchCondition = .never },
    ]
    for configure in configurations {
        let harness = try xrdpHarness(configure: configure)
        harness.connection.hasPresentedFrame = true
        try harness.receiveChannelData("cliprdr", clipboardData)
        #expect(try harness.sentPDUs().isEmpty)
        // It never becomes ready, which ends the session.
        #expect(throws: RDPConnectionError.self) { try harness.passDeadline() }
    }
}

/// The user has logged on, which xrdp does not say otherwise.
@Test func xrdpThatNeverAnswersEndsTheSession() throws {
    let harness = try xrdpHarness()
    harness.connection.hasPresentedFrame = true
    try harness.passDeadline()
    #expect(harness.wait == nil)
    try harness.receiveChannelData("cliprdr", clipboardData)
    #expect(try #require(harness.wait) > .seconds(25))
    let error = #expect(throws: RDPConnectionError.self) { try harness.passDeadline() }
    #expect(error?.failure == .timedOut)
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
    let error = #expect(throws: RDPConnectionError.self) { try harness.passDeadline() }
    #expect(error?.failure == .remoteAppLaunch(result: .init(program: "||App", code: .fileNotFound)))
}

private func uint32Hex(_ values: [UInt32]) -> String {
    values.map { value in
        withUnsafeBytes(of: value.littleEndian) { $0.map { String(format: " %02x", $0) }.joined() }
    }.joined()
}

private struct WindowPlace {
    var x: Int32
    var y: Int32
    var width: UInt32
    var height: UInt32

    var hex: String {
        uint32Hex([UInt32(bitPattern: x), UInt32(bitPattern: y), width, height])
    }

    /// An order that has window 1 there.
    var order: String {
        "2e 1b 00 00 0c 00 01 01 00 00 00" + hex
    }

    /// The same with resize margins: left, right, top and bottom.
    func order(margins: [UInt32]) -> String {
        "2e 2b 00 80 0c 00 09 01 00 00 00" + uint32Hex(margins) + hex
    }

    /// Window 1 as new and shown there, with resize margins.
    func listed(margins: [UInt32], showState: UInt8 = 5) -> String {
        "2e 2c 00 90 0c 00 19 01 00 00 00 0\(showState)" + uint32Hex(margins) + hex
    }

    /// What Windows makes of a move there that lacks `frame` pixels left, right and below.
    func less(frame: UInt32) -> WindowPlace {
        WindowPlace(x: x + Int32(frame), y: y, width: width - 2 * frame, height: height - frame)
    }

    /// The Window Move PDU that adds as much.
    func move(frame: Int) -> Data {
        var pdu = hexData("08 00 10 00 01 00 00 00")
        for edge in [Int(x) - frame, Int(y), Int(x) + Int(width) + frame, Int(y) + Int(height) + frame] {
            pdu.appendLittleEndianUInt16(UInt16(bitPattern: Int16(edge)))
        }
        return pdu
    }
}

/// Where window 1 is at first, and where the tests move it.
private let startPlace = WindowPlace(x: 0, y: 0, width: 64, height: 32)
private let askedPlace = WindowPlace(x: 100, y: 50, width: 64, height: 32)

private extension RemoteAppHarness {
    /// Moves window 1, as the app last saw it or in an older copy, and returns the PDU.
    func move(_ copy: RDPRemoteAppWindow? = nil, to place: WindowPlace = askedPlace) throws -> [Data] {
        let window = try #require(copy ?? connection.remoteApp?.model.windows[1])
        session?.moveWindow(window, to: .init(x: place.x, y: place.y), size: .init(width: place.width, height: place.height))
        return try sentPDUs()
    }

    var place: WindowPlace? {
        connection.remoteApp?.model.windows[1].map {
            WindowPlace(x: $0.origin.x, y: $0.origin.y, width: $0.size.width, height: $0.size.height)
        }
    }
}

extension WindowPlace: Equatable {}

/// Has joined a session whose server lists window 1.
private func harness(listing window: String) throws -> RemoteAppHarness {
    let harness = try RemoteAppHarness()
    try harness.receive(handshake)
    try harness.receiveOrders(synchronizationBegan, window, synchronizationCompleted)
    try harness.discardOutput()
    return harness
}

/// As Windows Server 2025 did: with a window it had not told the margins of, 7 pixels, and with a
/// fixed-size dialog, which it told 0 for and took off 2.
@Test(arguments: [(shownWindow, 7), (startPlace.listed(margins: [0, 0, 0, 0]), 2)])
func ownMoveIsSentAgainWithTheFrameItLacked(window: String, frame: Int) throws {
    let harness = try harness(listing: window)
    #expect(try harness.move() == [askedPlace.move(frame: 0)])
    // An order about something else is no answer.
    try harness.receiveOrders("2e 0c 00 10 00 00 01 01 00 00 00 05")
    #expect(try harness.sentPDUs().isEmpty)
    let smaller = askedPlace.less(frame: UInt32(frame))
    try harness.receiveOrders(smaller.order)
    #expect(try harness.sentPDUs() == [askedPlace.move(frame: frame)])
    #expect(harness.takeEvents().places.suffix(2) == [.init(x: smaller.x, y: 50), .init(x: 100, y: 50)])
    #expect(harness.place == askedPlace)

    // Later moves have the frame from the start, and the window keeps its size.
    for index in 1 ... 10 {
        let place = WindowPlace(x: 100 + 10 * Int32(index), y: 50, width: 64, height: 32)
        #expect(try harness.move(to: place) == [place.move(frame: frame)])
        try harness.receiveOrders(place.order)
        #expect(try harness.sentPDUs().isEmpty)
        #expect(harness.place == place)
    }
}

/// Many moves in a row: what comes after the last can still be the answers to those before, and Windows
/// Server 2025 tells wrong margins for a moment, which the next move then has.
@Test func lastOfManyOwnMovesIsSentAgain() throws {
    let last = WindowPlace(x: 140, y: 50, width: 64, height: 32)
    let earlier = [askedPlace, WindowPlace(x: 120, y: 50, width: 64, height: 32), WindowPlace(x: 130, y: 40, width: 64, height: 32)]
    let smaller = last.less(frame: 7)
    let placeAlone = "2e 13 00 00 08 00 01 01 00 00 00" + uint32Hex([UInt32(smaller.x), UInt32(smaller.y)])
    let sizeAlone = "2e 13 00 00 04 00 01 01 00 00 00" + uint32Hex([smaller.width, smaller.height])
    let answers = earlier.map { $0.less(frame: 7).order }
    for orders in [
        answers + [smaller.order],
        answers + [placeAlone],
        answers + [smaller.order(margins: [7, 7, 0, 7])],
        [placeAlone, sizeAlone],
        [sizeAlone, placeAlone],
    ] {
        let harness = try harness(listing: shownWindow)
        for place in earlier + [last] {
            _ = try harness.move(to: place)
        }
        try harness.receiveOrders(orders)
        #expect(try harness.sentPDUs() == [last.move(frame: 7)])
        #expect(harness.place == last)
    }

    for wrong: [UInt32] in [[0, 0, 0, 0], [12, 2, 3, 4], [12, 2, 2, 5]] {
        let harness = try harness(listing: startPlace.listed(margins: [7, 7, 0, 7]))
        #expect(try harness.move() == [askedPlace.move(frame: 7)])
        try harness.receiveOrders(startPlace.order(margins: wrong))
        _ = try harness.move(to: last)
        try harness.receiveOrders(askedPlace.order(margins: [7, 7, 0, 7]))
        #expect(try harness.sentPDUs().isEmpty)
        // Windows takes its 7 pixels off what the margins made of the place.
        try harness.receiveOrders(WindowPlace(
            x: 147 - Int32(wrong[0]),
            y: 50 - Int32(wrong[2]),
            width: 50 + wrong[0] + wrong[1],
            height: 25 + wrong[2] + wrong[3]
        ).order)
        #expect(try harness.sentPDUs() == [last.move(frame: 7)])
        #expect(harness.place == last)
    }
}

/// The answer to an earlier move can be to the last as if that lacked a frame: here one of 10 pixels.
@Test func answerToAnEarlierOwnMoveTeachesNoFrame() throws {
    let steps = [WindowPlace(x: 90, y: 50, width: 84, height: 42), WindowPlace(x: 80, y: 50, width: 104, height: 52)]
    let harness = try harness(listing: askedPlace.listed(margins: [7, 7, 0, 7]))
    for place in steps {
        #expect(try harness.move(to: place) == [place.move(frame: 7)])
    }
    for place in steps {
        try harness.receiveOrders(place.order)
        #expect(try harness.sentPDUs().isEmpty)
    }
    #expect(harness.place == steps[1])
}

/// The user lets go of a window where it was: an order about something else has it where the move asks.
@Test func ownMoveToTheSamePlaceIsAnsweredToo() throws {
    let harness = try harness(listing: startPlace.listed(margins: [0, 0, 0, 0]))
    #expect(try harness.move(to: startPlace) == [startPlace.move(frame: 0)])
    try harness.receiveOrders("2e 0f 00 04 00 00 01 01 00 00 00 02 00 41 00", startPlace.less(frame: 2).order)
    #expect(try harness.sentPDUs() == [startPlace.move(frame: 2)])
}

/// The program can insist on its place.
@Test func ownMoveIsSentAgainOnlyOnce() throws {
    let smaller = askedPlace.less(frame: 7)
    // The margins can come with the answer.
    for answer in [smaller.order, smaller.order(margins: [7, 7, 0, 7])] {
        let harness = try harness(listing: shownWindow)
        _ = try harness.move()
        try harness.receiveOrders(answer)
        #expect(try harness.sentPDUs() == [askedPlace.move(frame: 7)])
        try harness.receiveOrders(smaller.less(frame: 3).order, smaller.order)
        #expect(try harness.sentPDUs().isEmpty)
        #expect(harness.place == smaller)
    }
}

/// It can leave the desktop before it has said what it made of the move, and list the window there.
@Test func answerToAnOwnMoveCanComeInTheNextList() throws {
    let harness = try harness(listing: shownWindow)
    _ = try harness.move()
    try harness.receiveOrders(shownWindowDeleted, desktopNotMonitored)
    let list = [synchronizationBegan, askedPlace.less(frame: 7).listed(margins: [7, 7, 0, 7]), synchronizationCompleted]
    _ = harness.takeEvents()
    try harness.receiveOrders(list)
    #expect(try harness.sentPDUs() == [askedPlace.move(frame: 7)])
    #expect(harness.place == askedPlace)
    // Every copy the app gets has what the next move needs.
    let margins = RDPRemoteAppWindow.ResizeMargins(left: 7, right: 7, bottom: 7)
    #expect(harness.takeEvents().windows.map(\.moveMargins) == [margins, margins])
    // From then on the list is right.
    try harness.receiveOrders([shownWindowDeleted, desktopNotMonitored] + list)
    #expect(try harness.sentPDUs().isEmpty)
    #expect(harness.place == askedPlace.less(frame: 7))
}

/// The app moves the window before it hears that the server has left the desktop.
@Test func ownMoveCanCrossTheServersLeaving() throws {
    let harness = try harness(listing: shownWindow)
    let window = try #require(harness.connection.remoteApp?.model.windows[1])
    try harness.receiveOrders(shownWindowDeleted, desktopNotMonitored)
    #expect(try harness.move(window) == [askedPlace.move(frame: 0)])
    try harness.receiveOrders(
        synchronizationBegan,
        askedPlace.less(frame: 7).listed(margins: [7, 7, 0, 7]),
        synchronizationCompleted
    )
    #expect(try harness.sentPDUs() == [askedPlace.move(frame: 7)])
}

/// Windows Server 2025 can take its time: it listed the window where it had been, and moved it 2
/// seconds later.
@Test func ownMoveIsAnsweredOnlyOnceTheWindowHasMoved() throws {
    let harness = try harness(listing: shownWindow)
    _ = try harness.move(to: WindowPlace(x: 20, y: 20, width: 200, height: 100))
    _ = try harness.move()
    try harness.receiveOrders(
        shownWindowDeleted,
        desktopNotMonitored,
        synchronizationBegan,
        startPlace.listed(margins: [7, 7, 0, 7]),
        synchronizationCompleted
    )
    #expect(try harness.sentPDUs().isEmpty)
    #expect(harness.place == startPlace)
    try harness.receiveOrders(askedPlace.less(frame: 7).order)
    #expect(try harness.sentPDUs() == [askedPlace.move(frame: 7)])
    #expect(harness.place == askedPlace)
}

/// The size the frame leaves can be the one the window had, which Windows Server 2025 then does not
/// send: a window of 468x345 was to be 482x352.
@Test func answerToAnOwnMoveCanLeaveOutTheSize() throws {
    let harness = try harness(listing: shownWindow)
    let larger = WindowPlace(x: 100, y: 50, width: 78, height: 39)
    #expect(try harness.move(to: larger) == [larger.move(frame: 0)])
    try harness.receiveOrders("2e 23 00 80 08 00 09 01 00 00 00" + uint32Hex([7, 7, 0, 7, 107, 50]))
    #expect(try harness.sentPDUs() == [larger.move(frame: 7)])
    #expect(harness.place == larger)
    // After that the size is the one asked for.
    try harness.receiveOrders(larger.order)
    #expect(harness.place == larger)
}

/// A frame learned from an answer stands in for the margins told and is not added to them, and goes
/// when the window gets another frame.
@Test func frameLearnedFromAnAnswerIsNotKeptTooLong() throws {
    func learned() throws -> RemoteAppHarness {
        let harness = try harness(listing: startPlace.listed(margins: [0, 0, 0, 0]))
        _ = try harness.move()
        try harness.receiveOrders(askedPlace.less(frame: 2).order, askedPlace.order)
        try harness.discardOutput()
        return harness
    }
    let margins = "2e 1b 00 80 00 00 09 01 00 00 00" + uint32Hex([7, 7, 0, 7])
    let style = "2e 13 00 08 00 00 01 01 00 00 00" + uint32Hex([0x8000_0000, 0])
    let maximizedAndBack = ["2e 0c 00 10 00 00 01 01 00 00 00 03", "2e 0c 00 10 00 00 01 01 00 00 00 05"]
    for (orders, frame) in [([margins], 7), ([style], 0), (maximizedAndBack, 0), ([], 2)] {
        let harness = try learned()
        try harness.receiveOrders(orders)
        #expect(try harness.move(to: startPlace) == [startPlace.move(frame: frame)])
    }
    // The margins say what the answer did.
    let told = try harness(listing: shownWindow)
    _ = try told.move()
    try told.receiveOrders(askedPlace.less(frame: 7).order, margins, askedPlace.order)
    try told.discardOutput()
    #expect(try told.move(to: startPlace) == [startPlace.move(frame: 7)])

    // Nothing told that this window has no frame any more: it would grow with every move.
    let bare = try learned()
    #expect(try bare.move(to: startPlace) == [startPlace.move(frame: 2)])
    try bare.receiveOrders(WindowPlace(x: -2, y: 0, width: 68, height: 34).order)
    #expect(try bare.sentPDUs() == [startPlace.move(frame: 0)])
    try bare.receiveOrders(startPlace.order)
    #expect(try bare.move() == [askedPlace.move(frame: 0)])
}

@Test func ownMoveIsNotSentAgainForWhatNoFrameExplains() throws {
    let known = startPlace.listed(margins: [7, 7, 0, 7])
    let away = [shownWindowDeleted, desktopNotMonitored, synchronizationBegan]
    let endings: [(window: String, orders: [String])] = [
        (shownWindow, [askedPlace.order]),
        // Windows did nothing with it, and says so when it is back at the desktop.
        (shownWindow, away + [known, synchronizationCompleted]),
        (known, [startPlace.order]),
        // The program moves it after the answer.
        (known, [askedPlace.order, askedPlace.less(frame: 7).order]),
        (shownWindow, [askedPlace.order, askedPlace.less(frame: 7).order]),
        // As Windows Server 2025 maximized a window, with and without its margins told before: the frame
        // is on all four sides, and the order that says it is maximized can come after.
        (shownWindow, [WindowPlace(x: 108, y: 58, width: 48, height: 16).order(margins: [8, 8, 8, 8])]),
        (known, [WindowPlace(x: 101, y: 58, width: 62, height: 23).order(margins: [8, 8, 8, 8])]),
        (shownWindow, away + [askedPlace.less(frame: 7).listed(margins: [7, 7, 0, 7], showState: 3)]),
        (shownWindow, ["2e 0c 00 10 00 00 01 01 00 00 00 02", "2e 0c 00 10 00 00 01 01 00 00 00 05", askedPlace.less(frame: 7).order]),
        // Another window with the ID of this one, which was closed.
        (shownWindow, [shownWindowDeleted, askedPlace.less(frame: 7).listed(margins: [7, 7, 0, 7])]),
    ]
    // Programs with a size of their own: whole characters, a least size, a ratio from the top left, the
    // middle or the right edge, and one that takes no size at all.
    let programs = [
        WindowPlace(x: 100, y: 50, width: 60, height: 25),
        WindowPlace(x: 107, y: 50, width: 46, height: 25),
        WindowPlace(x: 100, y: 50, width: 122, height: 32),
        WindowPlace(x: 100, y: 50, width: 50, height: 32),
        WindowPlace(x: 107, y: 53, width: 50, height: 26),
        WindowPlace(x: 107, y: 53, width: 50, height: 22),
        WindowPlace(x: 107, y: 50, width: 50, height: 32),
        WindowPlace(x: 107, y: 50, width: 57, height: 32),
    ].flatMap { place in
        [shownWindow, known].map { (window: $0, orders: [place.order]) }
    }
    for (index, ending) in (endings + programs).enumerated() {
        let harness = try harness(listing: ending.window)
        _ = try harness.move()
        try harness.receiveOrders(ending.orders)
        #expect(try harness.sentPDUs().isEmpty, "ending \(index)")
        #expect(harness.connection.remoteApp?.model.windows[1]?.moveMargins == nil, "ending \(index)")
    }
}

@Test func ownMoveIsNotSentAgainOnceTheAppHasDoneSomethingElseWithTheWindow() throws {
    let smaller = askedPlace.less(frame: 7)
    let commanded = try harness(listing: shownWindow)
    _ = try commanded.move()
    #expect(commanded.session?.perform(.maximize, onWindow: 1) == true)
    try commanded.discardOutput()
    try commanded.receiveOrders(smaller.order)
    #expect(try commanded.sentPDUs().isEmpty)

    // The answer to the first move comes after the second went out.
    let moved = try harness(listing: shownWindow)
    _ = try moved.move()
    let later = WindowPlace(x: 300, y: 0, width: 64, height: 32)
    _ = try moved.move(to: later)
    try moved.receiveOrders(smaller.order)
    #expect(try moved.sentPDUs().isEmpty)

    // The app acts while the order is being read.
    let session = try #require(moved.session)
    let move = RDPRemoteAppWindowMove(windowID: 1, serverOrigin: .init(x: 100, y: 50), size: .init(width: 64, height: 32))
    _ = try moved.move(to: later)
    session.repeatMove(move)
    #expect(try moved.sentPDUs().isEmpty)
    try moved.connection.deliverPendingRemoteAppMoves()
    session.repeatMove(move)
    #expect(try moved.sentPDUs() == [askedPlace.move(frame: 0)])
}

/// Wider than that, it is the program's doing, unless the server tells a frame as wide.
@Test func ownMoveIsSentAgainForNoFrameOver32Pixels() throws {
    let place = WindowPlace(x: 100, y: 50, width: 400, height: 300)
    for (told, frame, isSentAgain) in [(0, 32, true), (0, 33, false), (33, 33, true)] as [(UInt32, UInt32, Bool)] {
        let harness = try harness(listing: startPlace.listed(margins: [told, told, 0, told]))
        _ = try harness.move(RDPRemoteAppWindow(id: 1), to: place)
        try harness.receiveOrders(place.less(frame: frame).order)
        #expect(try harness.sentPDUs() == (isSentAgain ? [place.move(frame: Int(frame))] : []))
    }
}

/// Windows Server 2025 told the margins and place of a maximized window before it said that it was
/// maximized.
@Test func ownMoveOfAWindowMaximizedSinceIsForgotten() throws {
    let harness = try harness(listing: startPlace.listed(margins: [7, 7, 0, 7]))
    _ = try harness.move()
    try harness.receiveOrders(
        WindowPlace(x: 0, y: 0, width: 1_280, height: 800).order(margins: [8, 8, 8, 8]),
        "2e 0c 00 10 00 00 01 01 00 00 00 03",
        "2e 0c 00 10 00 00 01 01 00 00 00 05",
        askedPlace.less(frame: 7).order(margins: [7, 7, 0, 7])
    )
    #expect(try harness.sentPDUs().isEmpty)
}

/// The app moves the window as it was before the margins came.
@Test func ownMoveOfAnOlderCopyOfTheWindowIsSentAgain() throws {
    let harness = try harness(listing: startPlace.listed(margins: [7, 7, 0, 7]))
    #expect(try harness.move(RDPRemoteAppWindow(id: 1)) == [askedPlace.move(frame: 0)])
    try harness.receiveOrders(askedPlace.less(frame: 7).order)
    #expect(try harness.sentPDUs() == [askedPlace.move(frame: 7)])
}

/// xrdp answers no move.
@Test func ownMovesOfClosedWindowsAreForgotten() throws {
    var model = RDPRemoteAppWindowModel()
    for _ in 0 ..< 5 {
        for id: UInt32 in 1 ... 5 {
            _ = try model.apply(hexData("2e 14 00 10 04 00 11" + uint32Hex([id]) + " 05" + uint32Hex([64, 32])))
            _ = model.moveWindow(.init(windowID: id, serverOrigin: .init(x: 5, y: 5), size: .init(width: 64, height: 32)))
            _ = try model.apply(hexData("2e 0b 00 00 00 00 21" + uint32Hex([id])))
        }
        #expect(model.unansweredMoves.count == 1)
    }
    _ = try model.apply(hexData(synchronizationBegan))
    _ = try model.apply(hexData(synchronizationCompleted))
    #expect(model.unansweredMoves.isEmpty)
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

    // The server's answer is here already: at 0,25, not 0,0, and at the size it was.
    #expect(session.moveWindow(window, to: .init(x: 0, y: 0), size: window.size))
    try harness.receiveOrders("2e 13 00 00 08 00 01 01 00 00 00 00 00 00 00 19 00 00 00")
    var refused = window
    refused.origin = .init(x: 0, y: 0)
    window.origin = .init(x: 0, y: 25)
    window.size = .init(width: 64, height: 32)
    window.visibleRegion = []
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
    let moves = session.takePendingActions().map { action in
        if case let .move(move) = action { Int16(move.serverOrigin.x) } else { Int16.min }
    }
    #expect(moves == sink.leftEdges.value)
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
    running.connection.remoteApp?.deadline = .now() - .milliseconds(1)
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

/// Network Level Authentication verifies the user, but Winlogon can still have a dialog for them,
/// or take its time over a first logon ([MS-RDPBCGR] 2.2.10.1.1.4.1.1).
@Test func userAtTheLogonScreenHasAllTheTimeTheyNeed() throws {
    for protocols: RDPSecurityProtocols in [.tls, .credSSP] {
        let harness = try RemoteAppHarness()
        harness.connection.selectedProtocols = protocols
        harness.connection.hasPresentedFrame = true
        harness.connection.awaitRemoteAppHandshake()
        try harness.passDeadline()
        #expect(harness.wait == nil)
        // They are in: now the server has to start.
        harness.connection.report.rdpLogonNotification = .plainNotify
        harness.connection.awaitRemoteAppHandshake()
        #expect(throws: RDPConnectionError.self) { try harness.passDeadline() }
    }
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
    // As long as the server has to start its side.
    #expect(try #require(capture.connection.phaseDeadline) - .now() > .seconds(25))
    // And as long again once it has.
    capture.connection.phaseDeadline = .now()
    try capture.receive(handshake)
    #expect(try #require(capture.connection.phaseDeadline) - .now() > .seconds(25))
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
    window.size = .init(width: 64, height: 32)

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

/// The handshakes of Windows Server 2025, Weston in WSL and xrdp 0.10.1 (live, 2026-12-22): only the
/// first rounds its windows' corners with black outside, and the build number does not tell.
@Test func theHandshakeSaysWhoRoundsCorners() throws {
    for (handshake, roundsCorners) in [
        ("13 00 0c 00 00 00 00 00 7f 00 00 00", true),
        ("13 00 0c 00 00 00 00 00 07 00 00 00", false),
        ("05 00 04 00 01 00 00 00", false),
    ] {
        let harness = try RemoteAppHarness()
        try harness.receive(handshake)
        #expect(try #require(harness.session).roundsCorners == roundsCorners, "\(handshake)")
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
    // Sound is joined whatever is off, for xrdp's session to speak on.
    configuration.audioPlaybackEnabled = false
    #expect(configuration.staticVirtualChannels.map(\.name) == ["drdynvc", "cliprdr", "rdpsnd", "rail"])
    configuration.clipboardEnabled = false
    #expect(configuration.staticVirtualChannels.map(\.name) == ["drdynvc", "rdpsnd", "rail"])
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
