import Foundation
@testable import RDPKit
import Testing

@Test func compositorCopiesSurfaceCacheEntriesBackToSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 4, height: 4), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 4)]
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 1,
            cacheKey: 0x0102_0304_0506_0708,
            cacheSlot: 7,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x09, 0x08, 0x07, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 4)]
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try cacheToSurfaceMessage(cacheSlot: 7, surfaceID: 1, points: [RDPGFXPoint16(x: 2, y: 2)]),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 42))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.frameID == 42)
    #expect(frame.codecName == "surface-bgra")
    #expect(frame.contentKind == .bitmap)
    #expect(frame.destinationRect == RDPFrameRect(left: 0, top: 0, right: 4, bottom: 4))
    #expect(frame.decodedBitmapBytesPerRow == 16)
    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 16) == [0x09, 0x08, 0x07, 0xFF])
    #expect(pixel(atX: 2, y: 2, data: bitmapData, bytesPerRow: 16) == [0x01, 0x02, 0x03, 0xFF])
    #expect(compositor.makeFrame(frameID: 43) == nil)
}

@Test func compositorDeletesSurfaceState() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 20, width: 2, height: 2), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 20,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)]
        ),
        clearCodec: clearCodec
    )
    try compositor.process(try deleteSurfaceMessage(surfaceID: 20), clearCodec: clearCodec)

    #expect(compositor.makeFrame(frameID: 25) == nil)
    #expect(compositor.surfaceRect(surfaceID: 20) == nil)
}

@Test func compositorPreservesSurfacesCacheAndContextsAcrossGraphicsReset() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)]
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 1,
            cacheKey: 1,
            cacheSlot: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 1,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 7,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTileStream()
        ),
        clearCodec: clearCodec
    )

    try compositor.process(try resetGraphicsMessage(width: 1920, height: 1080), clearCodec: clearCodec)
    try compositor.process(
        try cacheToSurfaceMessage(cacheSlot: 1, surfaceID: 1, points: [RDPGFXPoint16(x: 1, y: 1)]),
        clearCodec: clearCodec
    )
    try compositor.process(
        try deleteEncodingContextMessage(surfaceID: 1, codecContextID: 7),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 26))
    let bitmapData = try #require(frame.decodedBitmapData)
    #expect(compositor.outputRect() == RDPFrameRect(left: 0, top: 0, right: 1920, bottom: 1080))
    #expect(frame.graphicsOutputRect == compositor.outputRect())
    #expect(pixel(atX: 1, y: 1, data: bitmapData, bytesPerRow: 256) == [0x01, 0x02, 0x03, 0xFF])
}

@Test func compositorValidatesResetAndSurfaceLifetime() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 2, height: 2), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try createSurfaceMessage(surfaceID: 1, width: 2, height: 2),
            clearCodec: clearCodec
        )
    }
    try compositor.process(try deleteSurfaceMessage(surfaceID: 1), clearCodec: clearCodec)
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(try deleteSurfaceMessage(surfaceID: 1), clearCodec: clearCodec)
    }
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try makeGraphicsMessage(commandID: RDPGFXCommandID.resetGraphics, payload: Data()),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorEmitsEveryDirtySurfaceAtFrameEnd() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 4, outputHeight: 2)
    let clearCodec = RDPClearCodecDecoder()
    for surfaceID: UInt16 in [1, 2] {
        try compositor.process(
            try createSurfaceMessage(surfaceID: surfaceID, width: 2, height: 2),
            clearCodec: clearCodec
        )
        try compositor.process(
            try mapSurfaceToOutputMessage(surfaceID: surfaceID, x: UInt32(surfaceID - 1) * 2, y: 0),
            clearCodec: clearCodec
        )
        try compositor.process(
            try solidFillMessage(
                surfaceID: surfaceID,
                color: [UInt8(surfaceID), 0x02, 0x03, 0xFF],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)]
            ),
            clearCodec: clearCodec
        )
    }

    let frames = compositor.makeFrames(frameID: 27)

    #expect(frames.map(\.surfaceID) == [1, 2])
    #expect(frames.map(\.frameID) == [27, 27])
    #expect(frames.map(\.graphicsOutputRect) == [
        RDPFrameRect(left: 0, top: 0, right: 4, bottom: 2),
        RDPFrameRect(left: 0, top: 0, right: 4, bottom: 2),
    ])
    #expect(frames.map(\.destinationRect) == [
        RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2),
        RDPFrameRect(left: 2, top: 0, right: 4, bottom: 2),
    ])
    #expect(compositor.makeFrames(frameID: 28).isEmpty)
}

@Test func compositorFramesCarryTheLastGraphicsResetMonitors() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(
        try resetGraphicsMessage(width: 4, height: 2, monitors: [
            RDPMonitorDefinition(left: 0, top: 0, right: 1, bottom: 1, flags: RDPMonitorDefinition.primary),
            RDPMonitorDefinition(left: 2, top: 0, right: 3, bottom: 1, flags: 0),
        ]),
        clearCodec: clearCodec
    )
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 4, height: 2), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    let fill = try solidFillMessage(
        surfaceID: 1,
        color: [0x01, 0x02, 0x03, 0xFF],
        rects: [RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 2)]
    )
    try compositor.process(fill, clearCodec: clearCodec)

    #expect(compositor.makeFrames(frameID: 1).map(\.monitors) == [[
        RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2), isPrimary: true),
        RDPRemoteMonitor(rect: RDPFrameRect(left: 2, top: 0, right: 4, bottom: 2), isPrimary: false, index: 1),
    ]])

    try compositor.process(try resetGraphicsMessage(width: 4, height: 2), clearCodec: clearCodec)
    try compositor.process(fill, clearCodec: clearCodec)

    #expect(compositor.makeFrames(frameID: 2).map(\.monitors) == [[]])
}

@Test func compositorDoesNotEmitUnmappedOffscreenSurfaces() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 2, height: 2), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)]
        ),
        clearCodec: clearCodec
    )

    #expect(compositor.surfaceRect(surfaceID: 1) == nil)
    #expect(compositor.makeFrames(frameID: 29).isEmpty)
}

@Test func compositorUsesSolidFillAlphaOnlyForARGBSurfaces() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    for (surfaceID, pixelFormat) in [
        (UInt16(1), RDPGFXPixelFormat.argb8888),
        (UInt16(2), RDPGFXPixelFormat.xrgb8888),
    ] {
        try compositor.process(
            try createSurfaceMessage(surfaceID: surfaceID, width: 1, height: 1, pixelFormat: pixelFormat),
            clearCodec: clearCodec
        )
        try compositor.process(
            try mapSurfaceToOutputMessage(surfaceID: surfaceID, x: 0, y: 0),
            clearCodec: clearCodec
        )
        try compositor.process(
            try solidFillMessage(
                surfaceID: surfaceID,
                color: [0x01, 0x02, 0x03, 0x40],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)]
            ),
            clearCodec: clearCodec
        )
    }

    let frames = compositor.makeFrames(frameID: 30)
    let argbData = try #require(frames.first { $0.surfaceID == 1 }?.decodedBitmapData)
    let xrgbData = try #require(frames.first { $0.surfaceID == 2 }?.decodedBitmapData)
    #expect(Array(argbData) == [0x01, 0x02, 0x03, 0x40])
    #expect(Array(xrgbData) == [0x01, 0x02, 0x03, 0xFF])
}

/// Windows mixed mode draws text beside video on one surface. The snapshot keeps only what
/// other codecs drew last, so the decoded video is not painted over from this compositor.
@Test func compositorLeavesAreasVideoWroteLastOutOfItsSnapshots() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    for surfaceID: UInt16 in [1, 2] {
        try compositor.process(
            try createSurfaceMessage(surfaceID: surfaceID, width: 2, height: 2),
            clearCodec: clearCodec
        )
        try compositor.process(
            try mapSurfaceToOutputMessage(surfaceID: surfaceID, x: 0, y: 0),
            clearCodec: clearCodec
        )
        try compositor.process(
            try solidFillMessage(
                surfaceID: surfaceID,
                color: [UInt8(surfaceID), 0x02, 0x03, 0xFF],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)]
            ),
            clearCodec: clearCodec
        )
    }

    compositor.noteVideo(RDPGraphicsFrameSnapshot(
        frameID: 29,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2),
        regionRects: [RDPFrameRect(left: 0, top: 0, right: 1, bottom: 2)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    ))
    let frames = compositor.makeFrames(frameID: 29)

    #expect(frames.map(\.surfaceID) == [1, 2])
    #expect(frames.map(\.regionRects) == [
        [RDPFrameRect(left: 1, top: 0, right: 2, bottom: 2)],
        [RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2)],
    ])
    #expect(compositor.makeFrames(frameID: 30).isEmpty)
}

/// Video regions are relative to the update's destination; the area around them stays dirty.
@Test func compositorKeepsTextAroundVideoDrawnInsideIt() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 4, height: 4), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 4)]
        ),
        clearCodec: clearCodec
    )

    compositor.noteVideo(RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 1, top: 1, right: 3, bottom: 3),
        regionRects: [RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    ))

    #expect(compositor.makeFrames(frameID: 1).map(\.regionRects) == [[
        RDPFrameRect(left: 0, top: 0, right: 4, bottom: 1),
        RDPFrameRect(left: 0, top: 3, right: 4, bottom: 4),
        RDPFrameRect(left: 0, top: 1, right: 1, bottom: 3),
        RDPFrameRect(left: 3, top: 1, right: 4, bottom: 3),
    ]])
}

/// gnome-remote-desktop encodes AVC420 into unmapped surface 1 and copies it
/// to mapped surface 0 every frame (gnome fixture, sequence 143-144). The copy
/// brings pixels the compositor never decoded; neither this frame nor a later
/// one without video may paint them as a black bitmap over the video.
@Test func compositorDoesNotPaintCopiedVideoAsBlackInALaterFrame() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 64, outputHeight: 32)
    let clearCodec = RDPClearCodecDecoder()
    let fullSurface = RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 32)
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    let video = RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(fullSurface),
        regionRects: [RDPFrameRect(fullSurface)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    )
    compositor.noteVideo(video)
    let copy = try surfaceToSurfaceMessage(
        sourceSurfaceID: 1,
        destinationSurfaceID: 0,
        sourceRect: fullSurface,
        destinationPoints: [RDPGFXPoint16(x: 0, y: 0)]
    )

    // The decoder never got surface 1, so the client retargets its video instead.
    #expect(try compositor.process(copy, clearCodec: clearCodec) == nil)
    #expect(compositor.makeFrames(frameID: 1).isEmpty)
    // The next frame has no updates.
    #expect(compositor.makeFrames(frameID: 2).isEmpty)
}

/// A scroll of a surface carrying video copies pixels only the decoder holds, so the
/// decoder makes the copy; the session paints only what it drew there itself.
@Test func compositorHandsCopiesOfDecodedVideoToTheDecoder() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 64, outputHeight: 32)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try createSurfaceMessage(surfaceID: 2, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 0, width: 64, height: 32))
    #expect(compositor.makeFrames(frameID: 1).isEmpty)

    // Text over the video, then its top half scrolled down.
    try compositor.process(
        try solidFillMessage(surfaceID: 0, color: [0x01, 0x02, 0x03, 0xFF], rects: [RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)]),
        clearCodec: clearCodec
    )
    let scroll = try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 0,
            destinationSurfaceID: 0,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 16),
            destinationPoints: [RDPGFXPoint16(x: 0, y: 16)]
        ),
        clearCodec: clearCodec
    )
    #expect(scroll?.surfaceCopy == RDPGraphicsSurfaceCopy(source: .surface(0), destination: .surface(0), blocks: [.init(
        source: RDPFrameRect(left: 0, top: 0, right: 64, bottom: 16),
        destination: RDPFrameRect(left: 0, top: 16, right: 64, bottom: 32)
    )]))
    // The decoder's copy lacks the text, which the session paints at both places.
    #expect(compositor.makeFrames(frameID: 2).map(\.regionRects) == [[
        RDPFrameRect(left: 0, top: 0, right: 8, bottom: 8),
        RDPFrameRect(left: 0, top: 16, right: 8, bottom: 24),
    ]])

    // A copy of pixels only the session holds is the session's to paint.
    try compositor.process(
        try solidFillMessage(surfaceID: 2, color: [0x04, 0x05, 0x06, 0xFF], rects: [RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 32)]),
        clearCodec: clearCodec
    )
    let sessionCopy = try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 2,
            destinationSurfaceID: 0,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16),
            destinationPoints: [RDPGFXPoint16(x: 48, y: 0)]
        ),
        clearCodec: clearCodec
    )
    #expect(sessionCopy == nil)
    #expect(compositor.makeFrames(frameID: 3).map(\.regionRects) == [[RDPFrameRect(left: 48, top: 0, right: 64, bottom: 16)]])

    // The decoder holds what its copies put into an unmapped surface, and copies it on.
    #expect(!compositor.isOnDecoder(surfaceID: 2))
    try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 0,
            destinationSurfaceID: 2,
            sourceRect: RDPGFXRect16(left: 16, top: 16, right: 32, bottom: 32),
            destinationPoints: [RDPGFXPoint16(x: 0, y: 0)]
        ),
        clearCodec: clearCodec
    )
    #expect(compositor.isOnDecoder(surfaceID: 2))
    let copyBack = try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 2,
            destinationSurfaceID: 0,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16),
            destinationPoints: [RDPGFXPoint16(x: 48, y: 16)]
        ),
        clearCodec: clearCodec
    )
    #expect(copyBack?.surfaceCopy?.source == .surface(2))
    #expect(compositor.makeFrames(frameID: 4).isEmpty)
}

