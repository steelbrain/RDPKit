import Accelerate
import Foundation

final class RDPGFXSurfaceCompositor {
    private struct OutputMapping: Equatable {
        var x: UInt32
        var y: UInt32
        var targetWidth: UInt32? = nil
        var targetHeight: UInt32? = nil

        /// The target rectangle of a scaled mapping, or nil for an unscaled one.
        func scaledRect() throws -> RDPFrameRect? {
            guard let targetWidth, let targetHeight else {
                return nil
            }
            guard targetWidth > 0,
                  targetHeight > 0,
                  let right = UInt16(exactly: UInt64(x) + UInt64(targetWidth)),
                  let bottom = UInt16(exactly: UInt64(y) + UInt64(targetHeight))
            else {
                throw RDPDecodeError.invalidRDPGFXPDU
            }
            return RDPFrameRect(left: UInt16(x), top: UInt16(y), right: right, bottom: bottom)
        }
    }

    /// An offscreen surface (MS-RDPEGFX 3.3.1.6) holding packed BGRA pixels.
    private struct Surface {
        static let maximumDirtyRectCount = 1_024

        var surfaceID: UInt16
        var width: Int
        var height: Int
        var pixelFormat: UInt8
        var data: Data
        /// Where the surface shows: in the output, in a window or, with neither, nowhere.
        var outputMapping: OutputMapping?
        var windowMapping: RDPGraphicsWindowMapping?
        /// Whether some pixels here may not be opaque. The alpha channel then holds what the
        /// alpha codec, fills and copies wrote, and is exact even where only the decoder holds
        /// the colour; before that its bytes mean nothing and the surface is opaque.
        private(set) var hasAlpha = false
        /// Areas of a window's surface with alpha whose alpha the decoder may lack.
        private(set) var staleAlphaRects: [RDPGFXRect16] = []
        /// Areas the decoder lacks: their pixels are changed here and not yet in a snapshot.
        var dirtyRects: [RDPGFXRect16] = []
        /// Areas whose pixels only the decoder holds: video it decoded, or pixels a copy it
        /// made put there. This surface's own pixels there are stale. Past
        /// `maximumDirtyRectCount` rectangles the list collapses into its bounding box, which
        /// takes in areas the decoder lacks.
        var decodedRects: [RDPGFXRect16] = []
        /// Whether `decodedRects` holds only areas the decoder alone holds: false once it, or a
        /// list copied into it, collapsed into a box, until a write covers all it holds.
        var decodedRectsAreExact = true
        /// Whether anything was drawn here.
        private(set) var isDrawn = false
        /// Whether the app has dropped the window's picture, told that the window is gone, or
        /// refused it, and got none since.
        var isPictureForgotten = false
        /// Whether the decoder holds this surface: it gets the updates of a mapped surface,
        /// and of an unmapped one its copies wrote to.
        var isOnDecoder = false
        /// The last video update the server sent for this surface.
        var lastVideoUpdate: Int?
        /// The last update of the stream the decoder has for this surface, or gets with `heldVideo`
        /// and the current frame's: a copy can bring it another surface's.
        var decoderUpdate: Int?
        /// Video from before the decoder held this surface, from a keyframe on to the last, and the
        /// bytes it takes.
        private(set) var heldVideo: [RDPGraphicsFrameSnapshot] = []
        private(set) var heldVideoByteCount = 0
        /// Areas whose pixels are video here that neither the decoder nor `heldVideo` has.
        private(set) var missingRects: [RDPGFXRect16] = []

        /// Notes that `frame`, video, arrived. The decoder decodes it on this surface if it shows, as
        /// a failure there is known, and else if it can. Returns false for video the decoder would
        /// get and cannot decode, which leaves the pixels as they were, on both sides.
        mutating func receiveVideo(_ frame: inout RDPGraphicsFrameSnapshot, number: Int) -> Bool {
            let isMapped = outputMapping != nil || windowMapping != nil
            var update = RDPVideoUpdate(number: number, previousNumber: lastVideoUpdate)
            update.isKeyframe = !isMapped && frame.startsWithParameterSet && frame.isVideoResyncFrame
            update.isDecodable = isMapped || update.continuesStream(after: decoderUpdate)
            frame.videoUpdate = update
            lastVideoUpdate = number
            if update.isDecodable {
                decoderUpdate = number
            } else if isOnDecoder {
                markMissing(frame.videoSurfaceRegions.map(RDPGFXRect16.init))
                return false
            }
            noteVideo(frame)
            if !update.isDecodable {
                // Nothing before it is held either.
                loseVideo()
            }
            return true
        }

        /// Holds `frame` for when the decoder gets this surface, unless there is no keyframe before
        /// it or the surface's video would take more than `byteLimit`.
        mutating func holdVideo(_ frame: RDPGraphicsFrameSnapshot, byteLimit: Int) {
            let isKeyframe = frame.videoUpdate?.isKeyframe == true
            if isKeyframe, isAllVideo(in: frame) {
                dropHeldVideo()
            }
            let byteCount = RDPPendingGraphicsUpdate.frame(frame).byteCount
            if heldVideo.isEmpty && !isKeyframe
                || heldVideo.count >= RDPGFXSurfaceCompositor.maximumHeldVideoCount
                || heldVideoByteCount + byteCount > byteLimit
            {
                dropHeldVideo()
                loseVideo()
                decoderUpdate = nil
                guard isKeyframe, byteCount <= byteLimit else {
                    return
                }
                clearMissing(frame.videoSurfaceRegions.map(RDPGFXRect16.init))
            }
            // The bytes are part of the server's message, which can hold much else.
            var frame = frame
            frame.encodedVideoData = frame.encodedVideoData.withUnsafeBytes { Data($0) }
            frame.auxiliaryEncodedVideoData = frame.auxiliaryEncodedVideoData?.withUnsafeBytes { Data($0) }
            heldVideo.append(frame)
            heldVideoByteCount += byteCount
            decoderUpdate = frame.videoUpdate?.number
        }

        mutating func dropHeldVideo() {
            heldVideo = []
            heldVideoByteCount = 0
        }

        /// Whether `frame` writes all of what only video drew here.
        private func isAllVideo(in frame: RDPGraphicsFrameSnapshot) -> Bool {
            decodedRects.subtracting(frame.videoSurfaceRegions.map(RDPGFXRect16.init), limit: Self.maximumDirtyRectCount)?.isEmpty == true
        }

        /// Whether the surface shows without some of its video, which nothing but a keyframe
        /// brings back; says so once.
        mutating func takeLacksVideo() -> Bool {
            guard !missingRects.isEmpty, isShown else {
                return false
            }
            missingRects = []
            return true
        }

        /// Notes that neither the decoder nor `heldVideo` has any of the video here.
        mutating func loseVideo() {
            missingRects = decodedRects
        }

        private mutating func markMissing(_ rects: [RDPGFXRect16]) {
            clearMissing(rects)
            addMissing(rects)
        }

        /// Adds areas that `missingRects` does not list yet.
        private mutating func addMissing(_ rects: [RDPGFXRect16]) {
            if !rects.isEmpty {
                missingRects = (missingRects + rects).collapsed(beyond: Self.maximumDirtyRectCount)
            }
        }

        /// Rectangles that cut the areas into too many pieces leave them as they are: at worst a
        /// keyframe is asked for that need not be.
        private mutating func clearMissing(_ rects: @autoclosure () -> [RDPGFXRect16]) {
            if !missingRects.isEmpty {
                missingRects = missingRects.subtracting(rects(), limit: Self.maximumDirtyRectCount) ?? missingRects
            }
        }

        /// Notes that `frame`, video, wrote its regions last.
        mutating func noteVideo(_ frame: RDPGraphicsFrameSnapshot) {
            let regions = frame.videoSurfaceRegions.map(RDPGFXRect16.init)
            regions.forEach { markWrittenByVideo($0) }
            clearMissing(regions)
        }

        var bytesPerRow: Int {
            width * 4
        }

        /// The unscaled output rectangle; nil when unmapped or outside the 16-bit output space.
        var outputRect: RDPFrameRect? {
            guard let outputMapping,
                  let right = UInt16(exactly: UInt64(outputMapping.x) + UInt64(width)),
                  let bottom = UInt16(exactly: UInt64(outputMapping.y) + UInt64(height))
            else {
                return nil
            }
            return RDPFrameRect(left: UInt16(outputMapping.x), top: UInt16(outputMapping.y), right: right, bottom: bottom)
        }

        /// The window mapping as frames carry it.
        var shownWindowMapping: RDPGraphicsWindowMapping? {
            guard var mapping = windowMapping else {
                return nil
            }
            mapping.hasAlpha = hasAlpha
            return mapping
        }

        /// Whether the surface is in a window or in the 16-bit output space.
        var isShown: Bool {
            guard windowMapping == nil else {
                return true
            }
            do {
                _ = try outputMapping?.scaledRect()
                return outputRect != nil
            } catch {
                return false
            }
        }

        var wholeRect: RDPGFXRect16 {
            RDPGFXRect16(left: 0, top: 0, right: UInt16(width), bottom: UInt16(height))
        }

