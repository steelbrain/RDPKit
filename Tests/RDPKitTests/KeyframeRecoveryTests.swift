import Foundation
import NIOCore
@testable import RDPKit
import Testing

@Test func keyframeRequestsArePacedAndStopUntilVideoDecodesAgain() {
    var requests = RDPKeyframeRequests()
    let start = Date()
    func fails(atIntervals intervals: [Double]) -> [Bool] {
        intervals.map { requests.videoFailed(surfaceID: 1, at: start.addingTimeInterval($0 * RDPKeyframeRequests.minimumInterval)) }
    }

    #expect(fails(atIntervals: [0, 0.5, 1, 2, 3]) == [true, false, true, true, false])
    // Other codecs drew over the surface, whose video still decodes nothing.
    requests.stopWaiting(surfaceID: 1)
    #expect(!requests.isWaiting)
    #expect(fails(atIntervals: [4]) == [false])
    #expect(requests.isWaiting)
    requests.videoShown(surfaceID: 1)
    #expect(!requests.isWaiting)
    #expect(fails(atIntervals: [5]) == [true])
}

/// A monitor whose video failed once and that the server then leaves alone takes nothing from
/// the recovery of the others, however often they need one, and one whose video never decodes
/// stops asking whatever the others show.
@Test func keyframeRequestsAreCountedForEachSurface() {
    var requests = RDPKeyframeRequests()
    let start = Date()
    func fails(_ surfaceID: UInt16, atInterval interval: Double) -> Bool {
        requests.videoFailed(surfaceID: surfaceID, at: start.addingTimeInterval(interval * RDPKeyframeRequests.minimumInterval))
    }

    #expect(fails(1, atInterval: 0))
    for round in 1 ... 7 {
        #expect(fails(2, atInterval: Double(round) * 1.1))
        requests.videoShown(surfaceID: 2)
    }
    #expect(requests.isWaiting)

    let neverDecoding = (10 ..< 16).map { fails(3, atInterval: Double($0)) }
    #expect(neverDecoding == [true, true, true, false, false, false])
    requests.videoShown(surfaceID: 2)
    #expect(!fails(3, atInterval: 16))
    // Two that fail together share the requests, one an interval.
    let together = [fails(4, atInterval: 20), fails(5, atInterval: 20), fails(5, atInterval: 21)]
    #expect(together == [true, false, true])
}

/// A surface that starts to wait too soon after a request has one of its own once it is due,
/// though nothing more is drawn there, unless its video shows first or is drawn over.
@Test func aKeyframeRequestThatCameTooSoonStaysDue() {
    var requests = RDPKeyframeRequests()
    let start = Date()
    #expect(requests.timeUntilRequest(at: start) == nil)
    let asks = [requests.videoFailed(surfaceID: 1, at: start), requests.videoFailed(surfaceID: 2, at: start + 1)]
    #expect(asks == [true, false])
    #expect(requests.timeUntilRequest(at: start + 1) == RDPKeyframeRequests.minimumInterval - 1)
    #expect(requests.timeUntilRequest(at: start + 60) == 0)

    var shown = requests
    shown.videoShown(surfaceID: 2)
    #expect(shown.isWaiting)
    #expect(shown.timeUntilRequest(at: start + 1) == nil)

    var repainted = requests
    repainted.stopWaiting(surfaceID: 2)
    #expect(repainted.isWaiting)
    #expect(repainted.timeUntilRequest(at: start + 1) == nil)

    let dueAt = start + RDPKeyframeRequests.minimumInterval
    let isDue = [requests.isRequestDue(at: start + 2), requests.isRequestDue(at: dueAt), requests.isRequestDue(at: dueAt + 60)]
    #expect(isDue == [false, true, false])
}

/// Windows 11 answers a layout with new surfaces: video that never decodes stops asking on
/// those too, while a surface made later, for another reason, starts afresh.
@Test func keyframeRequestsGoOnWithTheSurfacesTheirAnswerMade() {
    var requests = RDPKeyframeRequests()
    let start = Date()
    func date(_ interval: Double) -> Date {
        start.addingTimeInterval(interval * RDPKeyframeRequests.minimumInterval)
    }

    var sent = 0
    for round in 0 ..< 6 {
        // Each request deletes the surface, whose successor fails too.
        if requests.videoFailed(surfaceID: UInt16(round), at: date(Double(round))) {
            sent += 1
        }
        requests.surfacesDeleted([UInt16(round)])
    }
    #expect(sent == RDPKeyframeRequests.maximumUnansweredRequests)
    #expect(!requests.isWaiting)
    let laterAsks = requests.videoFailed(surfaceID: 9, at: date(60))
    #expect(laterAsks)
}

/// Windows Server 2025 answers each request with a new surface of the same ID, Windows 11 with one
/// of another. Its video shows, so what fails there next asks again, however soon.
@Test(arguments: [0, 1] as [UInt16])
func keyframeRequestsStartAfreshOnceTheirAnswerShows(idStep: UInt16) {
    var requests = RDPKeyframeRequests()
    let start = Date()
    for round in 0 ..< 8 {
        let surfaceID = UInt16(round) * idStep
        let asks = requests.videoFailed(surfaceID: surfaceID, at: start.addingTimeInterval(Double(round) * 4))
        #expect(asks, "failure \(round + 1)")
        requests.surfacesDeleted([surfaceID])
        requests.videoShown(surfaceID: surfaceID + idStep)
    }
}

