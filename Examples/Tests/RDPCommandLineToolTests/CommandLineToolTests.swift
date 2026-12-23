import Foundation
import RDPCommandLineSupport
@testable import RDPFirstFrameCapture
@testable import RDPFrameBenchmark
import RDPKit
@testable import RDPPreflight
import Testing

@Test func connectionOptionsParseSharedFlagsAndLeaveToolFlags() throws {
    var cursor = RDPCommandLineArguments([
        "tool", "--host", "server", "--port", "3390", "--graphics-profile", "avc420", "--json",
    ])
    var options = RDPCommandLineConnectionOptions()
    var toolOptions: [String] = []
    while let option = cursor.nextOption() {
        if try options.parse(option, from: &cursor) == false {
            toolOptions.append(option)
        }
    }

    #expect(try options.requiredHost() == "server")
    #expect(options.port == 3390)
    #expect(options.graphicsCapabilityProfile == .avc420)
    #expect(toolOptions == ["--json"])
}

@Test func connectionOptionsReadPasswordFromEnvironment() throws {
    var options = RDPCommandLineConnectionOptions()
    #expect(try options.credentials(environment: [:]) == nil)

    options.username = "user"
    #expect(throws: RDPCommandLineError.missingCredential("--password-env is required when credentials are provided")) {
        try options.credentials(environment: [:])
    }

    options.passwordEnv = "RDP_PASSWORD"
    #expect(throws: RDPCommandLineError.missingPasswordEnv("RDP_PASSWORD")) {
        try options.credentials(environment: [:])
    }
    #expect(try options.credentials(environment: ["RDP_PASSWORD": "secret"])?.username == "user")
    #expect(throws: RDPCredentialValidationError.fieldTooLong(.password)) {
        try options.credentials(environment: ["RDP_PASSWORD": String(repeating: "p", count: 256)])
    }
}

@Test func firstFrameCaptureWaitsThirtySecondsByDefault() throws {
    let options = try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture"])

    #expect(options.settleSeconds == 30)
    #expect(options.connection.timeoutSeconds == 30)
}

@Test func firstFrameCaptureRunsUntilTheSettleWindowEnds() throws {
    let options = try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--host", "server"])

    // A frame limit would end the session before the settle window on a busy desktop.
    #expect(try options.configuration(environment: [:]).graphicsFrameCaptureLimit == nil)
}

@Test func firstFrameCaptureExplainsASettleWindowWithoutADecodedFrame() {
    // The settle window cancels the session, so the report's error is only "cancelled".
    var report = RDPSessionClient().dryRun(configuration: RDPConnectionConfiguration(host: "server"))
    report.status = "failure"
    report.stage = "rdp-graphics-dynamic-channel"
    report.error = "cancelled"

    let error = FirstFrameCaptureError.noDecodedFrame(report: report, lastDecodeFailure: "bad frame", settleSeconds: 30)

    #expect(error.description == "no frame decoded within --settle-seconds 30 "
        + "(stopped at rdp-graphics-dynamic-channel); last decode failure: bad frame")
}

@Test func firstFrameCaptureCanOverrideSettleWindow() throws {
    let options = try FirstFrameCaptureOptions.parse([
        "RDPFirstFrameCapture",
        "--settle-seconds", "45",
    ])

    #expect(options.settleSeconds == 45)
}

@Test func firstFrameCaptureCanRequestExplicitDesktopGeometry() throws {
    let options = try FirstFrameCaptureOptions.parse([
        "RDPFirstFrameCapture",
        "--desktop-width", "3456",
        "--desktop-height", "1908",
    ])

    #expect(options.connection.desktopWidth == 3456)
    #expect(options.connection.desktopHeight == 1908)
}

@Test func firstFrameCaptureRejectsDesktopGeometryOutsideProtocolLimits() {
    #expect(throws: RDPCommandLineError.invalidValue(option: "--desktop-width", value: "639", expected: "640...8192")) {
        try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--desktop-width", "639"])
    }
    #expect(throws: RDPCommandLineError.invalidValue(option: "--desktop-height", value: "8193", expected: "480...8192")) {
        try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--desktop-height", "8193"])
    }
}