        /// Whether what the server writes to the alpha channel counts: on a surface with valid
        /// alpha ([MS-RDPEGFX] 2.2.1.4), wherever it is mapped (3.3.5.1). The output shows none,
        /// but a window can show the surface later: the RemoteApp server of
        /// microsoft/weston-mirror (WSLg) sends the pixels before the mapping.
        var takesAlpha: Bool {
            pixelFormat == RDPGFXPixelFormat.argb8888
        }

        /// Makes the alpha channel count, opaque so far, ahead of the first write that is not.
        mutating func startAlpha() {
            guard !hasAlpha else {
                return
            }
            let bytesPerRow = bytesPerRow
            data.withUnsafeMutableBytes { buffer in
                guard let pixels = buffer.baseAddress else {
                    return
                }
                RDPPixelCopyAlpha.opaque.copy(
                    from: pixels,
                    bytesPerRow: bytesPerRow,
                    to: pixels,
                    bytesPerRow: bytesPerRow,
                    width: width,
                    height: height
                )
            }
            hasAlpha = true
            markAlphaStale(wholeRect)
        }

        mutating func markAlphaStale(_ rect: RDPGFXRect16) {
            guard hasAlpha, windowMapping != nil, let rect = clipped(rect) else {
                return
            }
            staleAlphaRects = (staleAlphaRects.subtracting(rect) + [rect]).collapsed(beyond: Self.maximumDirtyRectCount)
        }

        /// Shows the surface in a window. The decoder keeps the alpha of no other surface.
        mutating func map(to mapping: RDPGraphicsWindowMapping) {
            let wasInWindow = windowMapping != nil
            outputMapping = nil
            windowMapping = mapping
            if !wasInWindow {
                markAlphaStale(wholeRect)
            }
        }

        mutating func unmapWindow() {
            windowMapping = nil
            staleAlphaRects = []
        }

        /// Returns and forgets the areas whose alpha the decoder needs beside the dirty ones,
        /// which it gets with their colour. Sending it alpha it has does no harm.
        mutating func takeStaleAlphaRects() -> [RDPGFXRect16] {
            defer {
                staleAlphaRects = []
            }
            return staleAlphaRects.subtracting(dirtyRects, limit: Self.maximumDirtyRectCount) ?? staleAlphaRects
        }

        func contains(x: Int, y: Int, width: Int, height: Int) -> Bool {
            x >= 0 && y >= 0 && width >= 0 && height >= 0 && x + width <= self.width && y + height <= self.height
        }

        /// `rect` clipped to the surface; nil when nothing remains. RDPGFX_RECT16 right and bottom are exclusive.
        func clipped(_ rect: RDPGFXRect16) -> RDPGFXRect16? {
            let right = min(Int(rect.right), width)
            let bottom = min(Int(rect.bottom), height)
            guard right > Int(rect.left), bottom > Int(rect.top) else {
                return nil
            }
            return RDPGFXRect16(left: rect.left, top: rect.top, right: UInt16(right), bottom: UInt16(bottom))
        }

        /// A packed copy of the pixels in `rect`, which must be non-empty and inside the surface.
        func pixels(in rect: RDPGFXRect16) throws -> Data {
            guard clipped(rect) == rect else {
                throw RDPDecodeError.invalidRDPGFXPDU
            }
            let width = Int(rect.width)
            let height = Int(rect.height)
            var pixels = Data(count: width * height * 4)
            copyPixels(
                from: data,
                sourceBytesPerRow: bytesPerRow,
                sourceX: Int(rect.left),
                sourceY: Int(rect.top),
                to: &pixels,
                destinationBytesPerRow: width * 4,
                destinationX: 0,
                destinationY: 0,
                width: width,
                height: height
            )
            return pixels
        }

        /// Copies a `width` x `height` BGRA block at (`sourceX`, `sourceY`) of `source` to (`x`, `y`).
        /// By default the block is a decoded bitmap, whose alpha a surface with alpha ignores: only
        /// the alpha codec changes it ([MS-RDPEGFX] 3.3.5.1).
        mutating func write(
            _ source: Data,
            bytesPerRow sourceBytesPerRow: Int,
            sourceX: Int = 0,
            sourceY: Int = 0,
            width: Int,
            height: Int,
            x: Int,
            y: Int,
            alpha: RDPPixelCopyAlpha? = nil
        ) throws {
            guard contains(x: x, y: y, width: width, height: height),
                  sourceX >= 0,
                  sourceY >= 0,
                  sourceBytesPerRow >= (sourceX + width) * 4,
                  source.count >= sourceBytesPerRow * (sourceY + height)
            else {
                throw RDPDecodeError.invalidRDPGFXPDU
            }
            let bytesPerRow = bytesPerRow
            copyPixels(
                from: source,
                sourceBytesPerRow: sourceBytesPerRow,
                sourceX: sourceX,
                sourceY: sourceY,
                to: &data,
                destinationBytesPerRow: bytesPerRow,
                destinationX: x,
                destinationY: y,
                width: width,
                height: height,
                alpha: alpha ?? (hasAlpha ? .kept : .copied)
            )
        }

        /// Throws when one PDU would write more than sixteen times the surface's pixels, or 16M
        /// on a small one: a SolidFill, a copy or a RemoteFX update can list 65,535 rectangles
        /// or points, each as large as the surface, which would keep the session busy for minutes.
        func checkPixelsWritten(_ pixelCount: Int) throws {
            guard pixelCount <= max(16 * width * height, 1 << 24) else {
                throw RDPDecodeError.invalidRDPGFXPDU
            }
        }

        /// Fills `rect`, clipped to the surface; the fill alpha applies only to ARGB surfaces.
        mutating func fill(_ rect: RDPGFXRect16, color: RDPGFXColor32) {
            guard let rect = clipped(rect) else {
                return
            }
            let alpha = pixelFormat == RDPGFXPixelFormat.argb8888 ? color.alpha : 0xFF
            let pixel = UInt32(color.blue) | UInt32(color.green) << 8 | UInt32(color.red) << 16 | UInt32(alpha) << 24
            let bytesPerRow = bytesPerRow
            data.withUnsafeMutableBytes { buffer in
                for row in Int(rect.top) ..< Int(rect.bottom) {
                    for column in Int(rect.left) ..< Int(rect.right) {
                        buffer.storeBytes(of: pixel.littleEndian, toByteOffset: row * bytesPerRow + column * 4, as: UInt32.self)
                    }
                }
            }
        }

        /// Replaces the alpha channel of a `width` x `height` block at (`x`, `y`).
        mutating func setAlpha(_ alphaValues: Data, x: Int, y: Int, width: Int, height: Int) throws {
            guard contains(x: x, y: y, width: width, height: height),
                  alphaValues.count == width * height
            else {
                throw RDPDecodeError.invalidRDPGFXPDU
            }
            let bytesPerRow = bytesPerRow
            alphaValues.withUnsafeBytes { (alphaBuffer: UnsafeRawBufferPointer) in
                data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                    for row in 0 ..< height {
                        for column in 0 ..< width {
                            buffer[(y + row) * bytesPerRow + (x + column) * 4 + 3] = alphaBuffer[row * width + column]
                        }
                    }
                }
            }
        }

        /// What a copy of `rect` carries, relative to `rect`: the parts only the decoder holds,
        /// and, when the decoder holds this surface and so makes the copy itself, the parts
        /// its copy lacks. `isStaged` says that the copy's destination gets this surface's video.
        func copiedState(of rect: RDPGFXRect16, isStaged: Bool = false) -> RDPGFXCopiedState {
            var state = RDPGFXCopiedState(decoded: decodedRects.clipped(to: rect), decodedIsExact: decodedRectsAreExact)
            if isOnDecoder {
                state.missing = missingRects.clipped(to: rect)
                state.decoderLacks = state.decoded.isEmpty ? nil : dirtyRects.clipped(to: rect)
            } else if !isStaged {
                state.missing = state.decoded
            }
            return state.offsetBy(dx: -Int(rect.left), dy: -Int(rect.top))
        }

        /// Records an area this surface's pixels changed in, listing each pixel once: the
        /// rectangles recorded lose what `rect` covers, or `rect` loses what they cover,
        /// whichever leaves fewer rectangles. Past `maximumDirtyRectCount` rectangles a
        /// list collapses into its bounding box, which bounds it for surfaces whose
        /// updates are held back. While `decodedRects` is exact, the box of a dirty list leaves
        /// out each of them, where this surface's pixels are stale and the decoder takes them
        /// inside a snapshot's regions, unless the cut would leave more than half that many
        /// rectangles; a collapsed `decodedRects` takes in other updates, which stay.
        mutating func markDirty(_ rect: RDPGFXRect16) {
            guard let rect = clipped(rect) else {
                return
            }
            let kept = dirtyRects.filter { !rect.contains($0) }
            var marked = kept + [rect]
            if kept.contains(where: { $0.intersects(rect) }) {
                marked = kept.subtracting(rect) + [rect]
                // Rectangles entering `rect` from two sides can cut it into a number of pieces
                // quadratic in theirs, so the cut stops once it leaves no fewer.
                if let pieces = [rect].subtracting(kept, limit: min(marked.count - kept.count - 1, 64)) {
                    marked = kept + pieces
                }
            }
            setDecodedRects(decodedRects.subtracting(rect), adding: [], addedIsExact: true)
            dirtyRects = marked.collapsed(beyond: Self.maximumDirtyRectCount, excluding: exactDecodedRects)
            clearMissing([rect])
        }

