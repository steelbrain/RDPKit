import CoreVideo
import Foundation
import RDPKit
@testable import RDPRemoteAppCapture
import Testing

/// A server's side of the tool's connections: what it says once connected, and to each launch.
private final class RemoteAppServer: RemoteAppCommands, @unchecked Sendable {
    typealias Script = @Sendable (RemoteAppServer) -> Void

    enum Kind {
        case windows
        /// Says nothing of its windows while it has none.
        case weston
        /// Starts its side of RemoteApp only for a launch.
        case xrdp
    }

    let isEnhanced: Bool
    private let kind: Kind
    private let onConnected: Script
    private let onLaunch: Script
    private let lock = NSLock()
    private var capture: RemoteAppCapture?
    private var recordedLaunches: [String] = []
    private var recordedClosings: [UInt32] = []
    private var recordedLines: [String] = []
    private var recordedErrors: [String] = []
    private var recordedConditions: [RDPRemoteAppLaunchCondition] = []

    init(
        kind: Kind = .windows,
        isEnhanced: Bool = true,
        onConnected: @escaping Script = { $0.list([]) },
        onLaunch: @escaping Script
    ) {
        self.kind = kind
        self.isEnhanced = isEnhanced
        self.onConnected = onConnected
        self.onLaunch = onLaunch
    }

    var launches: [String] {
        lock.withLock { recordedLaunches }
    }

    var closings: [UInt32] {
        lock.withLock { recordedClosings }
    }

    var lines: [String] {
        lock.withLock { recordedLines }
    }

    var errors: [String] {
        lock.withLock { recordedErrors }
    }

    /// The launch condition of each connection.
    var conditions: [RDPRemoteAppLaunchCondition] {
        lock.withLock { recordedConditions }
    }

    func launch(_ app: RDPRemoteApp) throws -> Bool {
        lock.withLock { recordedLaunches.append(app.program) }
        onLaunch(self)
        return true
    }

    func perform(_ command: RDPRemoteAppSession.WindowCommand, onWindow id: UInt32) -> Bool {
        guard command == .close else {
            return false
        }
        lock.withLock { recordedClosings.append(id) }
        say(.windowDeleted(id: id))
        return true
    }

    func say(_ events: RDPRemoteAppEvent...) {
        let capture = lock.withLock { self.capture }
        for event in events {
            capture?.record(event)
        }
    }

    /// Lists `windows` as Windows does.
    func list(_ windows: [RDPRemoteAppWindow]) {
        say(.desktopMonitoringChanged(isMonitored: true), .synchronizationBegan)
        for window in windows {
            say(.windowCreated(window))
        }
        say(.synchronizationCompleted)
    }

    /// Opens a window and sends its picture.
    func open(_ window: RDPRemoteAppWindow) {
        say(.windowCreated(window))
        sendPicture(of: window.id)
    }

    func sendPicture(of id: UInt32?) {
        var imageBuffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, nil, &imageBuffer)
        guard let imageBuffer else {
            return
        }
        lock.withLock { capture }?.record(RDPDecodedFramePresentation(
            frame: RDPGraphicsFrameSnapshot(
                frameID: nil,
                surfaceID: 0,
                codecID: 0,
                codecName: "test",
                pixelFormat: 0,
                windowMapping: id.map { RDPGraphicsWindowMapping(windowID: UInt64($0), width: 8, height: 8) },
                destinationRect: RDPFrameRect(left: 0, top: 0, right: 8, bottom: 8),
                regionRects: [],
                encodedVideoData: Data()
            ),
            imageBuffer: imageBuffer
        ))
    }

    /// Runs the tool against this server, on a thread of its own as it blocks, and returns its exit
    /// code.
    func run(_ arguments: [String]) async -> Int32 {
        var tool = RemoteAppCaptureTool()
        tool.startSeconds = 0.05
        tool.listing.secondsAfterCompletion = 0.05
        tool.listing.secondsWithoutCompletion = 0.1
        tool.closeSeconds = 5
        tool.output = { line in self.lock.withLock { self.recordedLines.append(line) } }
        tool.errorOutput = { line in self.lock.withLock { self.recordedErrors.append(line) } }
        tool.connect = { configuration, capture, cancellation in
            self.connect(configuration, capture: capture, cancellation: cancellation)
        }
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread { [tool] in
                continuation.resume(returning: tool.run(["RDPRemoteAppCapture"] + arguments))
            }
        }
    }

    /// Runs the tool for a program, with its pictures in `directory`.
    func run(savingTo directory: URL, timeoutSeconds: Int = 30) async -> Int32 {
        await run([
            "--host", "server", "--program", "app", "--output-directory", directory.path, "--settle-seconds", "1",
            "--timeout-seconds", String(timeoutSeconds),
        ])
    }

    private func connect(
        _ configuration: RDPConnectionConfiguration,
        capture: RemoteAppCapture,
        cancellation: RDPConnectionCancellation
    ) -> @Sendable () -> RDPConnectionReport? {
        lock.withLock {
            self.capture = capture
            recordedConditions.append(configuration.remoteAppLaunchCondition)
        }
        let starts = kind != .xrdp || configuration.remoteAppLaunchCondition == .always
        Thread.detachNewThread {
            if starts {
                capture.ready(self)
                self.onConnected(self)
            }
            while cancellation.isCancelled == false {
                Thread.sleep(forTimeInterval: 0.01)
            }
            capture.ended(report())
        }
        let kind = kind
        return {
            var report = report()
            report.rdpClipboardMessages = [RDPClipboardMessageSummary(typeName: "monitor-ready", messageFlags: 0, dataLength: 0)]
            report.credSSPVersion = kind == .windows ? 6 : nil
            return report
        }
    }
}

