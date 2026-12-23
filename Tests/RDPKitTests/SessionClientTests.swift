import Foundation
@testable import RDPKit
import Testing

@Test func dryRunReportIncludesTargetCredentialsAndNegotiationBytes() {
    let credentials = RDPCredentials(username: "rdp-user", domain: "LAB", password: "secret")
    let configuration = RDPConnectionConfiguration(
        host: "192.0.2.10",
        port: 3390,
        credentials: credentials,
        timeoutSeconds: 5,
        hideCertificateWarnings: true
    )

    let report = RDPSessionClient().dryRun(configuration: configuration)

    #expect(report.status == "dry-run")
    #expect(report.stage == "x224-rdp-negotiation-request")
    #expect(report.target == "192.0.2.10:3390")
    #expect(report.username == "rdp-user")
    #expect(report.domain == "LAB")
    #expect(report.passwordConfigured)
    #expect(report.requestedProtocols == ["tls", "credssp"])
    #expect(report.requestHex == "03 00 00 13 0e e0 00 00 00 00 00 01 00 08 00 03 00 00 00")
    #expect(report.nextStage == "send negotiation request to server")
    #expect(report.error == nil)
}

@Test func dryRunCanRequestEarlyUserAuthorization() {
    let report = RDPSessionClient().dryRun(configuration: RDPConnectionConfiguration(
        host: "192.0.2.10",
        earlyUserAuthorizationEnabled: true
    ))

    #expect(report.requestedProtocols == ["tls", "credssp", "credssp-early-user-auth"])
    #expect(report.requestHex == "03 00 00 13 0e e0 00 00 00 00 00 01 00 08 00 0b 00 00 00")
}

@Test func connectionConfigurationClampsGraphicsFrameCaptureLimit() {
    #expect(RDPConnectionConfiguration(host: "example.test", graphicsFrameCaptureLimit: 0).graphicsFrameCaptureLimit == 1)
    #expect(RDPConnectionConfiguration(host: "example.test", graphicsFrameCaptureLimit: 999).graphicsFrameCaptureLimit == 120)
    #expect(RDPConnectionConfiguration(host: "example.test", graphicsFrameCaptureLimit: nil).graphicsFrameCaptureLimit == nil)
}

@Test func liveGraphicsUpdatesRecordOneRecentFrameForReports() {
    #expect(recordedGraphicsFrameLimit(targetFrameCount: nil) == 1)
    #expect(recordedGraphicsFrameLimit(targetFrameCount: 1) == 1)
    #expect(recordedGraphicsFrameLimit(targetFrameCount: 3) == 3)
}

@Test func liveGraphicsUpdatesBoundDiagnosticsForReports() {
    #expect(recordedGraphicsMessageLimit(targetFrameCount: nil) == 16)
    #expect(recordedGraphicsMessageLimit(targetFrameCount: 1) == 16)
    #expect(recordedGraphicsMessageLimit(targetFrameCount: 3) == 16)

    #expect(recordedGraphicsAcknowledgeLimit(targetFrameCount: nil) == 8)
    #expect(recordedGraphicsAcknowledgeLimit(targetFrameCount: 1) == 1)
    #expect(recordedGraphicsAcknowledgeLimit(targetFrameCount: 3) == 3)
}

@Test func connectionConfigurationClampsRequestedDesktopSize() {
    let small = RDPConnectionConfiguration(host: "example.test", desktopWidth: 1, desktopHeight: 1)
    let large = RDPConnectionConfiguration(host: "example.test", desktopWidth: 10000, desktopHeight: 10000)

    #expect(small.desktopWidth == 640)
    #expect(small.desktopHeight == 480)
    #expect(large.desktopWidth == 8192)
    #expect(large.desktopHeight == 8192)
}

@Test func connectionConfigurationNormalizesHostAndTimeout() {
    var configuration = RDPConnectionConfiguration(host: " example.test ", timeoutSeconds: -1)

    #expect(configuration.host == "example.test")
    #expect(configuration.timeoutSeconds == 1)

    // A connection clamps a timeout set after the initializer the same way.
    for timeoutSeconds in [0, -5] {
        configuration.timeoutSeconds = timeoutSeconds
        #expect(RDPClientConnection(configuration: configuration, callbacks: RDPSessionCallbacks())
            .configuration.timeoutSeconds == 1)
    }
}