        /// Records an area video wrote last. Only the decoder holds those pixels, so this
        /// surface's must not be painted over them.
        private mutating func markWrittenByVideo(_ rect: RDPGFXRect16) {
            setDecodedRects(decodedRects.subtracting(rect), adding: [rect], addedIsExact: true)
            dirtyRects = dirtyRects.subtracting(rect).collapsed(beyond: Self.maximumDirtyRectCount, excluding: exactDecodedRects)
        }

        /// Records a copy into `rect` of what `state` says, which leaves the decoder without
        /// `changed`, all in this surface's coordinates.
        mutating func markCopied(into rect: RDPGFXRect16, _ state: RDPGFXCopiedState, changed: [RDPGFXRect16]) {
            setDecodedRects(decodedRects.subtracting(rect), adding: state.decoded, addedIsExact: state.decodedIsExact)
            dirtyRects = (dirtyRects.subtracting(rect) + changed)
                .collapsed(beyond: Self.maximumDirtyRectCount, excluding: exactDecodedRects)
            clearMissing([rect])
            addMissing(state.missing)
            if state.decoderLacks != nil {
                isOnDecoder = true
            }
            // The decoder's copy takes the alpha it holds, which can be stale at the source.
            markAlphaStale(rect)
        }

        /// What a dirty list's box may leave out: `decodedRects` while it is exact.
        private var exactDecodedRects: [RDPGFXRect16] {
            decodedRectsAreExact ? decodedRects : []
        }