/// Cache entries of decoded video are the decoder's too. It drops them when the server
/// evicts them, or refills their slots with pixels only the session holds.
@Test func compositorHandsCacheCopiesOfDecodedVideoToTheDecoder() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 64, outputHeight: 32)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 0, width: 64, height: 32))

    let store = try compositor.process(
        try surfaceToCacheMessage(surfaceID: 0, cacheKey: 1, cacheSlot: 3, sourceRect: RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16)),
        clearCodec: clearCodec
    )
    #expect(store?.surfaceCopy == RDPGraphicsSurfaceCopy(source: .surface(0), destination: .cacheSlot(3), blocks: [.init(
        source: RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16),
        destination: RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16)
    )]))
    let restore = try compositor.process(
        try cacheToSurfaceMessage(cacheSlot: 3, surfaceID: 0, points: [RDPGFXPoint16(x: 48, y: 16)]),
        clearCodec: clearCodec
    )
    #expect(restore?.surfaceCopy == RDPGraphicsSurfaceCopy(source: .cacheSlot(3), destination: .surface(0), blocks: [.init(
        source: RDPFrameRect(left: 0, top: 0, right: 16, bottom: 16),
        destination: RDPFrameRect(left: 48, top: 16, right: 64, bottom: 32)
    )]))
    #expect(compositor.makeFrames(frameID: 1).isEmpty)
    #expect(compositor.decoderCacheSlots == [3])

    try compositor.process(try evictCacheEntryMessage(cacheSlot: 3), clearCodec: clearCodec)
    try compositor.process(
        try surfaceToCacheMessage(surfaceID: 0, cacheKey: 2, cacheSlot: 4, sourceRect: RDPGFXRect16(left: 16, top: 0, right: 32, bottom: 16)),
        clearCodec: clearCodec
    )
    try compositor.process(
        try solidFillMessage(surfaceID: 0, color: [0x01, 0x02, 0x03, 0xFF], rects: [RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 32)]),
        clearCodec: clearCodec
    )
    let refill = try compositor.process(
        try surfaceToCacheMessage(surfaceID: 0, cacheKey: 3, cacheSlot: 4, sourceRect: RDPGFXRect16(left: 16, top: 0, right: 32, bottom: 16)),
        clearCodec: clearCodec
    )
    #expect(refill == nil)
    #expect(compositor.takeEvictedDecoderCacheSlots() == [3, 4])
    #expect(compositor.takeEvictedDecoderCacheSlots().isEmpty)
    #expect(compositor.decoderCacheSlots.isEmpty)
}

/// ClearCodec layers draw over the destination: over video, only what they drew is the
/// session's to paint.
@Test func compositorKeepsVideoThatClearCodecLayersDoNotCover() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 8, outputHeight: 8)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 8, height: 8), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 0, width: 8, height: 8))

    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 0,
            codecID: RDPGFXCodecID.clearCodec,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 2, top: 2, right: 6, bottom: 6),
            bitmapData: clearCodecRawRegionStream(width: 2, height: 1, pixels: [0x10, 0x20, 0x30, 0x40, 0x50, 0x60])
        ),
        clearCodec: clearCodec
    )

    #expect(compositor.makeFrames(frameID: 1).map(\.regionRects) == [[RDPFrameRect(left: 2, top: 2, right: 4, bottom: 3)]])
}

/// A ClearCodec glyph stored over video keeps video pixels only the decoder holds, so the
/// decoder stores the glyph too, and draws it where the server hits it.
@Test func compositorHandsClearCodecGlyphsOverVideoToTheDecoder() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 8, outputHeight: 8)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 8, height: 8), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 0, width: 8, height: 8))
    let glyphRect = RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2)

    // One covered pixel; the glyph's other three are video.
    var store = clearCodecRawRegionStream(width: 1, height: 1, pixels: [0x10, 0x20, 0x30])
    store[0] = 0x01
    store.insert(contentsOf: [0x05, 0x00], at: 2)
    let stored = try compositor.process(
        try wireToSurface1Message(
            surfaceID: 0,
            codecID: RDPGFXCodecID.clearCodec,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2),
            bitmapData: store
        ),
        clearCodec: clearCodec
    )
    #expect(stored?.surfaceCopy == RDPGraphicsSurfaceCopy(source: .surface(0), destination: .clearCodecGlyph(5), blocks: [.init(
        source: glyphRect,
        destination: glyphRect
    )]))
    #expect(compositor.makeFrames(frameID: 1).map(\.regionRects) == [[RDPFrameRect(left: 0, top: 0, right: 1, bottom: 1)]])

    let hit = try compositor.process(
        try wireToSurface1Message(
            surfaceID: 0,
            codecID: RDPGFXCodecID.clearCodec,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 4, top: 4, right: 6, bottom: 6),
            bitmapData: Data([0x03, 0x01, 0x05, 0x00])
        ),
        clearCodec: clearCodec
    )
    #expect(hit?.surfaceCopy == RDPGraphicsSurfaceCopy(source: .clearCodecGlyph(5), destination: .surface(0), blocks: [.init(
        source: glyphRect,
        destination: RDPFrameRect(left: 4, top: 4, right: 6, bottom: 6)
    )]))
    // The decoder's glyph lacks the covered pixel, which the session paints.
    #expect(compositor.makeFrames(frameID: 2).map(\.regionRects) == [[RDPFrameRect(left: 4, top: 4, right: 5, bottom: 5)]])
}

/// Alpha over video, as Windows sends for RemoteApp windows: only the decoder has the
/// colour of what video wrote last, so it takes the alpha there itself. The output has none.
@Test(arguments: [false, true])
func compositorHandsAlphaOverAWindowsVideoToTheDecoder(inWindow: Bool) throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 4, outputHeight: 4)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 4, height: 4), clearCodec: clearCodec)
    try compositor.apply(inWindow ? mapToWindow(surface: 0, window: 5, width: 4, height: 4) : mapToOutput(0))
    try compositor.apply(fill(0, [1, 2, 3, 0xFF], RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 1)))
    var video = fullSurfaceVideo(surfaceID: 0, width: 4, height: 4)
    video.regionRects = [RDPFrameRect(left: 0, top: 1, right: 4, bottom: 4)]
    compositor.noteVideo(video)

    #expect(try compositor.process(
        graphicsHeader(alpha(0, width: 4, height: 4, Array(repeating: 0x40, count: 16))),
        clearCodec: clearCodec
    ) == nil)

    let alphaFrames = compositor.takeAlphaFrames(frameID: 1)
    #expect(alphaFrames.map(\.contentKind) == (inWindow ? [.alpha] : []))
    #expect(alphaFrames.map(\.destinationRect) == (inWindow ? [RDPFrameRect(left: 0, top: 0, right: 4, bottom: 4)] : []))
    #expect(alphaFrames.map(\.regionRects) == (inWindow ? [[RDPFrameRect(left: 0, top: 1, right: 4, bottom: 4)]] : []))
    for frame in alphaFrames {
        #expect(pixel(atX: 2, y: 3, data: try #require(frame.decodedBitmapData), bytesPerRow: 16)[3] == 0x40)
    }
    // The row video never wrote is the session's, colour and alpha.
    let bitmap = try #require(compositor.makeFrame(frameID: 1))
    #expect(bitmap.regionRects == [RDPFrameRect(left: 0, top: 0, right: 4, bottom: 1)])
    #expect(pixel(atX: 2, y: 0, data: try #require(bitmap.decodedBitmapData), bytesPerRow: 16) == [1, 2, 3, 0x40])
}

/// A surface's video before the decoder gets the surface is held from its last keyframe on,
/// within bounds. Past them the surface misses it once it shows, which is said once.
@Test func compositorHoldsVideoOfSurfacesTheDecoderLacksWithinBounds() throws {
    let limit = RDPGFXSurfaceCompositor.maximumHeldVideoCount
    func held(_ units: [RDPGraphicsFrameSnapshot], otherByteCount: Int = 0) throws -> (count: Int, lacking: [[UInt16]]) {
        let compositor = RDPGFXSurfaceCompositor(outputWidth: 4, outputHeight: 4)
        for surfaceID: UInt16 in [1, 2] {
            try compositor.apply(createSurface(surfaceID, width: 4, height: 4))
        }
        let other = otherByteCount > 0 ? [h264Video(surfaceID: 2, nalUnitTypes: [7, 8, 5], byteCount: otherByteCount)] : []
        for var unit in other + units {
            #expect(compositor.receiveVideo(&unit))
            #expect(!compositor.decoderTakesVideo(unit))
        }
        #expect(compositor.takeHeldVideo(surfaceID: 1).isEmpty)
        #expect(compositor.takeSurfacesLackingVideo().isEmpty)
        try compositor.apply(mapToOutput(1))
        let count = compositor.takeHeldVideo(surfaceID: 1).count
        #expect(compositor.takeHeldVideo(surfaceID: 1).isEmpty)
        return (count, [compositor.takeSurfacesLackingVideo(), compositor.takeSurfacesLackingVideo()])
    }
    let keyframe = h264Video(surfaceID: 1, nalUnitTypes: [7, 8, 5])
    let later = h264Video(surfaceID: 1, nalUnitTypes: [1])
    // It brings back only a part of what the video before it drew.
    var partialKeyframe = keyframe
    partialKeyframe.regionRects = [RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2)]
    func stream(_ laterCount: Int, _ rest: RDPGraphicsFrameSnapshot...) -> [RDPGraphicsFrameSnapshot] {
        [keyframe] + Array(repeating: later, count: laterCount) + rest
    }

    for (units, count) in [
        (stream(limit - 1), limit),
        (stream(3 * limit, keyframe, later), 2),
        ([later, keyframe], 1),
        (stream(1, partialKeyframe), 3),
        // What comes after it can draw the rest, as the keyframe itself is the whole picture.
        (stream(limit - 1, partialKeyframe, later), 2),
        ([], 0),
    ] {
        let result = try held(units)
        #expect(result.count == count)
        #expect(result.lacking == [[], []])
    }
    for (units, count) in [
        (stream(limit), 0),
        (stream(limit - 1, partialKeyframe), 1),
        ([later], 0),
    ] {
        let result = try held(units)
        #expect(result.count == count)
        #expect(result.lacking == [[1], []])
    }

    // The bytes are bounded for all surfaces together.
    let half = RDPGFXSurfaceCompositor.maximumHeldVideoByteCount / 2
    let large = h264Video(surfaceID: 1, nalUnitTypes: [7, 8, 5], byteCount: half)
    #expect(try held([large]).count == 1)
    #expect(try held([large, h264Video(surfaceID: 1, nalUnitTypes: [1], byteCount: half)]).lacking == [[1], []])
    #expect(try held([large], otherByteCount: half).lacking == [[1], []])
}

/// Video the decoder cannot decode on a surface it holds, shown nowhere, is missed there until a
/// keyframe or anything else draws over it.
@Test func compositorKnowsTheVideoItsDecoderCouldNotDecode() throws {
    let keyframe = h264Video(surfaceID: 1, nalUnitTypes: [7, 8, 5])
    var partialKeyframe = keyframe
    partialKeyframe.regionRects = [RDPFrameRect(left: 0, top: 0, right: 2, bottom: 2)]
    let part = RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 3)
    for (next, fills, lacking) in [
        ([], [], [1]),
        ([partialKeyframe], [], [1]),
        ([keyframe], [], []),
        ([], [part], [1]),
        ([], [part, RDPGFXRect16(left: 0, top: 3, right: 4, bottom: 4)], []),
        ([partialKeyframe], [RDPGFXRect16(left: 2, top: 0, right: 4, bottom: 4), RDPGFXRect16(left: 0, top: 2, right: 2, bottom: 4)], []),
    ] as [([RDPGraphicsFrameSnapshot], [RDPGFXRect16], [UInt16])] {
        let compositor = RDPGFXSurfaceCompositor(outputWidth: 4, outputHeight: 4)
        try compositor.apply(createSurface(1, width: 4, height: 4))
        try compositor.apply(mapToOutput(1))
        try compositor.apply(mapToWindow(surface: 1, window: 5, width: 0, height: 0))
        var lost = h264Video(surfaceID: 1, nalUnitTypes: [1])
        #expect(!compositor.receiveVideo(&lost))
        for var unit in next {
            #expect(compositor.receiveVideo(&unit))
            #expect(compositor.decoderTakesVideo(unit))
        }
        for rect in fills {
            try compositor.apply(fill(1, [0, 0, 0xFF, 0xFF], rect))
        }
        #expect(compositor.takeSurfacesLackingVideo() == [])
        try compositor.apply(mapToOutput(1))
        #expect(compositor.takeSurfacesLackingVideo() == lacking)
        #expect(compositor.takeSurfacesLackingVideo() == [])
    }
}