@Test func connectionConfigurationClampsScaleFactorsAndDropsAnIgnoredPhysicalSize() throws {
    let defaults = RDPConnectionConfiguration(host: "example.test")
    let clamped = RDPConnectionConfiguration(
        host: "example.test",
        scaleFactors: RDPDisplayScaleFactors(desktopScaleFactor: 900, deviceScaleFactor: 150),
        physicalSize: RDPDisplayPhysicalSize(widthMillimeters: 600, heightMillimeters: 9)
    )
    let kept = try RDPConnectionConfiguration(
        target: RDPConnectionTarget(host: "example.test", portText: "3389"),
        desktopSize: RDPDesktopSize(width: 1280, height: 720),
        scaleFactors: RDPDisplayScaleFactors(desktopScaleFactor: 50, deviceScaleFactor: 100),
        physicalSize: RDPDisplayPhysicalSize(widthMillimeters: 600, heightMillimeters: 340)
    )

    #expect(defaults.scaleFactors == RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100))
    #expect(defaults.physicalSize == nil)
    #expect(clamped.scaleFactors == RDPDisplayScaleFactors(desktopScaleFactor: 500, deviceScaleFactor: 140))
    #expect(clamped.physicalSize == nil)
    #expect(kept.scaleFactors == RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100))
    #expect(kept.physicalSize == RDPDisplayPhysicalSize(widthMillimeters: 600, heightMillimeters: 340))
}

/// A monitor layout goes to a server that accepts extended client data blocks ([MS-RDPBCGR]
/// 2.2.1.3), also one wider than 8192 pixels: Windows 11 and gnome-remote-desktop 51 start
/// three 3840x2160 monitors at 11520x2160 (observed live).
@Test func connectionConfigurationSendsAMonitorLayoutWiderThan8192Pixels() throws {
    let layout = try RDPMonitorLayout(monitors: [
        .singlePrimary(width: 3840, height: 2160),
        RDPDisplayControlMonitorLayout(left: 3840, width: 3840, height: 2160),
    ])
    let wide = try RDPMonitorLayout(monitors: layout.monitors + [
        RDPDisplayControlMonitorLayout(left: -3840, width: 3840, height: 2160),
    ])
    var configuration = RDPConnectionConfiguration(host: "example.test", monitorLayout: wide)

    #expect(RDPConnectionConfiguration(host: "example.test").monitorLayout == nil)
    #expect(configuration.monitorLayout == wide)
    #expect(configuration.connectionMonitorLayout(extendedClientDataSupported: true) == wide)
    #expect(configuration.connectionMonitorLayout(extendedClientDataSupported: false) == nil)

    configuration.monitorLayout = layout
    #expect(configuration.connectionMonitorLayout(extendedClientDataSupported: true) == layout)
}

/// A layout of separate groups of monitors is dropped, by the initializer or, when set after it,
/// before the connection sends it: given one at connect, Windows 11 starts one monitor of their
/// bounding box (observed live).
@Test func connectionConfigurationDropsAMonitorLayoutOfSeparateGroups() throws {
    let group = try RDPMonitorLayout(monitors: [
        .singlePrimary(width: 1280, height: 720),
        RDPDisplayControlMonitorLayout(left: 1280, width: 1280, height: 720),
    ])
    let separateGroups = try RDPMonitorLayout(monitors: group.monitors + [
        RDPDisplayControlMonitorLayout(left: 3000, width: 1280, height: 720),
        RDPDisplayControlMonitorLayout(left: 4280, width: 1280, height: 720),
    ])
    var configuration = RDPConnectionConfiguration(host: "example.test", monitorLayout: group)

    #expect(RDPConnectionConfiguration(host: "example.test", monitorLayout: separateGroups).monitorLayout == nil)
    #expect(configuration.connectionMonitorLayout(extendedClientDataSupported: true) == group)

    configuration.monitorLayout = separateGroups
    #expect(configuration.connectionMonitorLayout(extendedClientDataSupported: true) == nil)
}

/// Client Core Data holds 15 UTF-16 code units before its terminator ([MS-RDPBCGR] 2.2.1.3.2);
/// licensing and rdpdr send the same name. A name set after init is made valid for the
/// connection too.
@Test(arguments: [
    ("Studio Mac", "Studio Mac"),
    ("  Studio Mac\n", "Studio Mac"),
    ("Studio\tMac", "StudioMac"),
    ("Conference-Room-Mac", "Conference-Room"),
    // Cut between characters, without a space left before the cut.
    ("ABCDEFGHIJKLMN\u{1F600}", "ABCDEFGHIJKLMN"),
    ("ABCDEFGHIJKLMN X", "ABCDEFGHIJKLMN"),
    ("Café-Ü", "Café-Ü"),
    ("", "RDPKIT"),
    ("\u{0}\u{7} ", "RDPKIT"),
])
func connectionConfigurationKeepsAValidClientName(given: String, clientName: String) throws {
    var configuration = try RDPConnectionConfiguration(
        target: RDPConnectionTarget(host: "example.test", portText: "3389"),
        desktopSize: RDPDesktopSize(width: 1280, height: 720),
        clientName: given
    )
    #expect(configuration.clientName == clientName)

    configuration.clientName = given
    #expect(RDPClientConnection(configuration: configuration, callbacks: RDPSessionCallbacks()).clientName == clientName)
    #expect(RDPConnectionConfiguration(host: "example.test").clientName == "RDPKIT")
}

