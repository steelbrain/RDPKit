import CoreMedia
import CoreVideo
import Foundation
@testable import RDPKit
import Testing

// Surfaces mapped to RemoteApp windows ([MS-RDPEGFX] 2.2.2.20, 2.2.2.23), from the server's PDUs
// through a session and the decode queue to the pictures a client shows.

private let red: [UInt8] = [0, 0, 0xFF, 0xFF]
private let green: [UInt8] = [0, 0xFF, 0, 0xFF]
private let blue: [UInt8] = [0xFF, 0, 0, 0xFF]
private let white: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]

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

/// The mapped size is a part of the surface, and a target other than the surface's own size is no
/// larger than a desktop can be.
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

/// The desktop keeps the video that filled it when its surface stops showing there: it moves to
/// a window, another surface takes that window in the same frame, as at a logon or a UAC
/// prompt, or the window has no size.
@Test(arguments: ["moves", "is replaced", "shows nowhere"])
func theDesktopKeepsVideoWhoseSurfaceLeaves(how: String) throws {
    let updates = try greys(100, 200).map { video(1, $0) }
    let map = mapToWindow(surface: 1, window: 5, width: how == "shows nowhere" ? 0 : 64, height: 64)
    let replacement = [createSurface(3, width: 4, height: 4), fill(3, green), mapToWindow(surface: 3, window: 5, width: 4, height: 4)]
    let session = try show([
        [resetGraphics(width: 64, height: 64), createSurface(1, width: 64, height: 64), mapToOutput(1), updates[0]],
        [map] + (how == "is replaced" ? replacement : []) + [updates[1]],
        [createSurface(2, width: 1, height: 1), fill(2, red), mapToOutput(2)],
    ])

    #expect(session.failures == [])
    let desktop = try #require(session.pictures.last)
    #expect(desktop.frame.windowMapping == nil)
    #expect(desktop.pixel(0, 0) == red)
    #expect(desktop.pixels.dropFirst().allSatisfy { abs(Int($0[0]) - 100) <= 4 })
}

/// A surface another took the window of shows again where it is mapped next, with nothing drawn.
@Test(arguments: [false, true])
func aSurfaceWithoutItsWindowShowsWhereItIsMappedNext(onOutput: Bool) throws {
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 4, height: 4),
            fill(1, red),
            mapToWindow(surface: 1, window: 5, width: 4, height: 4),
        ],
        [createSurface(2, width: 4, height: 4), fill(2, green), mapToWindow(surface: 2, window: 5, width: 4, height: 4)],
        [onOutput ? mapToOutput(1, x: 2) : mapToWindow(surface: 1, window: 6, width: 4, height: 4)],
    ])

    #expect(session.pictures.map(\.frame.windowMapping?.windowID) == [5, 5, onOutput ? nil : 6])
    #expect(session.pictures.last?.pixel(2, 0) == red)
}

/// However often a frame maps a surface, it shows once, as mapped last.
@Test func aSurfaceMappedManyTimesInAFrameShowsOnce() throws {
    let units = try greys(100, 200)
    let maps = (1 ... 20).map { mapToWindow(surface: 1, window: 5, width: 64, height: 64, target: (UInt32($0), 4)) }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 5, width: 64, height: 64),
            video(1, units[0]),
        ],
        maps,
        maps + [mapToOutput(1)],
        maps + [video(1, units[1])],
    ])

    #expect(session.failures == [])
    #expect(session.pictures.map(\.frame.frameID) == [1, 2, 3, 4])
    #expect(session.pictures.map(\.size) == [[64, 64], [20, 4], [64, 64], [20, 4]])
    #expect(zip(session.pictures, [100, 100, 100, 200]).allSatisfy { $0.isGrey($1, 0, 0) })
    #expect(session.pictures.allSatisfy { $0.frame.regionRects == [$0.frame.destinationRect] })
}