@Test func toolsAskTheServerForAScale() throws {
    let options = try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--host", "rdp.example.com", "--scale", "200"])
    let configuration = try options.connection.configuration(credentials: nil, graphicsFrameCaptureLimit: 1)
    #expect(configuration.scaleFactors == RDPDisplayScaleFactors(desktopScaleFactor: 200, deviceScaleFactor: 180))

    let unscaled = try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--host", "rdp.example.com"])
    #expect(try unscaled.connection.configuration(credentials: nil, graphicsFrameCaptureLimit: 1).scaleFactors
        == RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100))

    for value in ["99", "501", "2x"] {
        #expect(throws: RDPCommandLineError.invalidValue(option: "--scale", value: value, expected: "a percentage in 100...500")) {
            try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--scale", value])
        }
    }
}

@Test func frameBenchmarkParsesSizes() throws {
    let args = try RDPFrameBenchmark.parseArguments([
        "RDPFrameBenchmark", "--desktop-size", "1920x1080", "--display-resize", "2768X1492",
    ])

    #expect(args.connection.desktopWidth == 1920)
    #expect(args.connection.desktopHeight == 1080)
    #expect(args.displayResize?.width == 2768)
    #expect(args.displayResize?.height == 1492)
}

@Test func frameBenchmarkRejectsSizesOutsideProtocolLimits() {
    // RDPConnectionConfiguration would otherwise clamp 320x200 to 640x480 without a word.
    #expect(throws: RDPCommandLineError.invalidValue(
        option: "--desktop-size",
        value: "320x200",
        expected: "<width>x<height> within 640...8192 x 480...8192"
    )) {
        try RDPFrameBenchmark.parseArguments(["RDPFrameBenchmark", "--desktop-size", "320x200"])
    }
    #expect(throws: RDPCommandLineError.invalidValue(
        option: "--display-resize",
        value: "100x100",
        expected: "<width>x<height> within 200...8192 x 200...8192"
    )) {
        try RDPFrameBenchmark.parseArguments(["RDPFrameBenchmark", "--display-resize", "100x100"])
    }
}

@Test func frameBenchmarkReportsWhyAProfileFailed() {
    var report = RDPSessionClient().dryRun(configuration: RDPConnectionConfiguration(host: "server"))
    report.status = "failure"
    report.error = "connection refused"

    let failed = RDPFrameBenchmark.captureOutcome(capturedFrameCount: 0, requestedFrameCount: 10, report: report)

    #expect(failed.status == "failure")
    #expect(failed.error == "captured 0 of 10 requested frames: connection refused")

    report.error = "cancelled"
    report.failure = .cancelled
    let stoppedAfterCapture = RDPFrameBenchmark.captureOutcome(
        capturedFrameCount: 10,
        requestedFrameCount: 10,
        report: report
    )
    #expect(stoppedAfterCapture.status == "success")
    #expect(stoppedAfterCapture.error == nil)

    report.status = "success"
    report.error = nil
    report.failure = nil
    let ended = RDPFrameBenchmark.captureOutcome(capturedFrameCount: 3, requestedFrameCount: 10, report: report)
    #expect(ended.status == "incomplete")
    #expect(ended.error == "captured 3 of 10 requested frames")
}

@Test func frameBenchmarkPeakMemoryIsNeverBelowItsSamples() {
    let start = ProcessSample(wallTime: Date(timeIntervalSince1970: 0), cpuTimeSeconds: 0, residentMemoryBytes: 1000)
    let end = ProcessSample(wallTime: Date(timeIntervalSince1970: 1), cpuTimeSeconds: 0, residentMemoryBytes: 3000)

    // The running peak began before `start` and saw nothing in between, as for a refused connection.
    let delta = measurementDelta(start: start, end: end, peakResidentMemoryBytes: 800)

    #expect(delta.residentMemoryDeltaBytes == 2000)
    #expect(delta.residentMemoryPeakDeltaBytes == 2000)
}

@Test func frameBenchmarkReportsDecodeStagesOnlyForTheStrategyThatTimesThem() {
    let rect = RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2)
    let frame = RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 0,
        codecID: 0,
        codecName: "surface-bgra",
        pixelFormat: 32,
        destinationRect: rect,
        regionRects: [rect],
        encodedVideoData: Data(),
        contentKind: .bitmap,
        decodedBitmapData: Data(repeating: 0xFF, count: 16),
        decodedBitmapBytesPerRow: 8
    )

    let pixelBuffer = RDPFrameBenchmark.benchmarkStrategy(.pixelBuffer, frames: [frame])
    let cgImage = RDPFrameBenchmark.benchmarkStrategy(.cgImage, frames: [frame])

    #expect(pixelBuffer.decodedFrameCount == 1)
    #expect(pixelBuffer.samplePreparationAverageMilliseconds != nil)
    #expect(cgImage.decodedFrameCount == 1)
    // decode(_:) does not time its stages, so 0 ms would be a made-up measurement.
    #expect(cgImage.samplePreparationAverageMilliseconds == nil)
    #expect(cgImage.videoToolboxAverageMilliseconds == nil)
    #expect(cgImage.imageConversionAverageMilliseconds == nil)
}

