import CoreImage
import Foundation
import RDPCommandLineSupport
import RDPKit

enum RemoteAppCaptureError: Error, CustomStringConvertible {
    case connectionFailed(String)
    case launchRefused(RDPRemoteAppLaunchResult)
    case noWindow(String)
    case noPicture(windowCount: Int)

    var description: String {
        switch self {
        case let .connectionFailed(message), let .noWindow(message):
            message
        case let .launchRefused(result):
            "the server refused the " + RDPRemoteAppEvent.launchCompleted(result).summary
        case let .noPicture(windowCount):
            "no picture of \(windowCount == 1 ? "a window" : "\(windowCount) windows") the program shows"
        }
    }
}

/// The tool, with what tests replace: the connection, how long to wait and where the output goes.
struct RemoteAppCaptureTool: Sendable {
    /// Starts a session that reports to the capture until it is cancelled, and returns what reads
    /// its report while it runs.
    typealias Connect = @Sendable (
        RDPConnectionConfiguration,
        RemoteAppCapture,
        RDPConnectionCancellation
    ) -> @Sendable () -> RDPConnectionReport?

    private struct Connection {
        var capture: RemoteAppCapture
        var cancellation: RDPConnectionCancellation
        var report: @Sendable () -> RDPConnectionReport?

        /// Whether the server says when it has listed its windows, as Windows does. Weston does not
        /// while there are none, and xrdp never does. Those two verify no credentials before the
        /// session and tell of no logon.
        var announcesWindows: Bool {
            guard let report = report() else {
                return true
            }
            return report.credSSPVersion != nil || report.rdpLogonNotification != nil
        }
    }

    /// Where the server's side runs but waits for a launch, this one opens no window.
    static let harmlessProgram = "/bin/true"

    var connect: Connect?
    /// How long a server whose session runs has to start its side of RemoteApp by itself.
    var startSeconds = 3.0
    var listing = RemoteAppWindowListing()
    /// How long a window told to close has to go; one that asks about unsaved changes stays.
    var closeSeconds = 10.0
    var output: @Sendable (String) -> Void = { print($0) }
    var errorOutput: @Sendable (String) -> Void = { fputs("\($0)\n", stderr) }

    /// Runs the tool and returns its exit code: 0 once every window the program shows has its
    /// picture saved.
    func run(_ arguments: [String]) -> Int32 {
        if RDPCommandLineArguments.requestsHelp(arguments) {
            output(Self.usage)
            return 0
        }
        do {
            let options = try RemoteAppCaptureOptions.parse(arguments)
            let directory = try options.requiredOutputDirectory()
            let configuration = try options.configuration()
            let connection = join(configuration)
            defer {
                connection.cancellation.cancel()
            }
            let result = Result {
                try launchProgram(of: configuration, over: connection, savingTo: directory)
                try saveWindows(of: connection.capture, settleSeconds: options.settleSeconds, to: directory)
            }
            closeWindows(of: connection.capture)
            // Tells the server the session is over before the process exits.
            connection.cancellation.cancel()
            for warning in connection.capture.waitForReport().warnings {
                errorOutput("warning[\(warning.code)]: \(warning.message)")
            }
            try result.get()
            return 0
        } catch {
            errorOutput(String(describing: error))
            if error is RDPCommandLineError {
                output(Self.usage)
            }
            return 1
        }
    }

    // MARK: Connecting

    /// Joins the user's session, or starts one, without launching the program: the windows listed
    /// then are the ones that were there before.
    private func join(_ configuration: RDPConnectionConfiguration) -> Connection {
        let connection = open(configuration)
        guard waitsForLaunch(connection, seconds: TimeInterval(configuration.timeoutSeconds)) else {
            return connection
        }
        output("The server starts RemoteApps only for a launch; connecting again to launch \(Self.harmlessProgram) first.")
        connection.cancellation.cancel()
        _ = connection.capture.waitForReport()
        var configuration = configuration
        configuration.remoteApp = RDPRemoteApp(program: Self.harmlessProgram)
        configuration.remoteAppLaunchCondition = .always
        return open(configuration)
    }