/// microsoft/weston-mirror maps a window again outside any frame when only its scale changes
/// (rdprail.c): it shows then, not with the next frame, which may be another window's. A surface
/// with nothing drawn on it gives the client nothing.
@Test func aWindowMappedOutsideAFrameShowsAtOnce() throws {
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 4, height: 4),
            fill(1, red),
            mapToWindow(surface: 1, window: 5, width: 4, height: 4, target: (4, 4)),
        ],
        [
            createSurface(3, width: 2, height: 2),
            mapToWindow(surface: 3, window: 7, width: 1, height: 1),
            mapToWindow(surface: 3, window: 7, width: 2, height: 2),
            mapToWindow(surface: 1, window: 5, width: 4, height: 4, target: (8, 8)),
        ],
        [createSurface(2, width: 2, height: 2), fill(2, green)],
        [mapToWindow(surface: 2, window: 6, width: 2, height: 2), mapToWindow(surface: 1, window: 5, width: 4, height: 4)],
        [],
    ], outsideFrames: [1, 3])

    #expect(session.snapshots.map(\.windowMapping?.windowID) == [5, 5, 6, 5])
    #expect(session.pictures.map(\.frame.frameID) == [1, nil, nil, nil])
    #expect(session.pictures.map(\.frame.windowMapping?.windowID) == [5, 5, 6, 5])
    #expect(session.pictures.map(\.size) == [[4, 4], [8, 8], [2, 2], [4, 4]])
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

/// What Windows Server 2025 (26100.1) maps for windows at 100, 150 and 200 %: a surface padded to
/// a multiple of 64 pixels, the window's part of it, and the surface's own size as the target,
/// which scales nothing. Video shows as the decoder's own picture, cropped.
@Test(arguments: [
    (surface: (UInt16(960), UInt16(512)), window: (UInt16(946), UInt16(512))),
    (surface: (1_472, 832), window: (1_422, 770)),
    (surface: (2_560, 1_472), window: (2_560, 1_440)),
    (surface: (64, 64), window: (1, 1)),
    (surface: (1_280, 64), window: (1_265, 4)),
])
func aPaddedSurfaceShowsItsWindowUnscaled(surface: (UInt16, UInt16), window: (UInt16, UInt16)) throws {
    let accessUnit = try encodeH264AnnexB(
        frames: [(luma: 100, chroma: 128)],
        width: Int(surface.0),
        height: Int(surface.1),
        usingSoftwareEncoder: true
    )[0]
    let whole = RDPGFXRect16(left: 0, top: 0, right: surface.0, bottom: surface.1)
    let lastPixel = RDPGFXRect16(left: window.0 - 1, top: window.1 - 1, right: window.0, bottom: window.1)
    let session = try show([
        [
            resetGraphics(width: 1_280, height: 720),
            createSurface(1, width: surface.0, height: surface.1, format: RDPGFXPixelFormat.xrgb8888),
            mapToWindow(
                surface: 1,
                window: 5,
                width: UInt32(window.0),
                height: UInt32(window.1),
                target: (UInt32(surface.0), UInt32(surface.1))
            ),
            video(1, accessUnit, whole),
        ],
        [fill(1, red, lastPixel)],
    ], readsPixels: false)

    #expect(session.failures == [])
    #expect(session.pictures.map(\.size) == [[Int(window.0), Int(window.1)], [Int(window.0), Int(window.1)]])
    #expect(session.pictures.map(\.isComposed) == [false, true])
    let drawn = try #require(session.pictures.last)
    #expect(drawn.frame.regionRects == [RDPFrameRect(lastPixel)])
    #expect(CVPixelBufferGetWidth(drawn.presentation.imageBuffer) == Int(window.0))
    #expect(CVPixelBufferGetHeight(drawn.presentation.imageBuffer) == Int(window.1))
}

