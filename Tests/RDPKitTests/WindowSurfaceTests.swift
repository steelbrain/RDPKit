import CoreMedia
import CoreVideo
import Foundation
@testable import RDPKit
import Testing

// Surfaces mapped to RemoteApp windows ([MS-RDPEGFX] 2.2.2.20, 2.2.2.23), from the server's PDUs
// through a session and the decode queue to the pictures a client shows.

// MARK: PDUs

@Test func parsesSurfaceToWindowMappings() throws {
    let plain = graphicsHeader(mapToWindow(surface: 7, window: 0x0102_0304_0506_0708, width: 640, height: 480))
    let map = try RDPGFXMapSurfaceToWindowPDU.parse(from: plain)
    #expect(map.surfaceID == 7)
    #expect(map.windowID == 0x0102_0304_0506_0708)
    #expect(map.mappedWidth == 640)
    #expect(map.mappedHeight == 480)
    #expect(map.targetSize == nil)

    let scaled = graphicsHeader(mapToWindow(surface: 7, window: 9, width: 640, height: 480, target: (320, 200)))
    let scaledMap = try RDPGFXMapSurfaceToWindowPDU.parse(from: scaled)
    #expect(scaledMap.windowID == 9)
    #expect(scaledMap.targetSize?.width == 320)
    #expect(scaledMap.targetSize?.height == 200)

    for (header, typeName) in [
        (plain, "rdpgfx-map-surface-to-window"),
        (scaled, "rdpgfx-map-surface-to-scaled-window"),
    ] {
        let summary = try RDPGFXMessageSummary.summarize(header)
        #expect(summary.typeName == typeName)
        #expect(summary.surfaceID == 7)
        #expect(summary.windowID == (header == plain ? 0x0102_0304_0506_0708 : 9))
        #expect(summary.width == 640)
        #expect(summary.height == 480)
    }
}

/// Each PDU has one size: 18 bytes after the header, 26 with a target.
@Test(arguments: [
    (RDPGFXCommandID.mapSurfaceToWindow, 17),
    (RDPGFXCommandID.mapSurfaceToWindow, 19),
    (RDPGFXCommandID.mapSurfaceToWindow, 26),
    (RDPGFXCommandID.mapSurfaceToScaledWindow, 18),
    (RDPGFXCommandID.mapSurfaceToScaledWindow, 25),
    (RDPGFXCommandID.mapSurfaceToScaledWindow, 27),
])
func rejectsSurfaceToWindowMappingsOfAnotherSize(commandID: UInt16, byteCount: Int) {
    #expect(throws: (any Error).self) {
        try RDPGFXMapSurfaceToWindowPDU.parse(from: graphicsHeader(graphicsMessage(
            commandID: commandID,
            payload: Data(repeating: 1, count: byteCount)
        )))
    }
}

/// The mapped size is a part of the surface, and a target is no larger than a desktop can be.
@Test(arguments: [
    (surface: UInt16(1), width: UInt32(9), height: UInt32(8), target: (UInt32, UInt32)?.none),
    (surface: 1, width: 8, height: 9, target: nil),
    (surface: 1, width: .max, height: .max, target: nil),
    (surface: 2, width: 8, height: 8, target: nil),
    (surface: 1, width: 8, height: 8, target: (32_767, 1)),
    (surface: 1, width: 8, height: 8, target: (1, .max)),
])
func compositorRejectsWindowMappingsItCannotShow(surface: UInt16, width: UInt32, height: UInt32, target: (UInt32, UInt32)?) throws {
    let compositor = RDPGFXSurfaceCompositor()
    try compositor.apply(createSurface(1, width: 8, height: 8))
    try compositor.apply(mapToWindow(surface: 1, window: 5, width: 8, height: 8))

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.apply(mapToWindow(surface: surface, window: 6, width: width, height: height, target: target))
    }
    // The mapping it had stays.
    #expect(compositor.windowMapping(surfaceID: 1) == RDPGraphicsWindowMapping(windowID: 5, width: 8, height: 8))
}

/// A window of no size, mapped or target, shows nothing until it has one.
@Test(arguments: [
    (width: UInt32(0), height: UInt32(2), target: (UInt32, UInt32)?.none),
    (width: 2, height: 0, target: nil),
    (width: 2, height: 2, target: (0, 2)),
    (width: 2, height: 2, target: (2, 0)),
])
func anEmptyWindowShowsNothing(width: UInt32, height: UInt32, target: (UInt32, UInt32)?) throws {
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 2, height: 2),
            fill(1, red),
            mapToWindow(surface: 1, window: 5, width: 2, height: 2),
        ],
        [mapToWindow(surface: 1, window: 5, width: width, height: height, target: target)],
        [fill(1, green)],
        [mapToWindow(surface: 1, window: 5, width: 2, height: 2)],
    ])

    #expect(session.pictures.map(\.frame.frameID) == [1, 4])
    #expect(session.pictures.last?.pixels.allSatisfy { $0 == green } == true)
}

/// A few bytes map a tiny surface to a window as large as a desktop, so the pictures are bounded
/// together: 16,384 x 16,384 pixels are the whole gigabyte.
@Test func compositorBoundsThePicturesOfAllWindows() throws {
    let compositor = RDPGFXSurfaceCompositor()
    for surface: UInt16 in 1 ... 3 {
        try compositor.apply(createSurface(surface, width: 8, height: 8))
    }
    try compositor.apply(mapToWindow(surface: 1, window: 1, width: 8, height: 8, target: (16_384, 16_384)))
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.apply(mapToWindow(surface: 2, window: 2, width: 1, height: 1))
    }
    // Another surface for the same window takes the place of its picture.
    try compositor.apply(mapToWindow(surface: 2, window: 1, width: 8, height: 8, target: (16_384, 16_384)))
    #expect(compositor.windowMapping(surfaceID: 1) == nil)
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.apply(mapToWindow(surface: 3, window: 3, width: 8, height: 8))
    }
    try compositor.apply(deleteSurface(2))
    try compositor.apply(mapToWindow(surface: 3, window: 3, width: 8, height: 8))
    #expect(compositor.windowMapping(surfaceID: 3)?.windowID == 3)
}