@Test func frameCountsStayWithinWhatASessionCaptures() throws {
    #expect(try parseArguments(["RDPPreflight", "--graphics-frames", "120"]).graphicsFrames == 120)
    // The benchmark's session asks for at least twice as many, as spares for frames it skips.
    #expect(try RDPFrameBenchmark.parseArguments(["RDPFrameBenchmark", "--frames", "60"]).frames == 60)

    // RDPConnectionConfiguration would otherwise clamp the session's frame limit to 120 without a word.
    #expect(throws: RDPCommandLineError.invalidValue(option: "--graphics-frames", value: "121", expected: "1...120")) {
        try parseArguments(["RDPPreflight", "--graphics-frames", "121"])
    }
    #expect(throws: RDPCommandLineError.invalidValue(option: "--frames", value: "61", expected: "1...60")) {
        try RDPFrameBenchmark.parseArguments(["RDPFrameBenchmark", "--frames", "61"])
    }
}

@Test func preflightRejectsWindowsClipboardTextThatCannotComeBackUnchanged() throws {
    let args = try parseArguments(["RDPPreflight", "--probe-windows-clipboard-text", "probe 1: a-b_c."])
    #expect(args.probeWindowsClipboardText == "probe 1: a-b_c.")

    // `set /p` drops leading spaces, so the clipboard would never match the probe.
    #expect(throws: RDPCommandLineError.invalidValue(
        option: "--probe-windows-clipboard-text",
        value: " probe",
        expected: "1...96 ASCII letters, digits, or \" -_:.\", not starting with a space"
    )) {
        try parseArguments(["RDPPreflight", "--probe-windows-clipboard-text", " probe"])
    }
}

/// A failure at a Server Redirection's target names that target and the redirection depth, in
/// text and JSON; the configured server's own report prints no depth.
@Test func preflightPrintsTheRedirectionDepthWhenARedirectionLedToTheTarget() throws {
    let configured = RDPSessionClient().dryRun(configuration: RDPConnectionConfiguration(host: "configured.example"))
    var redirected = configured
    redirected.target = "target.example:3389"
    redirected.redirectionDepth = 2
    let error = RDPConnectionError(.tls, description: "TLS handshake failed", report: redirected)
    let report = failureReport(args: nil, error: error)
    #expect(report.target == "target.example:3389")
    #expect(report.redirectionDepth == 2)

    func printedLines(_ report: RDPConnectionReport, json: Bool) throws -> [String] {
        var lines: [String] = []
        try printReport(report, json: json) { lines.append($0) }
        return lines
    }
    let lines = try printedLines(report, json: false)
    #expect(lines.prefix(4) == [
        "status: failure",
        "stage: x224-rdp-negotiation",
        "target: target.example:3389",
        "redirection depth: 2",
    ])
    #expect(try printedLines(configured, json: false).contains { $0.hasPrefix("redirection depth:") } == false)
    #expect(try printedLines(report, json: true).joined().contains("\"redirectionDepth\" : 2"))
}

/// The count of frame acknowledgements prints in text and JSON, ahead of the few kept in full.
@Test func preflightPrintsTheFrameAcknowledgementCount() throws {
    var report = RDPSessionClient().dryRun(configuration: RDPConnectionConfiguration(host: "server.example"))
    report.rdpGraphicsFrameAcknowledgeCount = 12
    report.rdpGraphicsFrameAcknowledgeHexes = ["01", "02"]

    var text: [String] = []
    try printReport(report, json: false) { text.append($0) }
    var json: [String] = []
    try printReport(report, json: true) { json.append($0) }

    let countLine = try #require(text.firstIndex(of: "rdp graphics frame acknowledge count: 12"))
    #expect(Array(text[countLine...].prefix(3)) == [
        "rdp graphics frame acknowledge count: 12",
        "rdp graphics frame acknowledge 1: 01",
        "rdp graphics frame acknowledge 2: 02",
    ])
    #expect(json.joined().contains("\"rdpGraphicsFrameAcknowledgeCount\" : 12"))
}