/// The window's part is scaled as the whole surface is, to the nearest pixel but to one at least.
@Test func aWindowsPictureHasTheScaleOfItsSurface() {
    func pictureWidth(_ width: UInt16, of surfaceWidth: UInt16, target: UInt16?) -> UInt16 {
        let mapping = RDPGraphicsWindowMapping(
            windowID: 1,
            width: width,
            height: width,
            surfaceWidth: surfaceWidth,
            surfaceHeight: surfaceWidth,
            targetWidth: target,
            targetHeight: target
        )
        #expect(mapping.pictureHeight == mapping.pictureWidth)
        return mapping.pictureWidth
    }

    #expect(pictureWidth(946, of: 960, target: nil) == 946)
    #expect(pictureWidth(946, of: 960, target: 960) == 946)
    #expect(pictureWidth(946, of: 960, target: 1_440) == 1_419)
    #expect(pictureWidth(946, of: 960, target: 720) == 710)
    #expect(pictureWidth(1, of: 64, target: 8) == 1)
    #expect(pictureWidth(8, of: 8, target: 16_384) == 16_384)
    #expect(pictureWidth(8, of: 8, target: 0) == 0)
    #expect(pictureWidth(0, of: 8, target: 16) == 0)
}

/// A window as wide as no desktop can be is fine when nothing scales it.
@Test func compositorTakesATargetOfTheSurfacesOwnSize() throws {
    let compositor = RDPGFXSurfaceCompositor()
    try compositor.apply(createSurface(1, width: 40_000, height: 64))
    try compositor.apply(mapToWindow(surface: 1, window: 5, width: 39_990, height: 60, target: (40_000, 64)))

    let mapping = try #require(compositor.windowMapping(surfaceID: 1))
    #expect(mapping.pictureWidth == 39_990 && mapping.pictureHeight == 60)
}

/// The server has the whole surface scaled to the target size, of which the window shows its part.
@Test func aWindowShowsItsPartOfTheScaledSurface() throws {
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
            mapToWindow(surface: 1, window: 5, width: 2, height: 2, target: (8, 12)),
        ],
        // Only the scale changes, and nothing is drawn.
        [mapToWindow(surface: 1, window: 5, width: 2, height: 2, target: (2, 4))],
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

/// A window is opaque up to its first see-through pixels, whatever brings those, and then where
/// nothing was drawn, and opaque pixels copied over others cover them.
@Test(arguments: ["alpha", "fill", "copy", "cache"])
func aWindowsAlphaStartsWithItsFirstSeeThroughPixels(from source: String) throws {
    let pixel = RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
    let shadow: [UInt8] = [0, 0, 0, 0x40]
    let shadowSurface = [createSurface(2, width: 1, height: 1), fill(2, shadow)]
    let drawing: [Data] = switch source {
    case "alpha": [
            uncompressed(1, width: 1, height: 1, x: 1, [[0, 0, 0, 0xFF]]),
            alpha(1, width: 1, height: 1, x: 1, [0x40]),
        ]
    case "fill": [fill(1, shadow, RDPGFXRect16(left: 1, top: 0, right: 2, bottom: 1))]
    case "copy": shadowSurface + [copySurface(2, to: 1, pixel, at: [(1, 0)])]
    default: shadowSurface + [cache(2, slot: 1, pixel), restore(slot: 1, to: 1, at: [(1, 0)])]
    }
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 3, height: 1),
            mapToWindow(surface: 1, window: 5, width: 3, height: 1),
            uncompressed(1, width: 1, height: 1, [red]),
        ],
        drawing,
        [
            createSurface(3, width: 1, height: 1, format: RDPGFXPixelFormat.xrgb8888),
            // Nothing is drawn there, so its pixels are black, without the alpha they show with.
            copySurface(3, to: 1, pixel, at: [(1, 0)]),
        ],
    ])

    let undrawn: [UInt8] = [0, 0, 0, 0xFF]
    #expect(session.pictures.map(\.pixels) == [[red, undrawn, undrawn], [red, shadow, undrawn], [red, undrawn, undrawn]])
    #expect(session.pictures.map { $0.frame.windowMapping?.hasAlpha } == [false, true, true])
}