/// Copies of missing video are missing where they go, on a surface, by way of the cache, and out of
/// one the decoder holds.
@Test(arguments: ["a surface", "the cache"], [false, true])
func compositorKnowsWhereMissingVideoIsCopied(through way: String, isOnDecoder: Bool) throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 4, outputHeight: 4)
    for surfaceID: UInt16 in [1, 2] {
        try compositor.apply(createSurface(surfaceID, width: 4, height: 4))
    }
    if isOnDecoder {
        try compositor.apply(mapToOutput(1))
        try compositor.apply(mapToWindow(surface: 1, window: 5, width: 0, height: 0))
    }
    var lost = h264Video(surfaceID: 1, nalUnitTypes: [1])
    #expect(compositor.receiveVideo(&lost) == !isOnDecoder)
    let part = RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
    if way == "the cache" {
        try compositor.apply(cache(1, slot: 1, part))
        try compositor.apply(restore(slot: 1, to: 2, at: [(1, 1)]))
    } else {
        try compositor.apply(copySurface(1, to: 2, part, at: [(1, 1)]))
    }
    try compositor.apply(mapToOutput(2))
    #expect(compositor.takeSurfacesLackingVideo() == [2])
}

@Test func compositorCollapsesHeldBackDirtyRectsIntoBoundingBox() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1_026, height: 2), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: (0 ..< 1_024).map { RDPGFXRect16(left: $0, top: 0, right: $0 + 1, bottom: 1) }
                + [RDPGFXRect16(left: 1_025, top: 1, right: 1_026, bottom: 2)]
        ),
        clearCodec: clearCodec
    )
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)

    let frame = try #require(compositor.makeFrame(frameID: 1))

    #expect(frame.regionRects == [RDPFrameRect(left: 0, top: 0, right: 1_026, bottom: 2)])
}

/// The bounding box of a collapsed dirty list leaves out video inside it, which only the
/// decoder holds, whether a fill or the video itself takes the list past its limit.
@Test func compositorLeavesVideoOutOfACollapsedDirtyList() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1_026, height: 3), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    func video(_ region: RDPFrameRect) {
        compositor.noteVideo(RDPGraphicsFrameSnapshot(
            frameID: 1,
            surfaceID: 1,
            codecID: RDPGFXCodecID.avc420,
            codecName: "avc420",
            pixelFormat: RDPGFXPixelFormat.xrgb8888,
            destinationRect: RDPFrameRect(left: 0, top: 0, right: 1_026, bottom: 3),
            regionRects: [region],
            encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
        ))
    }
    func fill(_ rects: [RDPGFXRect16]) throws {
        try compositor.process(try solidFillMessage(surfaceID: 1, color: [0x01, 0x02, 0x03, 0xFF], rects: rects), clearCodec: clearCodec)
    }

    // Video in the middle row, then 1,025 fills above and below it.
    video(RDPFrameRect(left: 0, top: 1, right: 1_026, bottom: 2))
    try fill(
        (0 ..< 1_024).map { RDPGFXRect16(left: $0, top: 0, right: $0 + 1, bottom: 1) }
            + [RDPGFXRect16(left: 1_025, top: 2, right: 1_026, bottom: 3)]
    )
    #expect(compositor.makeFrames(frameID: 1).map(\.regionRects) == [[
        RDPFrameRect(left: 0, top: 0, right: 1_026, bottom: 1),
        RDPFrameRect(left: 0, top: 2, right: 1_026, bottom: 3),
    ]])

    // 1,024 fills, then video that cuts one of them in two.
    try fill(
        (0 ..< 1_023).map { RDPGFXRect16(left: $0, top: 0, right: $0 + 1, bottom: 1) }
            + [RDPGFXRect16(left: 0, top: 2, right: 1_026, bottom: 3)]
    )
    video(RDPFrameRect(left: 1, top: 2, right: 2, bottom: 3))
    #expect(compositor.makeFrames(frameID: 2).map(\.regionRects) == [[
        RDPFrameRect(left: 0, top: 0, right: 1_026, bottom: 1),
        RDPFrameRect(left: 0, top: 2, right: 1, bottom: 3),
        RDPFrameRect(left: 2, top: 2, right: 1_026, bottom: 3),
    ]])
}

/// A copy that takes a dirty list past its limit leaves out video too, including the video
/// it copies, which only the decoder holds at the destination as well.
@Test func compositorLeavesVideoOutOfADirtyListACopyCollapses() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1_026, height: 4), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 1_026, bottom: 4),
        regionRects: [RDPFrameRect(left: 0, top: 1, right: 1_026, bottom: 2)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    ))
    // 1,024 fills: 1,023 pixels of the top row and one of the bottom row.
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: (0 ..< 1_023).map { RDPGFXRect16(left: $0, top: 0, right: $0 + 1, bottom: 1) }
                + [RDPGFXRect16(left: 0, top: 3, right: 1, bottom: 4)]
        ),
        clearCodec: clearCodec
    )

    // A 2x2 block, two fills above two video pixels, copied to the bottom right: its fill
    // row is the 1,025th rectangle, and only the decoder holds its video row there too.
    try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 1,
            destinationSurfaceID: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2),
            destinationPoints: [RDPGFXPoint16(x: 1_024, y: 2)]
        ),
        clearCodec: clearCodec
    )

    #expect(compositor.makeFrames(frameID: 1).map(\.regionRects) == [[
        RDPFrameRect(left: 0, top: 0, right: 1_026, bottom: 1),
        RDPFrameRect(left: 0, top: 2, right: 1_026, bottom: 3),
        RDPFrameRect(left: 0, top: 3, right: 1_024, bottom: 4),
    ]])
}

/// Cutting video out of a collapsed dirty list never takes out more than the video: a video
/// area whose cut would leave more than 512 pieces stays in the box and is painted over, as
/// every one inside the box was before the box left video out, and every fill around it stays
/// dirty.
@Test func compositorKeepsEveryFillWhenVideoCutsACollapsedDirtyListTooFinely() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 494, height: 494), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    // 345 video areas of 8x8 in 26x26 cells, each at a pseudo-random point of the first 24
    // columns and rows of its cell, so they are off any grid and the last two columns are free.
    var seed: UInt32 = 1
    func offset() -> UInt16 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return UInt16((seed >> 16) % 17)
    }
    var videoAreas: [RDPFrameRect] = []
    // 1,025 single pixels in the free columns, three in each cell.
    var fills: [RDPGFXRect16] = []
    for cell in 0 ..< 345 {
        let cellLeft = UInt16(cell % 19 * 26)
        let cellTop = UInt16(cell / 19 * 26)
        let left: UInt16 = cellLeft + offset()
        let top: UInt16 = cellTop + offset()
        videoAreas.append(RDPFrameRect(left: left, top: top, right: left + 8, bottom: top + 8))
        for index in UInt16(0) ..< 3 where fills.count < 1_025 {
            let x: UInt16 = cellLeft + 24 + index % 2
            let y: UInt16 = cellTop + index * 9
            fills.append(RDPGFXRect16(left: x, top: y, right: x + 1, bottom: y + 1))
        }
    }
    compositor.noteVideo(RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 494, bottom: 494),
        regionRects: videoAreas,
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    ))
    try compositor.process(try solidFillMessage(surfaceID: 1, color: [0x01, 0x02, 0x03, 0xFF], rects: fills), clearCodec: clearCodec)

    let regions = try #require(compositor.makeFrame(frameID: 1)).regionRects
    #expect(regions.count <= 1_024)
    let lostFills = fills.count { fill in
        !regions.contains { (region: RDPFrameRect) -> Bool in
            (region.left ..< region.right).contains(fill.left) && (region.top ..< region.bottom).contains(fill.top)
        }
    }
    #expect(lostFills == 0)
    let paintedVideoAreas = videoAreas.count { area in
        regions.contains { (region: RDPFrameRect) -> Bool in
            (region.left ..< region.right).overlaps(area.left ..< area.right)
                && (region.top ..< region.bottom).overlaps(area.top ..< area.bottom)
        }
    }
    // The fills' box takes in 324 of the areas, which a box that left none out painted over.
    let box = fills.dropFirst().reduce(fills[0]) {
        RDPGFXRect16(left: min($0.left, $1.left), top: min($0.top, $1.top), right: max($0.right, $1.right), bottom: max($0.bottom, $1.bottom))
    }
    let videoAreasInTheBox = videoAreas.count { area in
        (box.left ..< box.right).overlaps(area.left ..< area.right) && (box.top ..< box.bottom).overlaps(area.top ..< area.bottom)
    }
    #expect(videoAreasInTheBox == 324)
    #expect(paintedVideoAreas < videoAreasInTheBox)
}

/// A dirty list collapsing beside many video areas cuts it out of its box only while that
/// leaves at most 512 pieces, so it collapses again only hundreds of rectangles later: each
/// collapse cuts out every video area. Cutting up to 1,024 left a list at its limit, which the
/// next rectangle collapsed again, so a SolidFill of 65,535 pixels took minutes.
@Test func compositorCollapsesADirtyListBesideManyVideoAreasRarely() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 2_048, height: 2_048), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    // 1,024 video areas of 8x8, each at a pseudo-random point of a 32x32 cell, and a pixel
    // beside each one in its cell's free corner.
    var seed: UInt32 = 1
    func offset() -> UInt16 {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return UInt16((seed >> 16) % 17)
    }
    var videoAreas: [RDPFrameRect] = []
    var fills: [RDPGFXRect16] = []
    for cell in 0 ..< 1_024 {
        let cellLeft = UInt16(cell % 32 * 32)
        let cellTop = UInt16(cell / 32 * 32)
        let left: UInt16 = cellLeft + offset()
        let top: UInt16 = cellTop + offset()
        videoAreas.append(RDPFrameRect(left: left, top: top, right: left + 8, bottom: top + 8))
        fills.append(RDPGFXRect16(left: cellLeft + 30, top: cellTop + 30, right: cellLeft + 31, bottom: cellTop + 31))
    }
    // Then 1,000 pixels on a diagonal outside the video's box, each one growing the dirty box.
    fills += (UInt16(0) ..< 1_000).map { RDPGFXRect16(left: 1_030 + $0, top: 1_030 + $0, right: 1_031 + $0, bottom: 1_031 + $0) }
    compositor.noteVideo(RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 2_048, bottom: 2_048),
        regionRects: videoAreas,
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    ))

    let started = threadCPUTime()
    try compositor.process(try solidFillMessage(surfaceID: 1, color: [0x01, 0x02, 0x03, 0xFF], rects: fills), clearCodec: clearCodec)
    let elapsed = threadCPUTime() - started
    #expect(elapsed < .seconds(2), "\(elapsed)")
    #expect(try #require(compositor.makeFrame(frameID: 1)).regionRects.count <= 1_024)
}

/// Past 1,024 video areas their list collapses into its bounding box, which takes in pixels the
/// decoder lacks. A dirty list's box then leaves nothing out, so an update recorded inside that
/// box before it collapsed stays dirty instead of being lost until the server draws there
/// again; video inside the dirty box is painted over, as it was before boxes left video out.
@Test func compositorKeepsAnUpdateInsideCollapsedVideoAreasDirty() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 2_100, height: 8), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    let color: [UInt8] = [0x01, 0x02, 0x03, 0xFF]
    // A pixel, then 1,025 video pixels around it on the top row, every other one.
    try compositor.process(
        try solidFillMessage(surfaceID: 1, color: color, rects: [RDPGFXRect16(left: 1, top: 0, right: 2, bottom: 1)]),
        clearCodec: clearCodec
    )
    compositor.noteVideo(RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 2_100, bottom: 8),
        regionRects: (UInt16(0) ..< 1_025).map { RDPFrameRect(left: 2 * $0, top: 0, right: 2 * $0 + 1, bottom: 1) },
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    ))
    // 1,024 pixels on another row, which collapse the dirty list.
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: color,
            rects: (UInt16(0) ..< 1_024).map { RDPGFXRect16(left: 2 * $0, top: 4, right: 2 * $0 + 1, bottom: 5) }
        ),
        clearCodec: clearCodec
    )

    let regions = try #require(compositor.makeFrame(frameID: 1)).regionRects
    #expect(regions.contains { $0.left <= 1 && 1 < $0.right && $0.top == 0 })
}

/// Fills inside video cut its area into more pieces: a line across many strips of it cuts
/// each one. Past 1,024 the list collapses into its bounding box, as video and copies collapse
/// it, so each fill cuts at most that many. Unbounded, a SolidFill of a grid of lines over
/// full-surface video cut a list of up to 262,144 pieces with each line.
@Test func compositorBoundsTheVideoAreasFillsCut() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1_024, height: 1_024), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 1, width: 1_024, height: 1_024))
    // Lines down every other column, which cut the video into 512 strips, then across every
    // other row, each of which cuts every piece of those strips it crosses.
    let fills = (UInt16(0) ..< 512).map { RDPGFXRect16(left: 2 * $0, top: 0, right: 2 * $0 + 1, bottom: 1_024) }
        + (UInt16(0) ..< 512).map { RDPGFXRect16(left: 0, top: 2 * $0, right: 1_024, bottom: 2 * $0 + 1) }

    let started = threadCPUTime()
    try compositor.process(try solidFillMessage(surfaceID: 1, color: [0x01, 0x02, 0x03, 0xFF], rects: fills), clearCodec: clearCodec)
    let elapsed = threadCPUTime() - started
    #expect(elapsed < .seconds(2), "\(elapsed)")
    #expect(try #require(compositor.makeFrame(frameID: 1)).regionRects.count <= 1_024)
}

