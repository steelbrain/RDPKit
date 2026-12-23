import CoreImage
import Foundation
import RDPCommandLineSupport
import RDPKit

private enum RemoteAppCaptureError: Error, CustomStringConvertible {
    case connectionFailed(String)
    case noWindow(String)
    case noPicture(windowCount: Int)

    var description: String {
        switch self {
        case let .connectionFailed(message), let .noWindow(message):
            message
        case let .noPicture(windowCount):
            "no picture of \(windowCount == 1 ? "a window" : "\(windowCount) windows") the server shows"
        }
    }
}

private enum RemoteAppCaptureTool {
    /// How long a window told to close has to go; one that asks about unsaved changes stays.
    static let closeSeconds = 10.0

    static func main() {
        if RDPCommandLineArguments.requestsHelp(CommandLine.arguments) {
            printUsage()
            exit(0)
        }
        // Lines as they come, also into a file or pipe.
        setvbuf(stdout, nil, _IOLBF, 0)
        do {
            let options = try RemoteAppCaptureOptions.parse(CommandLine.arguments)
            let outputDirectory = try options.requiredOutputDirectory()
            let configuration = try options.configuration()
            let capture = RemoteAppCapture()
            let cancellation = RDPConnectionCancellation()
            startSession(configuration, capture: capture, cancellation: cancellation)
            defer {
                cancellation.cancel()
            }
            let captureResult = Result {
                try saveWindows(of: capture, options: options, to: outputDirectory)
            }
            closeWindows(of: capture)
            // Tells the server the session is over before the process exits.
            cancellation.cancel()
            let report = capture.waitForReport()
            for warning in report.warnings {
                fputs("warning[\(warning.code)]: \(warning.message)\n", stderr)
            }
            try captureResult.get()
        } catch {
            fputs("\(String(describing: error))\n", stderr)
            if error is RDPCommandLineError {
                printUsage()
            }
            exit(1)
        }
    }

    /// Runs the session on a thread of its own, as it blocks until the session ends.
    private static func startSession(
        _ configuration: RDPConnectionConfiguration,
        capture: RemoteAppCapture,
        cancellation: RDPConnectionCancellation
    ) {
        let decodeQueue = RDPFrameDecodeQueue(
            shouldCancel: { cancellation.isCancelled },
            onDecoded: { presentation, _, _, _ in capture.record(presentation) },
            onDecodeFailed: { _, errorDescription in fputs("decode failed: \(errorDescription)\n", stderr) }
        )
        let start = Date()
        let log: @Sendable (String) -> Void = { line in
            print(String(format: "%7.3f ", Date().timeIntervalSince(start)) + line)
        }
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
                cancellation: cancellation
            )
            decodeQueue.cancel()
            capture.ended(report)
        }
    }

    /// Waits for the program's first window, then `--settle-seconds` for its picture and the
    /// windows that follow it, and saves a picture of each.
    private static func saveWindows(
        of capture: RemoteAppCapture,
        options: RemoteAppCaptureOptions,
        to directory: URL
    ) throws {
        let context = CIContext()
        guard capture.wait(seconds: TimeInterval(options.connection.timeoutSeconds), until: { !$0.isEmpty }) else {
            if let report = capture.report {
                throw RemoteAppCaptureError.connectionFailed(report.error ?? "the session ended at \(report.stage) with no window")
            }
            var message = "no window within --timeout-seconds \(options.connection.timeoutSeconds)"
            if let desktop = capture.desktopImage(in: context) {
                let url = directory.appendingPathComponent("desktop.png")
                try RDPCommandLineImage.writePNG(desktop, to: url)
                message += "; \(url.path) shows the desktop"
            }
            throw RemoteAppCaptureError.noWindow(message)
        }
        _ = capture.wait(seconds: TimeInterval(options.settleSeconds)) { _ in false }
        let captures = capture.captures(in: context)
        for captured in captures.pictures {
            let url = directory.appendingPathComponent(captured.window.pictureFileName)
            try RDPCommandLineImage.writePNG(captured.image, to: url)
            print("wrote \(url.path) (\(captured.image.width)x\(captured.image.height), \(captured.source.rawValue)): \(captured.window.summary)")
        }
        for window in captures.windowsWithoutOne {
            print("no picture: \(window.summary)")
        }
        guard captures.windowsWithoutOne.isEmpty else {
            throw RemoteAppCaptureError.noPicture(windowCount: captures.windowsWithoutOne.count)
        }
    }

    /// Closes the session's windows as their close buttons do, again each second until none is left:
    /// a window with a dialog open closes only after the dialog did. The server does not say which
    /// program a window is of, so those of a session joined close too.
    private static func closeWindows(of capture: RemoteAppCapture) {
        guard let session = capture.session, capture.shownWindows.isEmpty == false else {
            return
        }
        let deadline = Date(timeIntervalSinceNow: closeSeconds)
        var areClosed = false
        while areClosed == false, capture.report == nil, Date() < deadline {
            for window in RemoteAppCapture.closableWindows(among: capture.shownWindows) {
                session.perform(.close, onWindow: window.id)
            }
            areClosed = capture.wait(seconds: 1) { $0.isEmpty }
        }
        if areClosed {
            print("closed every window")
        } else if let report = capture.report {
            print("the session ended before every window closed: \(report.error ?? report.stage)")
        } else {
            for window in capture.shownWindows {
                print("still open: \(window.summary)")
            }
        }
    }

    private static func printUsage() {
        print("""
        Usage: RDPRemoteAppCapture --host <host> --program <path or ||alias> --output-directory <directory> [--arguments <arguments>] [--working-directory <directory>] [--settle-seconds 3] [--port 3389] [--username <name>] [--domain <domain>] [--password-env <env>] [--timeout-seconds 30] [--desktop-width 1280] [--desktop-height 720] [--scale 100] [--graphics-profile automatic|avcThinClient|avc420|legacy] [--hide-certificate-warnings] [--legacy-rsa-key-exchange never|fallback|always]

        Starts a program as a RemoteApp and prints what the server says of its windows.
        --settle-seconds after the first window shows, writes each window's picture as
        window-<id>.png, closes the windows and ends the session. Exits with 1 when a window
        has no picture. Where the server sends only the desktop's picture, a window's picture
        is the part of it on the desktop, and shows what covers the window there.

        It closes every window the session has. When the user's session was still open on the
        server, those are also the ones of programs already running in it.
        """)
    }
}

RemoteAppCaptureTool.main()