/// The output shows no alpha, but a surface keeps what the server writes to it there
/// ([MS-RDPEGFX] 3.3.5.1), whose window shows it again.
@Test func aSurfaceKeepsItsAlphaWhileInTheOutput() throws {
    let session = try show([
        [
            resetGraphics(width: 3, height: 1),
            createSurface(1, width: 3, height: 1),
            uncompressed(1, width: 3, height: 1, [red, green, blue]),
            alpha(1, width: 3, height: 1, [0x10, 0x20, 0x30]),
            mapToWindow(surface: 1, window: 5, width: 3, height: 1),
        ],
        [mapToOutput(1)],
        [alpha(1, width: 1, height: 1, x: 1, [0x40]), uncompressed(1, width: 1, height: 1, x: 2, [white])],
        [mapToWindow(surface: 1, window: 5, width: 3, height: 1)],
    ])

    #expect(session.pictures.map(\.pixels) == [
        [[0, 0, 0xFF, 0x10], [0, 0xFF, 0, 0x20], [0xFF, 0, 0, 0x30]],
        [red, green, blue],
        [red, green, white],
        [[0, 0, 0xFF, 0x10], [0, 0xFF, 0, 0x40], [0xFF, 0xFF, 0xFF, 0x30]],
    ])
    #expect(session.pictures.map { $0.frame.windowMapping?.hasAlpha } == [true, nil, nil, true])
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
    #expect(session.pictures.map(\.frame.frameID) == [1, 2, 3, 4])
    #expect(session.pictures.prefix(3).map { $0.pixels.map { $0[3] } } == [
        values,
        values,
        Array(repeating: 1, count: 64) + values.dropFirst(64),
    ])
    for (picture, luma) in zip(session.pictures, [20, 120, 120, 220]) {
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
    #expect(direct.frame.windowMapping == RDPGraphicsWindowMapping(
        windowID: 5,
        width: 60,
        height: 50,
        surfaceWidth: 64,
        surfaceHeight: 64
    ))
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

/// An opaque window's video scales as other pictures do.
@Test(arguments: WindowVideo.allCases)
private func anOpaqueWindowScalesItsVideo(video: WindowVideo) throws {
    let updates = try video.updates(surface: 1, lumas: [20, 220])
    let session = try show([
        [
            resetGraphics(width: 8, height: 8),
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 5, width: 60, height: 40, target: (32, 128)),
            updates[0],
        ],
        [fill(1, red, RDPGFXRect16(left: 56, top: 0, right: 64, bottom: 4)), updates[1]],
        [fill(1, red, RDPGFXRect16(left: 56, top: 0, right: 64, bottom: 4))],
    ])

    #expect(session.failures == [])
    #expect(session.pictures.map(\.size) == [[30, 80], [30, 80], [30, 80]])
    #expect(session.pictures.allSatisfy { !$0.isMarkedPremultiplied && $0.pixels.allSatisfy { $0[3] == 0xFF } })
    for (picture, luma) in zip(session.pictures, [20, 220, 220]) {
        #expect(picture.isGrey(luma, 0, 0) && picture.isGrey(luma, 27, 7) && picture.isGrey(luma, 29, 79))
    }
    let last = try #require(session.pictures.last)
    #expect(last.pixel(28, 0) == red && last.pixel(29, 7) == red)
    #expect(last.isGrey(220, 28, 8))
    #expect(last.frame.regionRects == [RDPFrameRect(left: 28, top: 0, right: 30, bottom: 8)])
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

/// Alpha alone shows nothing, however often it comes and wherever the surface is mapped: the
/// window appears with its video.
@Test func aWindowWithAlphaButNoColourDoesNotShow() throws {
    let units = try greys(20, 120, 130)
    let values = (0 ..< 64 * 64).map { UInt8(truncatingIfNeeded: $0) }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 5, width: 64, height: 64),
            video(1, units[1]),
            alpha(1, width: 64, height: 64, values),
        ],
        [video(1, units[2]), alpha(1, width: 64, height: 1, Array(repeating: 9, count: 64))],
        [mapToWindow(surface: 1, window: 5, width: 60, height: 60)],
        [mapToOutput(1)],
        [mapToWindow(surface: 1, window: 5, width: 64, height: 64)],
        [video(1, units[0])],
    ])

    #expect(session.failures.count == 2)
    #expect(session.pictures.map(\.frame.frameID) == [6])
    let picture = try #require(session.pictures.last)
    #expect(picture.pixels.map { $0[3] } == Array(repeating: 9, count: 64) + values.dropFirst(64))
    #expect(picture.isGrey(20, 0, 0) && picture.isGrey(20, 63, 63))
}