/// One copy can put a thousand areas of video that nobody has at thousands of points. What it
/// takes along is worked out once: for each point again, 400 of them took 14 seconds.
@Test func compositorCopiesMissingVideoToManyPointsInTime() throws {
    let compositor = RDPGFXSurfaceCompositor()
    try compositor.apply(createSurface(1, width: 64, height: 64))
    try compositor.apply(createSurface(2, width: 2_048, height: 2_048))
    // Every other pixel of every other row, of video that goes on from a keyframe that never came.
    var areas: [RDPFrameRect] = []
    for top in stride(from: UInt16(0), to: 64, by: 2) {
        for left in stride(from: UInt16(0), to: 64, by: 2) {
            areas.append(RDPFrameRect(left: left, top: top, right: left + 1, bottom: top + 1))
        }
    }
    compositor.noteVideo(RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 1,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: 64, bottom: 64),
        regionRects: areas,
        encodedVideoData: Data([0x00, 0x00, 0x00, 0x01, 0x41])
    ))
    var points: [(UInt16, UInt16)] = []
    for index in UInt16(0) ..< 400 {
        points.append((index % 32 * 64, index / 32 * 64))
    }

    let started = threadCPUTime()
    try compositor.apply(copySurface(1, to: 2, .square64, at: points))
    let elapsed = threadCPUTime() - started
    #expect(elapsed < .seconds(3), "\(elapsed)")

    // The copies lack the video as their source does.
    try compositor.apply(mapToOutput(2))
    #expect(compositor.takeSurfacesLackingVideo() == [2])
}

/// An area drawn twice, or inside one already drawn, is listed once.
@Test func compositorListsEachChangedAreaOnce() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 4, outputHeight: 4)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 4, height: 4), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    let row = RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 1)
    let pixel = RDPGFXRect16(left: 1, top: 0, right: 2, bottom: 1)

    try compositor.process(
        try solidFillMessage(surfaceID: 1, color: [0x01, 0x02, 0x03, 0xFF], rects: [row, row, pixel]),
        clearCodec: clearCodec
    )
    #expect(compositor.makeFrames(frameID: 1).map(\.regionRects) == [[RDPFrameRect(row)]])
    try compositor.process(
        try solidFillMessage(surfaceID: 1, color: [0x01, 0x02, 0x03, 0xFF], rects: [pixel, row]),
        clearCodec: clearCodec
    )
    #expect(compositor.makeFrames(frameID: 2).map(\.regionRects) == [[RDPFrameRect(row)]])
}

/// Areas drawn over each other in part list their shared pixels once, cutting whichever
/// side leaves fewer rectangles.
@Test func compositorListsPartlyOverlappingAreasOnce() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 8, outputHeight: 4)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 8, height: 4), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    func fill(_ rects: [RDPGFXRect16]) throws {
        try compositor.process(try solidFillMessage(surfaceID: 1, color: [0x01, 0x02, 0x03, 0xFF], rects: rects), clearCodec: clearCodec)
    }

    // Either cut leaves three rectangles; the earlier one loses the shared pixels.
    try fill([RDPGFXRect16(left: 0, top: 0, right: 3, bottom: 2), RDPGFXRect16(left: 1, top: 1, right: 4, bottom: 4)])
    #expect(compositor.makeFrames(frameID: 1).map(\.regionRects) == [[
        RDPFrameRect(left: 0, top: 0, right: 3, bottom: 1),
        RDPFrameRect(left: 0, top: 1, right: 1, bottom: 2),
        RDPFrameRect(left: 1, top: 1, right: 4, bottom: 4),
    ]])
    // A glyph over the edge of a fill keeps only what sticks out, not three pieces of the fill.
    try fill([RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 4), RDPGFXRect16(left: 3, top: 1, right: 6, bottom: 3)])
    #expect(compositor.makeFrames(frameID: 2).map(\.regionRects) == [[
        RDPFrameRect(left: 0, top: 0, right: 4, bottom: 4),
        RDPFrameRect(left: 4, top: 1, right: 6, bottom: 3),
    ]])
}

@Test func compositorEvictsCachedSurfaceEntries() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 21, width: 3, height: 3), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 21,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)]
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 21,
            cacheKey: 0x0102_0304_0506_0708,
            cacheSlot: 9,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
        ),
        clearCodec: clearCodec
    )
    _ = compositor.makeFrame(frameID: 26)

    try compositor.process(try evictCacheEntryMessage(cacheSlot: 9), clearCodec: clearCodec)
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(try evictCacheEntryMessage(cacheSlot: 9), clearCodec: clearCodec)
    }
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try cacheToSurfaceMessage(cacheSlot: 9, surfaceID: 21, points: [RDPGFXPoint16(x: 1, y: 1)]),
            clearCodec: clearCodec
        )
    }
}

/// A SurfaceToCache the budget refuses still replaces the slot on the server's side, so
/// CacheToSurface must not paint what the slot held before.
@Test func compositorEmptiesTheSlotOfARejectedSurfaceToCache() throws {
    let compositor = RDPGFXSurfaceCompositor(maximumCacheByteCount: 16, maximumCacheSlot: 2)
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 21, width: 3, height: 3), clearCodec: clearCodec)
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 21,
            cacheKey: 1,
            cacheSlot: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
        ),
        clearCodec: clearCodec
    )
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToCacheMessage(
                surfaceID: 21,
                cacheKey: 2,
                cacheSlot: 1,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 3, bottom: 3)
            ),
            clearCodec: clearCodec
        )
    }

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try cacheToSurfaceMessage(cacheSlot: 1, surfaceID: 21, points: [RDPGFXPoint16(x: 1, y: 1)]),
            clearCodec: clearCodec
        )
    }
    // The emptied slot's bytes no longer count against the budget.
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 21,
            cacheKey: 3,
            cacheSlot: 2,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
        ),
        clearCodec: clearCodec
    )
}

@Test func compositorEnforcesNegotiatedSmallCacheSlotLimit() throws {
    let compositor = RDPGFXSurfaceCompositor(
        capabilitySet: .version8(flags: RDPGFXCapabilityFlags.smallCache)
    )
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 30, width: 1, height: 1), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToCacheMessage(
                surfaceID: 30,
                cacheKey: 1,
                cacheSlot: RDPGFXCacheSlot.smallCacheMaximumSlot + 1,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorEnforcesImplicitVersion103SmallCacheLimit() throws {
    var capabilityData = Data()
    capabilityData.appendLittleEndianUInt32(0)
    let compositor = RDPGFXSurfaceCompositor(capabilitySet: RDPGFXCapabilitySet(
        version: RDPGFXCapabilityVersion.version103,
        data: capabilityData
    ))
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 30, width: 1, height: 1), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToCacheMessage(
                surfaceID: 30,
                cacheKey: 1,
                cacheSlot: RDPGFXCacheSlot.smallCacheMaximumSlot + 1,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorEnforcesCacheByteBudgetAndAccountsForReplacement() throws {
    let compositor = RDPGFXSurfaceCompositor(maximumCacheByteCount: 16, maximumCacheSlot: 2)
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 31, width: 2, height: 2), clearCodec: clearCodec)
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 31,
            cacheKey: 1,
            cacheSlot: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
        ),
        clearCodec: clearCodec
    )

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToCacheMessage(
                surfaceID: 31,
                cacheKey: 2,
                cacheSlot: 2,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
            ),
            clearCodec: clearCodec
        )
    }

    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 31,
            cacheKey: 3,
            cacheSlot: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 31,
            cacheKey: 4,
            cacheSlot: 2,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
        ),
        clearCodec: clearCodec
    )
    try compositor.process(try evictCacheEntryMessage(cacheSlot: 2), clearCodec: clearCodec)
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 31,
            cacheKey: 5,
            cacheSlot: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
        ),
        clearCodec: clearCodec
    )
}

@Test func compositorBlitsClearCodecTilesIntoMappedSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 3, width: 3, height: 3), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 3, x: 10, y: 20), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 3,
            codecID: RDPGFXCodecID.clearCodec,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 1, top: 1, right: 3, bottom: 2),
            bitmapData: clearCodecRawRegionStream(width: 2, height: 1, pixels: [
                0x10, 0x20, 0x30,
                0x40, 0x50, 0x60,
            ])
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 9))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.frameID == 9)
    #expect(frame.destinationRect == RDPFrameRect(left: 10, top: 20, right: 13, bottom: 23))
    #expect(frame.regionRects == [RDPFrameRect(left: 11, top: 21, right: 13, bottom: 22)])
    #expect(frame.decodedBitmapBytesPerRow == 12)
    #expect(pixel(atX: 1, y: 1, data: bitmapData, bytesPerRow: 12) == [0x10, 0x20, 0x30, 0xFF])
    #expect(pixel(atX: 2, y: 1, data: bitmapData, bytesPerRow: 12) == [0x40, 0x50, 0x60, 0xFF])
}

@Test func compositorKeepsSurfacePixelsThatClearCodecLayersDoNotCover() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 3, width: 3, height: 1), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 3, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 3,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 3, bottom: 1)]
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 3,
            codecID: RDPGFXCodecID.clearCodec,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 3, bottom: 1),
            bitmapData: clearCodecRawRegionStream(width: 1, height: 1, pixels: [0x10, 0x20, 0x30])
        ),
        clearCodec: clearCodec
    )

    let bitmapData = try #require(compositor.makeFrame(frameID: 1)?.decodedBitmapData)

    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 12) == [0x10, 0x20, 0x30, 0xFF])
    #expect(pixel(atX: 1, y: 0, data: bitmapData, bytesPerRow: 12) == [0x01, 0x02, 0x03, 0xFF])
    #expect(pixel(atX: 2, y: 0, data: bitmapData, bytesPerRow: 12) == [0x01, 0x02, 0x03, 0xFF])
}

@Test func compositorLeavesEmittedFramePixelsUnchanged() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1, height: 1), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    for color: UInt8 in [0x01, 0x02] {
        try compositor.process(
            try solidFillMessage(
                surfaceID: 1,
                color: [color, color, color, 0xFF],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)]
            ),
            clearCodec: clearCodec
        )
    }
    let first = try #require(compositor.makeFrame(frameID: 1)?.decodedBitmapData)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x03, 0x03, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)]
        ),
        clearCodec: clearCodec
    )
    let second = try #require(compositor.makeFrame(frameID: 2)?.decodedBitmapData)

    #expect(first == Data([0x02, 0x02, 0x02, 0xFF]))
    #expect(second == Data([0x03, 0x03, 0x03, 0xFF]))
}

@Test func compositorRejectsDestinationRectOutsideSurfaceBeforeDecoding() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 4, height: 4), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 1,
                codecID: RDPGFXCodecID.planar,
                pixelFormat: RDPGFXPixelFormat.xrgb8888,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 0xFFFF, bottom: 0xFFFF),
                bitmapData: Data([0x30, 0x10])
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorAppliesScaledOutputOriginToSurfaceFrame() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 19, width: 3, height: 2), clearCodec: clearCodec)
    try compositor.process(
        try mapSurfaceToScaledOutputMessage(
            surfaceID: 19,
            x: 40,
            y: 50,
            targetWidth: 6,
            targetHeight: 4
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try solidFillMessage(
            surfaceID: 19,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 1, top: 0, right: 3, bottom: 2)]
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 24))

    #expect(frame.surfaceRect == RDPFrameRect(left: 40, top: 50, right: 43, bottom: 52))
    #expect(frame.mappedOutputRect == RDPFrameRect(left: 40, top: 50, right: 46, bottom: 54))
    #expect(compositor.mappedOutputRect(surfaceID: 19) == RDPFrameRect(left: 40, top: 50, right: 46, bottom: 54))
    // The snapshot is unscaled, like video; the decoder scales what it composes.
    #expect(frame.destinationRect == RDPFrameRect(left: 40, top: 50, right: 43, bottom: 52))
    #expect(frame.regionRects == [RDPFrameRect(left: 41, top: 50, right: 43, bottom: 52)])
    #expect(frame.decodedBitmapBytesPerRow == 12)
}

@Test func compositorBlitsUncompressedBitmapIntoMappedSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 11, width: 4, height: 3), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 11, x: 10, y: 20), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 11,
            codecID: RDPGFXCodecID.uncompressed,
            pixelFormat: RDPGFXPixelFormat.argb8888,
            destinationRect: RDPGFXRect16(left: 1, top: 1, right: 3, bottom: 2),
            bitmapData: Data([
                0x10, 0x20, 0x30, 0x40,
                0x50, 0x60, 0x70, 0x80,
            ])
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 16))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.destinationRect == RDPFrameRect(left: 10, top: 20, right: 14, bottom: 23))
    #expect(frame.regionRects == [RDPFrameRect(left: 11, top: 21, right: 13, bottom: 22)])
    #expect(frame.decodedBitmapBytesPerRow == 16)
    #expect(pixel(atX: 1, y: 1, data: bitmapData, bytesPerRow: 16) == [0x10, 0x20, 0x30, 0xFF])
    #expect(pixel(atX: 2, y: 1, data: bitmapData, bytesPerRow: 16) == [0x50, 0x60, 0x70, 0xFF])
}