@Test func connectionConfigurationBuildsFromValidatedTargetAndDesktopSize() throws {
    let target = try RDPConnectionTarget(host: " example.test ", portText: "3390")
    let desktopSize = try RDPDesktopSize(widthText: "1920", heightText: "1080")
    let credentials = RDPCredentials(username: "anees", password: "secret")

    let configuration = RDPConnectionConfiguration(
        target: target,
        credentials: credentials,
        timeoutSeconds: 12,
        hideCertificateWarnings: true,
        graphicsFrameCaptureLimit: nil,
        desktopSize: desktopSize,
        clipboardEnabled: false,
        audioPlaybackEnabled: true
    )

    #expect(configuration.host == "example.test")
    #expect(configuration.port == 3390)
    #expect(configuration.credentials == credentials)
    #expect(configuration.timeoutSeconds == 12)
    #expect(configuration.hideCertificateWarnings)
    #expect(configuration.graphicsFrameCaptureLimit == nil)
    #expect(configuration.desktopWidth == 1920)
    #expect(configuration.desktopHeight == 1080)
    #expect(configuration.clipboardEnabled == false)
    #expect(configuration.audioPlaybackEnabled)
    #expect(configuration.identity == RDPConnectionIdentity(
        host: "example.test",
        port: 3390,
        username: "anees"
    ))
    #expect(configuration.displayName == "anees@example.test:3390")
}

@Test func connectionConfigurationBuildsRequestedStaticVirtualChannels() {
    #expect(
        RDPConnectionConfiguration(
            host: "example.test",
            clipboardEnabled: false,
            audioPlaybackEnabled: false
        ).staticVirtualChannels == [.drdynvc]
    )
    #expect(
        RDPConnectionConfiguration(
            host: "example.test",
            clipboardEnabled: false,
            audioPlaybackEnabled: true
        ).staticVirtualChannels == [.drdynvc, .rdpdr, .rdpsnd]
    )
    #expect(
        RDPConnectionConfiguration(
            host: "example.test",
            clipboardEnabled: true,
            audioPlaybackEnabled: true
        ).staticVirtualChannels == [.drdynvc, .cliprdr, .rdpdr, .rdpsnd]
    )
    // Shared drives need rdpsnd as well as rdpdr, even with audio off.
    #expect(
        RDPConnectionConfiguration(
            host: "example.test",
            clipboardEnabled: false,
            audioPlaybackEnabled: false,
            sharedDrives: [RDPSharedDrive(name: "share", url: URL(fileURLWithPath: "/tmp"))]
        ).staticVirtualChannels == [.drdynvc, .rdpdr, .rdpsnd]
    )
}

@Test func connectionConfigurationCarriesGraphicsCapabilityProfile() throws {
    let target = try RDPConnectionTarget(host: "example.test", portText: "3390")
    let desktopSize = try RDPDesktopSize(widthText: "1920", heightText: "1080")

    let configuration = RDPConnectionConfiguration(
        target: target,
        graphicsFrameCaptureLimit: nil,
        desktopSize: desktopSize,
        graphicsCapabilityProfile: .avc420
    )

    #expect(configuration.graphicsCapabilityProfile == .avc420)
}

@Test func wireReceiveSampleConvertsBytesToMegabits() {
    let sample = RDPWireReceiveSample(
        byteCount: 125_000,
        receivedAt: Date(timeIntervalSince1970: 0)
    )

    #expect(sample.megabits == 1)
}

@Test func clientHonorsPreCancelledConnectionCancellation() {
    let cancellation = RDPConnectionCancellation()
    cancellation.cancel()

    let report = RDPSessionClient().run(
        configuration: RDPConnectionConfiguration(host: "example.test"),
        cancellation: cancellation
    )

    #expect(report.status == "failure")
    #expect(report.stage == "x224-rdp-negotiation")
    #expect(report.error == "cancelled")
}

@Test func connectionReportDerivesFirstFrameFromFrameList() {
    let frame = RDPGraphicsFrameSnapshot(
        frameID: 7,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: 32,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16),
        regionRects: [RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    )

    let report = RDPConnectionReport(
        status: "success",
        stage: "rdp-graphics-dynamic-channel",
        target: "example.test:3389",
        passwordConfigured: false,
        requestedProtocols: ["tls"],
        requestHex: "",
        rdpFastPathUpdateMessages: [
            RDPFastPathUpdateSummary(
                typeName: "fastpath-pointer-position",
                fragmentation: "single",
                compressed: false,
                byteCount: 4,
                pointerTypeName: "pointer-position"
            ),
        ],
        rdpGraphicsFrames: [frame],
        warnings: []
    )

    #expect(report.rdpGraphicsFrames == [frame])
    #expect(report.rdpGraphicsFirstFrame == frame)
    #expect(report.rdpFastPathUpdateMessages?.first?.typeName == "fastpath-pointer-position")
    #expect(frame.videoCodec == .h264)
    #expect(frame.videoByteCount == 4)
    #expect(frame.videoNalUnitTypes == [5])
}