        /// Notes a write: sets `decodedRects` to what is left of it, and `added`, the areas the
        /// write left only the decoder holding. Left pieces of a collapsed list stay inexact.
        private mutating func setDecodedRects(_ left: [RDPGFXRect16], adding added: [RDPGFXRect16], addedIsExact: Bool) {
            isDrawn = true
            let rects = left + added
            guard rects.count <= Self.maximumDirtyRectCount else {
                decodedRects = rects.collapsed(beyond: Self.maximumDirtyRectCount)
                decodedRectsAreExact = false
                return
            }
            decodedRectsAreExact = (left.isEmpty || decodedRectsAreExact) && addedIsExact
            decodedRects = rects
        }
    }

    private struct CacheEntry {
        var width: Int
        var height: Int
        var data: Data
        /// Whether the source had alpha; the entry is opaque otherwise.
        var hasAlpha = false
        var state: RDPGFXCopiedState

        var rect: RDPFrameRect {
            RDPFrameRect(left: 0, top: 0, right: UInt16(width), bottom: UInt16(height))
        }
    }

    private var surfaces: [UInt16: Surface] = [:]
    /// Surfaces the decoder holds that are mapped elsewhere than they last showed, or show again.
    private var redrawnSurfaceIDs: Set<UInt16> = []
    private var cacheSlots: [UInt16: CacheEntry] = [:]
    /// What each ClearCodec glyph holds beside its pixels, which the ClearCodec decoder keeps:
    /// as for a cache entry, in glyph coordinates.
    private var glyphs: [UInt16: RDPGFXCopiedState] = [:]
    private var videoUpdateCount = 0
    private var cachedByteCount = 0
    private var evictedDecoderCacheSlots: [UInt16] = []
    private var graphicsOutputRect: RDPFrameRect?
    /// The monitors of the last ResetGraphics, in graphics output coordinates.
    private(set) var monitors: [RDPRemoteMonitor] = []
    /// What is off about ``monitors``.
    private(set) var monitorLayoutIssues: RDPRemoteMonitorLayoutIssues = []
    private let maximumCacheByteCount: Int
    static let maximumSurfaceByteCount = 1 << 30
    /// The video updates held for one surface, and the bytes of those for all of them: enough for
    /// a server that maps a surface a few frames after it draws there, and little for a staging
    /// surface of gnome-remote-desktop's, which is never mapped.
    static let maximumHeldVideoCount = 16
    static let maximumHeldVideoByteCount = 1 << 24
    private let maximumCacheSlot: UInt16
    private let remoteFX: RDPRemoteFXDecoder
    /// The progressive tiles of each surface decoded in the current RDPGFX frame, by tile
    /// position: a region may rely on tiles an earlier WireToSurface2 of the frame sent
    /// (MS-RDPEGFX 2.2.4.2.1.5). The decoder keeps state at each of these positions, so they
    /// are capped with it, at `RDPRemoteFXDecoder.maximumProgressiveTileCount`.
    private var progressiveFrameTiles: [UInt16: [Int: RDPRemoteFXDecodedTile]] = [:]

    /// `isCancelled` stops a RemoteFX decode between tiles, as `RDPRemoteFXDecoder` explains.
    convenience init(
        capabilitySet: RDPGFXCapabilitySet? = nil,
        outputWidth: UInt16? = nil,
        outputHeight: UInt16? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) {
        let usesSmallCache = capabilitySet?.version == RDPGFXCapabilityVersion.version103
            || (capabilitySet?.flags.map {
                $0 & (RDPGFXCapabilityFlags.thinClient | RDPGFXCapabilityFlags.smallCache) != 0
            } ?? false)
        self.init(
            maximumCacheByteCount: usesSmallCache
                ? RDPGFXBitmapCache.smallCacheMaximumByteCount
                : RDPGFXBitmapCache.maximumByteCount,
            maximumCacheSlot: usesSmallCache
                ? RDPGFXCacheSlot.smallCacheMaximumSlot
                : RDPGFXCacheSlot.maximumSlot,
            isCancelled: isCancelled
        )
        if let outputWidth, let outputHeight {
            graphicsOutputRect = RDPFrameRect(left: 0, top: 0, right: outputWidth, bottom: outputHeight)
        }
    }

    init(
        maximumCacheByteCount: Int,
        maximumCacheSlot: UInt16,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) {
        precondition(maximumCacheByteCount > 0)
        precondition(maximumCacheSlot > 0)
        self.maximumCacheByteCount = maximumCacheByteCount
        self.maximumCacheSlot = maximumCacheSlot
        remoteFX = RDPRemoteFXDecoder(isCancelled: isCancelled)
    }

    /// Applies one RDPGFX PDU. Returns the update the decoder must make itself when the PDU
    /// copies pixels only the decoder holds; its frame ID is the caller's to set. The video that a
    /// staged copy takes along goes to its destination by itself.
    @discardableResult
    func process(
        _ message: RDPGFXHeader,
        clearCodec: RDPClearCodecDecoder,
        isStagedCopy: Bool = false
    ) throws -> RDPGraphicsFrameSnapshot? {
        switch message.commandID {
        case RDPGFXCommandID.resetGraphics:
            resetGraphics(try RDPGFXResetGraphicsPDU.parse(from: message))
        case RDPGFXCommandID.createSurface:
            try createSurface(RDPGFXCreateSurfacePDU.parse(from: message))
        case RDPGFXCommandID.deleteSurface:
            try deleteSurface(RDPGFXDeleteSurfacePDU.parse(from: message))
        case RDPGFXCommandID.deleteEncodingContext:
            try deleteEncodingContext(RDPGFXDeleteEncodingContextPDU.parse(from: message))
        case RDPGFXCommandID.mapSurfaceToOutput:
            try mapSurfaceToOutput(RDPGFXMapSurfaceToOutputPDU.parse(from: message))
        case RDPGFXCommandID.mapSurfaceToScaledOutput:
            try mapSurfaceToScaledOutput(RDPGFXMapSurfaceToScaledOutputPDU.parse(from: message))
        case RDPGFXCommandID.mapSurfaceToWindow, RDPGFXCommandID.mapSurfaceToScaledWindow:
            try mapSurfaceToWindow(RDPGFXMapSurfaceToWindowPDU.parse(from: message))
        case RDPGFXCommandID.wireToSurface1:
            return try wireToSurface(RDPGFXWireToSurface1PDU.parse(from: message), clearCodec: clearCodec)
        case RDPGFXCommandID.wireToSurface2:
            try wireToSurface(RDPGFXWireToSurface2PDU.parse(from: message))
        case RDPGFXCommandID.solidFill:
            try solidFill(RDPGFXSolidFillPDU.parse(from: message))
        case RDPGFXCommandID.surfaceToSurface:
            return try surfaceToSurface(RDPGFXSurfaceToSurfacePDU.parse(from: message), isStaged: isStagedCopy)
                .map { decoderCopyFrame($0, codecName: message.typeName) }
        case RDPGFXCommandID.surfaceToCache:
            return try surfaceToCache(RDPGFXSurfaceToCachePDU.parse(from: message))
                .map { decoderCopyFrame($0, codecName: message.typeName) }
        case RDPGFXCommandID.cacheToSurface:
            return try cacheToSurface(RDPGFXCacheToSurfacePDU.parse(from: message))
                .map { decoderCopyFrame($0, codecName: message.typeName) }
        case RDPGFXCommandID.evictCacheEntry:
            try evictCacheEntry(RDPGFXEvictCacheEntryPDU.parse(from: message))
        case RDPGFXCommandID.startFrame, RDPGFXCommandID.endFrame:
            progressiveFrameTiles = [:]
        default:
            break
        }
        return nil
    }

    func makeFrame(frameID: UInt32?) -> RDPGraphicsFrameSnapshot? {
        makeFrames(frameID: frameID).first
    }

    /// Notes that `frame`, a video update, arrived, and gives it its `videoUpdate`. The compositor
    /// does not decode video, so only the decoder holds the pixels it writes. Returns false for
    /// one that nothing can come of.
    func receiveVideo(_ frame: inout RDPGraphicsFrameSnapshot) -> Bool {
        guard let index = surfaces.index(forKey: frame.surfaceID) else {
            return false
        }
        videoUpdateCount += 1
        return surfaces.values[index].receiveVideo(&frame, number: videoUpdateCount)
    }

    /// Snapshots every mapped surface with dirty rectangles. Unmapped surfaces, and surfaces
    /// outside the output space, keep their dirty rectangles for a later frame. On a surface
    /// that also carries video the snapshot holds only what other codecs drew; its region
    /// rectangles say where, and the decoded video stays everywhere else.
    func makeFrames(frameID: UInt32?) -> [RDPGraphicsFrameSnapshot] {
        var frames: [RDPGraphicsFrameSnapshot] = []
        for surfaceID in surfaces.keys.sorted() {
            guard let surface = surfaces[surfaceID],
                  !surface.dirtyRects.isEmpty,
                  let frame = makeFrame(frameID: frameID, surface: surface)
            else {
                continue
            }
            frames.append(frame)
            surfaces[surfaceID]?.dirtyRects.removeAll()
        }
        return frames
    }

    /// The alpha the decoder lacks of the windows' surfaces, outside what `makeFrames` hands
    /// it next: for pixels only the decoder has the colour of, or whose alpha alone changed.
    /// The caller maps them.
    func takeAlphaFrames(frameID: UInt32?) -> [RDPGraphicsFrameSnapshot] {
        surfaces.keys.sorted().compactMap { surfaceID in
            guard let index = surfaces.index(forKey: surfaceID),
                  !surfaces.values[index].staleAlphaRects.isEmpty
            else {
                return nil
            }
            let rects = surfaces.values[index].takeStaleAlphaRects()
            guard !rects.isEmpty else {
                return nil
            }
            let surface = surfaces.values[index]
            return RDPGraphicsFrameSnapshot(
                frameID: frameID,
                surfaceID: surfaceID,
                codecID: RDPGFXCodecID.alpha,
                codecName: RDPGFXCodecID.name(for: RDPGFXCodecID.alpha),
                pixelFormat: surface.pixelFormat,
                destinationRect: RDPFrameRect(surface.wholeRect),
                regionRects: rects.map(RDPFrameRect.init),
                encodedVideoData: Data(),
                contentKind: .alpha,
                decodedBitmapData: surface.data,
                decodedBitmapBytesPerRow: surface.bytesPerRow
            )
        }
    }

    /// A redraw of each surface the decoder holds that was mapped elsewhere since the last call,
    /// however often, as its pixels may not change with the mapping: a new target size for its
    /// window is one. And of each that `redrawForgottenPictures` found. The caller maps them.
    func takeRedrawFrames(frameID: UInt32?) -> [RDPGraphicsFrameSnapshot] {
        defer {
            redrawnSurfaceIDs = []
        }
        return redrawnSurfaceIDs.sorted().filter { surfaces[$0].map { $0.isShown && $0.isDrawn } == true }.map { surfaceID in
            var frame = decoderCopyFrame(
                RDPGraphicsSurfaceCopy(source: .surface(surfaceID), destination: .surface(surfaceID), blocks: []),
                codecName: "surface-redraw"
            )
            frame.frameID = frameID
            return frame
        }
    }

    /// Notes that the app was told these windows are gone.
    func forgetPictures(ofWindows windowIDs: Set<UInt64>) {
        for index in surfaces.values.indices {
            if let windowID = surfaces.values[index].windowMapping?.windowID, windowIDs.contains(windowID) {
                surfaces.values[index].isPictureForgotten = true
            }
        }
    }

    /// Notes that the app got the picture of the window the surface is in, and whether it showed
    /// that or refused it.
    func notePicture(ofSurface surfaceID: UInt16, isShown: Bool) {
        surfaces[surfaceID]?.isPictureForgotten = !isShown
    }

    /// Has `takeRedrawFrames` name the surfaces of these windows whose picture is forgotten; returns
    /// whether there are any.
    func redrawForgottenPictures(ofWindows windowIDs: Set<UInt64>) -> Bool {
        let forgotten = surfaces.filter { _, surface in
            surface.isPictureForgotten && surface.windowMapping.map { windowIDs.contains($0.windowID) } == true
        }
        redrawnSurfaceIDs.formUnion(forgotten.keys)
        return !forgotten.isEmpty
    }

    private func makeFrame(frameID: UInt32?, surface: Surface) -> RDPGraphicsFrameSnapshot? {
        let windowMapping = surface.shownWindowMapping
        // A window's frame is in surface coordinates, the output's where the surface is mapped.
        let wholeRect = RDPFrameRect(surface.wholeRect)
        guard let drawnRect = windowMapping == nil ? surface.outputRect : wholeRect else {
            return nil
        }
        let mappedOutputRect: RDPFrameRect?
        do {
            mappedOutputRect = try surface.outputMapping?.scaledRect()
        } catch {
            return nil
        }

        // Unscaled, like video: the decoder scales the surface it composes.
        var frame = RDPGraphicsFrameSnapshot(
            frameID: frameID,
            surfaceID: surface.surfaceID,
            codecID: RDPGFXCodecID.uncompressed,
            codecName: "surface-bgra",
            pixelFormat: surface.pixelFormat,
            graphicsOutputRect: graphicsOutputRect,
            monitors: monitors,
            monitorLayoutIssues: monitorLayoutIssues,
            surfaceRect: surface.outputRect,
            mappedOutputRect: mappedOutputRect,
            windowMapping: windowMapping,
            destinationRect: drawnRect,
            regionRects: surface.dirtyRects.map {
                RDPFrameRect(
                    left: drawnRect.left + $0.left,
                    top: drawnRect.top + $0.top,
                    right: drawnRect.left + $0.right,
                    bottom: drawnRect.top + $0.bottom
                )
            },
            encodedVideoData: Data(),
            contentKind: .bitmap,
            decodedBitmapData: surface.data,
            decodedBitmapBytesPerRow: surface.bytesPerRow
        )
        frame.wholeSurfaceRect = wholeRect
        return frame
    }

    /// The snapshot of a copy the decoder makes; `surfaceID` is the surface it copies into,
    /// or else out of, and its regions are where it writes a surface.
    private func decoderCopyFrame(_ copy: RDPGraphicsSurfaceCopy, codecName: String) -> RDPGraphicsFrameSnapshot {
        let surfaceID: UInt16 = switch (copy.destination, copy.source) {
        case let (.surface(surfaceID), _), let (_, .surface(surfaceID)):
            surfaceID
        default:
            0
        }
        let destinations = copy.destination == .surface(surfaceID) ? copy.blocks.map(\.destination) : []
        return RDPGraphicsFrameSnapshot(
            frameID: nil,
            surfaceID: surfaceID,
            codecID: RDPGFXCodecID.uncompressed,
            codecName: codecName,
            pixelFormat: RDPGFXPixelFormat.xrgb8888,
            destinationRect: destinations.boundingRect ?? RDPFrameRect(left: 0, top: 0, right: 0, bottom: 0),
            regionRects: destinations,
            encodedVideoData: Data(),
            contentKind: .surfaceCopy,
            surfaceCopy: copy
        )
    }

    var surfaceIDs: [UInt16] {
        surfaces.keys.sorted()
    }

    func isOnDecoder(surfaceID: UInt16) -> Bool {
        surfaces[surfaceID]?.isOnDecoder == true
    }

    /// The last update of the stream the decoder has for a surface, or gets with the current frame.
    func decoderUpdate(surfaceID: UInt16) -> Int? {
        surfaces[surfaceID]?.decoderUpdate
    }

    /// Whether the decoder gets `frame`, a video update, now. If it only lacks the surface, the
    /// update is held for when it gets that.
    func decoderTakesVideo(_ frame: RDPGraphicsFrameSnapshot) -> Bool {
        guard let index = surfaces.index(forKey: frame.surfaceID), frame.videoUpdate?.isDecodable == true else {
            return false
        }
        guard !surfaces.values[index].isOnDecoder else {
            return true
        }
        let otherByteCount = surfaces.values.reduce(0) { $0 + $1.heldVideoByteCount } - surfaces.values[index].heldVideoByteCount
        surfaces.values[index].holdVideo(frame, byteLimit: Self.maximumHeldVideoByteCount - otherByteCount)
        return false
    }

    /// Whether only the decoder can hold some of a surface's pixels in `rect`, beside those in
    /// `regions`. gnome-remote-desktop copies each region of a frame's video, up to hundreds.
    func hasVideo(in rect: RDPGFXRect16, of surfaceID: UInt16, beside regions: [RDPGFXRect16]) -> Bool {
        guard let index = surfaces.index(forKey: surfaceID), !regions.contains(where: { $0.contains(rect) }) else {
            return false
        }
        let video = surfaces.values[index].decodedRects.clipped(to: rect)
        // A frame can hold thousands of copies, each over as many regions; past this they are
        // taken to be all the video.
        return video.count * regions.count <= 1 << 14
            && video.subtracting(regions, limit: Surface.maximumDirtyRectCount)?.isEmpty != true
    }

    /// Whether the decoder can decode another surface's video on this one: not when the server
    /// sends video for it too, as that goes on from its own.
    func canStageVideo(on surfaceID: UInt16) -> Bool {
        surfaces[surfaceID].map { $0.lastVideoUpdate == nil } == true
    }

    /// Notes that the decoder gets another surface's video on this one, up to an update.
    func noteStagedVideo(on surfaceID: UInt16, upTo update: Int) {
        surfaces[surfaceID]?.decoderUpdate = update
    }

    /// Has the decoder hold a surface whose video in `rect` the server copies, if it can decode
    /// any there.
    func giveDecoderVideo(of surfaceID: UInt16, in rect: RDPGFXRect16) {
        guard let index = surfaces.index(forKey: surfaceID),
              surfaces.values[index].decoderUpdate != nil,
              surfaces.values[index].decodedRects.contains(where: { $0.intersects(rect) })
        else {
            return
        }
        surfaces.values[index].isOnDecoder = true
    }

    /// Returns and forgets the video held for a surface the decoder holds now, for it to decode
    /// before anything else there.
    func takeHeldVideo(surfaceID: UInt16) -> [RDPGraphicsFrameSnapshot] {
        guard let index = surfaces.index(forKey: surfaceID),
              surfaces.values[index].isOnDecoder,
              !surfaces.values[index].heldVideo.isEmpty
        else {
            return []
        }
        defer {
            surfaces.values[index].dropHeldVideo()
        }
        return surfaces.values[index].heldVideo
    }

    func isShown(surfaceID: UInt16) -> Bool {
        surfaces[surfaceID]?.isShown == true
    }

    /// Notes that a surface that does not show is without its video, as the decoder failed there.
    func noteLostVideo(surfaceID: UInt16) {
        surfaces[surfaceID]?.loseVideo()
    }

    /// The surfaces that show without video they got earlier, each named once: while they showed
    /// nowhere, it was too much to hold, or the decoder failed or lacked what it goes on from.
    func takeSurfacesLackingVideo() -> [UInt16] {
        surfaces.keys.sorted().filter { surfaceID in
            guard let index = surfaces.index(forKey: surfaceID) else {
                return false
            }
            return surfaces.values[index].takeLacksVideo()
        }
    }

    /// Cache slots the decoder stored into, which it drops when the cache is.
    var decoderCacheSlots: [UInt16] {
        cacheSlots.filter { $0.value.state.decoderLacks != nil }.keys.sorted()
    }

    /// Returns and forgets the decoder's cache slots the server evicted or refilled
    /// without it since the last call.
    func takeEvictedDecoderCacheSlots() -> [UInt16] {
        defer {
            evictedDecoderCacheSlots = []
        }
        return evictedDecoderCacheSlots
    }

    func wholeSurfaceRect(surfaceID: UInt16) -> RDPFrameRect? {
        surfaces[surfaceID].map { RDPFrameRect($0.wholeRect) }
    }

    /// Where the surface is in the output; nil too for a scaled mapping that shows nothing.
    func surfaceRect(surfaceID: UInt16) -> RDPFrameRect? {
        surfaces[surfaceID].flatMap { $0.isShown ? $0.outputRect : nil }
    }

    func mappedOutputRect(surfaceID: UInt16) -> RDPFrameRect? {
        guard let mapping = surfaces[surfaceID]?.outputMapping else {
            return nil
        }
        return try? mapping.scaledRect()
    }

    func windowMapping(surfaceID: UInt16) -> RDPGraphicsWindowMapping? {
        surfaces[surfaceID]?.shownWindowMapping
    }

    func outputRect() -> RDPFrameRect? {
        graphicsOutputRect
    }

    /// Mutates a surface in place; copying it out and back would duplicate its pixels on every write.
    private func modifySurface<Result>(
        _ surfaceID: UInt16,
        _ body: (inout Surface) throws -> Result
    ) throws -> Result {
        guard let index = surfaces.index(forKey: surfaceID) else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        return try body(&surfaces.values[index])
    }

    private func resetGraphics(_ pdu: RDPGFXResetGraphicsPDU) {
        graphicsOutputRect = RDPFrameRect(
            left: 0,
            top: 0,
            right: UInt16(pdu.width),
            bottom: UInt16(pdu.height)
        )
        let layout = pdu.outputLayout
        monitors = layout.monitors
        monitorLayoutIssues = layout.issues
    }

    private func createSurface(_ pdu: RDPGFXCreateSurfacePDU) throws {
        let byteCount = Int(pdu.width) * Int(pdu.height) * 4
        let allocatedByteCount = surfaces.values.reduce(0) { $0 + $1.data.count }
        // Surface sizes come from the server; bound the memory a server can make us allocate.
        guard surfaces[pdu.surfaceID] == nil,
              allocatedByteCount + byteCount <= Self.maximumSurfaceByteCount
        else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        surfaces[pdu.surfaceID] = Surface(
            surfaceID: pdu.surfaceID,
            width: Int(pdu.width),
            height: Int(pdu.height),
            pixelFormat: pdu.pixelFormat,
            data: Data(count: byteCount)
        )
    }

    private func deleteSurface(_ pdu: RDPGFXDeleteSurfacePDU) throws {
        guard surfaces.removeValue(forKey: pdu.surfaceID) != nil else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        redrawnSurfaceIDs.remove(pdu.surfaceID)
        remoteFX.removeProgressiveState(surfaceID: pdu.surfaceID)
        progressiveFrameTiles[pdu.surfaceID] = nil
    }

    // Deleting an unknown context is ignored, as FreeRDP does.
    private func deleteEncodingContext(_ pdu: RDPGFXDeleteEncodingContextPDU) {
        remoteFX.removeProgressiveState(
            surfaceID: pdu.surfaceID,
            codecContextID: pdu.codecContextID
        )
    }

    private func mapSurfaceToOutput(_ pdu: RDPGFXMapSurfaceToOutputPDU) throws {
        try map(pdu.surfaceID, to: OutputMapping(x: pdu.outputOriginX, y: pdu.outputOriginY))
    }

    private func mapSurfaceToScaledOutput(_ pdu: RDPGFXMapSurfaceToScaledOutputPDU) throws {
        // The decoder allocates the scaled target for every frame; bound it like a surface.
        guard pdu.targetWidth <= RDPGFXResetGraphicsPDU.maximumDimension,
              pdu.targetHeight <= RDPGFXResetGraphicsPDU.maximumDimension,
              Int(pdu.targetWidth) * Int(pdu.targetHeight) * 4 <= Self.maximumSurfaceByteCount
        else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        try map(pdu.surfaceID, to: OutputMapping(
            x: pdu.outputOriginX,
            y: pdu.outputOriginY,
            targetWidth: pdu.targetWidth,
            targetHeight: pdu.targetHeight
        ))
    }

    private func map(_ surfaceID: UInt16, to mapping: OutputMapping) throws {
        try modifySurface(surfaceID) { surface in
            guard surface.outputMapping != mapping else {
                return
            }
            if surface.isOnDecoder {
                redrawnSurfaceIDs.insert(surfaceID)
            }
            surface.unmapWindow()
            surface.outputMapping = mapping
            surface.isOnDecoder = true
        }
    }

    /// Maps a surface to a window in place of where it showed before, and of the surface that
    /// window showed: a server that resizes a window maps a new surface to it, then deletes the
    /// old one (rdprail.c in microsoft/weston-mirror). A window of no size shows nothing, as a
    /// scaled output of none does.
    private func mapSurfaceToWindow(_ pdu: RDPGFXMapSurfaceToWindowPDU) throws {
        guard let index = surfaces.index(forKey: pdu.surfaceID) else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        let width = surfaces.values[index].width
        let height = surfaces.values[index].height
        // No surface is scaled to more than a desktop can be; its own size is always fine.
        let maximumDimension = Int(RDPGFXResetGraphicsPDU.maximumDimension)
        guard pdu.mappedWidth <= width,
              pdu.mappedHeight <= height,
              pdu.targetSize.map({ $0.width <= max(maximumDimension, width) && $0.height <= max(maximumDimension, height) }) ?? true
        else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        let mapping = RDPGraphicsWindowMapping(
            windowID: pdu.windowID,
            width: UInt16(pdu.mappedWidth),
            height: UInt16(pdu.mappedHeight),
            surfaceWidth: UInt16(width),
            surfaceHeight: UInt16(height),
            targetWidth: pdu.targetSize.map { UInt16($0.width) },
            targetHeight: pdu.targetSize.map { UInt16($0.height) }
        )
        // A client holds a picture for each window, and a target size can make a tiny surface's
        // as large as a desktop's: together they are bounded like the surfaces.
        let otherPictureByteCount = surfaces.values.reduce(0) { byteCount, surface in
            guard let other = surface.windowMapping, surface.surfaceID != pdu.surfaceID, other.windowID != pdu.windowID else {
                return byteCount
            }
            return byteCount + other.pictureByteCount
        }
        guard otherPictureByteCount + mapping.pictureByteCount <= Self.maximumSurfaceByteCount else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }

        for (surfaceID, surface) in surfaces where surfaceID != pdu.surfaceID && surface.windowMapping?.windowID == pdu.windowID {
            surfaces[surfaceID]?.unmapWindow()
        }
        guard mapping.width > 0, mapping.height > 0, mapping.pictureWidth > 0, mapping.pictureHeight > 0 else {
            surfaces.values[index].outputMapping = nil
            surfaces.values[index].unmapWindow()
            return
        }
        try modifySurface(pdu.surfaceID) { surface in
            guard surface.windowMapping != mapping else {
                return
            }
            if surface.isOnDecoder {
                redrawnSurfaceIDs.insert(pdu.surfaceID)
            }
            surface.map(to: mapping)
            surface.isOnDecoder = true
        }
    }

    private func wireToSurface(
        _ pdu: RDPGFXWireToSurface1PDU,
        clearCodec: RDPClearCodecDecoder
    ) throws -> RDPGraphicsFrameSnapshot? {
        let rect = pdu.destinationRect
        let x = Int(rect.left)
        let y = Int(rect.top)
        let width = Int(rect.width)
        let height = Int(rect.height)
        // CAVIDEO tiles are clipped to the surface; every other codec fills destRect exactly, so
        // destRect is validated before decoding sizes any buffer from it.
        guard let containsRect = surfaces[pdu.surfaceID]?.contains(x: x, y: y, width: width, height: height),
              rect.right >= rect.left,
              rect.bottom >= rect.top,
              containsRect || pdu.codecID == RDPGFXCodecID.cavideo
        else {
            if pdu.codecID == RDPGFXCodecID.clearCodec {
                clearCodec.skip(pdu.bitmapData)
            }
            throw RDPDecodeError.invalidRDPGFXPDU
        }

        switch pdu.codecID {
        case RDPGFXCodecID.uncompressed:
            guard pdu.bitmapData.count == width * height * 4 else {
                throw RDPDecodeError.invalidRDPGFXPDU
            }
            var pixels = pdu.bitmapData
            pixels.withUnsafeMutableBytes { buffer in
                for alphaOffset in stride(from: 3, to: buffer.count, by: 4) {
                    buffer[alphaOffset] = 0xFF
                }
            }
            try modifySurface(pdu.surfaceID) {
                try $0.write(pixels, bytesPerRow: width * 4, width: width, height: height, x: x, y: y)
            }
        case RDPGFXCodecID.planar:
            let pixels = try RDP6BitmapDecoder.decode(pdu.bitmapData, width: width, height: height)
            try modifySurface(pdu.surfaceID) {
                try $0.write(pixels, bytesPerRow: width * 4, width: width, height: height, x: x, y: y)
            }
        case RDPGFXCodecID.clearCodec:
            return try drawClearCodec(pdu, clearCodec: clearCodec)
                .map { decoderCopyFrame($0, codecName: RDPGFXCodecID.name(for: pdu.codecID)) }
        case RDPGFXCodecID.alpha:
            let alphaStream = try RDPGFXAlphaBitmapStream.parse(from: pdu.bitmapData, pixelCount: width * height)
            try modifySurface(pdu.surfaceID) { surface in
                // Opaque alpha for an opaque surface changes nothing: WSLg sends it with every
                // update of a window.
                guard surface.takesAlpha, surface.hasAlpha || !alphaStream.isOpaque else {
                    return
                }
                surface.startAlpha()
                try surface.setAlpha(alphaStream.alphaValues, x: x, y: y, width: width, height: height)
                surface.markAlphaStale(rect)
            }
            return nil
        case RDPGFXCodecID.cavideo:
            try writeRemoteFXTiles(pdu)
            return nil
        default:
            // AVC420 and AVC444 bitmaps are decoded from the PDU by the caller.
            return nil
        }
        surfaces[pdu.surfaceID]?.markDirty(rect)
        return nil
    }

    /// ClearCodec layers draw over the destination's pixels, which stay wherever no layer
    /// covers them, and a glyph keeps them too. Where only the decoder holds those pixels
    /// this surface's are stale: only what the layers drew is marked, and a glyph holding
    /// such pixels is the decoder's to store and draw, as a cache entry would be.
    private func drawClearCodec(_ pdu: RDPGFXWireToSurface1PDU, clearCodec: RDPClearCodecDecoder) throws -> RDPGraphicsSurfaceCopy? {
        let destination = try surfaces[pdu.surfaceID]?.pixels(in: pdu.destinationRect)
        let bitmap = try clearCodec.decode(
            pdu.bitmapData,
            width: Int(pdu.destinationRect.width),
            height: Int(pdu.destinationRect.height),
            destination: destination
        )
        let x = Int(pdu.destinationRect.left)
        let y = Int(pdu.destinationRect.top)
        let glyphRect = RDPFrameRect(left: 0, top: 0, right: UInt16(bitmap.width), bottom: UInt16(bitmap.height))
        let written = RDPGFXRect16(left: UInt16(x), top: UInt16(y), right: UInt16(x + bitmap.width), bottom: UInt16(y + bitmap.height))
        try modifySurface(pdu.surfaceID) { surface in
            try surface.write(bitmap.bgraData, bytesPerRow: bitmap.bytesPerRow, width: bitmap.width, height: bitmap.height, x: x, y: y)
            if case let .hit(index)? = bitmap.glyph {
                let state = glyphs[index] ?? RDPGFXCopiedState()
                let changed = state.changedRects(width: bitmap.width, height: bitmap.height, limit: Surface.maximumDirtyRectCount)
                surface.markCopied(into: written, state.offsetBy(dx: x, dy: y), changed: changed.offsetBy(dx: x, dy: y))
            } else {
                bitmap.coveredRects.offsetBy(dx: x, dy: y).forEach { surface.markDirty($0) }
            }
        }
        switch bitmap.glyph {
        case let .hit(index)?:
            guard glyphs[index]?.decoderLacks != nil else {
                return nil
            }
            return RDPGraphicsSurfaceCopy(
                source: .clearCodecGlyph(index),
                destination: .surface(pdu.surfaceID),
                blocks: [.init(source: glyphRect, destination: RDPFrameRect(written))]
            )
        case let .stored(index)?:
            let glyph = try modifySurface(pdu.surfaceID) { $0.copiedState(of: written) }
            glyphs[index] = glyph
            guard glyph.decoderLacks != nil else {
                return nil
            }
            return RDPGraphicsSurfaceCopy(
                source: .surface(pdu.surfaceID),
                destination: .clearCodecGlyph(index),
                blocks: [.init(source: RDPFrameRect(written), destination: glyphRect)]
            )
        case nil:
            return nil
        }
    }

    private func writeRemoteFXTiles(_ pdu: RDPGFXWireToSurface1PDU) throws {
        let originX = Int(pdu.destinationRect.left)
        let originY = Int(pdu.destinationRect.top)
        try modifySurface(pdu.surfaceID) { surface in
            // Tiles are drawn only in the region rects, which are in destRect coordinates
            // (MS-RDPRFX 2.2.2.3.3), clipped to destRect and the surface.
            let clipWidth = min(Int(pdu.destinationRect.width), surface.width - originX)
            let clipHeight = min(Int(pdu.destinationRect.height), surface.height - originY)
            let frame = try remoteFX.decode(pdu.bitmapData, clipSize: (width: clipWidth, height: clipHeight))
            // A tile fills its 64x64 cell, so a later tile at a position hides an earlier one.
            var tiles: [Int: RDPRemoteFXDecodedTile] = [:]
            for tile in frame.tiles {
                tiles[(tile.y / 64) << 16 | tile.x / 64] = tile
            }
            let regions = frame.regionRects.compactMap { region in
                let right = min(Int(region.right), clipWidth)
                let bottom = min(Int(region.bottom), clipHeight)
                return right > Int(region.left) && bottom > Int(region.top)
                    ? RDPFrameRect(left: region.left, top: region.top, right: UInt16(right), bottom: UInt16(bottom))
                    : nil
            }
            // A region lists up to 65,535 rectangles, each as large as the surface.
            try surface.checkPixelsWritten(regions.reduce(0) { $0 + Int($1.width) * Int($1.height) })
            for region in regions {
                for yIndex in Int(region.top) / 64 ... (Int(region.bottom) - 1) / 64 {
                    for xIndex in Int(region.left) / 64 ... (Int(region.right) - 1) / 64 {
                        guard let tile = tiles[yIndex << 16 | xIndex] else {
                            continue
                        }
                        let left = max(tile.x, Int(region.left))
                        let top = max(tile.y, Int(region.top))
                        let width = min(tile.x + 64, Int(region.right)) - left
                        let height = min(tile.y + 64, Int(region.bottom)) - top
                        let x = originX + left
                        let y = originY + top
                        try surface.write(
                            tile.bgraData,
                            bytesPerRow: tile.bytesPerRow,
                            sourceX: left - tile.x,
                            sourceY: top - tile.y,
                            width: width,
                            height: height,
                            x: x,
                            y: y
                        )
                        surface.markDirty(RDPGFXRect16(
                            left: UInt16(x),
                            top: UInt16(y),
                            right: UInt16(x + width),
                            bottom: UInt16(y + height)
                        ))
                    }
                }
            }
        }
    }

    private func wireToSurface(_ pdu: RDPGFXWireToSurface2PDU) throws {
        guard pdu.codecID == RDPGFXCodecID.caProgressive,
              surfaces[pdu.surfaceID] != nil
        else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }

        let frame = try remoteFX.decodeProgressive(
            pdu.bitmapData,
            surfaceID: pdu.surfaceID,
            codecContextID: pdu.codecContextID,
            surfaceSize: surfaces[pdu.surfaceID].map { (width: $0.width, height: $0.height) }
        )
        var tiles = progressiveFrameTiles[pdu.surfaceID, default: [:]]
        for tile in frame.tiles {
            tiles[(tile.y / 64) << 16 | tile.x / 64] = tile
        }
        progressiveFrameTiles[pdu.surfaceID] = tiles
        try modifySurface(pdu.surfaceID) { surface in
            // Tiles may carry pixels outside the region; only the region rects are updated
            // (MS-RDPEGFX 2.2.4.2.1.5). Progressive tiles are in surface coordinates.
            try surface.checkPixelsWritten(frame.regionRects.reduce(0) { $0 + Int($1.width) * Int($1.height) })
            for region in frame.regionRects {
                // What the tiles drew of the region, and whether that is all of it.
                var drawn: [RDPGFXRect16] = []
                var isDrawn = true
                let regionRight = min(Int(region.right), surface.width)
                let regionBottom = min(Int(region.bottom), surface.height)
                guard regionRight > Int(region.left), regionBottom > Int(region.top) else {
                    continue
                }
                for yIndex in Int(region.top) / 64 ... (regionBottom - 1) / 64 {
                    for xIndex in Int(region.left) / 64 ... (regionRight - 1) / 64 {
                        guard let tile = tiles[yIndex << 16 | xIndex] else {
                            isDrawn = false
                            continue
                        }
                        let left = max(tile.x, Int(region.left))
                        let top = max(tile.y, Int(region.top))
                        let right = min(tile.x + 64, regionRight)
                        let bottom = min(tile.y + 64, regionBottom)
                        try surface.write(
                            tile.bgraData,
                            bytesPerRow: tile.bytesPerRow,
                            sourceX: left - tile.x,
                            sourceY: top - tile.y,
                            width: right - left,
                            height: bottom - top,
                            x: left,
                            y: top
                        )
                        drawn.append(RDPGFXRect16(
                            left: UInt16(left),
                            top: UInt16(top),
                            right: UInt16(right),
                            bottom: UInt16(bottom)
                        ))
                    }
                }
                // Beside the tiles, the pixels here can be older than the decoder's.
                if isDrawn {
                    surface.markDirty(RDPGFXRect16(
                        left: region.left,
                        top: region.top,
                        right: region.right,
                        bottom: region.bottom
                    ))
                } else {
                    drawn.forEach { surface.markDirty($0) }
                }
            }
        }
    }

    private func solidFill(_ pdu: RDPGFXSolidFillPDU) throws {
        try modifySurface(pdu.surfaceID) { surface in
            try surface.checkPixelsWritten(pdu.fillRects.reduce(0) { $0 + Int($1.width) * Int($1.height) })
            if surface.takesAlpha, pdu.fillPixel.alpha != 0xFF {
                surface.startAlpha()
            }
            for rect in pdu.fillRects {
                surface.fill(rect, color: pdu.fillPixel)
                surface.markDirty(rect)
                surface.markAlphaStale(rect)
            }
        }
    }

    private func surfaceToSurface(_ pdu: RDPGFXSurfaceToSurfacePDU, isStaged: Bool) throws -> RDPGraphicsSurfaceCopy? {
        guard surfaces[pdu.destinationSurfaceID] != nil,
              let source = surfaces[pdu.sourceSurfaceID]
        else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        // `pixels` is a snapshot of the source, so copies within one surface may overlap.
        let pixels = try source.pixels(in: pdu.sourceRect)
        let state = source.copiedState(of: pdu.sourceRect, isStaged: isStaged)
        let rects = try copy(
            pixels,
            width: Int(pdu.sourceRect.width),
            height: Int(pdu.sourceRect.height),
            hasAlpha: source.hasAlpha,
            to: pdu.destinationPoints,
            surfaceID: pdu.destinationSurfaceID,
            state: state
        )
        guard state.decoderLacks != nil else {
            return nil
        }
        return RDPGraphicsSurfaceCopy(
            source: .surface(pdu.sourceSurfaceID),
            destination: .surface(pdu.destinationSurfaceID),
            blocks: rects.map { .init(source: RDPFrameRect(pdu.sourceRect), destination: RDPFrameRect($0)) }
        )
    }

    private func surfaceToCache(_ pdu: RDPGFXSurfaceToCachePDU) throws -> RDPGraphicsSurfaceCopy? {
        guard pdu.cacheSlot <= maximumCacheSlot else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        do {
            return try fillCacheSlot(pdu)
        } catch {
            // The server takes the slot to hold the new pixels either way, so a rejected
            // copy empties it rather than leave the old ones for a later CacheToSurface.
            if let entry = cacheSlots.removeValue(forKey: pdu.cacheSlot) {
                cachedByteCount -= entry.data.count
                if entry.state.decoderLacks != nil {
                    evictedDecoderCacheSlots.append(pdu.cacheSlot)
                }
            }
            throw error
        }
    }

    private func fillCacheSlot(_ pdu: RDPGFXSurfaceToCachePDU) throws -> RDPGraphicsSurfaceCopy? {
        guard let source = surfaces[pdu.surfaceID] else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        let pixels = try source.pixels(in: pdu.sourceRect)
        let replaced = cacheSlots[pdu.cacheSlot]
        let replacedByteCount = replaced?.data.count ?? 0
        guard pixels.count <= maximumCacheByteCount,
              cachedByteCount - replacedByteCount <= maximumCacheByteCount - pixels.count
        else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        let state = source.copiedState(of: pdu.sourceRect)
        if replaced?.state.decoderLacks != nil, state.decoderLacks == nil {
            evictedDecoderCacheSlots.append(pdu.cacheSlot)
        }
        let entry = CacheEntry(
            width: Int(pdu.sourceRect.width),
            height: Int(pdu.sourceRect.height),
            data: pixels,
            hasAlpha: source.hasAlpha,
            state: state
        )
        cacheSlots[pdu.cacheSlot] = entry
        cachedByteCount += pixels.count - replacedByteCount
        guard state.decoderLacks != nil else {
            return nil
        }
        return RDPGraphicsSurfaceCopy(
            source: .surface(pdu.surfaceID),
            destination: .cacheSlot(pdu.cacheSlot),
            blocks: [.init(source: RDPFrameRect(pdu.sourceRect), destination: entry.rect)]
        )
    }

    private func cacheToSurface(_ pdu: RDPGFXCacheToSurfacePDU) throws -> RDPGraphicsSurfaceCopy? {
        guard pdu.cacheSlot <= maximumCacheSlot,
              let entry = cacheSlots[pdu.cacheSlot]
        else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        let rects = try copy(
            entry.data,
            width: entry.width,
            height: entry.height,
            hasAlpha: entry.hasAlpha,
            to: pdu.destinationPoints,
            surfaceID: pdu.surfaceID,
            state: entry.state
        )
        guard entry.state.decoderLacks != nil else {
            return nil
        }
        return RDPGraphicsSurfaceCopy(
            source: .cacheSlot(pdu.cacheSlot),
            destination: .surface(pdu.surfaceID),
            blocks: rects.map { .init(source: entry.rect, destination: RDPFrameRect($0)) }
        )
    }

    private func evictCacheEntry(_ pdu: RDPGFXEvictCacheEntryPDU) throws {
        guard pdu.cacheSlot <= maximumCacheSlot,
              let entry = cacheSlots.removeValue(forKey: pdu.cacheSlot)
        else {
            throw RDPDecodeError.invalidRDPGFXPDU
        }
        cachedByteCount -= entry.data.count
        if entry.state.decoderLacks != nil {
            evictedDecoderCacheSlots.append(pdu.cacheSlot)
        }
    }

    /// Copies a packed `width` x `height` BGRA bitmap to each destination point of a surface
    /// and returns the rectangles written. `state` is in bitmap coordinates. A point outside the
    /// surface rejects the whole copy before anything is written, as the decoder never gets it.
    /// A copy brings its alpha to a surface that takes alpha, `hasAlpha` false for an opaque
    /// bitmap.
    private func copy(
        _ pixels: Data,
        width: Int,
        height: Int,
        hasAlpha: Bool,
        to points: [RDPGFXPoint16],
        surfaceID: UInt16,
        state: RDPGFXCopiedState
    ) throws -> [RDPGFXRect16] {
        try modifySurface(surfaceID) { surface in
            try surface.checkPixelsWritten(points.count * width * height)
            let rects = try points.map { point in
                let x = Int(point.x)
                let y = Int(point.y)
                guard surface.contains(x: x, y: y, width: width, height: height) else {
                    throw RDPDecodeError.invalidRDPGFXPDU
                }
                return RDPGFXRect16(left: UInt16(x), top: UInt16(y), right: UInt16(x + width), bottom: UInt16(y + height))
            }
            if hasAlpha, surface.takesAlpha, !rects.isEmpty {
                surface.startAlpha()
            }
            let alpha: RDPPixelCopyAlpha = surface.hasAlpha && !hasAlpha ? .opaque : .copied
            // Once for up to 65,535 points, as cutting a thousand areas out takes a while.
            let changed = state.changedRects(width: width, height: height, limit: Surface.maximumDirtyRectCount)
            for rect in rects {
                let x = Int(rect.left)
                let y = Int(rect.top)
                try surface.write(pixels, bytesPerRow: width * 4, width: width, height: height, x: x, y: y, alpha: alpha)
                surface.markCopied(into: rect, state.offsetBy(dx: x, dy: y), changed: changed.offsetBy(dx: x, dy: y))
            }
            return rects
        }
    }
}