/// A SolidFill or a copy can list 65,535 rectangles or points, each as large as the surface;
/// one that would write more than sixteen surfaces' worth of pixels is refused.
@Test func compositorRefusesAPDUThatWritesManyTimesTheSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    let whole = RDPGFXRect16(left: 0, top: 0, right: 1920, bottom: 1080)
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1920, height: 1080), clearCodec: clearCodec)

    try compositor.process(
        try solidFillMessage(surfaceID: 1, color: [1, 2, 3, 0xFF], rects: Array(repeating: whole, count: 2)),
        clearCodec: clearCodec
    )
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try solidFillMessage(surfaceID: 1, color: [1, 2, 3, 0xFF], rects: Array(repeating: whole, count: 65_535)),
            clearCodec: clearCodec
        )
    }
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToSurfaceMessage(
                sourceSurfaceID: 1,
                destinationSurfaceID: 1,
                sourceRect: whole,
                destinationPoints: Array(repeating: RDPGFXPoint16(x: 0, y: 0), count: 65_535)
            ),
            clearCodec: clearCodec
        )
    }
}

/// Rectangles already dirty that enter a new one from two sides would cut it into a number
/// of pieces quadratic in theirs; the cut gives up early, so one fill stays cheap. The bound
/// is on the CPU time of the fill's thread, which other work on a loaded machine does not
/// stretch as it does wall time: in a debug build the fill takes about 0.05 s of it, and the
/// full cut took about 4 s.
@Test func compositorMarksARectangleManyDirtyOnesEnterQuickly() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1_280, height: 720), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    // One-pixel teeth entering the fill below: from its left on each of 512 rows, and 100 rows
    // deep from its top on every other column, so a full cut leaves over 50,000 pieces. The
    // fill covers few pixels besides, so writing them takes a small part of the bound.
    var teeth: [RDPGFXRect16] = []
    for index in 0 ..< 512 {
        let top = UInt16(100 + index)
        teeth.append(RDPGFXRect16(left: 0, top: top, right: 110, bottom: top + 1))
    }
    for index in 0 ..< 511 {
        let left = UInt16(120 + 2 * index)
        teeth.append(RDPGFXRect16(left: left, top: 0, right: left + 1, bottom: 200))
    }
    try compositor.process(try solidFillMessage(surfaceID: 1, color: [1, 2, 3, 0xFF], rects: teeth), clearCodec: clearCodec)

    let started = threadCPUTime()
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [4, 5, 6, 0xFF],
            rects: [RDPGFXRect16(left: 100, top: 100, right: 1_150, bottom: 620)]
        ),
        clearCodec: clearCodec
    )
    #expect(threadCPUTime() - started < .milliseconds(500))
    // The dirty area is the fill and the parts of the teeth outside it, each pixel once.
    let frame = try #require(compositor.makeFrame(frameID: 1))
    var dirtyArea = 0
    for rect in frame.regionRects {
        dirtyArea += Int(rect.width) * Int(rect.height)
    }
    #expect(dirtyArea == 1_050 * 520 + 512 * 100 + 511 * 100)
}

@Test func compositorBlitsPlanarBitmapIntoMappedSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 32, width: 3, height: 2), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 32, x: 10, y: 20), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 32,
            codecID: RDPGFXCodecID.planar,
            pixelFormat: RDPGFXPixelFormat.argb8888,
            destinationRect: RDPGFXRect16(left: 1, top: 1, right: 3, bottom: 2),
            bitmapData: Data([
                0x00,
                0x40, 0x80,
                0x11, 0x22,
                0x33, 0x44,
                0x55, 0x66,
                0x00,
            ])
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 30))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.destinationRect == RDPFrameRect(left: 10, top: 20, right: 13, bottom: 22))
    #expect(frame.regionRects == [RDPFrameRect(left: 11, top: 21, right: 13, bottom: 22)])
    #expect(pixel(atX: 1, y: 1, data: bitmapData, bytesPerRow: 12) == [0x55, 0x33, 0x11, 0x40])
    #expect(pixel(atX: 2, y: 1, data: bitmapData, bytesPerRow: 12) == [0x66, 0x44, 0x22, 0x80])
}

@Test func compositorAppliesAlphaBitmapWithoutChangingColorChannels() throws {
    let compositor = RDPGFXSurfaceCompositor()
    try compositor.apply(createSurface(13, width: 3, height: 2))
    try compositor.apply(mapToWindow(surface: 13, window: 5, width: 3, height: 2))
    try compositor.apply(uncompressed(13, width: 3, height: 2, Array(repeating: [0x44, 0x44, 0x44, 0x44], count: 6)))
    // The first alpha makes the rest of the surface's count, opaque so far.
    try compositor.apply(alpha(13, width: 1, height: 1, [0x80]))
    #expect(compositor.takeAlphaFrames(frameID: 17).isEmpty)
    _ = compositor.makeFrame(frameID: 17)

    try compositor.apply(alpha(13, width: 2, height: 1, x: 1, [0x11, 0x22]))

    #expect(compositor.makeFrame(frameID: 18) == nil)
    let frame = try #require(compositor.takeAlphaFrames(frameID: 18).first)
    let bitmapData = try #require(frame.decodedBitmapData)
    #expect(frame.regionRects == [RDPFrameRect(left: 1, top: 0, right: 3, bottom: 1)])
    #expect((0 ..< 6).map { pixel(atX: $0 % 3, y: $0 / 3, data: bitmapData, bytesPerRow: 12) } == [
        [0x44, 0x44, 0x44, 0x80], [0x44, 0x44, 0x44, 0x11], [0x44, 0x44, 0x44, 0x22],
        [0x44, 0x44, 0x44, 0xFF], [0x44, 0x44, 0x44, 0xFF], [0x44, 0x44, 0x44, 0xFF],
    ])
}

@Test func compositorAppliesCompressedAlphaBitmap() throws {
    let compositor = RDPGFXSurfaceCompositor()
    try compositor.apply(createSurface(14, width: 3, height: 1))
    try compositor.apply(mapToWindow(surface: 14, window: 5, width: 3, height: 1))
    try compositor.apply(wireToSurface(
        14,
        codec: RDPGFXCodecID.alpha,
        rect: RDPGFXRect16(left: 0, top: 0, right: 3, bottom: 1),
        alphaBitmapStream(compressed: 1, payload: Data([0x7F, 0x03]))
    ))

    let frame = try #require(compositor.takeAlphaFrames(frameID: 19).first)
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 12) == [0x00, 0x00, 0x00, 0x7F])
    #expect(pixel(atX: 2, y: 0, data: bitmapData, bytesPerRow: 12) == [0x00, 0x00, 0x00, 0x7F])
}

@Test func compositorCopiesBetweenSurfaces() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 16, width: 3, height: 2), clearCodec: clearCodec)
    try compositor.process(try createSurfaceMessage(surfaceID: 17, width: 4, height: 3), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 17, x: 30, y: 40), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 16,
            codecID: RDPGFXCodecID.uncompressed,
            pixelFormat: RDPGFXPixelFormat.argb8888,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 3, bottom: 2),
            bitmapData: Data([
                0x01, 0x02, 0x03, 0xFF,
                0x04, 0x05, 0x06, 0xFF,
                0x07, 0x08, 0x09, 0xFF,
                0x10, 0x20, 0x30, 0xFF,
                0x40, 0x50, 0x60, 0xFF,
                0x70, 0x80, 0x90, 0xFF,
            ])
        ),
        clearCodec: clearCodec
    )
    _ = compositor.makeFrame(frameID: 20)

    try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 16,
            destinationSurfaceID: 17,
            sourceRect: RDPGFXRect16(left: 1, top: 0, right: 3, bottom: 2),
            destinationPoints: [RDPGFXPoint16(x: 1, y: 1)]
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 21))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.surfaceID == 17)
    #expect(frame.regionRects == [RDPFrameRect(left: 31, top: 41, right: 33, bottom: 43)])
    #expect(pixel(atX: 1, y: 1, data: bitmapData, bytesPerRow: 16) == [0x04, 0x05, 0x06, 0xFF])
    #expect(pixel(atX: 2, y: 1, data: bitmapData, bytesPerRow: 16) == [0x07, 0x08, 0x09, 0xFF])
    #expect(pixel(atX: 1, y: 2, data: bitmapData, bytesPerRow: 16) == [0x40, 0x50, 0x60, 0xFF])
    #expect(pixel(atX: 2, y: 2, data: bitmapData, bytesPerRow: 16) == [0x70, 0x80, 0x90, 0xFF])
}

@Test func compositorReplicatesWithinSameSurfaceUsingSourceSnapshot() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 18, width: 4, height: 1), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 18, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 18,
            codecID: RDPGFXCodecID.uncompressed,
            pixelFormat: RDPGFXPixelFormat.argb8888,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 1),
            bitmapData: Data([
                0x01, 0x00, 0x00, 0xFF,
                0x02, 0x00, 0x00, 0xFF,
                0x03, 0x00, 0x00, 0xFF,
                0x04, 0x00, 0x00, 0xFF,
            ])
        ),
        clearCodec: clearCodec
    )
    _ = compositor.makeFrame(frameID: 22)

    try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 18,
            destinationSurfaceID: 18,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 3, bottom: 1),
            destinationPoints: [RDPGFXPoint16(x: 1, y: 0)]
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 23))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.regionRects == [RDPFrameRect(left: 1, top: 0, right: 4, bottom: 1)])
    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 16) == [0x01, 0x00, 0x00, 0xFF])
    #expect(pixel(atX: 1, y: 0, data: bitmapData, bytesPerRow: 16) == [0x01, 0x00, 0x00, 0xFF])
    #expect(pixel(atX: 2, y: 0, data: bitmapData, bytesPerRow: 16) == [0x02, 0x00, 0x00, 0xFF])
    #expect(pixel(atX: 3, y: 0, data: bitmapData, bytesPerRow: 16) == [0x03, 0x00, 0x00, 0xFF])
}

@Test func compositorBlitsCAVideoRemoteFXTilesIntoMappedSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 5, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 5, x: 10, y: 20), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 5,
            codecID: RDPGFXCodecID.cavideo,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
            bitmapData: cavideoRemoteFXGrayTileStream()
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 11))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.frameID == 11)
    #expect(frame.destinationRect == RDPFrameRect(left: 10, top: 20, right: 74, bottom: 84))
    #expect(frame.regionRects == [RDPFrameRect(left: 10, top: 20, right: 74, bottom: 84)])
    #expect(frame.decodedBitmapBytesPerRow == 256)
    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 63, y: 63, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
}

@Test func compositorOffsetsCAVideoRemoteFXTileByDestinationRect() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 6, width: 96, height: 96), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 6, x: 10, y: 20), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 6,
            codecID: RDPGFXCodecID.cavideo,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 16, top: 8, right: 80, bottom: 72),
            bitmapData: cavideoRemoteFXGrayTileStream()
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 12))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.destinationRect == RDPFrameRect(left: 10, top: 20, right: 106, bottom: 116))
    #expect(frame.regionRects == [RDPFrameRect(left: 26, top: 28, right: 90, bottom: 92)])
    #expect(frame.decodedBitmapBytesPerRow == 384)
    #expect(pixel(atX: 15, y: 8, data: bitmapData, bytesPerRow: 384) == [0x00, 0x00, 0x00, 0x00])
    #expect(pixel(atX: 16, y: 8, data: bitmapData, bytesPerRow: 384) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 79, y: 71, data: bitmapData, bytesPerRow: 384) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 80, y: 71, data: bitmapData, bytesPerRow: 384) == [0x00, 0x00, 0x00, 0x00])
}

@Test func compositorClipsCAVideoRemoteFXTileToSurfaceBounds() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 7, width: 32, height: 32), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 7, x: 3, y: 4), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 7,
            codecID: RDPGFXCodecID.cavideo,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
            bitmapData: cavideoRemoteFXGrayTileStream()
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 13))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.destinationRect == RDPFrameRect(left: 3, top: 4, right: 35, bottom: 36))
    #expect(frame.regionRects == [RDPFrameRect(left: 3, top: 4, right: 35, bottom: 36)])
    #expect(frame.decodedBitmapBytesPerRow == 128)
    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 128) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 31, y: 31, data: bitmapData, bytesPerRow: 128) == [0x80, 0x80, 0x80, 0xFF])
}

@Test func compositorClipsCAVideoRemoteFXTileToRegion() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 8, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 8, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 8,
            codecID: RDPGFXCodecID.cavideo,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
            bitmapData: cavideoRemoteFXGrayTileStream(
                regionX: 16,
                regionY: 8,
                regionWidth: 10,
                regionHeight: 12
            )
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 27))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.regionRects == [RDPFrameRect(left: 16, top: 8, right: 26, bottom: 20)])
    #expect(pixel(atX: 15, y: 8, data: bitmapData, bytesPerRow: 256) == [0, 0, 0, 0])
    #expect(pixel(atX: 16, y: 8, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 25, y: 19, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 26, y: 19, data: bitmapData, bytesPerRow: 256) == [0, 0, 0, 0])
}

@Test func compositorBlitsCAVideoRemoteFXRLGR1Tile() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 8, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 8, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 8,
            codecID: RDPGFXCodecID.cavideo,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
            bitmapData: cavideoRemoteFXGrayTileStream(
                contextProperties: 0xA228,
                tileSetProperties: 0x4451
            )
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 14))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.regionRects == [RDPFrameRect(left: 0, top: 0, right: 64, bottom: 64)])
    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 63, y: 63, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
}