@Test func connectionReportCarriesIssuedClientLicenseForPersistence() throws {
    let license = RDPStoredClientLicense(
        version: 0x0006_0001,
        scope: "localhost",
        companyName: "Microsoft Corporation",
        productID: "A02",
        licenseInfo: Data([0x30, 0x82, 0x01, 0x02])
    )
    let report = RDPConnectionReport(
        status: "success",
        stage: "rdp-server-activation",
        target: "example.test:3389",
        passwordConfigured: false,
        requestedProtocols: ["tls"],
        requestHex: "",
        rdpIssuedClientLicense: license,
        warnings: []
    )
    let encoded = try JSONEncoder().encode(report)
    let json = try #require(String(data: encoded, encoding: .utf8))

    #expect(report.rdpIssuedClientLicense == license)
    #expect(json.contains("\"rdpIssuedClientLicense\""))
    #expect(json.contains("\"licenseInfo\""))
}

@Test func graphicsPathDescriptionNamesAVC444VideoPath() {
    let frame = RDPGraphicsFrameSnapshot(
        frameID: 2,
        surfaceID: 0,
        codecID: RDPGFXCodecID.avc444v2,
        codecName: RDPGFXCodecID.name(for: RDPGFXCodecID.avc444v2),
        pixelFormat: 32,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 1280, bottom: 720),
        regionRects: [RDPFrameRect(left: 0, top: 0, right: 1280, bottom: 720)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    )

    let description = RDPGraphicsPathDescription.describe(
        selectedCapabilityVersion: RDPGFXCapabilityVersion.version107,
        selectedCapabilityFlags: RDPGFXCapabilityFlags.defaultVersion107,
        firstFrame: frame,
        updateMessages: nil
    )

    #expect(description == "RDPGFX v10.7 AVC thin-client flags=0x00000042 -> avc444v2/H.264")
}

/// A server whose newest RDPGFX version is below 10.7 confirms an older 10.x set; its flags read
/// as that version defines them (MS-RDPEGFX 2.2.3).
@Test(arguments: [
    (RDPGFXCapabilityVersion.version106, 0x20, "RDPGFX v10.6 AVC disabled flags=0x00000020"),
    (RDPGFXCapabilityVersion.version104, 0x42, "RDPGFX v10.4 AVC thin-client flags=0x00000042"),
    (RDPGFXCapabilityVersion.version103, 0x40, "RDPGFX v10.3 AVC thin-client flags=0x00000040"),
    (RDPGFXCapabilityVersion.version10, 0x22, "RDPGFX v10.0 AVC disabled flags=0x00000022"),
    (RDPGFXCapabilityVersion.version101, nil, "RDPGFX v10.1"),
    // 10.2 defines no AVC_THINCLIENT, and only 10.7 SCALEDMAP_DISABLE.
    (RDPGFXCapabilityVersion.version102, 0x40, "RDPGFX v10.2 flags=0x00000040"),
    (RDPGFXCapabilityVersion.version105, 0x80, "RDPGFX v10.5 flags=0x00000080"),
] as [(UInt32, UInt32?, String)])
func graphicsPathDescriptionNamesEachVersion10Confirm(version: UInt32, flags: UInt32?, expected: String) {
    let description = RDPGraphicsPathDescription.describe(
        selectedCapabilityVersion: version,
        selectedCapabilityFlags: flags,
        firstFrame: nil,
        updateMessages: nil
    )

    #expect(description == expected)
}

@Test func graphicsPathDescriptionNamesCaprogressiveUpdatePath() throws {
    var payload = Data()
    payload.appendLittleEndianUInt16(0)
    payload.appendLittleEndianUInt16(RDPGFXCodecID.caProgressive)
    payload.appendLittleEndianUInt32(12)
    payload.appendUInt8(32)
    payload.appendLittleEndianUInt32(1)
    payload.appendUInt8(0x00)
    let message = try RDPGFXHeader.parse(
        from: graphicsMessage(commandID: RDPGFXCommandID.wireToSurface2, payload: payload)
    )
    let summary = try RDPGFXMessageSummary.summarize(message)

    let description = RDPGraphicsPathDescription.describe(
        selectedCapabilityVersion: RDPGFXCapabilityVersion.version81,
        selectedCapabilityFlags: RDPGFXCapabilityFlags.defaultVersion81,
        firstFrame: nil,
        updateMessages: [summary]
    )

    #expect(description == "RDPGFX v8.1 AVC420 flags=0x00000012 -> rdpgfx-wire-to-surface-2 caprogressive")
}