/// Every answer makes both surfaces anew: one shows its video, the other never does, and stops
/// asking.
@Test func keyframeRequestsStopForASurfaceBesideOneThatShows() {
    var requests = RDPKeyframeRequests()
    let start = Date()
    var sent = 0
    for step in 0 ..< 600 {
        if requests.videoFailed(surfaceID: 1, at: start.addingTimeInterval(Double(step) / 5)) {
            sent += 1
            requests.surfacesDeleted([1, 2])
        }
        requests.videoShown(surfaceID: 2)
    }
    #expect(sent == RDPKeyframeRequests.maximumUnansweredRequests)
}

/// A failed decode is not shown but goes on, a cancelled one ends the session.
@Test func frameDecodeCompletionSaysWhetherTheFrameWasShown() throws {
    try RDPFrameDecodeCompletion.decoded.requirePresented()
    let notPresented = #expect(throws: RDPGraphicsFrameNotPresented.self) {
        try RDPFrameDecodeCompletion.failed(errorDescription: "awaiting a keyframe").requirePresented()
    }
    #expect(notPresented?.reason == "awaiting a keyframe")
    #expect(throws: RDPFrameDecodeQueueError.cancelled) {
        try RDPFrameDecodeCompletion.cancelled.requirePresented()
    }
}

/// The layout asking for a keyframe never changes the desktop: the one last sent while it is
/// unanswered, then the server's monitors at the scale last sent, and none Display Control
/// cannot send as they are.
@Test func keyframeRequestLayoutKeepsTheServersDesktop() throws {
    let layouts = RDPDisplayLayoutRecord(connectLayout: .singlePrimary(width: 1280, height: 720, desktopScaleFactor: 200))
    #expect(layouts.keyframeRequestLayout() == nil)

    let server = [RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 1920, bottom: 1080), isPrimary: true)]
    layouts.noteResetGraphics(outputRect: nil, monitors: server, issues: [])
    let atConnectScale = try RDPMonitorLayout(
        remoteMonitors: server,
        scaleFactors: RDPDisplayScaleFactors(desktopScaleFactor: 200, deviceScaleFactor: 100)
    )
    #expect(layouts.keyframeRequestLayout() == atConnectScale)

    let sent = RDPMonitorLayout.singlePrimary(width: 2560, height: 1440, desktopScaleFactor: 150, deviceScaleFactor: 140)
    layouts.noteSent(sent)
    #expect(layouts.keyframeRequestLayout() == sent)

    // The server answered with a desktop of its own choosing, which stays.
    let answered = [RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 2400, bottom: 1350), isPrimary: true)]
    layouts.noteResetGraphics(outputRect: nil, monitors: answered, issues: [])
    #expect(layouts.keyframeRequestLayout() == (try RDPMonitorLayout(
        remoteMonitors: answered,
        scaleFactors: RDPDisplayScaleFactors(desktopScaleFactor: 150, deviceScaleFactor: 140)
    )))

    layouts.noteResetGraphics(outputRect: nil, monitors: [RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 1279, bottom: 720), isPrimary: true)], issues: [])
    #expect(layouts.keyframeRequestLayout() == nil)
}

/// A ResetGraphics answers the layouts it lays out the monitors of, and those sent before them,
/// so the keyframe request keeps asking for a later layout the server has yet to take. One
/// with other monitors answers the oldest, as the server changed it or reset on its own.
@Test func keyframeRequestLayoutKeepsALaterLayoutUntilItIsAnswered() throws {
    func monitor(_ width: UInt16, _ height: UInt16) -> [RDPRemoteMonitor] {
        [RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: width, bottom: height), isPrimary: true)]
    }
    func layout(_ width: UInt32, _ height: UInt32) -> RDPMonitorLayout {
        .singlePrimary(width: width, height: height, desktopScaleFactor: 200)
    }
    let layouts = RDPDisplayLayoutRecord(connectLayout: layout(1280, 720))
    layouts.noteResetGraphics(outputRect: nil, monitors: monitor(1280, 720), issues: [])

    // The window grew, then shrank, before the server took the first size.
    layouts.noteSent(layout(2880, 1800))
    layouts.noteSent(layout(2400, 1600))
    layouts.noteResetGraphics(outputRect: nil, monitors: monitor(2880, 1800), issues: [])
    #expect(layouts.isLastSentLayoutPending)
    #expect(layouts.keyframeRequestLayout() == layout(2400, 1600))
    // The request itself, the same monitors, waits for the same answer.
    layouts.noteSent(layout(2400, 1600))
    layouts.noteResetGraphics(outputRect: nil, monitors: monitor(2400, 1600), issues: [])
    #expect(!layouts.isLastSentLayoutPending)
    #expect(layouts.keyframeRequestLayout() == layout(2400, 1600))

    // A later answer takes the ones before it with it.
    layouts.noteSent(layout(2000, 1200))
    layouts.noteSent(layout(1800, 1200))
    layouts.noteSent(layout(1600, 1200))
    layouts.noteResetGraphics(outputRect: nil, monitors: monitor(1800, 1200), issues: [])
    #expect(layouts.keyframeRequestLayout() == layout(1600, 1200))
    layouts.noteResetGraphics(outputRect: nil, monitors: monitor(1600, 1200), issues: [])
    #expect(!layouts.isLastSentLayoutPending)

    // A server that changes what it is asked for answers each layout in turn.
    layouts.noteSent(layout(1400, 1000))
    layouts.noteSent(layout(1200, 1000))
    layouts.noteResetGraphics(outputRect: nil, monitors: monitor(1402, 1000), issues: [])
    #expect(layouts.keyframeRequestLayout() == layout(1200, 1000))
    layouts.noteResetGraphics(outputRect: nil, monitors: monitor(1202, 1000), issues: [])
    #expect(!layouts.isLastSentLayoutPending)
    #expect(layouts.keyframeRequestLayout() == layout(1202, 1000))

    // Sixteen unanswered layouts are kept, the newest.
    for width in stride(from: UInt32(1000), to: 1040, by: 2) {
        layouts.noteSent(layout(width, 800))
    }
    for _ in 1 ..< 16 {
        layouts.noteResetGraphics(outputRect: nil, monitors: monitor(640, 480), issues: [])
    }
    #expect(layouts.isLastSentLayoutPending)
    layouts.noteResetGraphics(outputRect: nil, monitors: monitor(640, 480), issues: [])
    #expect(!layouts.isLastSentLayoutPending)
}

