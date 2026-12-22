import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import RDPCommandLineSupport
import RDPKit
@testable import RDPRemoteAppCapture
import Testing

@Test func remoteAppCaptureLaunchesTheProgramWithItsArguments() throws {
    let options = try RemoteAppCaptureOptions.parse([
        "RDPRemoteAppCapture", "--host", "server", "--program", "||WordPad", "--arguments", "/p a.rtf",
        "--working-directory", "C:\\Texts", "--output-directory", "out", "--settle-seconds", "5",
    ])
    let configuration = try options.configuration(environment: [:])

    #expect(configuration.remoteApp == RDPRemoteApp(program: "||WordPad", arguments: "/p a.rtf", workingDirectory: "C:\\Texts"))
    #expect(configuration.graphicsFrameCaptureLimit == nil)
    // Weston ends a session without the clipboard's channel.
    #expect(configuration.clipboardEnabled)
    #expect(configuration.clipboardFetchesRemoteCopies == false)
    #expect(try options.requiredOutputDirectory().lastPathComponent == "out")
    #expect(options.settleSeconds == 5)
}

@Test func remoteAppCaptureNeedsAProgramAndADirectory() throws {
    let options = try RemoteAppCaptureOptions.parse(["RDPRemoteAppCapture", "--host", "server"])

    #expect(throws: RDPCommandLineError.missingRequiredOption("--program")) {
        try options.configuration(environment: [:])
    }
    #expect(throws: RDPCommandLineError.missingRequiredOption("--output-directory")) {
        try options.requiredOutputDirectory()
    }
    #expect(throws: RDPCommandLineError.unknownOption("--output")) {
        try RemoteAppCaptureOptions.parse(["RDPRemoteAppCapture", "--output", "a.png"])
    }
}

private func shownWindow(_ id: UInt32, x: Int32 = 0, y: Int32 = 0, width: UInt32 = 4, height: UInt32 = 4) -> RDPRemoteAppWindow {
    var window = RDPRemoteAppWindow(id: id)
    window.showState = .normal
    window.origin = RDPRemoteAppPoint(x: x, y: y)
    window.size = RDPRemoteAppSize(width: width, height: height)
    window.visibleRegion = [RDPRemoteAppRect(left: 0, top: 0, right: Int32(width), bottom: Int32(height))]
    return window
}

/// A picture in one color, or with each pixel's column and row in red and green.
private func presentation(
    width: UInt16,
    height: UInt16,
    windowID: UInt64? = nil,
    blue: UInt8 = 0
) throws -> RDPDecodedFramePresentation {
    var created: CVPixelBuffer?
    CVPixelBufferCreate(nil, Int(width), Int(height), kCVPixelFormatType_32BGRA, nil, &created)
    let imageBuffer = try #require(created)
    CVPixelBufferLockBaseAddress(imageBuffer, [])
    let base = try #require(CVPixelBufferGetBaseAddress(imageBuffer)).assumingMemoryBound(to: UInt8.self)
    for y in 0 ..< Int(height) {
        for x in 0 ..< Int(width) {
            let pixel = base + y * CVPixelBufferGetBytesPerRow(imageBuffer) + x * 4
            pixel[0] = blue
            pixel[1] = UInt8(y * 10)
            pixel[2] = UInt8(x * 10)
            pixel[3] = 0xFF
        }
    }
    CVPixelBufferUnlockBaseAddress(imageBuffer, [])
    return RDPDecodedFramePresentation(
        frame: RDPGraphicsFrameSnapshot(
            frameID: nil,
            surfaceID: 0,
            codecID: 0,
            codecName: "test",
            pixelFormat: 0,
            windowMapping: windowID.map { RDPGraphicsWindowMapping(windowID: $0, width: width, height: height) },
            destinationRect: RDPFrameRect(left: 0, top: 0, right: width, bottom: height),
            regionRects: [],
            encodedVideoData: Data()
        ),
        imageBuffer: imageBuffer
    )
}

/// Rows of RGBA pixels from the top.
private func pixels(of image: CGImage) throws -> [[[UInt8]]] {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let context = try #require(CGContext(
        data: &bytes,
        width: image.width,
        height: image.height,
        bitsPerComponent: 8,
        bytesPerRow: image.width * 4,
        space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return (0 ..< image.height).map { y in
        (0 ..< image.width).map { x in Array(bytes[(y * image.width + x) * 4 ..< (y * image.width + x) * 4 + 4]) }
    }
}

private func uncorrectedContext() -> CIContext {
    CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
}