// MARK: Windows beside the output

@Test func windowsShowInPicturesOfTheirOwnBesideTheDesktop() throws {
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 8, height: 8),
            mapToOutput(1),
            fill(1, blue),
            createSurface(2, width: 4, height: 4, format: RDPGFXPixelFormat.xrgb8888),
            fill(2, red),
            mapToWindow(surface: 2, window: 0x1_0000_0002, width: 4, height: 4),
            createSurface(3, width: 4, height: 4),
            fill(3, green),
            fill(3, white, RDPGFXRect16(left: 1, top: 0, right: 2, bottom: 1)),
            mapToWindow(surface: 3, window: 3, width: 3, height: 2),
        ],
        // Later updates of each show nothing of the others.
        [fill(1, white, RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1))],
        [fill(3, blue, RDPGFXRect16(left: 2, top: 1, right: 4, bottom: 4))],
    ])

    #expect(session.pictures.map(\.frame.windowMapping?.windowID) == [nil, 0x1_0000_0002, 3, nil, 3])
    #expect(session.pictures.map(\.frame.frameID) == [1, 1, 1, 2, 3])
    let desktop = session.pictures[0]
    #expect(desktop.size == [8, 8])
    #expect(desktop.pixels.allSatisfy { $0 == blue })
    #expect(session.pictures[1].size == [4, 4])
    #expect(session.pictures[1].pixels.allSatisfy { $0 == red })
    #expect(session.pictures[2].size == [3, 2])
    #expect(session.pictures[2].pixels == [green, white, green, green, green, green])

    #expect(session.pictures[3].pixels == [white] + Array(repeating: blue, count: 63))
    #expect(session.pictures[4].pixels == [green, white, green, green, green, blue])

    // The surface is no part of the desktop, which its frame still describes; the picture is
    // the window's own, and the change is where it is in that.
    for frame in [session.snapshots[2], session.pictures[4].frame] {
        #expect(frame.surfaceRect == nil)
        #expect(frame.mappedOutputRect == nil)
        #expect(frame.graphicsOutputRect == RDPFrameRect(left: 0, top: 0, right: 8, bottom: 8))
    }
    #expect(RDPServerLayout(session.snapshots[2]) == RDPServerLayout(session.snapshots[0]))
    #expect(session.snapshots[2].destinationRect == RDPFrameRect(left: 0, top: 0, right: 4, bottom: 4))
    #expect(session.pictures[4].frame.destinationRect == RDPFrameRect(left: 0, top: 0, right: 3, bottom: 2))
    #expect(session.pictures[4].frame.regionRects == [RDPFrameRect(left: 2, top: 1, right: 3, bottom: 2)])
}

/// A new mapping replaces the old, and shows the surface where it is now without the server
/// drawing it again.
@Test func aSurfaceShowsWhereItIsMappedLast() throws {
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 4, height: 4),
            fill(1, red),
            mapToOutput(1),
        ],
        [mapToWindow(surface: 1, window: 5, width: 4, height: 4)],
        [mapToWindow(surface: 1, window: 6, width: 2, height: 4)],
        [fill(1, green)],
        [mapToOutput(1, x: 4)],
        [fill(1, blue)],
    ])

    #expect(session.pictures.map(\.frame.windowMapping?.windowID) == [nil, 5, 6, 6, nil, nil])
    #expect(session.pictures.map(\.size) == [[8, 8], [4, 4], [2, 4], [2, 4], [8, 8], [8, 8]])
    #expect(session.pictures[1].pixels.allSatisfy { $0 == red })
    #expect(session.pictures[2].pixels.allSatisfy { $0 == red })
    #expect(session.pictures[3].pixels.allSatisfy { $0 == green })
    // The desktop keeps what the surface left there, and nothing it drew in the windows.
    #expect(session.pictures[4].pixel(0, 0) == red)
    #expect(session.pictures[4].pixel(4, 0) == green)
    #expect(session.pictures[5].pixel(0, 0) == red)
    #expect(session.pictures[5].pixel(4, 0) == blue)
}

/// Video that filled the desktop stays there when its surface moves to a window.
@Test func theDesktopKeepsVideoWhoseSurfaceMovesToAWindow() throws {
    let updates = try WindowVideo.avc420.updates(surface: 1, lumas: [100, 200])
    let session = try show([
        [resetGraphics(width: 64, height: 64), createSurface(1, width: 64, height: 64), mapToOutput(1), updates[0]],
        [mapToWindow(surface: 1, window: 5, width: 64, height: 64), updates[1]],
        [createSurface(2, width: 1, height: 1), fill(2, red), mapToOutput(2)],
    ])

    #expect(session.failures == [])
    #expect(session.pictures.map(\.frame.windowMapping?.windowID) == [nil, 5, 5, nil])
    #expect(session.pictures[2].pixels.allSatisfy { abs(Int($0[0]) - 200) <= 4 })
    let desktop = session.pictures[3]
    #expect(desktop.pixel(0, 0) == red)
    #expect(desktop.pixels.dropFirst().allSatisfy { abs(Int($0[0]) - 100) <= 4 })
}