/// A server that lists no monitors has a desktop of its graphics output's size; one whose
/// monitors RDPKit all left out gets no request.
@Test func keyframeRequestLayoutTakesTheOutputOfAServerWithNoMonitors() throws {
    let layouts = RDPDisplayLayoutRecord(connectLayout: .singlePrimary(width: 1280, height: 720, desktopScaleFactor: 200))
    let output = RDPFrameRect(left: 0, top: 0, right: 1920, bottom: 1080)
    layouts.noteResetGraphics(outputRect: output, monitors: [], issues: [])
    #expect(layouts.keyframeRequestLayout() == (try RDPMonitorLayout(
        remoteMonitors: [RDPRemoteMonitor(rect: output, isPrimary: true)],
        scaleFactors: RDPDisplayScaleFactors(desktopScaleFactor: 200, deviceScaleFactor: 100)
    )))

    layouts.noteResetGraphics(outputRect: output, monitors: [], issues: .clipped)
    #expect(layouts.keyframeRequestLayout() == nil)
}

/// Several monitors keep the scales they were asked for, which the server never says: the
/// layout that asked for them goes again, and other monitors get no request rather than a
/// guessed scale that could change them.
@Test func keyframeRequestLayoutAsksForSeveralMonitorsOnlyAtTheirKnownScales() throws {
    let layouts = RDPDisplayLayoutRecord(connectLayout: .singlePrimary(width: 1280, height: 720, desktopScaleFactor: 200))
    let primary = RDPRemoteMonitor(rect: RDPFrameRect(left: 1280, top: 0, right: 3200, bottom: 1080), isPrimary: true)
    let left = RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 56, right: 1280, bottom: 1080), isPrimary: false, index: 1)
    // The connect layout asked for one monitor, so the server's two have scales of their own.
    layouts.noteResetGraphics(outputRect: nil, monitors: [primary, left], issues: [])
    #expect(layouts.keyframeRequestLayout() == nil)

    let sent = try RDPMonitorLayout(monitors: [
        .singlePrimary(width: 1920, height: 1080, desktopScaleFactor: 150, deviceScaleFactor: 140),
        RDPDisplayControlMonitorLayout(left: -1280, top: 56, width: 1280, height: 1024, desktopScaleFactor: 100, deviceScaleFactor: 100),
    ])
    layouts.noteSent(sent)
    // The server lists the monitors asked for in an order of its own.
    layouts.noteResetGraphics(outputRect: nil, monitors: [left, primary], issues: [])
    #expect(layouts.keyframeRequestLayout() == sent)

    // A monitor moved, or another primary, is not the layout asked for.
    let moved = RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 1280, bottom: 1024), isPrimary: false, index: 1)
    layouts.noteResetGraphics(outputRect: nil, monitors: [primary, moved], issues: [])
    #expect(layouts.keyframeRequestLayout() == nil)
    var otherPrimary = [primary, left]
    otherPrimary[0].isPrimary = false
    otherPrimary[1].isPrimary = true
    layouts.noteResetGraphics(outputRect: nil, monitors: otherPrimary, issues: [])
    #expect(layouts.keyframeRequestLayout() == nil)
}

/// The server opening a Display Control channel, on dynamic channel `channelID`, and its caps.
func displayControlPackets(channelID: UInt8 = 2) throws -> (channel: Data, caps: Data) {
    func drdynvc(_ payload: Data) -> Data {
        mcsSendDataIndication(
            channelID: KRdpCapture.drdynvcChannelID,
            userData: RDPStaticVirtualChannelPDU(payload: payload).encodedUserData()
        )
    }
    var caps = Data()
    for value: UInt32 in [5, 20, 4, 3840, 2400] {
        caps.appendLittleEndianUInt32(value)
    }
    return (
        drdynvc(Data([0x10, channelID]) + Data("Microsoft::Windows::RDS::DisplayControl".utf8) + Data([0])),
        drdynvc(RDPDynamicVirtualChannelDataPDU(channelID: UInt32(channelID), payload: caps).encoded())
    )
}

/// KRdp's one 3840x2400 monitor, at the replay's connect scale, as the session on dynamic
/// channel `channelID` asks for it.
private func krdpKeyframeRequestLayout(channelID: UInt32 = 2) throws -> Data {
    let layout = try RDPMonitorLayout(
        remoteMonitors: [RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 3840, bottom: 2400), isPrimary: true)],
        scaleFactors: RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100)
    )
    return RDPDynamicVirtualChannelDataPDU(
        channelID: channelID,
        payload: RDPDisplayControlMonitorLayoutPDU(monitors: layout.monitors).encoded()
    ).encoded()
}