    private func open(_ configuration: RDPConnectionConfiguration) -> Connection {
        let capture = RemoteAppCapture(listing: listing)
        let cancellation = RDPConnectionCancellation()
        return Connection(
            capture: capture,
            cancellation: cancellation,
            report: (connect ?? startSession)(configuration, capture, cancellation)
        )
    }

    /// Whether the server is one that starts its side of RemoteApp only for a launch, as xrdp does:
    /// its session runs, as its clipboard has spoken, but the side does not start for a while. Windows
    /// starts it in its own time.
    private func waitsForLaunch(_ connection: Connection, seconds: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        var runsSince: Date?
        while connection.capture.report == nil, Date() < deadline {
            if connection.announcesWindows {
                runsSince = nil
            } else if let runsSince {
                if Date().timeIntervalSince(runsSince) >= startSeconds {
                    return true
                }
            } else if connection.report()?.rdpClipboardMessages?.isEmpty == false {
                runsSince = Date()
            }
            if connection.capture.waitForSession(seconds: min(0.25, startSeconds)) {
                return false
            }
        }
        return false
    }

    /// Runs the session on a thread of its own, as it blocks until the session ends.
    private func startSession(
        _ configuration: RDPConnectionConfiguration,
        capture: RemoteAppCapture,
        cancellation: RDPConnectionCancellation
    ) -> @Sendable () -> RDPConnectionReport? {
        let decodeQueue = RDPFrameDecodeQueue(
            shouldCancel: { cancellation.isCancelled },
            onDecoded: { presentation, _, _, _ in capture.record(presentation) },
            onDecodeFailed: { _, errorDescription in errorOutput("decode failed: \(errorDescription)") }
        )
        let start = Date()
        let log: @Sendable (String) -> Void = { line in
            output(String(format: "%7.3f ", Date().timeIntervalSince(start)) + line)
        }
        let liveReport = RDPLiveConnectionReport()
        Thread.detachNewThread {
            let report = RDPSessionClient().run(
                configuration: configuration,
                onGraphicsFrame: { frame in
                    // A frame that does not decode is reported as such, and the session goes on.
                    try decodeQueue.submitAndWait(
                        frame,
                        receivedAt: Date(),
                        shouldContinue: { cancellation.isCancelled == false }
                    ).requirePresented()
                },
                onRemoteAppReady: { session in
                    log("RemoteApp ready; windows come as \(session.isEnhanced ? "pictures of their own" : "parts of the desktop")")
                    capture.ready(session)
                },
                onRemoteAppEvent: { event in
                    log(event.summary)
                    capture.record(event)
                },
                liveReport: liveReport,
                cancellation: cancellation
            )
            decodeQueue.cancel()
            capture.ended(report)
        }
        return { liveReport.snapshot }
    }

    // MARK: Windows

    /// Waits for the list of the windows there before, launches the program and waits for its first
    /// window. A server that is not ready to launch gets it again, until the timeout.
    private func launchProgram(
        of configuration: RDPConnectionConfiguration,
        over connection: Connection,
        savingTo directory: URL
    ) throws {
        guard let program = configuration.remoteApp else {
            return
        }
        let capture = connection.capture
        let seconds = TimeInterval(configuration.timeoutSeconds)
        var firstLaunchDeadline: Date?
        var namedIDs: Set<UInt32> = []
        while true {
            // Without the list the tool could not tell its windows from others, so it launches none.
            let isListed = capture.waitForEarlierWindows(
                until: Date(timeIntervalSinceNow: seconds),
                announcesCompletion: { connection.announcesWindows }
            )
            guard isListed, let session = capture.session else {
                throw failure(
                    "the server did not list its windows within --timeout-seconds \(configuration.timeoutSeconds)",
                    of: capture,
                    savingTo: directory
                )
            }
            for window in capture.earlierWindows where namedIDs.insert(window.id).inserted {
                output("there before, stays open: \(window.summary)")
            }
            let launchDeadline = firstLaunchDeadline ?? Date(timeIntervalSinceNow: seconds)
            firstLaunchDeadline = launchDeadline
            _ = try session.launch(program)
            switch capture.waitForLaunch(until: Date(timeIntervalSinceNow: seconds)) {
            case .windowShown:
                return
            case let .refused(result)
                where (result.code == .hookNotLoaded || result.code == .sessionLocked) && Date() < launchDeadline:
                continue
            case let .refused(result):
                throw RemoteAppCaptureError.launchRefused(result)
            case .nothing:
                throw failure(
                    "no new window within --timeout-seconds \(configuration.timeoutSeconds)",
                    of: capture,
                    savingTo: directory
                )
            }
        }
    }