/// The PDUs microsoft/weston-mirror's rdprail.c sends when a window changes size: a new surface
/// drawn, then mapped to the window, before the old one is deleted.
@Test func aNewSurfaceTakesAWindowOver() throws {
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 2, height: 2),
            fill(1, red),
            mapToWindow(surface: 1, window: 5, width: 2, height: 2, target: (2, 2)),
        ],
        [
            createSurface(2, width: 3, height: 3),
            alpha(2, width: 3, height: 3, Array(repeating: 0x80, count: 9)),
            uncompressed(2, width: 3, height: 3, Array(repeating: green, count: 9)),
            mapToWindow(surface: 2, window: 5, width: 3, height: 3, target: (3, 3)),
        ],
        // The old surface shows nowhere now.
        [fill(1, blue)],
        [deleteSurface(1), fill(2, white, RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1))],
    ])

    #expect(session.pictures.map(\.frame.surfaceID) == [1, 2, 2])
    #expect(session.pictures.map(\.size) == [[2, 2], [3, 3], [3, 3]])
    #expect(session.pictures[1].pixels.allSatisfy { $0 == [0, 0xFF, 0, 0x80] })
    #expect(session.pictures[2].pixels == [white] + Array(repeating: [0, 0xFF, 0, 0x80], count: 8))
    #expect(session.snapshots.last?.deletedSurfaceIDs == [1])
}

// MARK: Scaling

/// The mapped part, not the surface, is what the target size holds.
@Test func aWindowShowsItsPartOfTheSurfaceAtTheTargetSize() throws {
    let quadrants: [[UInt8]] = [
        red, green, blue, blue,
        white, blue, blue, blue,
        blue, blue, blue, blue,
        blue, blue, blue, blue,
    ]
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 4, height: 4),
            alpha(1, width: 4, height: 4, [0x10, 0x20, 0, 0, 0x30, 0x40] + Array(repeating: 0, count: 10)),
            uncompressed(1, width: 4, height: 4, quadrants),
            mapToWindow(surface: 1, window: 5, width: 2, height: 2, target: (4, 6)),
        ],
        // Only the scale changes, and nothing is drawn.
        [mapToWindow(surface: 1, window: 5, width: 2, height: 2, target: (1, 2))],
        [fill(1, red, RDPGFXRect16(left: 1, top: 0, right: 4, bottom: 1)), mapToWindow(surface: 1, window: 5, width: 2, height: 2)],
    ])

    let topLeft: [UInt8] = [0, 0, 0xFF, 0x10]
    let topRight: [UInt8] = [0, 0xFF, 0, 0x20]
    let bottomLeft: [UInt8] = [0xFF, 0xFF, 0xFF, 0x30]
    let bottomRight: [UInt8] = [0xFF, 0, 0, 0x40]
    let first = try #require(session.pictures.first)
    #expect(first.size == [4, 6])
    #expect(first.frame.destinationRect == RDPFrameRect(left: 0, top: 0, right: 4, bottom: 6))
    #expect(first.pixels == Array(repeating: [topLeft, topLeft, topRight, topRight], count: 3).flatMap(\.self)
        + Array(repeating: [bottomLeft, bottomLeft, bottomRight, bottomRight], count: 3).flatMap(\.self))
    #expect(session.pictures[1].size == [1, 2])
    #expect(session.pictures[1].pixels == [topLeft, bottomLeft])
    let last = try #require(session.pictures.last)
    #expect(last.size == [2, 2])
    #expect(last.pixels == [topLeft, red, bottomLeft, bottomRight])
}

// MARK: Alpha

/// Alpha comes from the Alpha codec alone ([MS-RDPEGFX] 3.3.5.1), before or after the colour,
/// which stays as the server sent it.
@Test(arguments: [true, false])
func aWindowsPictureHasTheAlphaOfTheAlphaCodec(alphaFirst: Bool) throws {
    let values = (0 ..< 16).map { UInt8($0 * 17) }
    let colors: [[UInt8]] = (0 ..< 16).map { [UInt8($0), UInt8($0 * 2), UInt8($0 * 3), 0x77] }
    let alphaUpdate = alpha(1, width: 4, height: 4, values)
    let colorUpdate = uncompressed(1, width: 4, height: 4, colors)
    let session = try show([
        [resetGraphics(width: 8, height: 8), createSurface(1, width: 4, height: 4)]
            + (alphaFirst ? [alphaUpdate, colorUpdate] : [colorUpdate, alphaUpdate])
            + [mapToWindow(surface: 1, window: 5, width: 4, height: 4)],
        // Colour alone keeps the alpha, and alpha alone the colour.
        [uncompressed(1, width: 1, height: 1, x: 3, y: 3, [[1, 2, 3, 0]])],
        [alpha(1, width: 2, height: 1, [0xAA, 0xBB])],
        // A fill writes both.
        [fill(1, [9, 8, 7, 0x40], RDPGFXRect16(left: 1, top: 0, right: 2, bottom: 1))],
    ])

    var expected = zip(colors, values).map { Array($0.prefix(3)) + [$1] }
    #expect(session.pictures.count == 4)
    #expect(session.pictures.allSatisfy { $0.frame.windowMapping?.hasAlpha == true && $0.isMarkedPremultiplied })
    #expect(session.pictures[0].pixels == expected)
    expected[15] = [1, 2, 3, 0xFF]
    #expect(session.pictures[1].pixels == expected)
    expected[0][3] = 0xAA
    expected[1][3] = 0xBB
    #expect(session.pictures[2].pixels == expected)
    expected[1] = [9, 8, 7, 0x40]
    #expect(session.pictures[3].pixels == expected)
}