/// Video the handler does not show makes the session ask for a keyframe with the server's own
/// layout, at once when Display Control is up, or once it opens.
@Test(arguments: [false, true])
func videoThatIsNotShownAsksForAKeyframe(displayControlOpensLate: Bool) throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let layoutData = try krdpKeyframeRequestLayout()
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: displayControlOpensLate
            ? firstFrame + [displayControl.channel, displayControl.caps]
            : [displayControl.channel, displayControl.caps] + firstFrame,
        frameCaptureLimit: nil,
        onTrailingClientPacket: { channel, packet in
            if packet.range(of: layoutData) != nil {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { _ in
            throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
        }
    )

    #expect(run.clientPackets.contains { $0.range(of: layoutData) != nil })
    #expect(run.report.rdpKeyframeRequestCount == 1)
}

/// A surface that shows only after more video than the session holds for it needs a keyframe,
/// with nothing of it for the handler to fail at.
@Test func aSurfaceMappedAfterTooMuchVideoAsksForAKeyframe() throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let units = try greys(100, 120)
    let surface = createSurface(7, width: 64, height: 64) + video(7, units[0])
        + (0 ..< RDPGFXSurfaceCompositor.maximumHeldVideoCount).map { _ in video(7, units[1]) }.reduce(Data(), +)
    let layoutData = try krdpKeyframeRequestLayout()
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: [displayControl.channel, displayControl.caps] + firstFrame
            + graphicsPackets(KRdpCapture.startFrame(id: 900) + surface + KRdpCapture.endFrame(id: 900))
            + graphicsPackets(KRdpCapture.startFrame(id: 901) + mapToOutput(7) + KRdpCapture.endFrame(id: 901)),
        frameCaptureLimit: nil,
        onTrailingClientPacket: { channel, packet in
            if packet.range(of: layoutData) != nil {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { _ in }
    )

    #expect(run.clientPackets.contains { $0.range(of: layoutData) != nil })
    #expect(run.report.rdpKeyframeRequestCount == 1)
}

/// Video without the keyframe it goes on from is asked for once it would show: in its surface's
/// window, whichever of it and the copy that gives the decoder the surface comes first, or where it
/// is copied, which the decoder is not told to do.
@Test(arguments: ["before a copy onto it", "after a copy onto it", "before a copy of it"])
func videoWithoutAKeyframeAsksForOneOnceItShows(order: String) throws {
    let corner = RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)
    let video = video(1, try greys(100, 120)[1])
    let copy = copySurface(2, to: 1, corner, at: [(0, 0)])
    let frames: [[Data]] = switch order {
    case "before a copy onto it": [[video, copy], [mapToWindow(surface: 1, window: 5, width: 64, height: 64)]]
    case "after a copy onto it": [[copy, video], [mapToWindow(surface: 1, window: 5, width: 64, height: 64)]]
    default: [[video, copySurface(1, to: 2, corner, at: [(0, 0)])]]
    }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(2, width: 64, height: 64),
            mapToOutput(2),
            RDPKitTests.video(2, try greys(50)[0]),
            createSurface(1, width: 64, height: 64),
        ],
    ] + frames)

    #expect(session.failures == [])
    #expect(session.asksForKeyframe)
    #expect(session.snapshots.contains { $0.contentKind == .surfaceCopy } == (order != "before a copy of it"))
}

/// So does one that shows so soon after another request that its own is not due yet, though the
/// server sends nothing more.
@Test func aSurfaceMappedRightAfterAKeyframeRequestAsksForItsOwn() throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let units = try greys(100, 120)
    let layoutData = try krdpKeyframeRequestLayout()
    let requestCount = Locked(0)
    let start = Date()
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: [displayControl.channel, displayControl.caps] + firstFrame
            + graphicsPackets(KRdpCapture.startFrame(id: 900) + createSurface(7, width: 64, height: 64) + mapToOutput(7)
                + video(7, units[0]) + KRdpCapture.endFrame(id: 900))
            // No keyframe comes before it.
            + graphicsPackets(KRdpCapture.startFrame(id: 901) + createSurface(8, width: 64, height: 64)
                + video(8, units[1]) + KRdpCapture.endFrame(id: 901))
            + graphicsPackets(KRdpCapture.startFrame(id: 902) + mapToOutput(8, x: 64) + KRdpCapture.endFrame(id: 902)),
        frameCaptureLimit: nil,
        onTrailingClientPacket: { channel, packet in
            if packet.range(of: layoutData) != nil, requestCount.withLock({ $0 += 1; return $0 }) == 2 {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { frame in
            if frame.surfaceID == 7 {
                throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
            }
        }
    )

    #expect(run.report.rdpKeyframeRequestCount == 2)
    #expect(Date().timeIntervalSince(start) >= RDPKeyframeRequests.minimumInterval)
}

/// A session with RDPGFX whose app does not get the video of some surfaces decoded. Display Control
/// never opens, so a request that is due stays held.
private final class UndecodedVideoHarness {
    /// The surfaces whose video fails.
    let failing = Locked<Set<UInt16>>([])
    private let remoteApp: RemoteAppHarness
    private var frameID: UInt32 = 0

    var connection: RDPClientConnection {
        remoteApp.connection
    }

    /// When a request is due, if none goes out before that.
    var secondsUntilRequest: TimeInterval? {
        connection.keyframeRequests.timeUntilRequest(at: Date())
    }

    init() throws {
        let failing = failing
        remoteApp = try RemoteAppHarness(onGraphicsFrame: { frame in
            if frame.contentKind == .video, failing.value.contains(frame.surfaceID) {
                throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
            }
        })
        connection.drdynvcChannelID = 1004
        try connection.openGraphicsPipeline(channelID: 1)
        let capability = RDPGFXCapabilitySet(version: connection.configuration.graphicsCapabilityProfile.capabilitySets[0].version, flags: 0)
        try graphics(graphicsMessage(commandID: RDPGFXCommandID.capsConfirm, payload: capability.encoded))
        try graphics(resetGraphics(width: 64, height: 64))
    }