@Test func graphicsPathDescriptionNamesCAVideoRemoteFXUpdatePath() {
    var summary = RDPGFXMessageSummary(typeName: "rdpgfx-wire-to-surface-1")
    summary.codecName = "cavideo"
    summary.cavideoTileCount = 2
    summary.cavideoTileSetEntropyAlgorithms = ["rlgr3"]

    let description = RDPGraphicsPathDescription.describe(
        selectedCapabilityVersion: RDPGFXCapabilityVersion.version81,
        selectedCapabilityFlags: RDPGFXCapabilityFlags.thinClient
            | RDPGFXCapabilityFlags.smallCache
            | RDPGFXCapabilityFlags.avc420Enabled,
        firstFrame: nil,
        updateMessages: [summary]
    )

    #expect(
        description == """
        RDPGFX v8.1 thin-client AVC420 flags=0x00000013 -> rdpgfx-wire-to-surface-1 cavideo remotefx tiles=2 entropy=rlgr3
        """.trimmingCharacters(in: .whitespacesAndNewlines)
    )
}

@Test func graphicsPathDescriptionPreservesCAVideoPathForDecodedBitmapFrame() {
    var summary = RDPGFXMessageSummary(typeName: "rdpgfx-wire-to-surface-1")
    summary.codecName = "cavideo"
    summary.cavideoTileCount = 1
    summary.cavideoTileSetEntropyAlgorithms = ["rlgr3"]
    let frame = RDPGraphicsFrameSnapshot(
        frameID: 4,
        surfaceID: 1,
        codecID: RDPGFXCodecID.uncompressed,
        codecName: "surface-bgra",
        pixelFormat: 32,
        destinationRect: RDPFrameRect(left: 10, top: 20, right: 74, bottom: 84),
        regionRects: [RDPFrameRect(left: 10, top: 20, right: 74, bottom: 84)],
        encodedVideoData: Data(),
        contentKind: .bitmap,
        decodedBitmapData: Data(repeating: 0x80, count: 64 * 64 * 4),
        decodedBitmapBytesPerRow: 64 * 4
    )
    let cases: [(version: UInt32, flags: UInt32, description: String)] = [
        (
            RDPGFXCapabilityVersion.version8,
            RDPGFXCapabilityFlags.thinClient,
            """
            RDPGFX v8 thin-client flags=0x00000001 -> rdpgfx-wire-to-surface-1 cavideo remotefx tiles=1 entropy=rlgr3 -> surface-bgra
            """.trimmingCharacters(in: .whitespacesAndNewlines)
        ),
        (
            RDPGFXCapabilityVersion.version81,
            RDPGFXCapabilityFlags.thinClient,
            """
            RDPGFX v8.1 thin-client flags=0x00000001 -> rdpgfx-wire-to-surface-1 cavideo remotefx tiles=1 entropy=rlgr3 -> surface-bgra
            """.trimmingCharacters(in: .whitespacesAndNewlines)
        ),
    ]

    for testCase in cases {
        let description = RDPGraphicsPathDescription.describe(
            selectedCapabilityVersion: testCase.version,
            selectedCapabilityFlags: testCase.flags,
            firstFrame: frame,
            updateMessages: [summary]
        )

        #expect(description == testCase.description)
    }
}

@Test func graphicsFrameSnapshotReportsHEVCVideoMetadata() {
    let frame = RDPGraphicsFrameSnapshot(
        frameID: 8,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "hevc-test",
        videoCodec: .hevc,
        pixelFormat: 32,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16),
        regionRects: [RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16)],
        encodedVideoData: Data([
            0x00, 0x00, 0x01, 0x40, 0x01,
            0x00, 0x00, 0x01, 0x42, 0x01,
            0x00, 0x00, 0x01, 0x44, 0x01,
            0x00, 0x00, 0x01, 0x26, 0x01,
        ])
    )

    #expect(frame.videoByteCount == 20)
    #expect(frame.videoNalUnitTypes == [32, 33, 34, 19])
}

@Test func stagedVideoCopyRejectsDestinationsOutsideCoordinateRange() {
    let frame = RDPGraphicsFrameSnapshot(
        frameID: 9,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 40_000, bottom: 10),
        regionRects: [RDPFrameRect(left: 0, top: 0, right: 40_000, bottom: 10)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    )
    let sourceRect = RDPGFXRect16(left: 0, top: 0, right: 40_000, bottom: 10)

    for x in [-1, Int(Int16.max)] {
        #expect(stagedVideoCopy(of: frame, sourceRect: sourceRect, offset: RDPGFXOffset(x: x, y: 0), surfaceID: 2) == nil)
    }
}