    /// Why the session has ended, or else `message` with the desktop's picture, which shows what a
    /// server without windows waits for, such as a logon.
    private func failure(_ message: String, of capture: RemoteAppCapture, savingTo directory: URL) -> any Error {
        if let report = capture.report {
            return RemoteAppCaptureError.connectionFailed(report.error ?? "the session ended at \(report.stage) with no window")
        }
        guard let desktop = capture.desktopImage(in: CIContext()) else {
            return RemoteAppCaptureError.noWindow(message)
        }
        let url = directory.appendingPathComponent("desktop.png")
        do {
            try RDPCommandLineImage.writePNG(desktop, to: url)
        } catch {
            return error
        }
        return RemoteAppCaptureError.noWindow(message + "; \(url.path) shows the desktop")
    }

    /// Waits `settleSeconds` for the pictures of the program's windows and the windows that follow
    /// the first, and saves a picture of each.
    private func saveWindows(of capture: RemoteAppCapture, settleSeconds: Int, to directory: URL) throws {
        _ = capture.wait(seconds: TimeInterval(settleSeconds)) { _ in false }
        let captures = capture.captures(in: CIContext())
        for captured in captures.pictures {
            let url = directory.appendingPathComponent(captured.window.pictureFileName)
            try RDPCommandLineImage.writePNG(captured.image, to: url)
            output("wrote \(url.path) (\(captured.image.width)x\(captured.image.height), \(captured.source.rawValue)): \(captured.window.summary)")
        }
        for window in captures.windowsWithoutOne {
            output("no picture: \(window.summary)")
        }
        guard captures.windowsWithoutOne.isEmpty else {
            throw RemoteAppCaptureError.noPicture(windowCount: captures.windowsWithoutOne.count)
        }
    }

    /// Closes the windows that came after the launch as their close buttons do, again each second
    /// until none is left: a window with a dialog open closes only after the dialog did.
    private func closeWindows(of capture: RemoteAppCapture) {
        guard let session = capture.session, capture.openWindows.isEmpty == false else {
            return
        }
        let deadline = Date(timeIntervalSinceNow: closeSeconds)
        var areClosed = false
        while areClosed == false, capture.report == nil, Date() < deadline {
            for window in RemoteAppCapture.closableWindows(among: capture.openWindows) {
                _ = session.perform(.close, onWindow: window.id)
            }
            areClosed = capture.waitForClosing(seconds: 1)
        }
        if areClosed {
            let stayingCount = capture.earlierWindows.count
            output("closed the program's windows" + (stayingCount == 0 ? "" : "; \(stayingCount) there before stay open"))
        } else if let report = capture.report {
            output("the session ended before the program's windows closed: \(report.error ?? report.stage)")
        } else {
            for window in capture.openWindows {
                output("still open: \(window.summary)")
            }
        }
    }

    static let usage = """
    Usage: RDPRemoteAppCapture --host <host> --program <path or ||alias> --output-directory <directory> [--arguments <arguments>] [--working-directory <directory>] [--settle-seconds 3] [--port 3389] [--username <name>] [--domain <domain>] [--password-env <env>] [--timeout-seconds 30] [--desktop-width 1280] [--desktop-height 720] [--scale 100] [--graphics-profile automatic|avcThinClient|avc420|legacy] [--hide-certificate-warnings] [--legacy-rsa-key-exchange never|fallback|always]

    Starts a program as a RemoteApp and prints what the server says of its windows.
    --settle-seconds after the program's first window shows, writes the picture of each of its
    windows as window-<id>.png, closes them and ends the session. Exits with 1 when one of them
    has no picture. Where the server sends only the desktop's picture, a window's picture is the
    part of it on the desktop, and shows what covers the window there.

    When the user's session was still open on the server, the windows it has stay open, with no
    picture taken. The program's are those that came after its launch, whichever program in the
    session they are of.
    """
}