private func report(stage: String = "receive", error: String? = nil) -> RDPConnectionReport {
    RDPConnectionReport(
        status: "failure",
        stage: stage,
        target: "server",
        passwordConfigured: false,
        requestedProtocols: [],
        requestHex: "",
        warnings: [],
        error: error
    )
}

private func window(
    _ id: UInt32,
    title: String = "",
    owner: UInt32? = nil,
    showState: RDPRemoteAppWindow.ShowState = .normal
) -> RDPRemoteAppWindow {
    var window = RDPRemoteAppWindow(id: id)
    window.title = title
    window.ownerID = owner
    window.showState = showState
    window.size = RDPRemoteAppSize(width: 8, height: 8)
    window.visibleRegion = [RDPRemoteAppRect(left: 0, top: 0, right: 8, bottom: 8)]
    return window
}

/// A directory of its own for `body`'s pictures, and the names of those in it afterwards.
private func pictureNames(of body: (URL) async throws -> Void) async throws -> [String] {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: directory)
    }
    try await body(directory)
    return try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
}

@Test func remoteAppCaptureToolSucceedsWithAPictureOfEachWindow() async throws {
    let server = RemoteAppServer { server in
        server.open(window(1))
        server.open(window(2, owner: 1))
    }
    let names = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory) == 0)
    }

    #expect(names == ["window-1.png", "window-2.png"])
    #expect(server.launches == ["app"])
    #expect(server.conditions == [.never])
    // The dialog before its owner.
    #expect(server.closings == [2, 1])
    #expect(server.lines.last == "closed the program's windows")
    #expect(server.errors.isEmpty)
}

@Test func remoteAppCaptureToolFailsForAWindowWithoutAPicture() async throws {
    let server = RemoteAppServer { server in
        server.open(window(1))
        server.say(.windowCreated(window(2)))
    }
    let names = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory) == 1)
    }

    #expect(names == ["window-1.png"])
    #expect(server.closings == [1, 2])
    #expect(server.errors == ["no picture of a window the program shows"])
}

@Test func remoteAppCaptureToolFailsForARefusedLaunch() async throws {
    let server = RemoteAppServer { server in
        server.say(.launchCompleted(RDPRemoteAppLaunchResult(program: "app", code: .fileNotFound, systemError: 2)))
    }
    _ = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory) == 1)
    }

    #expect(server.launches == ["app"])
    #expect(server.errors == [#"the server refused the launch of "app": RAIL_EXEC_E_FILE_NOT_FOUND, system error 2"#])
}

/// Windows refuses launches while it gets ready for them. The refusal of one says nothing of the
/// next, whose window takes a moment.
@Test func remoteAppCaptureToolLaunchesAgainWhenTheServerWasNotReady() async throws {
    let server = RemoteAppServer { server in
        if server.launches.count < 3 {
            server.say(.launchCompleted(RDPRemoteAppLaunchResult(program: "app", code: .hookNotLoaded)))
        } else {
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 0.3)
                server.open(window(1))
            }
        }
    }
    _ = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory) == 0)
    }
    #expect(server.launches.count == 3)

    let neverReady = RemoteAppServer { server in
        server.say(.launchCompleted(RDPRemoteAppLaunchResult(program: "app", code: .hookNotLoaded)))
    }
    _ = try await pictureNames { directory in
        #expect(await neverReady.run(savingTo: directory, timeoutSeconds: 1) == 1)
    }
    #expect(neverReady.launches.count > 1)
}