    /// RDPGFX PDUs, in no frame of their own.
    func graphics(_ messages: Data...) throws {
        try connection.handleGraphicsMessage(Data([0xE0, 0x04]) + messages.reduce(Data(), +), packet: Data())
    }

    func frame(_ messages: Data...) throws {
        frameID += 1
        try graphics(KRdpCapture.startFrame(id: frameID) + messages.reduce(Data(), +) + KRdpCapture.endFrame(id: frameID))
    }

    /// The session wakes now, though no request may be due.
    func wake() {
        connection.keyframeWakeAt = .now()
        connection.sendDueKeyframeRequest()
    }
}

/// Unmaps a surface from its window or the output: a window without a size shows none.
private func unmap(_ surfaceID: UInt16) -> Data {
    mapToWindow(surface: surfaceID, window: 5, width: 0, height: 0)
}

/// A surface deleted or hidden while it waits for a keyframe asks for none, whether its request was
/// held or not due yet. Beside it, another goes on waiting.
@Test(arguments: ["deletion", "unmapping", "another surface in its window"], [false, true])
func aSurfaceThatShowsNoMoreAsksForNoKeyframe(hiddenBy: String, isBesideAnother: Bool) throws {
    let harness = try UndecodedVideoHarness()
    let connection = harness.connection
    let units = try greys(100, 120)
    harness.failing.withLock { $0 = [7, 8] }
    try harness.graphics(
        createSurface(7, width: 64, height: 64),
        createSurface(8, width: 64, height: 64),
        createSurface(9, width: 64, height: 64),
        mapToOutput(7),
        mapToWindow(surface: 8, window: 6, width: 64, height: 64)
    )
    if isBesideAnother {
        try harness.frame(video(7, units[0]))
        #expect(connection.isKeyframeRequestHeld)
    }
    try harness.frame(video(8, units[0]))
    // The other one's request came just before.
    #expect(isBesideAnother ? harness.secondsUntilRequest != nil : connection.isKeyframeRequestHeld)

    // The session can wake before the frame ends.
    let hiding = switch hiddenBy {
    case "deletion": deleteSurface(8)
    case "unmapping": unmap(8)
    default: mapToWindow(surface: 9, window: 6, width: 64, height: 64)
    }
    try harness.graphics(KRdpCapture.startFrame(id: 100), hiding)
    harness.wake()
    #expect(harness.secondsUntilRequest == nil && connection.keyframeWakeAt == nil)
    #expect(connection.isKeyframeRequestHeld == isBesideAnother)
    #expect(connection.keyframeRequests.isWaiting == isBesideAnother)

    try harness.graphics(KRdpCapture.endFrame(id: 100))
    #expect(harness.secondsUntilRequest == nil && connection.isKeyframeRequestHeld == isBesideAnother)
}

/// Nor does it once Display Control opens with the frame that hides it.
@Test(arguments: [false, true])
func displayControlOpensForNoHiddenSurface(isHidden: Bool) throws {
    let harness = try UndecodedVideoHarness()
    let connection = harness.connection
    harness.failing.withLock { $0 = [7] }
    try harness.graphics(createSurface(7, width: 64, height: 64), mapToOutput(7), createSurface(8, width: 64, height: 64), mapToOutput(8))
    try harness.frame(video(7, try greys(100)[0]))
    #expect(connection.isKeyframeRequestHeld)

    connection.pendingDisplayControlSession = RDPDisplayControlSession(
        dynamicChannelID: 2,
        capabilities: RDPDisplayControlCapabilities(maxNumMonitors: 1, maxMonitorAreaFactorA: 3840, maxMonitorAreaFactorB: 2400),
        userChannelID: 1007,
        staticChannelID: 1004,
        channel: try #require(connection.transport?.channel),
        layouts: connection.displayLayouts
    )
    try harness.frame(isHidden ? unmap(7) : Data(), fill(8, [1, 2, 3, 0xFF], RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)))
    #expect(connection.displayControlSession != nil && !connection.isKeyframeRequestHeld)
    // The request goes out, or finds no layout to ask with.
    let requests = (connection.report.rdpKeyframeRequestCount ?? 0) + connection.report.warnings.count { $0.code == "keyframe-request-skipped" }
    #expect(requests == (isHidden ? 0 : 1))
}

/// A surface hidden while its video waits for a keyframe, or whose video fails while it is hidden,
/// asks for one when it shows again, unless something has drawn over the video by then.
@Test(arguments: ["shown", "asked for", "hidden"], ["nothing", "a keyframe", "a fill"])
func aHiddenSurfaceAsksForAKeyframeOnceItShowsAgain(failedWhile: String, drawnSince: String) throws {
    let harness = try UndecodedVideoHarness()
    let connection = harness.connection
    let units = try greys(100, 120)
    try harness.graphics(createSurface(7, width: 64, height: 64), mapToOutput(7))
    try harness.frame(video(7, units[0]))
    harness.failing.withLock { $0 = [7] }
    if failedWhile == "hidden" {
        try harness.graphics(unmap(7))
        try harness.frame(video(7, units[1]))
    } else {
        try harness.frame(video(7, units[1]))
        #expect(connection.isKeyframeRequestHeld)
        // As if it had gone out.
        connection.isKeyframeRequestHeld = failedWhile == "shown"
        try harness.frame(unmap(7))
    }
    #expect(!connection.keyframeRequests.isWaiting && !connection.isKeyframeRequestHeld)

    harness.failing.withLock { $0 = [] }
    switch drawnSince {
    case "a keyframe": try harness.frame(video(7, units[0]))
    case "a fill": try harness.frame(fill(7, [1, 2, 3, 0xFF]))
    default: break
    }
    try harness.graphics(mapToOutput(7))
    #expect(connection.keyframeRequests.isWaiting == (drawnSince == "nothing"))
    // The request for a failure while it showed came just before.
    #expect(connection.isKeyframeRequestHeld == (drawnSince == "nothing" && failedWhile == "hidden"))
    #expect((connection.keyframeWakeAt != nil) == (drawnSince == "nothing" && failedWhile != "hidden"))
}

