import Foundation
@testable import RDPKit
import Testing

// Which pictures an app gets of windows the server deletes and creates again on the same surfaces.

private let green: [UInt8] = [0, 0xFF, 0, 0xFF]

/// A RemoteApp session with RDPGFX, and an app that keeps the last picture of every window, listed
/// yet or not, until it is told that the window is gone.
private final class PictureHarness {
    private struct App {
        var log: [String] = []
        var pictures: [UInt64: ShownPicture] = [:]
        var frameIDs: [UInt32?] = []
        /// The window whose creation makes the app cancel the session.
        var cancellingWindowID: UInt32?
        /// Whether the app decodes the next picture but does not show it.
        var refusesNextPicture = false
    }

    private let app: Locked<App>
    private let queue: RDPFrameDecodeQueue
    private let remoteApp: RemoteAppHarness
    private var frameID: UInt32 = 0

    var connection: RDPClientConnection {
        remoteApp.connection
    }

    /// The frame IDs of the snapshots so far.
    var frameIDs: [UInt32?] {
        app.value.frameIDs
    }

    init(captureLimit: Int? = nil) throws {
        let app = Locked(App())
        let cancellation = RDPConnectionCancellation()
        let queue = RDPFrameDecodeQueue(
            shouldCancel: { false },
            onDecoded: { presentation, _, _, _ in
                do {
                    let picture = try ShownPicture(presentation)
                    app.withLock { app in
                        guard !app.refusesNextPicture else {
                            return
                        }
                        guard let id = presentation.frame.windowMapping?.windowID else {
                            app.log.append("desktop")
                            return
                        }
                        app.log.append("picture \(id)")
                        app.pictures[id] = picture
                    }
                } catch {
                    Issue.record(error)
                }
            },
            onDecodeFailed: { _, _ in app.withLock { $0.log.append("failure") } }
        )
        self.app = app
        self.queue = queue
        remoteApp = try RemoteAppHarness(
            configure: { $0.graphicsFrameCaptureLimit = captureLimit },
            onEvent: { event in
                app.withLock { app in
                    switch event {
                    case let .windowCreated(window):
                        app.log.append("created \(window.id)")
                        if window.id == app.cancellingWindowID {
                            cancellation.cancel()
                        }
                    case let .windowDeleted(id):
                        app.log.append("deleted \(id)")
                        app.pictures[UInt64(id)] = nil
                    default:
                        break
                    }
                }
            },
            onGraphicsFrame: { frame in
                app.withLock { $0.frameIDs.append(frame.frameID) }
                try queue.submitAndWait(frame, receivedAt: Date(), shouldContinue: { true }).requirePresented()
                try app.withLock { app in
                    if app.refusesNextPicture {
                        app.refusesNextPicture = false
                        app.log.append("refused")
                        throw RDPGraphicsFrameNotPresented(reason: "refused")
                    }
                }
            },
            cancellation: cancellation
        )
        connection.drdynvcChannelID = 1004
        try connection.openGraphicsPipeline(channelID: 1)
        let capability = RDPGFXCapabilitySet(version: connection.configuration.graphicsCapabilityProfile.capabilitySets[0].version, flags: 0)
        try graphics(graphicsMessage(commandID: RDPGFXCommandID.capsConfirm, payload: capability.encoded))
        try graphics(resetGraphics(width: 64, height: 64))
    }

    deinit {
        queue.cancel()
    }

    func cancel(atWindow id: UInt32) {
        app.withLock { $0.cancellingWindowID = id }
    }

    func refuseNextPicture() {
        app.withLock { $0.refusesNextPicture = true }
    }

    /// RDPGFX PDUs, in no frame of their own.
    func graphics(_ messages: Data...) throws {
        try connection.handleGraphicsMessage(Data([0xE0, 0x04]) + messages.reduce(Data(), +), packet: Data())
    }

    func startFrame() throws {
        frameID += 1
        try graphics(KRdpCapture.startFrame(id: frameID))
    }

    func endFrame() throws {
        try graphics(KRdpCapture.endFrame(id: frameID))
    }

    func frame(_ messages: Data...) throws {
        try startFrame()
        for message in messages {
            try graphics(message)
        }
        try endFrame()
    }

    /// Windowing orders in one Orders update.
    func receiveOrders(_ hexes: String...) throws {
        try remoteApp.receiveOrders(hexes)
    }