/// What a copy carries out of its source.
private struct RDPGFXCopiedState {
    /// The parts only the decoder holds.
    var decoded: [RDPGFXRect16] = []
    /// Whether that list is exact, not from a collapsed one.
    var decodedIsExact = true
    /// When the decoder makes the copy too, the parts its copy lacks. Otherwise it lacks all.
    var decoderLacks: [RDPGFXRect16]?
    /// The parts that are video neither side has.
    var missing: [RDPGFXRect16] = []

    func offsetBy(dx: Int, dy: Int) -> RDPGFXCopiedState {
        RDPGFXCopiedState(
            decoded: decoded.offsetBy(dx: dx, dy: dy),
            decodedIsExact: decodedIsExact,
            decoderLacks: decoderLacks?.offsetBy(dx: dx, dy: dy),
            missing: missing.offsetBy(dx: dx, dy: dy)
        )
    }

    /// The parts of a copy of `width` x `height` pixels that the decoder lacks where it goes.
    func changedRects(width: Int, height: Int, limit: Int) -> [RDPGFXRect16] {
        decoderLacks ?? [RDPGFXRect16(left: 0, top: 0, right: UInt16(width), bottom: UInt16(height))]
            .subtracting(decoded)
            .collapsed(beyond: limit, excluding: decodedIsExact ? decoded : [])
    }
}