/// Regions that would take unbounded work to apply collapse into their bounding box; the
/// regions servers send, which cover each pixel about once, stay as they are.
@Test func videoRegionsCollapseWhenTooManyOrCoveringTheUpdateManyTimesOver() {
    let update = RDPFrameRect(left: 100, top: 0, right: 2148, bottom: 64)
    let pixels = (0 ..< rdpMaximumVideoRegionCount).map {
        RDPFrameRect(left: UInt16($0), top: 0, right: UInt16($0 + 1), bottom: 1)
    }
    #expect(pixels.boundedVideoRegions(within: update) == pixels)
    let onePixelMore = pixels + [RDPFrameRect(left: 2000, top: 63, right: 2001, bottom: 64)]
    #expect(onePixelMore.boundedVideoRegions(within: update) == [RDPFrameRect(left: 0, top: 0, right: 2001, bottom: 64)])

    let whole = RDPFrameRect(left: 100, top: 0, right: 2148, bottom: 64)
    let fourTimes = Array(repeating: whole, count: 4)
    #expect(fourTimes.boundedVideoRegions(within: update) == fourTimes)
    #expect((fourTimes + [RDPFrameRect(left: 100, top: 0, right: 101, bottom: 1)]).boundedVideoRegions(within: update) == [whole])
    // Only the area inside the update's right and bottom edges counts.
    let overhanging = Array(repeating: RDPFrameRect(left: 2147, top: 63, right: 65535, bottom: 65535), count: 8)
    #expect(overhanging.boundedVideoRegions(within: update) == overhanging)
}

/// An access unit for unmapped staging surface 2 at (0, 0)-(64, 16), with the 1,024 regions a
/// video update keeps at most, one pixel each.
private func stagingSurfaceVideo() -> RDPGraphicsFrameSnapshot {
    let regions = (0 ..< UInt16(rdpMaximumVideoRegionCount)).map {
        RDPFrameRect(left: $0 % 64, top: $0 / 64, right: $0 % 64 + 1, bottom: $0 / 64 + 1)
    }
    return RDPGraphicsFrameSnapshot(
        frameID: 9,
        surfaceID: 2,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 64, bottom: 16),
        regionRects: regions,
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    )
}

/// A frame of 64 access units for staging surface 2, each going on from the one before.
private func stagingSurfaceUpdates(_ video: RDPGraphicsFrameSnapshot = stagingSurfaceVideo()) -> RDPPendingGraphicsUpdates {
    var updates = RDPPendingGraphicsUpdates()
    for number in 1 ... 64 {
        var video = video
        video.videoUpdate = RDPVideoUpdate(number: number, previousNumber: number == 1 ? nil : number - 1, isKeyframe: number == 1)
        updates.append(.frame(video))
    }
    return updates
}

/// Copies of surface 2 as a session makes them, one after another, whose destinations had no
/// video before. Returns how many the updates took on.
@discardableResult
private func stage(_ copies: [RDPGFXSurfaceToSurfacePDU], in updates: inout RDPPendingGraphicsUpdates) throws -> Int {
    var lastUpdates: [UInt16: Int] = [:]
    var count = 0
    for copy in copies {
        guard let staged = try updates.stagedCopy(copy, after: lastUpdates[copy.destinationSurfaceID]) else {
            continue
        }
        updates.place(staged)
        lastUpdates[staged.surfaceID] = staged.lastUpdate
        count += 1
    }
    return count
}

/// The access units the copies placed.
private func stagedVideo(_ updates: RDPPendingGraphicsUpdates) -> [RDPGraphicsFrameSnapshot] {
    updates.inWireOrder.compactMap(\.video).filter { $0.stagingSurfaceID != nil }
}

/// A staged copy can list thousands of points, for each of a frame's 64 access units of 1,024
/// regions: what it carries of each one is worked out once, not again for every point. The
/// decoder decodes a unit at one place, so points apart from each other need its source.
@Test func stagedVideoCopiesAreMadeInTimeLinearInTheirPoints() throws {
    func copy(_ point: (Int) -> RDPGFXPoint16) -> RDPGFXSurfaceToSurfacePDU {
        RDPGFXSurfaceToSurfacePDU(
            sourceSurfaceID: 2,
            destinationSurfaceID: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1),
            destinationPoints: (0 ..< 65_535).map(point)
        )
    }
    var updates = stagingSurfaceUpdates()
    let started = Date()
    let apart = try stage([copy { RDPGFXPoint16(x: Int16($0 % 1_024), y: Int16($0 / 1_024)) }], in: &updates)
    #expect(apart == 0)
    let together = try stage([copy { _ in RDPGFXPoint16(x: 5, y: 7) }], in: &updates)
    #expect(together == 1)
    #expect(Date().timeIntervalSince(started) < 1)
    let staged = stagedVideo(updates)
    #expect(staged.count == 64)
    #expect(staged.allSatisfy {
        $0.surfaceID == 1
            && $0.destinationRect == RDPFrameRect(left: 5, top: 7, right: 69, bottom: 23)
            && $0.regionRects == [RDPFrameRect(left: 0, top: 0, right: 1, bottom: 1)]
    })
}