/// The desktop's picture shows what the server waits for instead.
@Test func remoteAppCaptureToolFailsWithoutAWindow() async throws {
    let server = RemoteAppServer { $0.sendPicture(of: nil) }
    let names = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory, timeoutSeconds: 1) == 1)
    }

    #expect(names == ["desktop.png"])
    #expect(server.errors.count == 1)
    #expect(server.errors.first?.hasPrefix("no new window within --timeout-seconds 1; ") == true)
}

/// Without the list of the windows there before, it could close someone's.
@Test func remoteAppCaptureToolLaunchesNothingBeforeTheListOfWindows() async throws {
    let server = RemoteAppServer(onConnected: { $0.say(.windowCreated(window(1))) }, onLaunch: { _ in })
    _ = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory, timeoutSeconds: 1) == 1)
    }

    #expect(server.launches.isEmpty)
    #expect(server.closings.isEmpty)
    #expect(server.errors == ["the server did not list its windows within --timeout-seconds 1"])
}

@Test func remoteAppCaptureToolFailsWhenTheSessionEnds() async throws {
    var tool = RemoteAppCaptureTool()
    tool.output = { _ in }
    let errors = Errors()
    tool.errorOutput = { errors.append($0) }
    tool.connect = { _, capture, _ in
        capture.ended(report(stage: "credssp", error: "logon failed"))
        return { nil }
    }
    let arguments = ["RDPRemoteAppCapture", "--host", "server", "--program", "app", "--output-directory", "out"]

    #expect(tool.run(arguments) == 1)
    #expect(errors.lines == ["logon failed"])
}

private final class Errors: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var lines: [String] {
        lock.withLock { recorded }
    }

    func append(_ line: String) {
        lock.withLock { recorded.append(line) }
    }
}

@Test func remoteAppCaptureToolShowsItsUsage() async {
    let server = RemoteAppServer { _ in }

    #expect(await server.run(["--help"]) == 0)
    #expect(server.lines == [RemoteAppCaptureTool.usage])
    #expect(await server.run(["--host", "server"]) == 1)
    #expect(server.lines.count == 2)
    #expect(server.conditions.isEmpty)
}

/// Windows Server 2025 lists the session's windows, deletes them when it leaves its desktop for a
/// moment, and lists them again with the same IDs. They stay open, as does a dialog one of them
/// opens meanwhile; the tool's are the others.
@Test func remoteAppCaptureToolLeavesTheWindowsThatWereThere() async throws {
    let earlier = [window(1, title: "report.txt"), window(2, showState: .hidden), window(3, title: "mail", showState: .minimized)]
    let server = RemoteAppServer(
        onConnected: { server in
            server.list(earlier)
            server.say(.windowDeleted(id: 1), .windowDeleted(id: 2), .windowDeleted(id: 3), .desktopMonitoringChanged(isMonitored: false))
            server.list(earlier)
        },
        onLaunch: { server in
            server.open(window(0x10))
            // It leaves its desktop once more, and a window hidden before shows.
            server.say(.windowDeleted(id: 1), .windowDeleted(id: 2), .windowDeleted(id: 3), .windowDeleted(id: 0x10))
            server.say(.desktopMonitoringChanged(isMonitored: false))
            server.list([window(1, title: "report.txt"), window(2, title: "tool window"), window(3, title: "mail", showState: .minimized)])
            server.open(window(0x10))
            server.open(window(0x11, owner: 1))
            server.open(window(0x12, owner: 0x11))
            server.say(.windowCreated(window(0x13, owner: 0x10, showState: .minimized)))
        }
    )
    let names = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory) == 0)
    }

    #expect(names == ["window-10.png"])
    // The minimized one the program opened has no picture, but closes too.
    #expect(server.closings == [0x13, 0x10])
    let kept = server.lines.filter { $0.hasPrefix("there before, stays open: ") }
    #expect(kept.count == 2)
    #expect(kept.first?.contains(#"0x1 "report.txt""#) == true)
    #expect(kept.last?.contains(#"0x3 "mail""#) == true)
    #expect(server.lines.last == "closed the program's windows; 5 there before stay open")
}

@Test func remoteAppCaptureToolLaunchesInAnEmptySessionOfWeston() async throws {
    let server = RemoteAppServer(kind: .weston, onConnected: { _ in }, onLaunch: { server in
        server.list([])
        server.open(window(1))
    })
    let names = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory) == 0)
    }

    #expect(names == ["window-1.png"])
    #expect(server.conditions == [.never])
    #expect(server.closings == [1])
}