/// Neither the alpha bytes of other codecs nor opaque alpha make a window see-through, and a
/// surface without valid alpha (XRGB) takes none.
@Test func anOpaqueWindowsPictureIsOpaque() throws {
    let transparent = Array(repeating: [UInt8](arrayLiteral: 1, 2, 3, 0), count: 4)
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 2, height: 2),
            alpha(1, width: 2, height: 2, [0xFF, 0xFF, 0xFF, 0xFF]),
            uncompressed(1, width: 2, height: 2, transparent),
            mapToWindow(surface: 1, window: 5, width: 2, height: 2),
            createSurface(2, width: 2, height: 2, format: RDPGFXPixelFormat.xrgb8888),
            alpha(2, width: 2, height: 2, [0, 0x40, 0x80, 0xC0]),
            uncompressed(2, width: 2, height: 2, transparent),
            mapToWindow(surface: 2, window: 6, width: 2, height: 2),
        ],
    ])

    #expect(session.pictures.map(\.frame.windowMapping) == [
        RDPGraphicsWindowMapping(windowID: 5, width: 2, height: 2),
        RDPGraphicsWindowMapping(windowID: 6, width: 2, height: 2),
    ])
    for picture in session.pictures {
        #expect(picture.pixels.allSatisfy { $0 == [1, 2, 3, 0xFF] })
        #expect(!picture.isMarkedPremultiplied)
    }
}

/// A window that turns opaque in the output, or see-through again in a window, is redrawn so.
@Test func aSurfacesAlphaStartsAfreshOutsideTheOutput() throws {
    let session = try show([
        [
            resetGraphics(width: 2, height: 1),
            createSurface(1, width: 2, height: 1),
            uncompressed(1, width: 2, height: 1, [red, green]),
            alpha(1, width: 2, height: 1, [0x10, 0x20]),
            mapToWindow(surface: 1, window: 5, width: 2, height: 1),
        ],
        [mapToOutput(1)],
        [mapToWindow(surface: 1, window: 5, width: 2, height: 1)],
        [alpha(1, width: 1, height: 1, [0x30])],
    ])

    #expect(session.pictures.map(\.pixels).first == [[0, 0, 0xFF, 0x10], [0, 0xFF, 0, 0x20]])
    #expect(session.pictures.map(\.frame.windowMapping?.windowID).contains(nil))
    let last = session.pictures.suffix(2)
    #expect(last.first?.pixels == [red, green])
    #expect(last.first?.frame.windowMapping?.hasAlpha == false)
    #expect(last.last?.pixels == [[0, 0, 0xFF, 0x30], green])
}

// MARK: Video

private enum WindowVideo: CaseIterable, CustomTestStringConvertible {
    case avc420
    case avc444

    var testDescription: String {
        self == .avc420 ? "AVC420" : "AVC444"
    }

    /// Updates that show 64x64 greys of `lumas`, in turn.
    func updates(surface: UInt16, lumas: [UInt8]) throws -> [Data] {
        switch self {
        case .avc420:
            return try encodeH264AnnexB(frames: lumas.map { (luma: $0, chroma: 128) }).map { accessUnit in
                wireToSurface(surface, codec: RDPGFXCodecID.avc420, rect: .square64, avc420Stream(accessUnit))
            }
        case .avc444:
            // Each picture is a main view, then a neutral auxiliary one.
            var views: [(luma: UInt8, chroma: UInt8)] = []
            for luma in lumas {
                views += [(luma: luma, chroma: 128), (luma: 128, chroma: 128)]
            }
            let accessUnits = try encodeH264AnnexB(frames: views)
            return lumas.indices.map { index in
                let main = avc420Stream(accessUnits[2 * index])
                // Layout code 0, both views, in the two highest bits of the first one's size.
                var stream = Data()
                stream.appendLittleEndianUInt32(UInt32(main.count))
                stream.append(main)
                stream.append(avc420Stream(accessUnits[2 * index + 1]))
                return wireToSurface(surface, codec: RDPGFXCodecID.avc444, rect: .square64, stream)
            }
        }
    }
}

/// Video has no alpha of its own: the window's stays under it, and comes with the video it is
/// for in one picture.
@Test(arguments: WindowVideo.allCases)
private func aWindowsVideoShowsWithItsAlpha(video: WindowVideo) throws {
    let updates = try video.updates(surface: 1, lumas: [20, 120, 220])
    let values = (0 ..< 64 * 64).map { UInt8(truncatingIfNeeded: $0 &* 7) }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 5, width: 64, height: 64),
            updates[0],
            alpha(1, width: 64, height: 64, values),
        ],
        [updates[1]],
        [alpha(1, width: 64, height: 1, Array(repeating: 1, count: 64))],
        [mapToWindow(surface: 1, window: 5, width: 64, height: 64, target: (32, 32)), updates[2]],
    ])

    #expect(session.failures == [])
    #expect(session.pictures.allSatisfy { $0.frame.windowMapping?.hasAlpha == true && $0.isMarkedPremultiplied })
    // The remap redraws the window ahead of the video.
    #expect(session.pictures.map(\.frame.frameID) == [1, 2, 3, 4, 4])
    #expect(session.pictures.prefix(3).map { $0.pixels.map { $0[3] } } == [
        values,
        values,
        Array(repeating: 1, count: 64) + values.dropFirst(64),
    ])
    for (picture, luma) in zip(session.pictures, [20, 120, 120, 120, 220]) {
        #expect(picture.pixels.allSatisfy { pixel in pixel.prefix(3).allSatisfy { abs(Int($0) - luma) <= 4 } })
    }
    let scaled = try #require(session.pictures.last)
    #expect(scaled.size == [32, 32])
    #expect(scaled.pixel(3, 0)[3] == 1)
    #expect(scaled.pixel(3, 5)[3] == values[10 * 64 + 6])
}