/// A copy of (63, 15)-(64, 16) to a point left of x = 63 or above y = 15 would move the access
/// unit's corner left of or above (0, 0), where the decoder can decode none.
@Test(arguments: [RDPGFXPoint16(x: 62, y: 15), RDPGFXPoint16(x: 63, y: 14)])
func aStagedVideoCopyThatWouldMoveItsUnitsOffTheSurfaceIsNotMade(point: RDPGFXPoint16) throws {
    let sourceRect = RDPGFXRect16(left: 63, top: 15, right: 64, bottom: 16)
    var updates = stagingSurfaceUpdates()
    for (point, count) in [(point, 0), (RDPGFXPoint16(x: 63, y: 15), 1)] {
        let copy = RDPGFXSurfaceToSurfacePDU(sourceSurfaceID: 2, destinationSurfaceID: 1, sourceRect: sourceRect, destinationPoints: [point])
        let staged = try stage([copy], in: &updates)
        #expect(staged == count)
    }
}

/// A frame can hold thousands of copies after its 64 access units of 1,024 regions. One whose
/// point does not put a placed unit where it is needs its source on the decoder, and is
/// checked before what it carries of the unit is worked out.
@Test func manyOnePointStagedVideoCopiesAreMadeInTimeLinearInTheirCount() throws {
    let copies = (0 ..< 4_032).map { index in
        RDPGFXSurfaceToSurfacePDU(
            sourceSurfaceID: 2,
            destinationSurfaceID: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 16),
            destinationPoints: [RDPGFXPoint16(x: Int16(index % 64), y: Int16(index / 64))]
        )
    }
    var updates = stagingSurfaceUpdates()
    let started = Date()
    let count = try stage(copies, in: &updates)
    #expect(Date().timeIntervalSince(started) < 2)
    // The first copy places every unit where it was, with all its regions.
    #expect(count == 1)
    let staged = stagedVideo(updates)
    #expect(staged.count == 64)
    #expect(staged.allSatisfy {
        $0.destinationRect == RDPFrameRect(left: 0, top: 0, right: 64, bottom: 16)
            && $0.regionRects == stagingSurfaceVideo().regionRects
    })
}

/// A frame's staged copies carry at most 4,096 access units in all, as many as updates a frame
/// may hold: 64 copies of 64 units each, whether each copy adds its regions to the units the
/// first one placed or places them on a surface of its own. Past that, thousands of copies
/// held the session thread for minutes and their regions took gigabytes. The units here have
/// one region each, as the count does not depend on regions, to keep the test fast.
@Test(arguments: [false, true])
func stagedVideoCopiesCarryAtMostAFramesUpdateCountOfAccessUnits(toSurfaces: Bool) throws {
    var video = stagingSurfaceVideo()
    video.regionRects = [RDPFrameRect(left: 0, top: 0, right: 1, bottom: 1)]
    let copies = (0 ..< 65).map { index in
        RDPGFXSurfaceToSurfacePDU(
            sourceSurfaceID: 2,
            destinationSurfaceID: toSurfaces ? UInt16(3 + index) : 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 16),
            destinationPoints: [RDPGFXPoint16(x: 0, y: 0)]
        )
    }
    var updates = stagingSurfaceUpdates(video)
    let count = try stage(copies.dropLast(), in: &updates)
    #expect(count == 64)
    #expect(stagedVideo(updates).count == (toSurfaces ? 64 * 64 : 64))

    // A deletion in between counts none of them anew.
    updates.settle(beforeDeleting: 9, held: []) { $0 }
    let error = #expect(throws: RDPConnectionError.self) {
        try stage([copies[64]], in: &updates)
    }
    #expect(error?.description == "server sent staged video copies of more than 4096 access units without ending the frame")
}

private func pendingCopy(of sourceID: UInt16, to surfaceID: UInt16) -> RDPPendingGraphicsUpdate {
    let rect = RDPFrameRect(left: 0, top: 0, right: 8, bottom: 8)
    var frame = RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: surfaceID,
        codecID: 0,
        codecName: "surface-copy",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: rect,
        regionRects: [],
        encodedVideoData: Data(),
        contentKind: .surfaceCopy
    )
    frame.surfaceCopy = RDPGraphicsSurfaceCopy(
        source: .surface(sourceID),
        destination: .surface(surfaceID),
        blocks: [.init(source: rect, destination: rect)]
    )
    return .frame(frame)
}