@Test func compositorBlitsCAPROGRESSIVETileSimple() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 27, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 27, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 27,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 0,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTileStream()
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 16))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.codecName == "surface-bgra")
    #expect(frame.regionRects == [RDPFrameRect(left: 0, top: 0, right: 64, bottom: 64)])
    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 63, y: 63, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
}

@Test func compositorMarksCAPROGRESSIVERegionsWithSharedTiles() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 27, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 27, x: 0, y: 0), clearCodec: clearCodec)
    let bitmapData = caprogressiveRemoteFXRegionsStream(regions: [
        caprogressiveRemoteFXGrayRegionBlock(
            regionWidth: 32,
            tiles: [CAPROGRESSIVERemoteFXGrayTile(xIndex: 0, yIndex: 0)]
        ),
        caprogressiveRemoteFXGrayRegionBlock(
            regionX: 32,
            regionWidth: 32,
            quantCount: 0,
            tiles: []
        ),
    ])
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 27,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 0,
            pixelFormat: 0x20,
            bitmapData: bitmapData
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 28))
    let decoded = try #require(frame.decodedBitmapData)

    #expect(frame.regionRects == [
        RDPFrameRect(left: 0, top: 0, right: 32, bottom: 64),
        RDPFrameRect(left: 32, top: 0, right: 64, bottom: 64),
    ])
    #expect(pixel(atX: 0, y: 0, data: decoded, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 63, y: 63, data: decoded, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
}

@Test func compositorClipsCAPROGRESSIVETileSimpleAtSurfaceBounds() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 28, width: 96, height: 96), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 28, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 28,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 0,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTileStream(
                regionX: 64,
                regionY: 64,
                tileXIndex: 1,
                tileYIndex: 1
            )
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 17))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.regionRects == [RDPFrameRect(left: 64, top: 64, right: 96, bottom: 96)])
    #expect(pixel(atX: 63, y: 63, data: bitmapData, bytesPerRow: 384) == [0x00, 0x00, 0x00, 0x00])
    #expect(pixel(atX: 64, y: 64, data: bitmapData, bytesPerRow: 384) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 95, y: 95, data: bitmapData, bytesPerRow: 384) == [0x80, 0x80, 0x80, 0xFF])
}

@Test func compositorRejectsSurfacesBeyondTheAllocationBudget() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try createSurfaceMessage(surfaceID: 1, width: 65_535, height: 65_535),
            clearCodec: clearCodec
        )
    }
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1_920, height: 1_080), clearCodec: clearCodec)
}

// Like FreeRDP, a progressive tile outside the surface's tile grid rejects the PDU, so a
// server cannot grow per-tile state for positions the surface does not have.
@Test func compositorRejectsCAPROGRESSIVETilesOutsideSurfaceBounds() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 32, width: 64, height: 64), clearCodec: clearCodec)
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface2Message(
                surfaceID: 32,
                codecID: RDPGFXCodecID.caProgressive,
                codecContextID: 0,
                pixelFormat: 0x20,
                bitmapData: caprogressiveRemoteFXGrayTileStream(
                    regionX: 64,
                    regionY: 0,
                    tileXIndex: 1,
                    tileYIndex: 0
                )
            ),
            clearCodec: clearCodec
        )
    }
    #expect(compositor.makeFrame(frameID: 18) == nil)
}

@Test func compositorIgnoresCAPROGRESSIVETileSimpleTailData() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 30, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 30, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 30,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 0,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTileStream(tailData: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 18))
    let bitmapData = try #require(frame.decodedBitmapData)

    #expect(frame.regionRects == [RDPFrameRect(left: 0, top: 0, right: 64, bottom: 64)])
    #expect(pixel(atX: 32, y: 32, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
}

@Test func compositorRejectsCAPROGRESSIVEDifferenceTileWithoutReference() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 29, width: 64, height: 64), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface2Message(
                surfaceID: 29,
                codecID: RDPGFXCodecID.caProgressive,
                codecContextID: 0,
                pixelFormat: 0x20,
                bitmapData: caprogressiveRemoteFXGrayTileStream(tileFlags: 1)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorAppliesCAPROGRESSIVESubBandDifferenceTile() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 29, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 29, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 29,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 0,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTilesStream(
                tiles: [CAPROGRESSIVERemoteFXGrayTile(
                    xIndex: 0,
                    yIndex: 0,
                    yData: rlgrSingleOneComponent()
                )]
            )
        ),
        clearCodec: clearCodec
    )
    let originalFrame = try #require(compositor.makeFrame(frameID: 18))
    let originalBitmapData = try #require(originalFrame.decodedBitmapData)
    let grayBitmapData = Data((0 ..< 64 * 64).flatMap { _ in [UInt8](arrayLiteral: 0x80, 0x80, 0x80, 0xFF) })
    #expect(originalBitmapData != grayBitmapData)
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 29,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 1,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTileStream(frameIndex: 2, tileFlags: 1)
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 19))
    let bitmapData = try #require(frame.decodedBitmapData)
    #expect(bitmapData == originalBitmapData)
}

@Test func compositorDiscardsCAPROGRESSIVEReferenceWhenSurfaceIsDeleted() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 29, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 29,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 0,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTileStream()
        ),
        clearCodec: clearCodec
    )
    try compositor.process(try deleteSurfaceMessage(surfaceID: 29), clearCodec: clearCodec)
    try compositor.process(try createSurfaceMessage(surfaceID: 29, width: 64, height: 64), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface2Message(
                surfaceID: 29,
                codecID: RDPGFXCodecID.caProgressive,
                codecContextID: 1,
                pixelFormat: 0x20,
                bitmapData: caprogressiveRemoteFXGrayTileStream(frameIndex: 2, tileFlags: 1)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsWireToSurface2WithNonCAPROGRESSIVECodec() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 31, width: 64, height: 64), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface2Message(
                surfaceID: 31,
                codecID: RDPGFXCodecID.cavideo,
                codecContextID: 0,
                pixelFormat: 0x20,
                bitmapData: Data()
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsCAVideoRemoteFXUnsupportedContextProperties() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 8, width: 64, height: 64), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 8,
                codecID: RDPGFXCodecID.cavideo,
                pixelFormat: 0x20,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
                bitmapData: cavideoRemoteFXGrayTileStream(contextProperties: 0xA808)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorIgnoresCAVideoRemoteFXAdvisoryProperties() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 8, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 8, x: 0, y: 0), clearCodec: clearCodec)

    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 8,
            codecID: RDPGFXCodecID.cavideo,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
            bitmapData: cavideoRemoteFXGrayTileStream(
                contextID: 42,
                contextProperties: 0x8027,
                tileSetIndex: 42,
                tileSetProperties: 0xD3CE,
                tileSetTileSize: 42
            )
        ),
        clearCodec: clearCodec
    )

    let frame = try #require(compositor.makeFrame(frameID: 16))
    let bitmapData = try #require(frame.decodedBitmapData)
    #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
}

@Test func compositorRejectsCAVideoRemoteFXUnsupportedTileSetEntropy() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 8, width: 64, height: 64), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 8,
                codecID: RDPGFXCodecID.cavideo,
                pixelFormat: 0x20,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
                bitmapData: cavideoRemoteFXGrayTileStream(tileSetProperties: 0x4851)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorIgnoresCAVideoRemoteFXTilesOutsideSurfaceBounds() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 9, width: 32, height: 32), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface1Message(
            surfaceID: 9,
            codecID: RDPGFXCodecID.cavideo,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 128, bottom: 64),
            bitmapData: cavideoRemoteFXGrayTileStream(
                channelWidth: 128,
                tileXIndex: 1
            )
        ),
        clearCodec: clearCodec
    )

    #expect(compositor.makeFrame(frameID: 15) == nil)
}

/// A CAVIDEO region lists up to 65,535 rectangles and a tile set up to 65,535 tiles; drawing
/// every tile in every rectangle would keep the session busy for hours. A rectangle draws the
/// tiles of the cells it covers, and an update that would write more than sixteen times the
/// surface's pixels (or 16M on a small one) is refused.
@Test func compositorRefusesACAVideoUpdateThatWritesManyTimesTheSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 64, height: 64), clearCodec: clearCodec)
    // The rectangles count only where they meet the surface.
    let update = { (regionRectangleCount: UInt16) in
        try wireToSurface1Message(
            surfaceID: 1,
            codecID: RDPGFXCodecID.cavideo,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: 0, top: 0, right: 128, bottom: 128),
            bitmapData: cavideoRemoteFXGrayTileStream(
                channelWidth: 128,
                channelHeight: 128,
                regionWidth: 128,
                regionHeight: 128,
                regionRectangleCount: regionRectangleCount
            )
        )
    }

    try compositor.process(try update(4_096), clearCodec: clearCodec)
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(try update(4_097), clearCodec: clearCodec)
    }
}

/// A tile fills its cell, so of the tiles sent for one position only the last shows.
@Test func compositorDrawsTheLastCAVideoRemoteFXTileSentForAPosition() throws {
    func drawn(_ tileYComponents: [Data?]) throws -> Data {
        let compositor = RDPGFXSurfaceCompositor()
        let clearCodec = RDPClearCodecDecoder()
        try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 64, height: 64), clearCodec: clearCodec)
        try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 1,
                codecID: RDPGFXCodecID.cavideo,
                pixelFormat: 0x20,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
                bitmapData: cavideoRemoteFXGrayTileStream(
                    tilePositions: Array(repeating: (x: 0, y: 0), count: tileYComponents.count),
                    tileYComponents: tileYComponents
                )
            ),
            clearCodec: clearCodec
        )
        return try #require(compositor.makeFrame(frameID: 1)?.decodedBitmapData)
    }
    let grey = try drawn([nil])
    let patterned = try drawn([rlgrSingleOneComponent()])

    #expect(grey != patterned)
    #expect(try drawn([rlgrSingleOneComponent(), nil]) == grey)
    #expect(try drawn([nil, nil, rlgrSingleOneComponent()]) == patterned)
}

@Test func compositorReportsClearCodecDecodeFailures() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 4, width: 2, height: 2), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.truncated(needed: 1, remaining: 0)) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 4,
                codecID: RDPGFXCodecID.clearCodec,
                pixelFormat: 0x20,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2),
                bitmapData: Data([0x00])
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorReportsUncompressedBitmapLengthMismatch() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 12, width: 2, height: 2), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 12,
                codecID: RDPGFXCodecID.uncompressed,
                pixelFormat: RDPGFXPixelFormat.xrgb8888,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2),
                bitmapData: Data(repeating: 0, count: 15)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorReportsAlphaBitmapDecodeFailures() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 15, width: 2, height: 2), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 15,
                codecID: RDPGFXCodecID.alpha,
                pixelFormat: RDPGFXPixelFormat.argb8888,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2),
                bitmapData: alphaBitmapStream(compressed: 0, payload: Data([0xAA, 0xBB, 0xCC]))
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsSurfaceToCacheSourceRectOutsideSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 22, width: 2, height: 2), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToCacheMessage(
                surfaceID: 22,
                cacheKey: 0x0102_0304_0506_0708,
                cacheSlot: 10,
                sourceRect: RDPGFXRect16(left: 1, top: 1, right: 3, bottom: 2)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsSurfaceToCacheWithMissingSourceSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToCacheMessage(
                surfaceID: 99,
                cacheKey: 0x0102_0304_0506_0708,
                cacheSlot: 10,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsSurfaceToSurfaceSourceRectOutsideSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 23, width: 2, height: 2), clearCodec: clearCodec)
    try compositor.process(try createSurfaceMessage(surfaceID: 24, width: 2, height: 2), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToSurfaceMessage(
                sourceSurfaceID: 23,
                destinationSurfaceID: 24,
                sourceRect: RDPGFXRect16(left: 0, top: 1, right: 2, bottom: 3),
                destinationPoints: [RDPGFXPoint16(x: 0, y: 0)]
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsSurfaceToSurfaceWithMissingSourceSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 24, width: 2, height: 2), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToSurfaceMessage(
                sourceSurfaceID: 99,
                destinationSurfaceID: 24,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1),
                destinationPoints: [RDPGFXPoint16(x: 0, y: 0)]
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsCacheToSurfaceWithMissingCacheSlot() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 25, width: 2, height: 2), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try cacheToSurfaceMessage(cacheSlot: 10, surfaceID: 25, points: [RDPGFXPoint16(x: 0, y: 0)]),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsNegativeSignedDestinationPoints() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 26, width: 2, height: 2), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(
            surfaceID: 26,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)]
        ),
        clearCodec: clearCodec
    )
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 26,
            cacheKey: 0x0102_0304_0506_0708,
            cacheSlot: 11,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
        ),
        clearCodec: clearCodec
    )

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try cacheToSurfaceMessage(cacheSlot: 11, surfaceID: 26, points: [RDPGFXPoint16(x: -1, y: 0)]),
            clearCodec: clearCodec
        )
    }
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToSurfaceMessage(
                sourceSurfaceID: 26,
                destinationSurfaceID: 26,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1),
                destinationPoints: [RDPGFXPoint16(x: 0, y: -1)]
            ),
            clearCodec: clearCodec
        )
    }
}