/// The windows known before a launch the server refused stay known, though it lists none of them
/// before the next: Windows can have left its desktop in between.
@Test func remoteAppCaptureToolRemembersTheWindowsOfAnEarlierList() async throws {
    let earlier = window(1, title: "report.txt")
    let server = RemoteAppServer(onConnected: { $0.list([earlier]) }, onLaunch: { server in
        if server.launches.count == 1 {
            server.say(.launchCompleted(RDPRemoteAppLaunchResult(program: "app", code: .sessionLocked)))
            server.say(.windowDeleted(id: 1), .desktopMonitoringChanged(isMonitored: false))
            server.list([])
        } else {
            server.open(earlier)
            server.open(window(0x10))
        }
    })
    let names = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory) == 0)
    }

    #expect(server.launches.count == 2)
    #expect(names == ["window-10.png"])
    #expect(server.closings == [0x10])
    #expect(server.lines.last == "closed the program's windows; 1 there before stay open")
}

/// xrdp starts its side of RemoteApp only for a launch, so a program without windows goes first and
/// xrdp lists what is there, which it announces with nothing.
@Test func remoteAppCaptureToolHasXrdpStartWithAHarmlessProgram() async throws {
    let server = RemoteAppServer(
        kind: .xrdp,
        isEnhanced: false,
        onConnected: { $0.say(.windowCreated(window(1, title: "xterm"))) },
        onLaunch: { server in
            // It lists the windows again after each launch.
            server.say(.windowCreated(window(1, title: "xterm")), .windowCreated(window(2)))
            server.sendPicture(of: nil)
        }
    )
    let names = try await pictureNames { directory in
        #expect(await server.run(savingTo: directory) == 0)
    }

    #expect(names == ["window-2.png"])
    #expect(server.conditions == [.never, .always])
    #expect(server.launches == ["app"])
    #expect(server.closings == [2])
    #expect(server.lines.last == "closed the program's windows; 1 there before stay open")
}

// MARK: - When the list of windows is complete

private let start = Date(timeIntervalSince1970: 0)

/// When the list is complete after `events`, each at its second.
private func completionDate(
    announcesCompletion: Bool = true,
    _ events: [(TimeInterval, RDPRemoteAppEvent)]
) -> Date? {
    var listing = RemoteAppWindowListing()
    listing.noteReady(at: start)
    for (seconds, event) in events {
        listing.note(event, at: start + seconds)
    }
    return listing.completionDate(announcesCompletion: announcesCompletion)
}

@Test func remoteAppCaptureWaitsForWindowsToComeBackToItsDesktop() {
    let events: [(TimeInterval, RDPRemoteAppEvent)] = [
        (3, .desktopMonitoringChanged(isMonitored: true)), (3, .synchronizationBegan), (3, .windowCreated(window(1))),
        (3.1, .synchronizationCompleted), (4, .windowDeleted(id: 1)), (4, .desktopMonitoringChanged(isMonitored: false)),
        (6, .desktopMonitoringChanged(isMonitored: true)), (6, .synchronizationBegan), (6, .windowCreated(window(1))),
        (6.1, .synchronizationCompleted),
    ]

    for count in 0 ... 3 {
        #expect(completionDate(Array(events[..<count])) == nil)
    }
    #expect(completionDate(Array(events[..<4])) == start + 5.1)
    for count in 6 ... 9 {
        #expect(completionDate(Array(events[..<count])) == nil)
    }
    #expect(completionDate(events) == start + 8.1)
    // Titles, the window in front and the like change nothing about which windows there are.
    #expect(completionDate(events + [(7, .windowUpdated(window(1))), (7, .activeWindowChanged(id: 1))]) == start + 8.1)
}

/// A Windows server that checks no credentials first is at its logon screen for a while, and tells
/// of the logon only then.
@Test func remoteAppCaptureAsksAgainWhetherASilentServerIsWindows() {
    var listing = RemoteAppWindowListing()
    listing.secondsWithoutCompletion = 0.05
    let capture = RemoteAppCapture(listing: listing)
    capture.record(.windowCreated(window(1)))
    var answers = [false, true]

    #expect(capture.waitForEarlierWindows(
        until: Date(timeIntervalSinceNow: 0.3),
        announcesCompletion: { answers.count > 1 ? answers.removeFirst() : answers[0] }
    ) == false)
    #expect(answers == [true])
}

/// Weston says nothing of its windows while it has none, and xrdp never that it has listed them.
@Test func remoteAppCaptureTakesTheSilenceOfOtherServersForTheEndOfTheirList() {
    #expect(completionDate(announcesCompletion: false, []) == start + 5)
    #expect(completionDate(announcesCompletion: false, [(1, .windowCreated(window(1)))]) == start + 6)
    // Weston, once there is a window.
    let listed: [(TimeInterval, RDPRemoteAppEvent)] = [
        (1, .desktopMonitoringChanged(isMonitored: true)), (1, .synchronizationBegan), (1, .synchronizationCompleted),
        (1.5, .windowCreated(window(1))),
    ]
    #expect(completionDate(announcesCompletion: false, listed) == start + 3.5)
}