/// A window half off the desktop, with a visible region of two parts, keeps its size and is clear
/// where it does not show.
@Test func remoteAppCaptureCutsAWindowOutOfTheDesktop() throws {
    let desktop = try #require(try RDPCommandLineImage.image(of: presentation(width: 12, height: 8), in: uncorrectedContext()))
    var window = shownWindow(7, x: -2, y: 3)
    window.visibleRegion = [
        RDPRemoteAppRect(left: 0, top: 0, right: 4, bottom: 2),
        RDPRemoteAppRect(left: 3, top: 2, right: 4, bottom: 4),
    ]

    let image = try #require(RemoteAppCapture.image(of: window, cutFrom: desktop, monitors: []))
    let clear: [UInt8] = [0, 0, 0, 0]
    #expect(try pixels(of: image) == [
        [clear, clear, [0, 30, 0, 255], [10, 30, 0, 255]],
        [clear, clear, [0, 40, 0, 255], [10, 40, 0, 255]],
        [clear, clear, clear, [10, 50, 0, 255]],
        [clear, clear, clear, [10, 60, 0, 255]],
    ])

    window.origin.x = 12
    #expect(RemoteAppCapture.image(of: window, cutFrom: desktop, monitors: []) == nil)
    window.origin.x = 0
    window.visibleRegion = []
    #expect(RemoteAppCapture.image(of: window, cutFrom: desktop, monitors: []) == nil)
}

/// The windows shown each get their own picture where the server sent one, and their part of the
/// desktop's otherwise; hidden, minimized and deleted ones get none.
@Test func remoteAppCaptureTakesThePictureOfEachWindowShown() throws {
    let capture = RemoteAppCapture()
    var hidden = shownWindow(3)
    hidden.showState = .hidden
    var minimized = shownWindow(4)
    minimized.showState = .minimized
    for window in [shownWindow(1), shownWindow(2, x: 1, y: 1), hidden, minimized, shownWindow(5, width: 0), shownWindow(6)] {
        capture.record(.windowCreated(window))
    }
    capture.record(.windowDeleted(id: 6))
    try capture.record(presentation(width: 12, height: 8))
    try capture.record(presentation(width: 4, height: 4, windowID: 1, blue: 200))
    try capture.record(presentation(width: 4, height: 4, windowID: 9, blue: 100))

    let captures = capture.captures(in: uncorrectedContext())
    #expect(captures.map(\.window.id) == [1, 2])
    #expect(captures.map(\.source) == [.ownPicture, .desktopPicture])
    #expect(try pixels(of: captures[0].image)[0][0] == [0, 0, 200, 255])
    #expect(try pixels(of: captures[1].image)[0][0] == [10, 10, 0, 255])
    #expect(capture.desktopImage(in: uncorrectedContext())?.width == 12)
}

@Test func remoteAppCaptureClosesADialogBeforeItsOwner() {
    var dialog = shownWindow(2)
    dialog.ownerID = 1
    var topLevel = shownWindow(3)
    // xrdp names its root window, which the client is not sent.
    topLevel.ownerID = 0x221

    #expect(RemoteAppCapture.closableWindows(among: [shownWindow(1), dialog, topLevel]).map(\.id) == [2, 3])
    #expect(RemoteAppCapture.closableWindows(among: [shownWindow(1), topLevel]).map(\.id) == [1, 3])
}

@Test func remoteAppCaptureStopsWaitingWhenTheSessionEnds() async {
    let capture = RemoteAppCapture()
    #expect(capture.wait(seconds: 0.01) { !$0.isEmpty } == false)
    let waited = Task.detached { capture.wait(seconds: 60) { !$0.isEmpty } }
    capture.record(.windowCreated(shownWindow(1)))
    #expect(await waited.value)

    let ended = Task.detached { capture.wait(seconds: 60) { $0.isEmpty } }
    capture.ended(RDPConnectionReport(
        status: "failure",
        stage: "receive",
        target: "server",
        passwordConfigured: false,
        requestedProtocols: [],
        requestHex: "",
        warnings: []
    ))
    #expect(await ended.value == false)
    #expect(capture.waitForReport().stage == "receive")
}

/// What the server names a window goes neither into a path nor unescaped to the terminal.
@Test func remoteAppCaptureQuotesWhatTheServerSays() {
    var window = shownWindow(0x1F, x: -5, y: 7)
    window.title = "../\u{1B}[2J\"x\"\n"

    #expect(window.pictureFileName == "window-1f.png")
    #expect(RDPRemoteAppEvent.windowCreated(window).summary
        == #"window created: 0x1f "../\u{1B}[2J\"x\"\n" normal at -5,7 size 4x4 style 0x0/0x0"#)
    #expect(RDPRemoteAppEvent.launchCompleted(RDPRemoteAppLaunchResult(program: "a", code: .fileNotFound, systemError: 2)).summary
        == #"launch of "a": RAIL_EXEC_E_FILE_NOT_FOUND, system error 2"#)
    #expect(RDPRemoteAppEvent.windowOrderChanged([2, 1]).summary == "windows from front to back: 0x2 0x1")
    #expect(RDPRemoteAppEvent.activeWindowChanged(id: nil).summary == "active window: none of the session's")
}