/// An inverted region of a video update writes nothing: it must not wrap around the 16-bit
/// coordinate space into an area that video did not write, where text drawn earlier is kept.
@Test func compositorIgnoresAnInvertedVideoRegion() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 256, outputHeight: 64)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 256, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    try compositor.process(
        try solidFillMessage(surfaceID: 0, color: [0x01, 0x02, 0x03, 0xFF], rects: [RDPGFXRect16(left: 64, top: 0, right: 100, bottom: 64)]),
        clearCodec: clearCodec
    )
    // Relative to the update, as it fits the update's size; 100 + 65500 wraps to 64.
    compositor.noteVideo(RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: 0,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 100, top: 0, right: 200, bottom: 64),
        regionRects: [RDPFrameRect(left: 65500, top: 0, right: 10, bottom: 64)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    ))

    #expect(compositor.makeFrames(frameID: 1).map(\.regionRects) == [[RDPFrameRect(left: 64, top: 0, right: 100, bottom: 64)]])
}

/// The decoder's copy to several points of a surface spans all of them.
@Test func compositorNamesTheAreaADecoderCopyWrites() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 64, outputHeight: 32)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 0, width: 64, height: 32))

    let copy = try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 0,
            destinationSurfaceID: 0,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16),
            destinationPoints: [RDPGFXPoint16(x: 32, y: 16), RDPGFXPoint16(x: 8, y: 8)]
        ),
        clearCodec: clearCodec
    )

    #expect(copy?.regionRects == [
        RDPFrameRect(left: 32, top: 16, right: 48, bottom: 32),
        RDPFrameRect(left: 8, top: 8, right: 24, bottom: 24),
    ])
    #expect(copy?.destinationRect == RDPFrameRect(left: 8, top: 8, right: 48, bottom: 32))
}

/// A decoder copy holds a rectangle and a block for each destination point, and waits for
/// the frame's end with the bytes it holds counted, so a server that lists thousands of
/// points and never ends its frame cannot grow them without bound.
@Test func pendingCopiesCountTheRectanglesTheyHold() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 64, outputHeight: 32)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 0, width: 64, height: 32))
    let copy = try surfaceToSurfaceMessage(
        sourceSurfaceID: 0,
        destinationSurfaceID: 0,
        sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1),
        destinationPoints: Array(repeating: RDPGFXPoint16(x: 0, y: 0), count: 4_096)
    )

    let decoderCopy = try #require(try compositor.process(copy, clearCodec: clearCodec))
    #expect(RDPPendingGraphicsUpdate.frame(decoderCopy).byteCount == 4_096 * (8 + 16))
}

/// A copy holds six times its bytes on the wire, and up to 65,535 points, so a server that never
/// ends its frame must not grow them without bound: they stop at 16 desktops. A Demand Active can
/// set a desktop of 16384x16384, 1 GiB, so also at the 1 GiB all RDPGFX surfaces may hold.
@Test(arguments: [
    (UInt16(1_280), UInt16(720), 16 * 1_280 * 720 * 4, "16 desktops"),
    (16_384, 16_384, RDPGFXSurfaceCompositor.maximumSurfaceByteCount, "1073741824 bytes"),
])
func pendingCopiesStopAtAMemoryBound(width: UInt16, height: UInt16, byteCount: Int, bound: String) throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 64, outputHeight: 32)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 0, width: 64, height: 32))
    let decoderCopy = try #require(try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 0,
            destinationSurfaceID: 0,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1),
            destinationPoints: Array(repeating: RDPGFXPoint16(x: 0, y: 0), count: 65_535)
        ),
        clearCodec: clearCodec
    ))
    let copy = RDPPendingGraphicsUpdate.frame(decoderCopy)
    let connection = RDPClientConnection(configuration: RDPConnectionConfiguration(host: "example.test"), callbacks: RDPSessionCallbacks())
    #expect(RDPClientConnection.acceptsDesktopSize(width: width, height: height))
    connection.resizeDesktop(width: width, height: height)

    var heldCount = 0
    let error = #expect(throws: RDPConnectionError.self) {
        while true {
            try connection.appendPendingGraphicsUpdate(copy)
            heldCount += 1
        }
    }
    #expect(error?.description == "server sent more than \(bound) of updates without ending the frame")
    #expect(heldCount == byteCount / copy.byteCount)
}

/// A copy with a destination point outside the surface is rejected whole, so the copies to
/// its other points are not recorded as ones the decoder made.
@Test func compositorRejectsCopiesWithAnyDestinationOutsideTheSurface() throws {
    let compositor = RDPGFXSurfaceCompositor(outputWidth: 64, outputHeight: 32)
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 0, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try createSurfaceMessage(surfaceID: 2, width: 64, height: 32), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 0, x: 0, y: 0), clearCodec: clearCodec)
    compositor.noteVideo(fullSurfaceVideo(surfaceID: 0, width: 64, height: 32))

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToSurfaceMessage(
                sourceSurfaceID: 0,
                destinationSurfaceID: 2,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16),
                destinationPoints: [RDPGFXPoint16(x: 0, y: 0), RDPGFXPoint16(x: 56, y: 0)]
            ),
            clearCodec: clearCodec
        )
    }
    #expect(!compositor.isOnDecoder(surfaceID: 2))
    let copyBack = try compositor.process(
        try surfaceToSurfaceMessage(
            sourceSurfaceID: 2,
            destinationSurfaceID: 0,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16),
            destinationPoints: [RDPGFXPoint16(x: 0, y: 0)]
        ),
        clearCodec: clearCodec
    )
    #expect(copyBack == nil)
}

@Test func compositorRejectsSurfaceMappingWithMissingSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try mapSurfaceToOutputMessage(surfaceID: 99, x: 0, y: 0),
            clearCodec: clearCodec
        )
    }
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try mapSurfaceToScaledOutputMessage(
                surfaceID: 99,
                x: 0,
                y: 0,
                targetWidth: 2,
                targetHeight: 2
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorIgnoresSurfaceMappingsOutsideCoordinateRange() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 2, height: 2), clearCodec: clearCodec)
    try compositor.process(
        try mapSurfaceToOutputMessage(surfaceID: 1, x: UInt32.max, y: UInt32.max),
        clearCodec: clearCodec
    )
    try compositor.process(
        try solidFillMessage(
            surfaceID: 1,
            color: [0x01, 0x02, 0x03, 0xFF],
            rects: [RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)]
        ),
        clearCodec: clearCodec
    )

    #expect(compositor.surfaceRect(surfaceID: 1) == nil)
    #expect(compositor.makeFrames(frameID: 1).isEmpty)

    try compositor.process(
        try mapSurfaceToScaledOutputMessage(
            surfaceID: 1,
            x: UInt32.max,
            y: UInt32.max,
            targetWidth: 2,
            targetHeight: 2
        ),
        clearCodec: clearCodec
    )

    #expect(compositor.mappedOutputRect(surfaceID: 1) == nil)
    #expect(compositor.makeFrames(frameID: 2).isEmpty)
}

/// Every frame allocates the scaled target, so its size is bounded like a surface.
@Test func compositorRejectsOversizedScaledOutputTargets() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 2, height: 2), clearCodec: clearCodec)

    for (width, height): (UInt32, UInt32) in [(UInt32.max, 2), (2, 32_767), (32_766, 32_766)] {
        #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
            try compositor.process(
                try mapSurfaceToScaledOutputMessage(surfaceID: 1, x: 0, y: 0, targetWidth: width, targetHeight: height),
                clearCodec: clearCodec
            )
        }
    }
    try compositor.process(
        try mapSurfaceToScaledOutputMessage(surfaceID: 1, x: 0, y: 0, targetWidth: 16_384, targetHeight: 16_384),
        clearCodec: clearCodec
    )
}

@Test func compositorRejectsVideoUpdatesWithInvalidSurfaceBounds() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 99,
                codecID: RDPGFXCodecID.avc420,
                pixelFormat: 0x20,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2),
                bitmapData: Data([0x01])
            ),
            clearCodec: clearCodec
        )
    }

    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 2, height: 2), clearCodec: clearCodec)
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 1,
                codecID: RDPGFXCodecID.avc444,
                pixelFormat: 0x20,
                destinationRect: RDPGFXRect16(left: 1, top: 0, right: 3, bottom: 2),
                bitmapData: Data([0x01])
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorTracksAndDeletesProgressiveCodecContexts() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 1,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 42,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTileStream()
        ),
        clearCodec: clearCodec
    )

    try compositor.process(
        try deleteEncodingContextMessage(surfaceID: 1, codecContextID: 42),
        clearCodec: clearCodec
    )
    try compositor.process(
        try deleteEncodingContextMessage(surfaceID: 1, codecContextID: 42),
        clearCodec: clearCodec
    )
}

@Test func compositorRequiresKnownCodecContextForProgressiveUpgrade() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 41, width: 64, height: 64), clearCodec: clearCodec)
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 41,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 7,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXGrayTilesStream(
                tiles: [CAPROGRESSIVERemoteFXGrayTile(
                    blockType: 0xCCC6,
                    xIndex: 0,
                    yIndex: 0,
                    progressiveQuality: 0xFF
                )]
            )
        ),
        clearCodec: clearCodec
    )
    let upgradeStream = caprogressiveRemoteFXGrayTilesStream(
        frameIndex: 2,
        tiles: [CAPROGRESSIVERemoteFXGrayTile(
            blockType: 0xCCC7,
            xIndex: 0,
            yIndex: 0,
            progressiveQuality: 0xFF
        )]
    )

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface2Message(
                surfaceID: 41,
                codecID: RDPGFXCodecID.caProgressive,
                codecContextID: 8,
                pixelFormat: 0x20,
                bitmapData: upgradeStream
            ),
            clearCodec: clearCodec
        )
    }
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 41,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 7,
            pixelFormat: 0x20,
            bitmapData: upgradeStream
        ),
        clearCodec: clearCodec
    )
}

@Test func compositorUpgradesProgressiveTileFirstSentEarlierInTheSamePDU() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 64, height: 64), clearCodec: clearCodec)
    let quantTables = [Data([50] + Array(repeating: UInt8(0x11), count: 15))]
    let stream = caprogressiveRemoteFXRegionsStream(regions: [
        caprogressiveRemoteFXGrayRegionBlock(
            progressiveQuantTables: quantTables,
            tiles: [CAPROGRESSIVERemoteFXGrayTile(blockType: 0xCCC6, xIndex: 0, yIndex: 0, progressiveQuality: 0)]
        ),
        caprogressiveRemoteFXGrayRegionBlock(
            progressiveQuantTables: quantTables,
            tiles: [CAPROGRESSIVERemoteFXGrayTile(
                blockType: 0xCCC7,
                xIndex: 0,
                yIndex: 0,
                progressiveQuality: 0xFF,
                ySrlData: srlAllZeroComponent(count: 4015),
                yRawData: Data(repeating: 0, count: 11),
                cbSrlData: srlAllZeroComponent(count: 4015),
                cbRawData: Data(repeating: 0, count: 11),
                crSrlData: srlAllZeroComponent(count: 4015),
                crRawData: Data(repeating: 0, count: 11)
            )]
        ),
    ])

    // The codec context is new, but its first pass of the tile precedes the upgrade.
    try compositor.process(
        try wireToSurface2Message(
            surfaceID: 1,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 9,
            pixelFormat: 0x20,
            bitmapData: stream
        ),
        clearCodec: clearCodec
    )
}

/// Video for a surface that lacks some takes its regions out of what is missing, one by one: 24 that
/// end left of where they start took 8 seconds, each doubling the pieces, and 1,024 strips across
/// each other 5 seconds.
@Test func videoRegionsCutTheMissingAreasInTheirTime() throws {
    let whole = RDPFrameRect(left: 0, top: 0, right: 2_048, bottom: 2_048)
    func video(_ regions: [RDPFrameRect]) -> RDPGraphicsFrameSnapshot {
        RDPGraphicsFrameSnapshot(
            frameID: 1,
            surfaceID: 1,
            codecID: RDPGFXCodecID.avc420,
            codecName: "avc420",
            pixelFormat: RDPGFXPixelFormat.xrgb8888,
            destinationRect: whole,
            regionRects: regions.boundedVideoRegions(within: whole),
            // No keyframe.
            encodedVideoData: Data([0, 0, 0, 1, 0x41, 1, 2, 3])
        )
    }
    let inverted = (UInt16(0) ..< 20).map { RDPFrameRect(left: 1_100 - $0, top: 0, right: 900 + $0, bottom: 2_048) }
    // One past the update's edge, for all to be in surface coordinates.
    let outside = RDPFrameRect(left: 0, top: 2_050, right: 1, bottom: 2_051)
    let strips = (UInt16(0) ..< 512).map { RDPFrameRect(left: 4 * $0 + 1, top: 0, right: 4 * $0 + 2, bottom: 2_048) }
        + (UInt16(0) ..< 512).map { RDPFrameRect(left: 0, top: 4 * $0 + 1, right: 2_048, bottom: 4 * $0 + 2) }
    for regions in [inverted + [outside], strips] {
        let compositor = RDPGFXSurfaceCompositor()
        try compositor.apply(createSurface(1, width: 2_048, height: 2_048))
        compositor.noteVideo(video([whole]))
        let started = threadCPUTime()
        compositor.noteVideo(video(regions))
        let elapsed = threadCPUTime() - started
        #expect(elapsed < .milliseconds(400), "\(elapsed) for \(regions.count) regions")
    }
}