/// A failing graphics update prints which of its PDUs failed, how many it held and which one
/// its summaries start at: around the failing PDU, not at the update's first, in an update of
/// more than 64.
@Test func preflightPrintsWhereTheFailingUpdatesSummariesStart() throws {
    var report = RDPSessionClient().dryRun(configuration: RDPConnectionConfiguration(host: "server.example"))
    report.rdpGraphicsFailureUpdatePayloadHex = "00"
    report.rdpGraphicsFailureUpdateMessageIndex = 80
    report.rdpGraphicsFailureUpdateFirstMessageIndex = 48
    report.rdpGraphicsFailureUpdateMessageCount = 161

    var text: [String] = []
    try printReport(report, json: false) { text.append($0) }

    let indexLine = try #require(text.firstIndex(of: "rdp graphics failure update message index: 80"))
    #expect(Array(text[indexLine...].prefix(3)) == [
        "rdp graphics failure update message index: 80",
        "rdp graphics failure update message count: 161",
        "rdp graphics failure update first message index: 48",
    ])
}

/// RSA key exchange stays off unless asked for, as in RDPConnectionConfiguration, and every
/// tool passes the choice on.
@Test func connectionOptionsPassLegacyRSAKeyExchangeOn() throws {
    let defaults = try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--host", "server"])
    #expect(try defaults.configuration(environment: [:]).legacyRSAKeyExchange == .never)

    let capture = try FirstFrameCaptureOptions.parse([
        "RDPFirstFrameCapture", "--host", "server", "--legacy-rsa-key-exchange", "fallback",
    ])
    #expect(try capture.configuration(environment: [:]).legacyRSAKeyExchange == .fallback)
    let preflight = try parseArguments(["RDPPreflight", "--legacy-rsa-key-exchange", "always"])
    #expect(preflight.connection.legacyRSAKeyExchange == .always)
    let benchmark = try RDPFrameBenchmark.parseArguments(["RDPFrameBenchmark", "--legacy-rsa-key-exchange", "fallback"])
    #expect(benchmark.connection.legacyRSAKeyExchange == .fallback)

    #expect(throws: RDPCommandLineError.invalidValue(
        option: "--legacy-rsa-key-exchange",
        value: "yes",
        expected: "never|fallback|always"
    )) {
        try parseArguments(["RDPPreflight", "--legacy-rsa-key-exchange", "yes"])
    }
}

/// The text report says when the connection fell back to RSA key exchange, and only then.
@Test func preflightPrintsRSAKeyExchangeOnlyWhenUsed() throws {
    var report = RDPSessionClient().dryRun(configuration: RDPConnectionConfiguration(host: "server"))
    report.tlsProtocol = "tlsv12"
    func printedLines() throws -> [String] {
        var lines: [String] = []
        try printReport(report, json: false) { lines.append($0) }
        return lines
    }

    report.usedLegacyRSAKeyExchange = false
    #expect(try printedLines().contains("tls key exchange: RSA") == false)
    report.usedLegacyRSAKeyExchange = true
    let lines = try printedLines()
    let tlsLine = try #require(lines.firstIndex(of: "tls protocol: tlsv12"))
    #expect(lines[tlsLine + 1] == "tls key exchange: RSA")
}

@Test func connectionOptionsRejectPortZero() {
    #expect(throws: RDPCommandLineError.invalidValue(option: "--port", value: "0", expected: "1...65535")) {
        try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--port", "0"])
    }
}

@Test func firstFrameCaptureRejectsNonPositiveSettleWindow() {
    #expect(throws: RDPCommandLineError.invalidValue(
        option: "--settle-seconds",
        value: "0",
        expected: "a positive integer"
    )) {
        try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--settle-seconds", "0"])
    }
}

@Test func firstFrameCaptureRejectsUnknownAndValuelessOptions() {
    #expect(throws: RDPCommandLineError.unknownOption("--frames")) {
        try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--frames", "60"])
    }
    #expect(throws: RDPCommandLineError.missingValue("--output")) {
        try FirstFrameCaptureOptions.parse(["RDPFirstFrameCapture", "--output"])
    }
}

@Test func firstFrameCaptureRecordsLatestDecodedFrameAcrossThreads() async {
    let recorder = LatestDecodedFrameRecorder<Int>()

    await withTaskGroup(of: Void.self) { group in
        for value in 1 ... 60 {
            group.addTask { recorder.recordDecoded(value) }
        }
    }
    recorder.recordFailure("bad frame")

    #expect(recorder.snapshot.decodedFrameCount == 60)
    #expect(recorder.snapshot.latest != nil)
    #expect(recorder.snapshot.lastFailure == "bad frame")
}