extension RDPGFXRect16 {
    init(_ rect: RDPFrameRect) {
        self.init(left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom)
    }

    func contains(_ rect: RDPGFXRect16) -> Bool {
        left <= rect.left && top <= rect.top && right >= rect.right && bottom >= rect.bottom
    }

    func intersects(_ rect: RDPGFXRect16) -> Bool {
        left < rect.right && rect.left < right && top < rect.bottom && rect.top < bottom
    }
}

extension [RDPGFXRect16] {
    /// These rectangles less `rect`; each one it cuts leaves up to four pieces. Built in one
    /// array, as the lists cut here run to a thousand rectangles and most are not cut.
    func subtracting(_ rect: RDPGFXRect16) -> [RDPGFXRect16] {
        var pieces: [RDPGFXRect16] = []
        pieces.reserveCapacity(count + 3)
        for piece in self {
            guard piece.intersects(rect) else {
                pieces.append(piece)
                continue
            }
            let top = Swift.max(piece.top, rect.top)
            let bottom = Swift.min(piece.bottom, rect.bottom)
            for cut in [
                RDPGFXRect16(left: piece.left, top: piece.top, right: piece.right, bottom: top),
                RDPGFXRect16(left: piece.left, top: bottom, right: piece.right, bottom: piece.bottom),
                RDPGFXRect16(left: piece.left, top: top, right: Swift.min(rect.left, piece.right), bottom: bottom),
                RDPGFXRect16(left: Swift.max(rect.right, piece.left), top: top, right: piece.right, bottom: bottom),
            ] where cut.right > cut.left && cut.bottom > cut.top {
                pieces.append(cut)
            }
        }
        return pieces
    }