    /// New Window orders in one Orders update.
    func list(_ ids: UInt8...) throws {
        try remoteApp.receiveOrders(ids.map { "2e 0b 00 00 00 00 11 0\($0) 00 00 00" })
    }

    func delete(_ id: UInt8) throws {
        try receiveOrders("2e 0b 00 00 00 00 21 0\(id) 00 00 00")
    }

    /// The server leaves the desktop with the windows, as for its logon and lock screens.
    func deleteAll() throws {
        try receiveOrders("2e 07 00 01 00 00 04")
    }

    /// What the app saw since the last call.
    func takeLog() -> [String] {
        app.withLock { app in
            defer { app.log = [] }
            return app.log
        }
    }

    /// The colour or alpha at the top-left of the picture the app has of a window.
    func pixel(ofWindow id: UInt64) -> [UInt8]? {
        app.value.pictures[id]?.pixel(0, 0)
    }
}

private func mapToWindow(surface: UInt16, window: UInt64) -> Data {
    mapToWindow(surface: surface, window: window, width: 64, height: 64)
}

/// As Windows Server 2025 does when a client joins its session: it lists the windows, draws them,
/// changes desktops and lists them again, on the surfaces they had.
@Test func windowsListedAgainShowTheirLastPictures() throws {
    let harness = try PictureHarness()
    let video = try greys(100, 200)
    try harness.list(5, 6, 7)
    try harness.graphics(createSurface(1, width: 64, height: 64), mapToWindow(surface: 1, window: 5))
    try harness.frame(fill(1, green))
    try harness.graphics(createSurface(2, width: 64, height: 64), mapToWindow(surface: 2, window: 6))
    try harness.frame(RDPKitTests.video(2, video[0]))
    #expect(harness.takeLog() == ["created 5", "created 6", "created 7", "picture 5", "picture 6"])

    try harness.deleteAll()
    try harness.list(6, 7, 5)
    #expect(harness.takeLog() == [
        "deleted 5", "deleted 6", "deleted 7",
        "created 6", "created 7", "created 5", "picture 5", "picture 6",
    ])
    #expect(harness.pixel(ofWindow: 5) == green)
    #expect(try #require(harness.pixel(ofWindow: 6)).prefix(3).allSatisfy { abs(Int($0) - 100) <= 4 })
    // They are no frames of the server's.
    #expect(harness.frameIDs == [1, 2, nil, nil])
    #expect(harness.connection.report.rdpGraphicsFrameAcknowledgeCount == 2)

    // Once more, and for one window alone.
    try harness.deleteAll()
    try harness.list(5, 6)
    #expect(harness.takeLog().suffix(4) == ["created 5", "created 6", "picture 5", "picture 6"])
    try harness.delete(6)
    try harness.list(6)
    #expect(harness.takeLog() == ["deleted 6", "created 6", "picture 6"])

    // The video goes on where it was.
    try harness.frame(RDPKitTests.video(2, video[1]))
    #expect(harness.takeLog() == ["picture 6"])
    #expect(try #require(harness.pixel(ofWindow: 6)).prefix(3).allSatisfy { abs(Int($0) - 200) <= 4 })
}

/// Surfaces mapped by one message between frames show together, once it is done, as each time goes
/// over all the surfaces there are. Before a frame that follows in the message they show by
/// themselves.
@Test func surfacesMappedByOneMessageBetweenFramesShowAtOnce() throws {
    let harness = try PictureHarness()
    try harness.list(5, 6, 7)
    try harness.graphics(createSurface(1, width: 64, height: 64), createSurface(2, width: 64, height: 64))
    try harness.frame(fill(1, green), fill(2, green))
    _ = harness.takeLog()

    try harness.graphics(
        mapToWindow(surface: 1, window: 7),
        mapToWindow(surface: 1, window: 5),
        mapToWindow(surface: 2, window: 6)
    )
    #expect(harness.takeLog().sorted() == ["picture 5", "picture 6"])

    try harness.graphics(
        mapToWindow(surface: 1, window: 7),
        KRdpCapture.startFrame(id: 9),
        fill(2, green),
        KRdpCapture.endFrame(id: 9)
    )
    #expect(harness.takeLog() == ["picture 7", "picture 6"])
    #expect(harness.frameIDs.suffix(2) == [nil, 9])
}