/// An opaque window's video shows as it was decoded, cropped to the mapped size, and stays under
/// what is drawn over it; neither touches the desktop.
@Test(arguments: WindowVideo.allCases)
private func anOpaqueWindowShowsItsVideoAsDecoded(video: WindowVideo) throws {
    let updates = try video.updates(surface: 2, lumas: [20, 220])
    let session = try show([
        [resetGraphics(width: 8, height: 8), createSurface(1, width: 8, height: 8), fill(1, blue), mapToOutput(1)],
        [
            createSurface(2, width: 64, height: 64),
            mapToWindow(surface: 2, window: 5, width: 60, height: 50),
            updates[0],
        ],
        [fill(2, red, RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1))],
        [fill(1, white, RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1))],
        [updates[1]],
    ])

    #expect(session.failures == [])
    let direct = session.pictures[1]
    #expect(direct.frame.contentKind == .video)
    #expect(direct.frame.windowMapping == RDPGraphicsWindowMapping(windowID: 5, width: 60, height: 50))
    #expect(direct.frame.destinationRect == RDPFrameRect(left: 0, top: 0, right: 60, bottom: 50))
    // AVC444's two views each name a region.
    #expect(!direct.frame.regionRects.isEmpty)
    #expect(direct.frame.regionRects.allSatisfy { $0 == direct.frame.destinationRect })
    #expect(!direct.isMarkedPremultiplied)

    let drawn = session.pictures[2]
    #expect(drawn.size == [60, 50])
    #expect(drawn.pixel(0, 0) == red)
    #expect(drawn.pixels.dropFirst().allSatisfy { pixel in
        pixel[3] == 0xFF && pixel.prefix(3).allSatisfy { abs(Int($0) - 20) <= 4 }
    })
    #expect(session.pictures[3].frame.windowMapping == nil)
    #expect(session.pictures[3].pixels == [white] + Array(repeating: blue, count: 63))
    #expect(session.pictures[4].frame.windowMapping?.windowID == 5)
}

/// Alpha sent while the window's video waits for a keyframe is there when it comes.
@Test func aWindowsAlphaWaitsForItsVideo() throws {
    let units = try encodeH264AnnexB(frames: [(luma: 20, chroma: 128), (luma: 120, chroma: 128)], usingSoftwareEncoder: true)
    let values = (0 ..< 64 * 64).map { UInt8(truncatingIfNeeded: $0) }
    func video(_ accessUnit: Data) -> Data {
        wireToSurface(1, codec: RDPGFXCodecID.avc420, rect: .square64, avc420Stream(accessUnit))
    }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 5, width: 64, height: 64),
            video(units[1]),
            alpha(1, width: 64, height: 64, values),
        ],
        [video(units[0])],
    ])

    #expect(session.failures.count == 1)
    #expect(session.pictures.map(\.frame.frameID) == [2])
    #expect(session.pictures.last?.pixels.map { $0[3] } == values)
    #expect(session.pictures.last?.pixels.allSatisfy { abs(Int($0[0]) - 20) <= 4 } == true)
}

/// Pixels keep their alpha, or are opaque without, when they are copied to a window, from a
/// surface or the cache, whether the session or only the decoder has them.
@Test func copiesBringTheirAlphaToAWindow() throws {
    let video = try WindowVideo.avc420.updates(surface: 1, lumas: [100])[0]
    let values = (0 ..< 64 * 64).map { UInt8(truncatingIfNeeded: $0 &* 3) }
    let square = RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            // Decoded video with alpha, and an opaque surface.
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 1, width: 64, height: 64),
            video,
            alpha(1, width: 64, height: 64, values),
            createSurface(2, width: 2, height: 2),
            fill(2, green),
            createSurface(3, width: 4, height: 4),
            fill(3, [0, 0, 0, 0]),
            mapToWindow(surface: 3, window: 3, width: 4, height: 4),
        ],
        [
            copySurface(1, to: 3, square, at: [(0, 0)]),
            copySurface(2, to: 3, square, at: [(2, 0)]),
            cache(1, slot: 1, square),
            cache(2, slot: 2, square),
            restore(slot: 1, to: 3, at: [(2, 2)]),
            restore(slot: 2, to: 3, at: [(0, 2)]),
        ],
    ])

    #expect(session.failures == [])
    let picture = try #require(session.pictures.last)
    #expect(picture.frame.windowMapping?.windowID == 3)
    let videoAlpha = [values[0], values[1], values[64], values[65]]
    for y in 0 ..< 2 {
        for x in 0 ..< 2 {
            #expect(picture.pixel(x, y)[3] == videoAlpha[y * 2 + x])
            #expect(picture.pixel(x + 2, y + 2)[3] == videoAlpha[y * 2 + x])
            #expect(picture.pixel(x, y).prefix(3).allSatisfy { abs(Int($0) - 100) <= 4 })
            #expect(picture.pixel(x + 2, y + 2).prefix(3).allSatisfy { abs(Int($0) - 100) <= 4 })
            #expect(picture.pixel(x + 2, y) == green)
            #expect(picture.pixel(x, y + 2) == green)
        }
    }
}