/// Video that fails on a hidden surface asks for a keyframe where it is copied to one that shows:
/// at once for a copy in its frame, which the decoder made without it, and for a later one then.
@Test(arguments: [false, true])
func videoThatFailsOnAHiddenSurfaceAsksForAKeyframeWhereItIsCopied(inItsFrame: Bool) throws {
    let harness = try UndecodedVideoHarness()
    let units = try greys(100, 120)
    let copy = copySurface(7, to: 1, .square64, at: [(0, 0)])
    try harness.graphics(
        createSurface(1, width: 64, height: 64),
        mapToOutput(1),
        createSurface(7, width: 64, height: 64),
        mapToWindow(surface: 7, window: 6, width: 64, height: 64)
    )
    try harness.frame(video(7, units[0]))
    try harness.graphics(unmap(7))
    harness.failing.withLock { $0 = [7] }
    if inItsFrame {
        try harness.frame(video(7, units[1]), copy)
    } else {
        try harness.frame(video(7, units[1]))
        #expect(!harness.connection.keyframeRequests.isWaiting)
        try harness.frame(copy)
    }
    #expect(harness.connection.keyframeRequests.isWaiting && harness.connection.isKeyframeRequestHeld)
    try harness.frame(fill(1, [1, 2, 3, 0xFF], RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)))
    #expect(harness.connection.isKeyframeRequestHeld)
}

/// The session goes on waking for a request that was not due yet when it woke.
@Test func aSessionWakesAgainForAKeyframeRequest() throws {
    let harness = try UndecodedVideoHarness()
    let units = try greys(100)
    harness.failing.withLock { $0 = [7, 8] }
    try harness.graphics(
        createSurface(7, width: 64, height: 64),
        mapToOutput(7),
        createSurface(8, width: 64, height: 64),
        mapToWindow(surface: 8, window: 6, width: 64, height: 64)
    )
    try harness.frame(video(7, units[0]))
    try harness.frame(video(8, units[0]))
    let first = try #require(harness.connection.keyframeWakeAt)
    #expect(first > .now())

    harness.wake()
    let second = try #require(harness.connection.keyframeWakeAt)
    #expect(second > .now())
}

/// A ResetGraphics may list no monitors ([MS-RDPEGFX] 2.2.2.14): the session then asks for a
/// keyframe with one monitor of the graphics output's size.
@Test func aServerWithNoMonitorsIsAskedForAKeyframeAtItsOutputSize() throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    var reset = Data()
    for value: UInt32 in [1920, 1080, 0] {
        reset.appendLittleEndianUInt32(value)
    }
    // The PDU is always 340 bytes, its unused monitor slots padding.
    reset.append(Data(count: 340 - 8 - reset.count))
    let video = KRdpCapture.graphicsPacket(
        graphicsMessage(commandID: RDPGFXCommandID.resetGraphics, payload: reset)
            + KRdpCapture.startFrame(id: 900) + KRdpCapture.avc420Update() + KRdpCapture.endFrame(id: 900)
    )
    let layout = try RDPMonitorLayout(
        remoteMonitors: [RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 1920, bottom: 1080), isPrimary: true)],
        scaleFactors: RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100)
    )
    let layoutData = RDPDynamicVirtualChannelDataPDU(
        channelID: 2,
        payload: RDPDisplayControlMonitorLayoutPDU(monitors: layout.monitors).encoded()
    ).encoded()
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: [displayControl.channel, displayControl.caps] + firstFrame + [video],
        frameCaptureLimit: nil,
        onTrailingClientPacket: { channel, packet in
            if packet.range(of: layoutData) != nil {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { frame in
            if frame.frameID == 900 {
                throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
            }
        }
    )

    #expect(run.clientPackets.contains { $0.range(of: layoutData) != nil })
    #expect(run.report.rdpKeyframeRequestCount == 1)
}