/// However a new window's order, mapping and drawing come, the app gets one picture of it.
@Test(arguments: [
    ["list", "map", "draw"],
    ["list", "draw", "map"],
    ["map", "list", "draw"],
    ["map", "draw", "list"],
    ["draw", "list", "map"],
    ["draw", "map", "list"],
])
func aNewWindowShowsOnce(steps: [String]) throws {
    let harness = try PictureHarness()
    try harness.graphics(createSurface(1, width: 64, height: 64))
    for step in steps {
        switch step {
        case "list": try harness.list(5)
        case "map": try harness.graphics(mapToWindow(surface: 1, window: 5))
        default: try harness.frame(fill(1, green))
        }
    }
    #expect(harness.takeLog().sorted() == ["created 5", "picture 5"])

    try harness.deleteAll()
    try harness.list(5)
    #expect(harness.takeLog() == ["deleted 5", "created 5", "picture 5"])
}

/// What the server does to window 5, with surface 0, while it is not listed.
private enum Absence: String, CaseIterable, CustomTestStringConvertible {
    case drawn, videoDrawn, alphaDrawn
    case videoFails, cached, desktopDrawn
    case mappedAsBefore, mappedAtAnotherSize, mappedToAnotherWindow, mappedToTheOutput
    case surfaceDeleted, surfaceReplaced

    var testDescription: String {
        rawValue
    }

    /// The pictures the app gets meanwhile, and when windows 5 and 6 are listed then.
    var pictures: (meanwhile: [String], listed: [String]) {
        switch self {
        case .drawn, .videoDrawn, .alphaDrawn, .mappedAtAnotherSize, .surfaceReplaced: (["picture 5"], [])
        case .videoFails: (["failure"], ["picture 5"])
        case .desktopDrawn: (["desktop"], ["picture 5"])
        case .cached, .mappedAsBefore: ([], ["picture 5"])
        case .mappedToAnotherWindow: (["picture 6"], [])
        case .mappedToTheOutput: (["desktop"], [])
        case .surfaceDeleted: ([], [])
        }
    }
}

/// The app keeps what comes of a window that is not listed, so nothing comes twice.
@Test(arguments: Absence.allCases)
private func aWindowListedAgainShowsWhatTheAppLacks(absence: Absence) throws {
    let harness = try PictureHarness()
    let video = try greys(100, 200)
    try harness.list(5)
    try harness.graphics(createSurface(0, width: 64, height: 64), mapToWindow(surface: 0, window: 5))
    try harness.frame(RDPKitTests.video(0, video[0]))
    try harness.deleteAll()
    #expect(harness.takeLog() == ["created 5", "picture 5", "deleted 5"])

    let corner = RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
    switch absence {
    case .drawn: try harness.frame(fill(0, green, corner))
    case .videoDrawn: try harness.frame(RDPKitTests.video(0, video[1]))
    case .alphaDrawn: try harness.frame(alpha(0, width: 1, height: 1, [0x40]))
    case .videoFails: try harness.frame(RDPKitTests.video(0, Data([0, 0, 0, 1, 0x65, 0xFF])))
    case .cached: try harness.frame(cache(0, slot: 1, corner))
    case .desktopDrawn:
        try harness.connection.handleFastPath(KRdpCapture.fastPathSurfaceBits(left: 0, top: 0, pixel: Data([1, 2, 3, 4])))
    case .mappedAsBefore: try harness.graphics(mapToWindow(surface: 0, window: 5))
    case .mappedAtAnotherSize:
        try harness.graphics(mapToWindow(surface: 0, window: 5, width: 64, height: 64, target: (32, 32)))
    case .mappedToAnotherWindow: try harness.graphics(mapToWindow(surface: 0, window: 6))
    case .mappedToTheOutput: try harness.graphics(mapToOutput(0))
    case .surfaceDeleted: try harness.graphics(deleteSurface(0))
    case .surfaceReplaced:
        try harness.frame(createSurface(1, width: 64, height: 64), fill(1, green), mapToWindow(surface: 1, window: 5), deleteSurface(0))
    }
    #expect(harness.takeLog() == absence.pictures.meanwhile)

    try harness.list(5, 6)
    #expect(harness.takeLog().filter { !$0.hasPrefix("created") } == absence.pictures.listed)
}

@Test func aWindowNeverDrawnShowsOnceItIs() throws {
    let harness = try PictureHarness()
    try harness.list(5)
    try harness.graphics(createSurface(1, width: 64, height: 64), mapToWindow(surface: 1, window: 5))
    try harness.deleteAll()
    try harness.list(5)
    #expect(harness.takeLog() == ["created 5", "deleted 5", "created 5"])
    #expect(harness.frameIDs == [])

    try harness.frame(fill(1, green))
    #expect(harness.takeLog() == ["picture 5"])
}