/// HEVC reaches the compositor like AVC420, as a 4:2:0 picture.
@Test func anHEVCPictureKeepsItsWindowsAlpha() throws {
    let compositor = RDPDecodedVideoSurfaceCompositor()
    let rect = RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16)
    let values = (0 ..< 256).map { UInt8($0) }
    func frame(_ contentKind: RDPGraphicsFrameContentKind, bitmap: Data? = nil) -> RDPGraphicsFrameSnapshot {
        RDPGraphicsFrameSnapshot(
            frameID: 1,
            surfaceID: 1,
            codecID: RDPGFXCodecID.avc420,
            codecName: "test",
            videoCodec: .hevc,
            pixelFormat: RDPGFXPixelFormat.argb8888,
            graphicsOutputRect: rect,
            windowMapping: RDPGraphicsWindowMapping(windowID: 5, width: 16, height: 16, hasAlpha: true),
            destinationRect: rect,
            regionRects: [rect],
            // An IDR_W_RADL picture.
            encodedVideoData: contentKind == .video ? Data([0, 0, 0, 1, 0x26, 0x01]) : Data(),
            contentKind: contentKind,
            decodedBitmapData: bitmap,
            decodedBitmapBytesPerRow: bitmap == nil ? nil : 64
        )
    }
    let white = try whiteYUVPixelBuffer(width: 16, height: 16)
    _ = try compositor.presentation(for: frame(.video), decodedImageBuffer: white)
    let alpha = try #require(try compositor.presentation(applying: frame(.alpha, bitmap: Data(values.flatMap { [0, 0, 0, $0] }))))
    #expect(try ShownPicture(alpha).pixels == values.map { [0xFF, 0xFF, 0xFF, $0] })
    let video = try #require(try compositor.presentation(for: frame(.video), decodedImageBuffer: white))
    #expect(try ShownPicture(video).pixels == values.map { [0xFF, 0xFF, 0xFF, $0] })
}

// MARK: Memory

/// The decoder keeps a window's pixel buffers until its surface goes, shows elsewhere or gives
/// the window to another.
@Test func windowsPicturesAreFreedWithTheirSurfaces() throws {
    let compositor = RDPDecodedVideoSurfaceCompositor()
    @discardableResult
    func show(_ surfaceID: UInt16, window: UInt64?, target: UInt16? = nil, deleted: [UInt16] = []) throws -> RDPDecodedFramePresentation? {
        let rect = RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2)
        return try compositor.presentation(
            for: RDPGraphicsFrameSnapshot(
                frameID: 1,
                surfaceID: surfaceID,
                codecID: RDPGFXCodecID.uncompressed,
                codecName: "surface-bgra",
                pixelFormat: RDPGFXPixelFormat.argb8888,
                graphicsOutputRect: rect,
                surfaceRect: window == nil ? rect : nil,
                windowMapping: window.map {
                    RDPGraphicsWindowMapping(windowID: $0, width: 2, height: 2, targetWidth: target, targetHeight: target)
                },
                destinationRect: rect,
                regionRects: [rect],
                encodedVideoData: Data(),
                contentKind: .bitmap,
                decodedBitmapData: Data(repeating: 0xFF, count: 16),
                decodedBitmapBytesPerRow: 8,
                deletedSurfaceIDs: deleted
            ),
            decodedImageBuffer: whiteYUVPixelBuffer(width: 2, height: 2)
        )
    }

    try show(1, window: 1)
    try show(2, window: 2)
    try show(3, window: 3)
    #expect(compositor.windowPictureCount == 3)
    try show(4, window: 1)
    #expect(compositor.windowPictureCount == 3)
    try show(2, window: nil)
    #expect(compositor.windowPictureCount == 2)
    try show(4, window: 1, deleted: [3])
    #expect(compositor.windowPictureCount == 1)
    try show(4, window: 9)
    #expect(compositor.windowPictureCount == 1)
    try show(5, window: nil, deleted: [4])
    #expect(compositor.windowPictureCount == 0)
}

// MARK: Consumers

/// A window's pictures share one display format whether or not it has alpha, so a view need not
/// flush when that changes, and are cropped like the desktop's when they are the decoder's own.
@Test func sampleBuffersShowAWindowsPictures() throws {
    let factory = RDPFrameSampleBufferFactory()
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            fill(1, red),
            mapToWindow(surface: 1, window: 5, width: 60, height: 50),
        ],
        [alpha(1, width: 1, height: 1, [0x80])],
        [
            createSurface(2, width: 64, height: 64),
            mapToWindow(surface: 2, window: 5, width: 60, height: 50),
        ] + (try WindowVideo.avc420.updates(surface: 2, lumas: [100])),
    ])
    #expect(session.pictures.map(\.size) == [[60, 50], [60, 50], [60, 50]])
    #expect(session.pictures.map(\.isMarkedPremultiplied) == [false, true, false])

    for (index, picture) in session.pictures.enumerated() {
        #expect(factory.willChangeDisplayFormat(for: picture.presentation) == (index != 1))
        let sampleBuffer = try factory.makeSampleBuffer(for: picture.presentation)
        let format = try #require(CMSampleBufferGetFormatDescription(sampleBuffer))
        #expect(CMVideoFormatDescriptionMatchesImageBuffer(format, imageBuffer: picture.presentation.imageBuffer))
        let shown = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
        #expect(shown == CGRect(x: 0, y: 0, width: 60, height: 50))
    }
}

/// `decode(_:)` gives a bitmap frame's image without composing it, so it crops the surface.
@Test func aWindowsDecodedImageIsItsPartOfTheSurface() throws {
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 4, height: 4),
            fill(1, red),
            mapToWindow(surface: 1, window: 5, width: 3, height: 2),
        ],
    ])
    let image = try RDPVideoToolboxFrameDecoder().decode(try #require(session.snapshots.first))
    #expect(image.width == 3)
    #expect(image.height == 2)
}

// MARK: Harness

private let red: [UInt8] = [0, 0, 0xFF, 0xFF]
private let green: [UInt8] = [0, 0xFF, 0, 0xFF]
private let blue: [UInt8] = [0xFF, 0, 0, 0xFF]
private let white: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]