    func subtracting(_ rects: [RDPGFXRect16]) -> [RDPGFXRect16] {
        rects.reduce(self) { $0.subtracting($1) }
    }

    /// These rectangles less `rects`, or nil once the pieces number more than `limit`.
    func subtracting(_ rects: [RDPGFXRect16], limit: Int) -> [RDPGFXRect16]? {
        var pieces = self
        for rect in rects {
            pieces = pieces.subtracting(rect)
            guard pieces.count <= limit else {
                return nil
            }
        }
        return pieces
    }

    /// The parts of these rectangles inside `rect`.
    func clipped(to rect: RDPGFXRect16) -> [RDPGFXRect16] {
        compactMap { piece in
            let clipped = RDPGFXRect16(
                left: Swift.max(piece.left, rect.left),
                top: Swift.max(piece.top, rect.top),
                right: Swift.min(piece.right, rect.right),
                bottom: Swift.min(piece.bottom, rect.bottom)
            )
            return clipped.right > clipped.left && clipped.bottom > clipped.top ? clipped : nil
        }
    }

    /// These rectangles moved by (`dx`, `dy`), which must keep them in 16-bit coordinates.
    func offsetBy(dx: Int, dy: Int) -> [RDPGFXRect16] {
        map {
            RDPGFXRect16(
                left: UInt16(Int($0.left) + dx),
                top: UInt16(Int($0.top) + dy),
                right: UInt16(Int($0.right) + dx),
                bottom: UInt16(Int($0.bottom) + dy)
            )
        }
    }