/// A window's new surface, drawn while the window is gone, shows once the window is listed, though the
/// app refused its first picture; and so does one that the app refused as it was handed over again.
@Test func aRefusedPictureComesAgainWithItsWindow() throws {
    let harness = try PictureHarness()
    try harness.list(5)
    try harness.graphics(createSurface(1, width: 64, height: 64), mapToWindow(surface: 1, window: 5))
    try harness.frame(fill(1, [0, 0, 0xFF, 0xFF]))
    try harness.deleteAll()
    _ = harness.takeLog()

    harness.refuseNextPicture()
    try harness.frame(createSurface(2, width: 64, height: 64), mapToWindow(surface: 2, window: 5), deleteSurface(1), fill(2, green))
    try harness.list(5)
    #expect(harness.takeLog() == ["refused", "created 5", "picture 5"])
    #expect(harness.pixel(ofWindow: 5) == green)

    harness.refuseNextPicture()
    for picture in ["refused", "picture 5"] {
        try harness.deleteAll()
        try harness.list(5)
        #expect(harness.takeLog() == ["deleted 5", "created 5", picture])
    }
}

/// A window listed within an RDPGFX frame shows at its end, once with all the frame draws there.
@Test(arguments: ["nothing", "a fill", "video"])
func aWindowListedAgainWithinAFrameShowsAtItsEnd(drawn: String) throws {
    let harness = try PictureHarness()
    let video = try greys(100, 200)
    try harness.list(5)
    try harness.graphics(createSurface(1, width: 64, height: 64), mapToWindow(surface: 1, window: 5))
    try harness.frame(RDPKitTests.video(1, video[0]))
    _ = harness.takeLog()

    try harness.startFrame()
    if drawn == "a fill" {
        try harness.graphics(fill(1, green))
    } else if drawn == "video" {
        try harness.graphics(RDPKitTests.video(1, video[1]))
    }
    try harness.deleteAll()
    try harness.list(5)
    #expect(harness.takeLog() == ["deleted 5", "created 5"])
    try harness.endFrame()
    #expect(harness.takeLog() == ["picture 5"])
    #expect(harness.frameIDs.allSatisfy { $0 != nil })
    #expect(harness.connection.report.rdpGraphicsFrameAcknowledgeCount == 2)
}

/// A picture handed over again is no frame of the server's: a capture run neither counts nor records
/// it, and waits no longer for the next.
@Test func aPictureHandedOverAgainCountsForNoCapture() throws {
    let harness = try PictureHarness(captureLimit: 2)
    try harness.graphics(createSurface(1, width: 64, height: 64), mapToWindow(surface: 1, window: 5))
    // New and shown at 1x1: a capture run counts frames while there is something to see.
    let shownWindow = "2e 14 00 10 04 00 11 05 00 00 00 05 01 00 00 00 01 00 00 00"
    try harness.receiveOrders(shownWindow)
    try harness.frame(fill(1, green))
    #expect(harness.connection.graphicsFramesCaptured == 1)
    let deadline = try #require(harness.connection.phaseDeadline)

    try harness.deleteAll()
    try harness.receiveOrders(shownWindow)
    #expect(harness.takeLog().suffix(2) == ["created 5", "picture 5"])
    #expect(harness.connection.graphicsFramesCaptured == 1)
    #expect(harness.connection.phaseDeadline == deadline)
    #expect(!harness.connection.sessionEnded)

    try harness.frame(fill(1, green))
    #expect(harness.connection.graphicsFramesCaptured == 2)
    #expect(harness.connection.report.rdpGraphicsFrames?.map(\.frameID) == [1, 2])
}

/// An app that cancels while the windows are listed gets no more pictures.
@Test func cancellingAtAWindowListedAgainLeavesItsPictureOut() throws {
    let harness = try PictureHarness()
    try harness.graphics(createSurface(1, width: 64, height: 64), mapToWindow(surface: 1, window: 5))
    try harness.graphics(createSurface(2, width: 64, height: 64), mapToWindow(surface: 2, window: 6))
    try harness.frame(fill(1, green), fill(2, green))
    try harness.list(5, 6)
    try harness.deleteAll()
    _ = harness.takeLog()
    harness.cancel(atWindow: 6)
    #expect(throws: RDPConnectionError.self) {
        try harness.list(5, 6)
    }
    #expect(harness.takeLog() == ["created 5", "created 6"])
}