/// A window mapped again shows its later video as decoded, as before.
@Test func aWindowMappedAgainStillShowsItsVideoAsDecoded() throws {
    let units = try greys(20, 60, 120)
    let half = RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 32)
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 5, width: 64, height: 64),
            video(1, units[0]),
        ],
        [video(1, units[1], region: half)],
        [mapToWindow(surface: 1, window: 5, width: 60, height: 64)],
        [video(1, units[2], region: half)],
    ])

    #expect(session.pictures.map(\.frame.contentKind) == [.video, .video, .bitmap, .video])
}

/// The decoder's own copy within a window brings the alpha the server had set there, however
/// lately.
@Test func aCopiedVideosAlphaIsItsLatest() throws {
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 5, width: 64, height: 64),
            video(1, try greys(100)[0]),
            alpha(1, width: 64, height: 1, Array(repeating: 0x40, count: 64)),
        ],
        [
            alpha(1, width: 8, height: 8, Array(repeating: 0x80, count: 64)),
            copySurface(1, to: 1, RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8), at: [(32, 32)]),
        ],
    ])

    #expect(session.failures == [])
    let picture = try #require(session.pictures.last)
    #expect([(0, 0), (39, 32), (39, 39)].allSatisfy { picture.pixel($0.0, $0.1)[3] == 0x80 && picture.isGrey(100, $0.0, $0.1) })
    #expect([(40, 32), (0, 8)].allSatisfy { picture.pixel($0.0, $0.1)[3] == 0xFF })
    #expect(picture.pixel(8, 0)[3] == 0x40)
}

/// Video drawn over a fill in the same frame hides the fill's colour, not its alpha.
@Test func videoKeepsTheAlphaOfTheFillUnderIt() throws {
    let updates = try greys(100, 200)
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToWindow(surface: 1, window: 5, width: 64, height: 64),
            video(1, updates[0]),
            alpha(1, width: 1, height: 1, x: 63, y: 63, [0x10]),
        ],
        [fill(1, [0, 0, 0, 0x40], RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)), video(1, updates[1])],
    ])

    #expect(session.failures == [])
    let picture = try #require(session.pictures.last)
    #expect(picture.pixel(7, 7)[3] == 0x40 && picture.isGrey(200, 7, 7))
    #expect(picture.pixel(8, 8)[3] == 0xFF && picture.isGrey(200, 8, 8))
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
/// the window to another, or until they take too much.
@Test func windowsPicturesAreFreedWithTheirSurfaces() throws {
    let compositor = RDPDecodedVideoSurfaceCompositor(maximumPictureByteCount: 3 * 16)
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
    for window: UInt64 in 6 ... 8 {
        try show(UInt16(window), window: window)
    }
    #expect(compositor.windowPictureCount == 3)
    try show(9, window: 9)
    #expect(compositor.windowPictureCount == 1)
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

/// `decode(_:)` gives a frame's image without composing it, so it crops the update to the part of
/// the surface the window shows.
@Test(arguments: [
    ("a bitmap", nil, [60, 50]),
    ("video", .square64, [60, 50]),
    ("video of its middle", RDPGFXRect16(left: 16, top: 32, right: 48, bottom: 64), [32, 18]),
    ("video of its corner", RDPGFXRect16(left: 32, top: 32, right: 64, bottom: 64), [28, 18]),
    ("video beside what it shows", RDPGFXRect16(left: 32, top: 60, right: 64, bottom: 64), [32, 4]),
] as [(String, RDPGFXRect16?, [Int])])
func aWindowsDecodedImageIsItsPartOfTheSurface(update: String, videoRect: RDPGFXRect16?, size: [Int]) throws {
    let unit = try greys(100)[0]
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            videoRect.map { video(1, unit, $0) } ?? fill(1, red),
            mapToWindow(surface: 1, window: 5, width: 60, height: 50),
        ],
    ])
    let image = try RDPVideoToolboxFrameDecoder().decode(try #require(session.snapshots.first))
    #expect([image.width, image.height] == size)
}