/// Two layouts sent before the server answers the first: the keyframe request after video
/// fails to decode asks for the second, which the server is still to take, not for the first
/// the server's monitors show, which would leave the desktop at the earlier size.
@Test func aKeyframeRequestAsksForTheLayoutTheServerIsStillToTake() throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    var reset = Data()
    // The first layout's one monitor, inclusive bounds.
    for value: UInt32 in [2880, 1800, 1, 0, 0, 2879, 1799, 1] {
        reset.appendLittleEndianUInt32(value)
    }
    reset.append(Data(count: 340 - 8 - reset.count))
    let answer = KRdpCapture.graphicsPacket(
        graphicsMessage(commandID: RDPGFXCommandID.resetGraphics, payload: reset)
            + KRdpCapture.startFrame(id: 900) + KRdpCapture.avc420Update() + KRdpCapture.endFrame(id: 900)
    )
    let first = RDPMonitorLayout.singlePrimary(width: 2880, height: 1800, desktopScaleFactor: 200)
    let second = RDPMonitorLayout.singlePrimary(width: 2400, height: 1600, desktopScaleFactor: 200)
    func data(_ layout: RDPMonitorLayout) -> Data {
        RDPDynamicVirtualChannelDataPDU(
            channelID: 2,
            payload: RDPDisplayControlMonitorLayoutPDU(monitors: layout.monitors).encoded()
        ).encoded()
    }
    let firstData = data(first)
    let secondData = data(second)
    let layoutsSeen = Locked(0)
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: [displayControl.channel, displayControl.caps] + firstFrame + [answer],
        frameCaptureLimit: nil,
        onTrailingClientPacket: { channel, packet in
            if packet.range(of: firstData) != nil || packet.range(of: secondData) != nil,
               layoutsSeen.withLock({ $0 += 1; return $0 }) == 3
            {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { frame in
            if frame.frameID == 900 {
                throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
            }
        },
        onDisplayControlReady: { session in
            #expect((try? session.send(first)) == true)
            #expect((try? session.send(second)) == true)
        }
    )

    #expect(run.report.rdpKeyframeRequestCount == 1)
    #expect(run.clientPackets.filter { $0.range(of: firstData) != nil }.count == 1)
    #expect(run.clientPackets.filter { $0.range(of: secondData) != nil }.count == 2)
}

/// A bitmap frame the handler does not show asks for no keyframe: only video waits for one.
@Test func aBitmapFrameThatIsNotShownAsksForNoKeyframe() throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let refused = Locked([RDPGraphicsFrameContentKind]())
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: [displayControl.channel, displayControl.caps] + firstFrame
            + [KRdpCapture.fastPathSurfaceBits(left: 1, top: 1, pixel: Data([1, 2, 3, 0xFF]))],
        frameCaptureLimit: nil,
        onEnd: { channel in
            // Time for a request, which would go out as the client handles the frame.
            channel.eventLoop.scheduleTask(in: .milliseconds(500)) {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { frame in
            if frame.contentKind != .video {
                refused.withLock { $0.append(frame.contentKind) }
                throw RDPGraphicsFrameNotPresented(reason: "not shown")
            }
        }
    )

    #expect(refused.value == [.bitmap])
    #expect(run.report.rdpKeyframeRequestCount == nil)
    #expect(!run.report.warnings.contains { $0.code == "keyframe-request-skipped" })
}

/// Keyframe recovery is per connection: a redirection's next connection asks for a keyframe of
/// its own at once, however recently the one before asked.
@Test func eachConnectionOfARedirectionAsksForAKeyframe() throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let layoutData = try krdpKeyframeRequestLayout()
    let redirection = KRdpCapture.ioPacket(KRdpCapture.redirection(
        flags: RDPServerRedirectionPDU.Flags.loadBalanceInfo.rawValue
    ))
    let requests = Locked(0)
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: [displayControl.channel, displayControl.caps] + firstFrame + [redirection],
        appendingAfterReconnect: [displayControl.channel, displayControl.caps] + firstFrame,
        frameCaptureLimit: nil,
        onTrailingClientPacket: { channel, packet in
            if packet.range(of: layoutData) != nil, requests.withLock({ $0 += 1; return $0 }) == 2 {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { _ in
            throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
        }
    )

    #expect(run.report.redirectionDepth == 1)
    #expect(run.clientPackets.filter { $0.range(of: layoutData) != nil }.count == 2)
}