    /// These rectangles, or past `limit` of them their bounding box.
    func collapsed(beyond limit: Int) -> [RDPGFXRect16] {
        guard count > limit, let first else {
            return self
        }
        return [dropFirst().reduce(first) { bounds, rect in
            RDPGFXRect16(
                left: Swift.min(bounds.left, rect.left),
                top: Swift.min(bounds.top, rect.top),
                right: Swift.max(bounds.right, rect.right),
                bottom: Swift.max(bounds.bottom, rect.bottom)
            )
        }]
    }

    /// These rectangles, or past `limit` of them their bounding box less each of `excluded`
    /// whose cut leaves no more than half of `limit` pieces; the others stay in the box. A cut
    /// drops what these rectangles share with `excluded`, which for a dirty list is exact
    /// `decodedRects`: only stale pixels. Half, so that more rectangles must come before the
    /// next collapse, each of which costs a cut per excluded rectangle.
    func collapsed(beyond limit: Int, excluding excluded: [RDPGFXRect16]) -> [RDPGFXRect16] {
        guard count > limit else {
            return self
        }
        return excluded.reduce(collapsed(beyond: limit)) { pieces, rect in
            let cut = pieces.subtracting(rect)
            return cut.count <= limit / 2 ? cut : pieces
        }
    }
}

/// What copying BGRA pixels does to the alpha channel.
enum RDPPixelCopyAlpha {
    /// The source's alpha goes along.
    case copied
    /// The destination keeps its own.
    case kept
    /// The destination becomes opaque.
    case opaque

    /// Copies a `width` x `height` block, both inside their buffers. vImage takes about as long as
    /// `memcpy` to set the alpha of a desktop, a loop here nine times as long.
    func copy(
        from source: UnsafeRawPointer,
        bytesPerRow sourceBytesPerRow: Int,
        to destination: UnsafeMutableRawPointer,
        bytesPerRow destinationBytesPerRow: Int,
        width: Int,
        height: Int
    ) {
        guard width > 0, height > 0 else {
            return
        }
        guard self != .copied else {
            for row in 0 ..< height {
                memcpy(destination + row * destinationBytesPerRow, source + row * sourceBytesPerRow, width * 4)
            }
            return
        }
        var sourceBuffer = vImage_Buffer(
            data: UnsafeMutableRawPointer(mutating: source),
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: sourceBytesPerRow
        )
        var destinationBuffer = vImage_Buffer(
            data: destination,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: destinationBytesPerRow
        )
        // The mask names the first channel in its highest bit of four; alpha is the last.
        let flags = vImage_Flags(kvImageDoNotTile)
        let error = if self == .opaque {
            vImageOverwriteChannelsWithScalar_ARGB8888(0xFF, &sourceBuffer, &destinationBuffer, 0b0001, flags)
        } else {
            withUnsafePointer(to: destinationBuffer) {
                vImageSelectChannels_ARGB8888(&sourceBuffer, $0, &destinationBuffer, 0b1110, flags)
            }
        }
        assert(error == kvImageNoError)
    }
}

/// Copies a `width` x `height` block of 4-byte pixels between row-major buffers.
private func copyPixels(
    from source: Data,
    sourceBytesPerRow: Int,
    sourceX: Int,
    sourceY: Int,
    to destination: inout Data,
    destinationBytesPerRow: Int,
    destinationX: Int,
    destinationY: Int,
    width: Int,
    height: Int,
    alpha: RDPPixelCopyAlpha = .copied
) {
    source.withUnsafeBytes { sourceBuffer in
        destination.withUnsafeMutableBytes { destinationBuffer in
            guard let sourceBase = sourceBuffer.baseAddress,
                  let destinationBase = destinationBuffer.baseAddress
            else {
                return
            }
            alpha.copy(
                from: sourceBase + sourceY * sourceBytesPerRow + sourceX * 4,
                bytesPerRow: sourceBytesPerRow,
                to: destinationBase + destinationY * destinationBytesPerRow + destinationX * 4,
                bytesPerRow: destinationBytesPerRow,
                width: width,
                height: height
            )
        }
    }
}