/// A frame can copy to a surface, delete it and make it again thousands of times. What each
/// deletion drops is gone, or it would take gigabytes that no limit counts, and a deletion takes
/// no longer for what the ones before it dropped.
@Test func updatesDroppedByDeletionsAreNotKept() {
    var updates = RDPPendingGraphicsUpdates()
    let started = threadCPUTime()
    for _ in 0 ..< 4_000 {
        for _ in 0 ..< 10 {
            updates.append(pendingCopy(of: 2, to: 1))
        }
        updates.settle(beforeDeleting: 1, held: []) { $0 }
        updates.append(.deletedSurface(1))
    }
    #expect(threadCPUTime() - started < .seconds(3))
    #expect(updates.count == 4_000)
    #expect(updates.inWireOrder.count == updates.count)
}

/// What writes a deleted surface stays for the copies out of it that are left, and no others.
@Test(arguments: [false, true])
func updatesOfADeletedSurfaceStayForItsReaders(readerIsDropped: Bool) {
    var updates = RDPPendingGraphicsUpdates()
    updates.append(pendingCopy(of: 1, to: 2))
    updates.append(pendingCopy(of: 2, to: 3))
    updates.append(pendingCopy(of: 1, to: 2))
    if readerIsDropped {
        updates.settle(beforeDeleting: 3, held: []) { $0 }
        #expect(updates.count == 2)
    }
    updates.settle(beforeDeleting: 2, held: []) { $0 }
    #expect(updates.inWireOrder.map(\.writtenSurfaceID) == (readerIsDropped ? [] : [2, 3]))
    #expect(updates.count == updates.inWireOrder.count)

    // A surface made under the same ID has only its own.
    updates.append(pendingCopy(of: 1, to: 2))
    updates.settle(beforeDeleting: 2, held: []) { $0 }
    #expect(updates.inWireOrder.map(\.writtenSurfaceID) == (readerIsDropped ? [] : [2, 3]))
}

/// What a surface's video covers in a frame grows with its updates and the copies that bring it.
@Test func aSurfacesPendingVideoCoversWhatItsCopiesBring() throws {
    func video(_ number: Int, top: UInt16) -> RDPPendingGraphicsUpdate {
        var video = stagingSurfaceVideo()
        video.regionRects = [RDPFrameRect(left: 0, top: top, right: 64, bottom: top + 8)]
        video.videoUpdate = RDPVideoUpdate(number: number, previousNumber: number == 1 ? nil : number - 1, isKeyframe: number == 1)
        return .frame(video)
    }
    func half(left: UInt16) -> RDPGFXSurfaceToSurfacePDU {
        RDPGFXSurfaceToSurfacePDU(
            sourceSurfaceID: 2,
            destinationSurfaceID: 1,
            sourceRect: RDPGFXRect16(left: left, top: 0, right: left + 32, bottom: 16),
            destinationPoints: [RDPGFXPoint16(x: Int16(left), y: 0)]
        )
    }
    var updates = RDPPendingGraphicsUpdates()
    #expect(updates.videoRegions(ofSurface: 2).isEmpty)
    updates.append(video(1, top: 0))
    #expect(updates.videoRegions(ofSurface: 2) == [RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 8)])

    try stage([half(left: 0)], in: &updates)
    #expect(updates.videoRegions(ofSurface: 1) == [RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 8)])
    try stage([half(left: 32)], in: &updates)
    #expect(updates.videoRegions(ofSurface: 1).count == 2)

    updates.append(video(2, top: 8))
    #expect(updates.videoRegions(ofSurface: 2).count == 2)
}

/// gnome-remote-desktop copies each damage rectangle of its staging surface with a
/// SurfaceToSurface of its own; each copy carries the access unit's part inside it.
@Test func stagedVideoCopyCarriesTheRegionsInsideTheCopiedRectangle() throws {
    let frame = RDPGraphicsFrameSnapshot(
        frameID: 9,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 8, top: 4, right: 72, bottom: 36),
        regionRects: [
            RDPFrameRect(left: 0, top: 0, right: 16, bottom: 8),
            RDPFrameRect(left: 32, top: 16, right: 64, bottom: 32),
        ],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    )

    let staged = try #require(stagedVideoCopy(
        of: frame,
        sourceRect: RDPGFXRect16(left: 40, top: 20, right: 56, bottom: 36),
        offset: RDPGFXOffset(x: 10, y: 10),
        surfaceID: 0
    ))
    #expect(staged.surfaceID == 0)
    #expect(staged.destinationRect == RDPFrameRect(left: 18, top: 14, right: 82, bottom: 46))
    #expect(staged.regionRects == [RDPFrameRect(left: 32, top: 16, right: 48, bottom: 32)])
    #expect(staged.encodedVideoData == frame.encodedVideoData)
    // A copy outside every region carries none of the access unit.
    #expect(stagedVideoCopy(
        of: frame,
        sourceRect: RDPGFXRect16(left: 8, top: 20, right: 24, bottom: 36),
        offset: RDPGFXOffset(x: 0, y: 0),
        surfaceID: 0
    ) == nil)
}