/// A picture the decoder presented, read pixel by pixel in BGRA.
private struct ShownPicture: @unchecked Sendable {
    var presentation: RDPDecodedFramePresentation
    var frame: RDPGraphicsFrameSnapshot
    /// The part the frame shows, row by row.
    var pixels: [[UInt8]]
    var isMarkedPremultiplied: Bool

    var size: [Int] {
        [Int(frame.width), Int(frame.height)]
    }

    init(_ presentation: RDPDecodedFramePresentation) throws {
        self.presentation = presentation
        frame = presentation.frame
        pixels = try Self.pixels(
            of: presentation.imageBuffer,
            width: Int(presentation.frame.width),
            height: Int(presentation.frame.height)
        )
        let mode = CVBufferCopyAttachment(presentation.imageBuffer, kCVImageBufferAlphaChannelModeKey, nil) as? String
        isMarkedPremultiplied = mode == kCVImageBufferAlphaChannelMode_PremultipliedAlpha as String
    }

    /// The bytes of a BGRA picture as they are, or a decoder's YUV one as Core Image shows it.
    private static func pixels(of imageBuffer: CVImageBuffer, width: Int, height: Int) throws -> [[UInt8]] {
        guard CVPixelBufferGetPixelFormatType(imageBuffer) == kCVPixelFormatType_32BGRA else {
            let bytes = try coreImageBGRA(imageBuffer)
            let bytesPerRow = CVPixelBufferGetWidth(imageBuffer) * 4
            return pixels(width: width, height: height) { bytes[$1 * bytesPerRow + $0] }
        }
        CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(imageBuffer))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(imageBuffer)
        return pixels(width: width, height: height) { base.load(fromByteOffset: $1 * bytesPerRow + $0, as: UInt8.self) }
    }

    private static func pixels(width: Int, height: Int, byteAt: (_ x: Int, _ row: Int) -> UInt8) -> [[UInt8]] {
        var pixels: [[UInt8]] = []
        for row in 0 ..< height {
            for column in 0 ..< width {
                pixels.append((0 ..< 4).map { byteAt(column * 4 + $0, row) })
            }
        }
        return pixels
    }

    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
        pixels[y * Int(frame.width) + x]
    }
}

private struct ShownSession {
    var snapshots: [RDPGraphicsFrameSnapshot] = []
    var pictures: [ShownPicture] = []
    /// Why updates did not decode.
    var failures: [String] = []
}

/// Runs a session whose server sends `frames`, RDPGFX frames 1 and on of these PDUs each, and
/// returns what its decode queue presents.
private func show(_ frames: [[Data]]) throws -> ShownSession {
    let shown = Locked(ShownSession())
    let queue = RDPFrameDecodeQueue(
        shouldCancel: { false },
        onDecoded: { presentation, _, _, _ in
            do {
                let picture = try ShownPicture(presentation)
                shown.withLock { $0.pictures.append(picture) }
            } catch {
                Issue.record(error)
            }
        },
        onDecodeFailed: { _, reason in shown.withLock { $0.failures.append(reason) } }
    )
    defer { queue.cancel() }
    let packets = frames.enumerated().flatMap { index, messages in
        let id = UInt32(index + 1)
        return graphicsPackets(KRdpCapture.startFrame(id: id) + messages.reduce(Data(), +) + KRdpCapture.endFrame(id: id))
    }
    let run = try KRdpCapture.run(prefix: 39, appending: packets, frameCaptureLimit: frames.count, onGraphicsFrame: { frame in
        shown.withLock { $0.snapshots.append(frame) }
        try queue.submitAndWait(frame, receivedAt: Date(), shouldContinue: { true }).requirePresented()
    })
    #expect(run.report.status == "success")
    #expect(run.report.rdpGraphicsFrameAcknowledgeCount == frames.count)
    return shown.value
}

/// PDUs of any length on the graphics channel, in as many packets as they need.
private func graphicsPackets(_ messages: Data) -> [Data] {
    // One uncompressed segment holds up to 65,535 bytes ([MS-RDPEGFX] 2.2.5.1), and a message of
    // the channel several ([MS-RDPEDYC] 2.2.3).
    var segments: [Data] = []
    var rest = messages[...]
    while !rest.isEmpty {
        segments.append(Data([0x04]) + rest.prefix(60_000))
        rest = rest.dropFirst(60_000)
    }
    var payload = Data()
    if segments.count == 1 {
        payload = Data([0xE0]) + segments[0]
    } else {
        payload.append(0xE1)
        payload.appendLittleEndianUInt16(UInt16(segments.count))
        payload.appendLittleEndianUInt32(UInt32(messages.count))
        for segment in segments {
            payload.appendLittleEndianUInt32(UInt32(segment.count))
            payload.append(segment)
        }
    }

    return RDPDynamicVirtualChannelDataPacketizer(channelID: KRdpCapture.graphicsChannelID, payload: payload)
        .encodedPDUs()
        .map { pdu in
            mcsSendDataIndication(
                channelID: KRdpCapture.drdynvcChannelID,
                userData: RDPStaticVirtualChannelPDU(payload: pdu).encodedUserData()
            )
        }
}

private extension RDPGFXSurfaceCompositor {
    func apply(_ message: Data) throws {
        try process(graphicsHeader(message), clearCodec: RDPClearCodecDecoder())
    }
}

private extension RDPGFXRect16 {
    static let square64 = RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64)
}

private func whiteYUVPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
    var created: CVPixelBuffer?
    CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
        &created
    )
    let buffer = try #require(created)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for (plane, value) in [(0, Int32(255)), (1, 128)] {
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
        memset(base, value, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
    }
    return buffer
}

// MARK: Server PDUs

private func graphicsHeader(_ message: Data) -> RDPGFXHeader {
    do {
        return try RDPGFXHeader.parse(from: message)
    } catch {
        fatalError("not an RDPGFX PDU: \(error)")
    }
}