/// A request held until Display Control opens goes out once, through the first session: a
/// second Display Control channel the server opens after it does not send it again.
@Test func aHeldKeyframeRequestGoesOutOnceAcrossDisplayControlSessions() throws {
    let firstChannel = try displayControlPackets()
    let secondChannel = try displayControlPackets(channelID: 3)
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let firstLayoutData = try krdpKeyframeRequestLayout()
    let secondLayoutData = try krdpKeyframeRequestLayout(channelID: 3)
    let sessions = Locked(0)
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: firstFrame + [firstChannel.channel, firstChannel.caps, secondChannel.channel, secondChannel.caps],
        frameCaptureLimit: nil,
        onTrailingClientPacket: { channel, packet in
            guard packet.range(of: firstLayoutData) != nil else {
                return
            }
            // Time for a second request, which would go out as the second session is handed out.
            channel.eventLoop.scheduleTask(in: .milliseconds(500)) {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { _ in
            throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
        },
        onDisplayControlReady: { _ in
            sessions.withLock { $0 += 1 }
        }
    )

    #expect(sessions.value == 2)
    #expect(run.report.rdpKeyframeRequestCount == 1)
    #expect(run.clientPackets.filter { $0.range(of: firstLayoutData) != nil }.count == 1)
    #expect(!run.clientPackets.contains { $0.range(of: secondLayoutData) != nil })
}

/// A request held on a connection that redirects stays with it: the connection the redirection
/// leads to, whose video shows, asks for nothing when its Display Control opens.
@Test func aHeldKeyframeRequestDoesNotReachARedirectionsTarget() throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let layoutData = try krdpKeyframeRequestLayout()
    let redirection = KRdpCapture.ioPacket(KRdpCapture.redirection(
        flags: RDPServerRedirectionPDU.Flags.loadBalanceInfo.rawValue
    ))
    let isDisplayControlReady = Locked(false)
    let segments = Locked(0)
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: firstFrame + [redirection],
        appendingAfterReconnect: [displayControl.channel, displayControl.caps] + firstFrame,
        frameCaptureLimit: nil,
        onEnd: { channel in
            guard segments.withLock({ $0 += 1; return $0 }) == 2 else {
                return
            }
            // Time for a request, which would go out as Display Control is handed out.
            channel.eventLoop.scheduleTask(in: .milliseconds(500)) {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { _ in
            // The first connection has no Display Control, so its request waits for one.
            if !isDisplayControlReady.value {
                throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
            }
        },
        onDisplayControlReady: { _ in
            isDisplayControlReady.withLock { $0 = true }
        }
    )

    #expect(run.report.redirectionDepth == 1)
    #expect(isDisplayControlReady.value)
    #expect(run.report.presentedFrameCount ?? 0 > 0)
    #expect(run.report.rdpKeyframeRequestCount == nil)
    #expect(!run.clientPackets.contains { $0.range(of: layoutData) != nil })
}

/// Video shown before Display Control opens drops the request held for it, and a session with
/// recovery off asks for nothing. The client cancels the session from the last callback before
/// the request would go out, so the server is still there to take it.
@Test(arguments: [true, false])
func keyframeRecoverySendsNothingOnceVideoIsShownOrWhenOff(recovers: Bool) throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let layoutData = try krdpKeyframeRequestLayout()
    let shownVideo = KRdpCapture.graphicsPacket(
        KRdpCapture.startFrame(id: 900) + KRdpCapture.avc420Update() + KRdpCapture.endFrame(id: 900)
    )
    let cancellation = RDPConnectionCancellation()
    let handled = Locked(0)
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: recovers
            ? firstFrame + [shownVideo, displayControl.channel, displayControl.caps]
            : [displayControl.channel, displayControl.caps] + firstFrame,
        frameCaptureLimit: nil,
        recoversVideoWithLayoutResend: recovers,
        onGraphicsFrame: { _ in
            let count = handled.withLock { $0 += 1; return $0 }
            if count == 1 {
                if !recovers {
                    cancellation.cancel()
                }
                throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
            }
        },
        onDisplayControlReady: { _ in
            if recovers {
                cancellation.cancel()
            }
        },
        cancellation: cancellation
    )

    #expect(handled.value == (recovers ? 2 : 1))
    #expect(!run.clientPackets.contains { $0.range(of: layoutData) != nil })
    #expect(run.report.rdpKeyframeRequestCount == nil)
}

/// Each surface, such as a monitor's, has a video stream of its own: one that shows leaves the
/// request held for another's in place, until that one shows or is deleted.
@Test(arguments: [false, true])
func videoOfOneSurfaceAnswersNoRequestForAnother(firstIsDeleted: Bool) throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let layoutData = try krdpKeyframeRequestLayout()
    func message(_ commandID: UInt16, _ words: [UInt16], _ bytes: [UInt8] = []) -> Data {
        var payload = Data()
        words.forEach { payload.appendLittleEndianUInt16($0) }
        payload.append(contentsOf: bytes)
        return graphicsMessage(commandID: commandID, payload: payload)
    }
    // Surface 1 is the capture's, whose video does not show.
    let secondSurface = message(RDPGFXCommandID.createSurface, [2, 64, 64], [RDPGFXPixelFormat.xrgb8888])
        + message(RDPGFXCommandID.mapSurfaceToOutput, [2, 0, 0, 0, 0, 0])
    let deletion = firstIsDeleted ? message(RDPGFXCommandID.deleteSurface, [1]) : Data()
    let secondVideo = KRdpCapture.graphicsPacket(
        KRdpCapture.startFrame(id: 900) + deletion + secondSurface + KRdpCapture.avc420Update(surfaceID: 2)
            + KRdpCapture.endFrame(id: 900)
    )
    let shown = Locked([UInt16]())
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: firstFrame + [secondVideo, displayControl.channel, displayControl.caps],
        frameCaptureLimit: nil,
        onEnd: { channel in
            guard firstIsDeleted else {
                return
            }
            // Time for a request, which would go out as Display Control is handed out.
            channel.eventLoop.scheduleTask(in: .milliseconds(500)) {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onTrailingClientPacket: { channel, packet in
            if packet.range(of: layoutData) != nil {
                KRdpCapture.endConnection(channel, .close)
            }
        },
        onGraphicsFrame: { frame in
            guard frame.surfaceID == 2 else {
                throw RDPGraphicsFrameNotPresented(reason: "awaiting a keyframe")
            }
            shown.withLock { $0.append(frame.surfaceID) }
        }
    )

    #expect(shown.value == [2])
    #expect(run.report.rdpKeyframeRequestCount == (firstIsDeleted ? nil : 1))
    #expect(run.clientPackets.contains { $0.range(of: layoutData) != nil } == !firstIsDeleted)
}

/// The Display Control session carries the context of its connection: here one a redirection
/// led to, over TLS, so the server checked no credential.
@Test func displayControlSessionCarriesTheContextOfItsConnection() throws {
    let displayControl = try displayControlPackets()
    let firstFrame = try KRdpCapture.events()[39...].map { try #require($0.bytes) }
    let context = Locked<RDPConnectionContext?>(nil)
    let run = try KRdpCapture.run(
        prefix: 39,
        appending: [displayControl.channel, displayControl.caps] + firstFrame,
        redirectionDepth: 1,
        onDisplayControlReady: { session in context.withLock { $0 = session.connectionContext } }
    )

    #expect(run.report.status == "success")
    #expect(context.value == RDPConnectionContext(redirectionDepth: 1, credentialsVerifiedBeforeActivation: false))
}