/// The server counts a ClearCodec stream it sends for a place outside the surface, and the next one
/// follows it.
@Test func clearCodecGoesOnAfterAnUpdateOutsideTheSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 64, height: 64), clearCodec: clearCodec)
    func update(_ sequenceNumber: UInt8, left: UInt16) throws -> RDPGFXHeader {
        // Four residual pixels of one colour.
        var stream = Data([0, sequenceNumber])
        stream.appendLittleEndianUInt32(4)
        stream.appendLittleEndianUInt32(0)
        stream.appendLittleEndianUInt32(0)
        stream.append(contentsOf: [1, 2, 3, 4])
        return try wireToSurface1Message(
            surfaceID: 1,
            codecID: RDPGFXCodecID.clearCodec,
            pixelFormat: 0x20,
            destinationRect: RDPGFXRect16(left: left, top: 0, right: left + 2, bottom: 2),
            bitmapData: stream
        )
    }
    try compositor.process(update(0, left: 0), clearCodec: clearCodec)
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(update(1, left: 63), clearCodec: clearCodec)
    }
    try compositor.process(update(2, left: 2), clearCodec: clearCodec)
}

/// MS-RDPEGFX 2.2.4.2.1.5: a region may be covered by tiles an earlier WireToSurface2 of
/// the same RDPGFX frame sent.
@Test func compositorDrawsProgressiveRegionsWithTilesOfEarlierPDUsInTheFrame() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 128, height: 64), clearCodec: clearCodec)
    try compositor.process(try mapSurfaceToOutputMessage(surfaceID: 1, x: 0, y: 0), clearCodec: clearCodec)
    func progressive(_ region: Data) throws -> RDPGFXHeader {
        try wireToSurface2Message(
            surfaceID: 1,
            codecID: RDPGFXCodecID.caProgressive,
            codecContextID: 1,
            pixelFormat: 0x20,
            bitmapData: caprogressiveRemoteFXRegionsStream(regions: [region])
        )
    }
    let frameMessages = { (frameID: UInt32) throws -> (start: RDPGFXHeader, end: RDPGFXHeader) in
        var start = Data()
        start.appendLittleEndianUInt32(0)
        start.appendLittleEndianUInt32(frameID)
        var end = Data()
        end.appendLittleEndianUInt32(frameID)
        return try (
            makeGraphicsMessage(commandID: RDPGFXCommandID.startFrame, payload: start),
            makeGraphicsMessage(commandID: RDPGFXCommandID.endFrame, payload: end)
        )
    }

    let first = try frameMessages(1)
    try compositor.process(first.start, clearCodec: clearCodec)
    try compositor.process(
        progressive(caprogressiveRemoteFXGrayRegionBlock(
            regionWidth: 32,
            tiles: [CAPROGRESSIVERemoteFXGrayTile(xIndex: 0, yIndex: 0)]
        )),
        clearCodec: clearCodec
    )
    try compositor.process(
        progressive(caprogressiveRemoteFXGrayRegionBlock(regionX: 32, regionWidth: 32, quantCount: 0, tiles: [])),
        clearCodec: clearCodec
    )
    try compositor.process(first.end, clearCodec: clearCodec)
    let firstFrame = try #require(compositor.makeFrame(frameID: 1)?.decodedBitmapData)

    #expect(pixel(atX: 40, y: 10, data: firstFrame, bytesPerRow: 512) == [0x80, 0x80, 0x80, 0xFF])
    #expect(pixel(atX: 70, y: 10, data: firstFrame, bytesPerRow: 512) == [0, 0, 0, 0])

    // The next frame has none of the earlier frame's tiles.
    let second = try frameMessages(2)
    try compositor.process(
        try solidFillMessage(surfaceID: 1, color: [1, 2, 3, 0xFF], rects: [RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64)]),
        clearCodec: clearCodec
    )
    try compositor.process(second.start, clearCodec: clearCodec)
    try compositor.process(
        progressive(caprogressiveRemoteFXGrayRegionBlock(quantCount: 0, tiles: [])),
        clearCodec: clearCodec
    )
    try compositor.process(second.end, clearCodec: clearCodec)
    let secondFrame = try #require(compositor.makeFrame(frameID: 2)?.decodedBitmapData)

    #expect(pixel(atX: 10, y: 10, data: secondFrame, bytesPerRow: 512) == [1, 2, 3, 0xFF])
}

@Test func compositorRejectsProgressiveUpdateWithMissingSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface2Message(
                surfaceID: 99,
                codecID: RDPGFXCodecID.caProgressive,
                codecContextID: 1,
                pixelFormat: 0x20,
                bitmapData: caprogressiveRemoteFXGrayTileStream()
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorRejectsSolidFillWithMissingSurface() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try solidFillMessage(
                surfaceID: 99,
                color: [0x01, 0x02, 0x03, 0xFF],
                rects: [RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)]
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorValidatesDestinationSurfacesEvenWithoutDestinationPoints() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()
    try compositor.process(try createSurfaceMessage(surfaceID: 1, width: 1, height: 1), clearCodec: clearCodec)
    try compositor.process(
        try surfaceToCacheMessage(
            surfaceID: 1,
            cacheKey: 1,
            cacheSlot: 1,
            sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)
        ),
        clearCodec: clearCodec
    )

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try cacheToSurfaceMessage(cacheSlot: 1, surfaceID: 99, points: []),
            clearCodec: clearCodec
        )
    }
    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try surfaceToSurfaceMessage(
                sourceSurfaceID: 1,
                destinationSurfaceID: 99,
                sourceRect: RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1),
                destinationPoints: []
            ),
            clearCodec: clearCodec
        )
    }
}

@Test func compositorReportsCAVideoRemoteFXDecodeFailures() throws {
    let compositor = RDPGFXSurfaceCompositor()
    let clearCodec = RDPClearCodecDecoder()

    try compositor.process(try createSurfaceMessage(surfaceID: 10, width: 64, height: 64), clearCodec: clearCodec)

    #expect(throws: RDPDecodeError.invalidRDPGFXPDU) {
        try compositor.process(
            try wireToSurface1Message(
                surfaceID: 10,
                codecID: RDPGFXCodecID.cavideo,
                pixelFormat: 0x20,
                destinationRect: RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64),
                bitmapData: Data([0x00])
            ),
            clearCodec: clearCodec
        )
    }
}

/// An access unit of these NAL units for a 4x4 surface, of `byteCount` bytes.
private func h264Video(surfaceID: UInt16, nalUnitTypes: [UInt8], byteCount: Int = 32) -> RDPGraphicsFrameSnapshot {
    var frame = fullSurfaceVideo(surfaceID: surfaceID, width: 4, height: 4)
    let nalUnits = Data(nalUnitTypes.flatMap { [0, 0, 0, 1, $0] })
    frame.encodedVideoData = nalUnits + Data(repeating: 0xFF, count: byteCount - nalUnits.count)
    return frame
}

private func fullSurfaceVideo(surfaceID: UInt16, width: UInt16, height: UInt16) -> RDPGraphicsFrameSnapshot {
    RDPGraphicsFrameSnapshot(
        frameID: 1,
        surfaceID: surfaceID,
        codecID: RDPGFXCodecID.avc420,
        codecName: "avc420",
        pixelFormat: RDPGFXPixelFormat.xrgb8888,
        destinationRect: RDPFrameRect(left: 0, top: 0, right: width, bottom: height),
        regionRects: [RDPFrameRect(left: 0, top: 0, right: width, bottom: height)],
        encodedVideoData: Data([0x00, 0x00, 0x01, 0x65])
    )
}

private func createSurfaceMessage(
    surfaceID: UInt16,
    width: UInt16,
    height: UInt16,
    pixelFormat: UInt8 = RDPGFXPixelFormat.argb8888
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    payload.appendLittleEndianUInt16(width)
    payload.appendLittleEndianUInt16(height)
    payload.appendUInt8(pixelFormat)
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.createSurface, payload: payload)
}

private func deleteSurfaceMessage(surfaceID: UInt16) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.deleteSurface, payload: payload)
}

private func mapSurfaceToOutputMessage(surfaceID: UInt16, x: UInt32, y: UInt32) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    payload.appendLittleEndianUInt16(0)
    payload.appendLittleEndianUInt32(x)
    payload.appendLittleEndianUInt32(y)
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.mapSurfaceToOutput, payload: payload)
}

private func mapSurfaceToScaledOutputMessage(
    surfaceID: UInt16,
    x: UInt32,
    y: UInt32,
    targetWidth: UInt32,
    targetHeight: UInt32
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    payload.appendLittleEndianUInt16(0)
    payload.appendLittleEndianUInt32(x)
    payload.appendLittleEndianUInt32(y)
    payload.appendLittleEndianUInt32(targetWidth)
    payload.appendLittleEndianUInt32(targetHeight)
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.mapSurfaceToScaledOutput, payload: payload)
}

private func solidFillMessage(surfaceID: UInt16, color: [UInt8], rects: [RDPGFXRect16]) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    payload.append(contentsOf: color)
    payload.appendLittleEndianUInt16(UInt16(rects.count))
    for rect in rects {
        payload.append(rectangleData(rect))
    }
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.solidFill, payload: payload)
}

private func surfaceToCacheMessage(
    surfaceID: UInt16,
    cacheKey: UInt64,
    cacheSlot: UInt16,
    sourceRect: RDPGFXRect16
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    payload.appendLittleEndianUInt64(cacheKey)
    payload.appendLittleEndianUInt16(cacheSlot)
    payload.append(rectangleData(sourceRect))
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.surfaceToCache, payload: payload)
}

private func evictCacheEntryMessage(cacheSlot: UInt16) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(cacheSlot)
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.evictCacheEntry, payload: payload)
}

private func surfaceToSurfaceMessage(
    sourceSurfaceID: UInt16,
    destinationSurfaceID: UInt16,
    sourceRect: RDPGFXRect16,
    destinationPoints: [RDPGFXPoint16]
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(sourceSurfaceID)
    payload.appendLittleEndianUInt16(destinationSurfaceID)
    payload.append(rectangleData(sourceRect))
    payload.appendLittleEndianUInt16(UInt16(destinationPoints.count))
    for point in destinationPoints {
        payload.appendLittleEndianUInt16(UInt16(bitPattern: point.x))
        payload.appendLittleEndianUInt16(UInt16(bitPattern: point.y))
    }
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.surfaceToSurface, payload: payload)
}

private func cacheToSurfaceMessage(
    cacheSlot: UInt16,
    surfaceID: UInt16,
    points: [RDPGFXPoint16]
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(cacheSlot)
    payload.appendLittleEndianUInt16(surfaceID)
    payload.appendLittleEndianUInt16(UInt16(points.count))
    for point in points {
        payload.appendLittleEndianUInt16(UInt16(bitPattern: point.x))
        payload.appendLittleEndianUInt16(UInt16(bitPattern: point.y))
    }
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.cacheToSurface, payload: payload)
}

private func wireToSurface1Message(
    surfaceID: UInt16,
    codecID: UInt16,
    pixelFormat: UInt8,
    destinationRect: RDPGFXRect16,
    bitmapData: Data
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    payload.appendLittleEndianUInt16(codecID)
    payload.appendUInt8(pixelFormat)
    payload.append(rectangleData(destinationRect))
    payload.appendLittleEndianUInt32(UInt32(bitmapData.count))
    payload.append(bitmapData)
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.wireToSurface1, payload: payload)
}

private func wireToSurface2Message(
    surfaceID: UInt16,
    codecID: UInt16,
    codecContextID: UInt32,
    pixelFormat: UInt8,
    bitmapData: Data
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    payload.appendLittleEndianUInt16(codecID)
    payload.appendLittleEndianUInt32(codecContextID)
    payload.appendUInt8(pixelFormat)
    payload.appendLittleEndianUInt32(UInt32(bitmapData.count))
    payload.append(bitmapData)
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.wireToSurface2, payload: payload)
}

private func deleteEncodingContextMessage(
    surfaceID: UInt16,
    codecContextID: UInt32
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt16(surfaceID)
    payload.appendLittleEndianUInt32(codecContextID)
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.deleteEncodingContext, payload: payload)
}

private func resetGraphicsMessage(
    width: UInt32,
    height: UInt32,
    monitors: [RDPMonitorDefinition] = []
) throws -> RDPGFXHeader {
    var payload = Data()
    payload.appendLittleEndianUInt32(width)
    payload.appendLittleEndianUInt32(height)
    payload.appendLittleEndianUInt32(UInt32(monitors.count))
    for monitor in monitors {
        for value in [monitor.left, monitor.top, monitor.right, monitor.bottom] {
            payload.appendLittleEndianUInt32(UInt32(bitPattern: value))
        }
        payload.appendLittleEndianUInt32(monitor.flags)
    }
    payload.append(Data(repeating: 0, count: 320 - monitors.count * 20))
    return try makeGraphicsMessage(commandID: RDPGFXCommandID.resetGraphics, payload: payload)
}

private func makeGraphicsMessage(commandID: UInt16, payload: Data) throws -> RDPGFXHeader {
    try RDPGFXHeader.parse(from: graphicsMessage(commandID: commandID, payload: payload))
}

private func alphaBitmapStream(compressed: UInt16, payload: Data) -> Data {
    var data = Data()
    data.appendLittleEndianUInt16(0x414C)
    data.appendLittleEndianUInt16(compressed)
    data.append(payload)
    return data
}