private func resetGraphics(width: UInt32, height: UInt32) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt32(width)
    payload.appendLittleEndianUInt32(height)
    payload.append(Data(count: 324))
    return graphicsMessage(commandID: RDPGFXCommandID.resetGraphics, payload: payload)
}

private func createSurface(_ id: UInt16, width: UInt16, height: UInt16, format: UInt8 = RDPGFXPixelFormat.argb8888) -> Data {
    var payload = Data()
    for value in [id, width, height] {
        payload.appendLittleEndianUInt16(value)
    }
    payload.appendUInt8(format)
    return graphicsMessage(commandID: RDPGFXCommandID.createSurface, payload: payload)
}

private func deleteSurface(_ id: UInt16) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    return graphicsMessage(commandID: RDPGFXCommandID.deleteSurface, payload: payload)
}

private func mapToOutput(_ id: UInt16, x: UInt32 = 0, y: UInt32 = 0) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    payload.appendLittleEndianUInt16(0)
    payload.appendLittleEndianUInt32(x)
    payload.appendLittleEndianUInt32(y)
    return graphicsMessage(commandID: RDPGFXCommandID.mapSurfaceToOutput, payload: payload)
}

/// MapSurfaceToWindow, or MapSurfaceToScaledWindow with a target.
private func mapToWindow(
    surface: UInt16,
    window: UInt64,
    width: UInt32,
    height: UInt32,
    target: (UInt32, UInt32)? = nil
) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(surface)
    payload.appendLittleEndianUInt64(window)
    payload.appendLittleEndianUInt32(width)
    payload.appendLittleEndianUInt32(height)
    if let target {
        payload.appendLittleEndianUInt32(target.0)
        payload.appendLittleEndianUInt32(target.1)
    }
    let commandID = target == nil ? RDPGFXCommandID.mapSurfaceToWindow : RDPGFXCommandID.mapSurfaceToScaledWindow
    return graphicsMessage(commandID: commandID, payload: payload)
}

/// Fills `rect`, or the whole of a surface no larger than 64x64.
private func fill(_ id: UInt16, _ color: [UInt8], _ rect: RDPGFXRect16? = nil) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    payload.append(contentsOf: color)
    payload.appendLittleEndianUInt16(1)
    payload.append(rectangleData(rect ?? RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64)))
    return graphicsMessage(commandID: RDPGFXCommandID.solidFill, payload: payload)
}

private func wireToSurface(_ id: UInt16, codec: UInt16, rect: RDPGFXRect16, _ stream: Data) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    payload.appendLittleEndianUInt16(codec)
    payload.appendUInt8(RDPGFXPixelFormat.argb8888)
    payload.append(rectangleData(rect))
    payload.appendLittleEndianUInt32(UInt32(stream.count))
    payload.append(stream)
    return graphicsMessage(commandID: RDPGFXCommandID.wireToSurface1, payload: payload)
}

private func uncompressed(_ id: UInt16, width: UInt16, height: UInt16, x: UInt16 = 0, y: UInt16 = 0, _ pixels: [[UInt8]]) -> Data {
    let rect = RDPGFXRect16(left: x, top: y, right: x + width, bottom: y + height)
    return wireToSurface(id, codec: RDPGFXCodecID.uncompressed, rect: rect, Data(pixels.flatMap(\.self)))
}

/// An uncompressed Alpha codec stream ([MS-RDPEGFX] 2.2.4.3).
private func alpha(_ id: UInt16, width: UInt16, height: UInt16, _ values: [UInt8]) -> Data {
    var stream = Data()
    stream.appendLittleEndianUInt16(0x414C)
    stream.appendLittleEndianUInt16(0)
    stream.append(contentsOf: values)
    return wireToSurface(id, codec: RDPGFXCodecID.alpha, rect: RDPGFXRect16(left: 0, top: 0, right: width, bottom: height), stream)
}

/// An access unit for one region of 64x64 pixels ([MS-RDPEGFX] 2.2.4.4).
private func avc420Stream(_ accessUnit: Data) -> Data {
    var stream = Data()
    stream.appendLittleEndianUInt32(1)
    stream.append(rectangleData(.square64))
    stream.append(contentsOf: [22, 100])
    stream.append(accessUnit)
    return stream
}

private func copySurface(_ source: UInt16, to destination: UInt16, _ rect: RDPGFXRect16, at points: [(UInt16, UInt16)]) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(source)
    payload.appendLittleEndianUInt16(destination)
    payload.append(rectangleData(rect))
    payload.append(pointsData(points))
    return graphicsMessage(commandID: RDPGFXCommandID.surfaceToSurface, payload: payload)
}

private func cache(_ surface: UInt16, slot: UInt16, _ rect: RDPGFXRect16) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(surface)
    payload.appendLittleEndianUInt64(UInt64(slot))
    payload.appendLittleEndianUInt16(slot)
    payload.append(rectangleData(rect))
    return graphicsMessage(commandID: RDPGFXCommandID.surfaceToCache, payload: payload)
}

private func restore(slot: UInt16, to surface: UInt16, at points: [(UInt16, UInt16)]) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(slot)
    payload.appendLittleEndianUInt16(surface)
    payload.append(pointsData(points))
    return graphicsMessage(commandID: RDPGFXCommandID.cacheToSurface, payload: payload)
}

private func pointsData(_ points: [(UInt16, UInt16)]) -> Data {
    var data = Data()
    data.appendLittleEndianUInt16(UInt16(points.count))
    for point in points {
        data.appendLittleEndianUInt16(point.0)
        data.appendLittleEndianUInt16(point.1)
    }
    return data
}
