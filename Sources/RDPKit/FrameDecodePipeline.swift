import CoreImage
import CoreVideo
import Foundation

public struct RDPDecodedFramePresentation: @unchecked Sendable {
    public var frame: RDPGraphicsFrameSnapshot
    /// The decoded picture. Coded video can be larger than `frame`: only its top-left
    /// `frame.width` x `frame.height` is shown.
    public var imageBuffer: CVImageBuffer

    public init(frame: RDPGraphicsFrameSnapshot, imageBuffer: CVImageBuffer) {
        self.frame = frame
        self.imageBuffer = imageBuffer
    }
}

public struct RDPFrameDecodeTiming: Sendable {
    public var samplePreparationMilliseconds: Double
    public var videoToolboxMilliseconds: Double
    public var imageConversionMilliseconds: Double
    public var totalMilliseconds: Double
    public var decodedPixelFormat: UInt32?
    public var usesHardwareAcceleration: Bool?

    public init(
        samplePreparationMilliseconds: Double,
        videoToolboxMilliseconds: Double,
        imageConversionMilliseconds: Double,
        totalMilliseconds: Double,
        decodedPixelFormat: UInt32?,
        usesHardwareAcceleration: Bool?
    ) {
        self.samplePreparationMilliseconds = samplePreparationMilliseconds
        self.videoToolboxMilliseconds = videoToolboxMilliseconds
        self.imageConversionMilliseconds = imageConversionMilliseconds
        self.totalMilliseconds = totalMilliseconds
        self.decodedPixelFormat = decodedPixelFormat
        self.usesHardwareAcceleration = usesHardwareAcceleration
    }
}

public enum RDPFrameDecodeCompletion: Equatable, Sendable {
    case decoded
    case failed(errorDescription: String)
    case cancelled

    /// Ends an `onGraphicsFrame` handler by how the frame decoded: returns when it did, throws
    /// `RDPGraphicsFrameNotPresented` when it failed, so the session goes on, acknowledges the
    /// frame and, for video, asks for a keyframe
    /// (``RDPConnectionConfiguration/recoversVideoWithLayoutResend``), and throws
    /// ``RDPFrameDecodeQueueError/cancelled`` for a cancelled decode, which ends the session.
    public func requirePresented() throws {
        if case let .failed(errorDescription) = self {
            throw RDPGraphicsFrameNotPresented(reason: errorDescription)
        }
        try requireDecoded()
    }

    public func requireDecoded() throws {
        switch self {
        case .decoded:
            return
        case .failed(let errorDescription):
            throw RDPFrameDecodeQueueError.decodeFailed(errorDescription)
        case .cancelled:
            throw RDPFrameDecodeQueueError.cancelled
        }
    }
}

public enum RDPFrameDecodeQueueError: Error, Equatable, CustomStringConvertible, Sendable {
    case decodeFailed(String)
    case cancelled

    public var description: String {
        switch self {
        case .decodeFailed(let errorDescription):
            return "frame decode failed: \(errorDescription)"
        case .cancelled:
            return "frame decode was cancelled before updating the graphics output"
        }
    }
}

private final class RDPFrameDecodeCompletionWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: RDPFrameDecodeCompletion?

    func store(_ completion: RDPFrameDecodeCompletion) {
        lock.withLock {
            self.completion = completion
        }
    }

    func load() -> RDPFrameDecodeCompletion? {
        lock.withLock { completion }
    }
}

final class RDPDecodedVideoSurfaceCompositor {
    private struct Surface {
        var width: Int
        var height: Int
        var bytesPerRow: Int
        var data: Data
    }

    /// Where a surface's video comes from: a stream of its own, or a staging surface's, whose
    /// ID can name a new surface once it is deleted.
    private struct VideoSource: Equatable {
        var stagingSurfaceID: UInt16?
        var destinationRect: RDPFrameRect
        var isDeleted = false
    }

    /// The top-left `width` x `height` of a decoded picture, whole and shown as it is.
    private struct DecodedPicture {
        var width: Int
        var height: Int
        var imageBuffer: CVImageBuffer
    }

    /// What the graphics output shows. It stays there when the surface it came from is deleted,
    /// moves or changes, until another update draws over it.
    private enum GraphicsOutput {
        case composed(Surface)
        case decoded(DecodedPicture)
    }

    /// The window picture a surface was last composed into: the pixel buffers of the window's
    /// size, which its next frames reuse.
    private struct WindowPicture {
        var windowID: UInt64
        var byteCount: Int
        var pool: RDPBGRAPixelBufferPool
    }

    private var surfaces: [UInt16: Surface] = [:]
    private var directSurfaces: [UInt16: DecodedPicture] = [:]
    private var chromaEnhancedAVC444Surfaces = Set<UInt16>()
    /// Surfaces that show something else than their last decoded picture beside its regions:
    /// what other codecs drew, as in Windows mixed mode, or what was there before when copies
    /// brought only a part of the video, or video of another stream.
    private var surfacesApartFromVideo = Set<UInt16>()
    private var videoSources: [UInt16: VideoSource] = [:]
    /// Surfaces that got alpha and no colours to show with it yet, as when their video waits
    /// for a keyframe.
    private var surfacesWithoutColor = Set<UInt16>()
    /// Cache entries and ClearCodec glyphs the session's surface copies stored here.
    private var storedBlocks: [RDPGraphicsSurfaceCopy.Location: Surface] = [:]
    private var graphicsOutput: GraphicsOutput?
    /// Where surfaces changed since they last showed, in surface coordinates.
    private var unshownRegions: [UInt16: [RDPFrameRect]] = [:]
    private var windowPictures: [UInt16: WindowPicture] = [:]
    private let imageConverter = RDPDecodedImageBufferConverter()
    private let pixelBufferPool = RDPBGRAPixelBufferPool()
    /// The most bytes the windows' pictures take, one of each.
    private let maximumPictureByteCount: Int

    init(maximumPictureByteCount: Int = RDPGFXSurfaceCompositor.maximumSurfaceByteCount) {
        self.maximumPictureByteCount = maximumPictureByteCount
    }

    /// Composes `frame` and returns what the graphics output shows, or, for a surface mapped to
    /// a window, that window's picture; nil for video of a surface mapped to neither, which
    /// only later copies out of the surface bring there, and for an update that a later one
    /// completes.
    func presentation(
        for frame: RDPGraphicsFrameSnapshot,
        decodedImageBuffer: CVImageBuffer
    ) throws -> RDPDecodedFramePresentation? {
        forgetDeletedState(before: frame)
        guard frame.contentKind == .video else {
            let bitmap = bitmapSurface(from: frame)
            // The rectangles are where the surface is in the output, or in a window its own.
            let surfaceRect = frame.windowMapping != nil ? frame.destinationRect : frame.surfaceRect
            if frame.windowMapping != nil || frame.graphicsOutputRect != nil, let bitmap, let surfaceRect {
                try materializeDirectSurface(surfaceID: frame.surfaceID)
                let surface = merge(bitmap, regionRects: frame.regionRects, surfaceRect: surfaceRect, into: frame.surfaceID)
                surfacesApartFromVideo.insert(frame.surfaceID)
                return try presentation(
                    of: surface,
                    changedBy: frame,
                    in: frame.regionRects.compactMap { $0.relative(to: surfaceRect) }
                )
            }
            guard frame.windowMapping == nil else {
                return nil
            }
            directSurfaces[frame.surfaceID] = nil
            surfaces[frame.surfaceID] = frame.mappedOutputRect == nil ? bitmap : nil
            if frame.graphicsOutputRect != nil, let bitmap {
                return try graphicsOutputPresentation(from: frame, displayedSurface: bitmap)
            }
            return RDPDecodedFramePresentation(frame: frame, imageBuffer: decodedImageBuffer)
        }

        let updateRect = frame.destinationRect
        let windowMapping = frame.windowMapping
        let isUnmapped = windowMapping == nil && frame.graphicsOutputRect != nil && frame.surfaceRect == nil
        // The update can be larger than its surface: a copy of part of a staging surface's video
        // keeps the size of the whole. Without the session's word on it, a surface not in the
        // output is as large as what this compositor holds of it, and as what its window shows.
        let heldSize = isUnmapped || windowMapping != nil ? heldSurfaceSize(frame.surfaceID) : (width: 0, height: 0)
        let surfaceRect = frame.surfaceRect ?? frame.wholeSurfaceRect ?? inferredSurfaceRect(
            from: updateRect,
            minimumWidth: max(heldSize.width, Int(windowMapping?.width ?? 0)),
            minimumHeight: max(heldSize.height, Int(windowMapping?.height ?? 0))
        )
        let surfaceWidth = Int(surfaceRect.width)
        let surfaceHeight = Int(surfaceRect.height)
        guard surfaceWidth > 0, surfaceHeight > 0 else {
            return RDPDecodedFramePresentation(frame: frame, imageBuffer: decodedImageBuffer)
        }

        noteVideoSource(of: frame, surfaceRect: surfaceRect)
        surfacesWithoutColor.remove(frame.surfaceID)
        let canPresentDirectly = !isUnmapped && canPresentDirectly(frame, surfaceRect: surfaceRect)
        recordAVC444ChromaUpdate(frame)
        if canPresentDirectly,
           var presentation = directPresentation(
            for: frame,
            decodedImageBuffer: decodedImageBuffer,
            surfaceRect: surfaceRect
        ) {
            let picture = DecodedPicture(width: surfaceWidth, height: surfaceHeight, imageBuffer: decodedImageBuffer)
            surfaces[frame.surfaceID] = nil
            directSurfaces[frame.surfaceID] = picture
            if windowMapping == nil {
                graphicsOutput = .decoded(picture)
            }
            // The surface shows unscaled at the picture's top-left, so its coordinates are the same.
            guard let regions = regionsToShow(presentation.frame.regionRects, of: frame) else {
                return nil
            }
            presentation.frame.regionRects = regions.compactMap {
                clippedOutputRect($0, outputRect: presentation.frame.destinationRect)
            }
            // A window shows the decoder's own picture now.
            windowPictures[frame.surfaceID] = nil
            return presentation
        }

        try materializeDirectSurface(surfaceID: frame.surfaceID)
        let copyRegions = videoCopyRegions(
            updateRect: updateRect,
            regionRects: frame.regionRects + frame.auxiliaryRegionRects,
            relative: frame.hasRelativeRegions,
            sourceWidth: CVPixelBufferGetWidth(decodedImageBuffer),
            sourceHeight: CVPixelBufferGetHeight(decodedImageBuffer),
            surfaceWidth: max(surfaceWidth, surfaces[frame.surfaceID]?.width ?? 0),
            surfaceHeight: max(surfaceHeight, surfaces[frame.surfaceID]?.height ?? 0)
        )
        // Only the part of the picture the regions copy is converted.
        let source = try copyRegions.sourceBounds.map { try imageConverter.bgraData(from: decodedImageBuffer, in: $0) }
        var surface = takeSurface(for: frame.surfaceID, width: surfaceWidth, height: surfaceHeight)
        if let source {
            for region in copyRegions {
                copy(
                    source: source.data,
                    sourceBytesPerRow: source.bytesPerRow,
                    destination: &surface.data,
                    destinationBytesPerRow: surface.bytesPerRow,
                    sourceX: region.sourceX - source.x,
                    sourceY: region.sourceY - source.y,
                    destinationX: region.destinationX,
                    destinationY: region.destinationY,
                    width: region.width,
                    height: region.height,
                    alpha: windowMapping?.hasAlpha == true ? .kept : .copied
                )
            }
        }
        surfaces[frame.surfaceID] = surface
        guard !isUnmapped else {
            return nil
        }
        guard frame.graphicsOutputRect != nil || windowMapping != nil else {
            return try presentation(from: frame, surface: surface, surfaceRect: surfaceRect)
        }
        return try presentation(of: surface, changedBy: frame, in: copyRegions.map {
            RDPFrameRect(
                left: UInt16($0.destinationX),
                top: UInt16($0.destinationY),
                right: UInt16($0.destinationX + $0.width),
                bottom: UInt16($0.destinationY + $0.height)
            )
        })
    }

    /// Applies an update the session made of this compositor's own pixels: a
    /// ``RDPGraphicsSurfaceCopy``, or alpha for its decoded pixels. Returns the presentation
    /// of a mapped surface it changed, and nil for anything else, or when it reads pixels
    /// this compositor never got.
    func presentation(applying frame: RDPGraphicsFrameSnapshot) throws -> RDPDecodedFramePresentation? {
        forgetDeletedState(before: frame)
        switch frame.contentKind {
        case .surfaceCopy:
            return try makeCopy(frame)
        case .alpha:
            return try setAlpha(frame)
        case .video, .bitmap:
            return nil
        }
    }

    private func makeCopy(_ frame: RDPGraphicsFrameSnapshot) throws -> RDPDecodedFramePresentation? {
        guard let surfaceCopy = frame.surfaceCopy else {
            return nil
        }
        // Every block copies the source as it was before the copy.
        var blocks: [(pixels: Surface, destination: RDPFrameRect)] = []
        for block in surfaceCopy.blocks {
            guard let pixels = try pixels(of: surfaceCopy.source, in: block.source) else {
                blocks = []
                break
            }
            blocks.append((pixels, block.destination))
        }
        guard case let .surface(surfaceID) = surfaceCopy.destination else {
            storedBlocks[surfaceCopy.destination] = blocks.last?.pixels
            return nil
        }
        guard !blocks.isEmpty else {
            return try redraw(surfaceID, for: frame, isWhole: surfaceCopy.blocks.isEmpty)
        }
        surfacesWithoutColor.remove(surfaceID)
        return try presentation(of: frame, changing: surfaceID, in: blocks.map(\.destination)) { surface in
            for (pixels, destination) in blocks {
                copy(
                    source: pixels.data,
                    sourceBytesPerRow: pixels.bytesPerRow,
                    destination: &surface.data,
                    destinationBytesPerRow: surface.bytesPerRow,
                    sourceX: 0,
                    sourceY: 0,
                    destinationX: Int(destination.left),
                    destinationY: Int(destination.top),
                    width: min(pixels.width, Int(destination.width)),
                    height: min(pixels.height, Int(destination.height))
                )
            }
        }
    }

    /// Shows a surface that did not change if it holds anything: the whole of it once it is
    /// mapped elsewhere, or what earlier updates of the frame left to a copy that could not be made.
    private func redraw(_ surfaceID: UInt16, for frame: RDPGraphicsFrameSnapshot, isWhole: Bool) throws -> RDPDecodedFramePresentation? {
        guard holdsColor(surfaceID), isWhole || unshownRegions[surfaceID] != nil else {
            return nil
        }
        try materializeDirectSurface(surfaceID: surfaceID)
        guard let surface = surfaces[surfaceID] else {
            return nil
        }
        if isWhole {
            unshownRegions[surfaceID] = nil
        }
        return try presentation(of: surface, changedBy: frame, in: isWhole
            ? [RDPFrameRect(left: 0, top: 0, right: UInt16(surface.width), bottom: UInt16(surface.height))]
            : [])
    }

    private func setAlpha(_ frame: RDPGraphicsFrameSnapshot) throws -> RDPDecodedFramePresentation? {
        // A window's surface keeps alpha that comes before its colour, but does not show yet.
        guard let alpha = bitmapSurface(from: frame), holdsSurface(frame.surfaceID) || frame.windowMapping != nil else {
            return nil
        }
        if !holdsSurface(frame.surfaceID) {
            surfacesWithoutColor.insert(frame.surfaceID)
        }
        let rect = frame.destinationRect
        return try presentation(of: frame, changing: frame.surfaceID, in: frame.regionRects) { surface in
            let bytesPerRow = surface.bytesPerRow
            let surfaceWidth = surface.width
            let surfaceHeight = surface.height
            surface.data.withUnsafeMutableBytes { (pixels: UnsafeMutableRawBufferPointer) in
                alpha.data.withUnsafeBytes { (alphaPixels: UnsafeRawBufferPointer) in
                    for region in frame.regionRects {
                        let left = max(Int(region.left), Int(rect.left))
                        let top = max(Int(region.top), Int(rect.top))
                        let right = min(Int(region.right), Int(rect.right), surfaceWidth)
                        let bottom = min(Int(region.bottom), Int(rect.bottom), surfaceHeight)
                        for y in top ..< max(top, bottom) {
                            for x in left ..< max(left, right) {
                                pixels[y * bytesPerRow + x * 4 + 3] = alphaPixels[
                                    (y - Int(rect.top)) * alpha.bytesPerRow + (x - Int(rect.left)) * 4 + 3
                                ]
                            }
                        }
                    }
                }
            }
        }
    }

    /// Changes the surface's pixels in `regions`, in surface coordinates, and keeps the
    /// pixels this compositor holds everywhere else; presents the surface when it is mapped and
    /// has colours.
    private func presentation(
        of frame: RDPGraphicsFrameSnapshot,
        changing surfaceID: UInt16,
        in regions: [RDPFrameRect],
        _ change: (inout Surface) -> Void
    ) throws -> RDPDecodedFramePresentation? {
        try materializeDirectSurface(surfaceID: surfaceID)
        let shownRect = frame.wholeSurfaceRect ?? frame.windowMapping?.mappedRect ?? frame.surfaceRect
        var surface = takeSurface(
            for: surfaceID,
            width: regions.map { Int($0.right) }.reduce(Int(shownRect?.width ?? 0), max),
            height: regions.map { Int($0.bottom) }.reduce(Int(shownRect?.height ?? 0), max)
        )
        change(&surface)
        surfaces[surfaceID] = surface
        surfacesApartFromVideo.insert(surfaceID)
        guard !surfacesWithoutColor.contains(surfaceID) else {
            return nil
        }
        return try presentation(of: surface, changedBy: frame, in: regions)
    }

    /// Shows a surface where `frame` maps it, with what it and earlier updates changed there; nil
    /// when a later one of its RDPGFX frame will, or when it is mapped nowhere.
    private func presentation(
        of surface: Surface,
        changedBy frame: RDPGraphicsFrameSnapshot,
        in regions: [RDPFrameRect]
    ) throws -> RDPDecodedFramePresentation? {
        guard let regions = regionsToShow(regions, of: frame) else {
            return nil
        }
        if let mapping = frame.windowMapping {
            return try windowPresentation(from: frame, mapping: mapping, surface: surface, regionRects: regions)
        }
        guard frame.graphicsOutputRect != nil, let surfaceRect = frame.surfaceRect else {
            return nil
        }
        var changed = frame
        changed.destinationRect = RDPFrameRect(left: 0, top: 0, right: surfaceRect.width, bottom: surfaceRect.height)
        changed.regionRects = regions
        return try presentation(from: changed, surface: surface, surfaceRect: surfaceRect)
    }

    /// Where the surface changed since it last showed, with `regions`, which `frame` changed; nil
    /// when a later update of its RDPGFX frame shows it.
    private func regionsToShow(_ regions: [RDPFrameRect], of frame: RDPGraphicsFrameSnapshot) -> [RDPFrameRect]? {
        var regions = (unshownRegions.removeValue(forKey: frame.surfaceID) ?? []) + regions
        if regions.count > rdpMaximumVideoRegionCount, let bounds = regions.boundingRect {
            regions = [bounds]
        }
        guard frame.isCompletedLaterInFrame else {
            return regions
        }
        unshownRegions[frame.surfaceID] = regions
        return nil
    }

    func forgetDeletedState(before frame: RDPGraphicsFrameSnapshot) {
        // A surface remapped, and one whose window shows this frame's surface now, are done
        // with the picture they had.
        let windowID = frame.windowMapping?.windowID
        for (surfaceID, picture) in windowPictures
            where surfaceID == frame.surfaceID ? picture.windowID != windowID : picture.windowID == windowID
        {
            windowPictures[surfaceID] = nil
        }
        for surfaceID in frame.deletedSurfaceIDs {
            windowPictures[surfaceID] = nil
            surfaces[surfaceID] = nil
            directSurfaces[surfaceID] = nil
            chromaEnhancedAVC444Surfaces.remove(surfaceID)
            surfacesApartFromVideo.remove(surfaceID)
            surfacesWithoutColor.remove(surfaceID)
            unshownRegions[surfaceID] = nil
            videoSources[surfaceID] = nil
            for (id, source) in videoSources where source.stagingSurfaceID == surfaceID {
                videoSources[id]?.isDeleted = true
            }
        }
        for slot in frame.evictedCacheSlots {
            storedBlocks[.cacheSlot(slot)] = nil
        }
    }

    private func holdsSurface(_ surfaceID: UInt16) -> Bool {
        surfaces[surfaceID] != nil || directSurfaces[surfaceID] != nil
    }

    private func holdsColor(_ surfaceID: UInt16) -> Bool {
        holdsSurface(surfaceID) && !surfacesWithoutColor.contains(surfaceID)
    }

    private func heldSurfaceSize(_ surfaceID: UInt16) -> (width: Int, height: Int) {
        if let direct = directSurfaces[surfaceID] {
            return (direct.width, direct.height)
        }
        return surfaces[surfaceID].map { ($0.width, $0.height) } ?? (0, 0)
    }

    /// A copy of `rect` of a surface or stored block, or nil when this compositor never got it.
    private func pixels(of location: RDPGraphicsSurfaceCopy.Location, in rect: RDPFrameRect) throws -> Surface? {
        let width = Int(rect.width)
        let height = Int(rect.height)
        var pixels = Surface(width: width, height: height, bytesPerRow: width * 4, data: Data(count: width * height * 4))
        switch location {
        case .cacheSlot, .clearCodecGlyph:
            guard let entry = storedBlocks[location] else {
                return nil
            }
            copyBlock(of: entry, in: rect, to: &pixels)
        case let .surface(surfaceID):
            if let directSurface = directSurfaces[surfaceID] {
                let bounds = CGRect(x: Int(rect.left), y: Int(rect.top), width: width, height: height)
                    .intersection(CGRect(
                        x: 0,
                        y: 0,
                        width: CVPixelBufferGetWidth(directSurface.imageBuffer),
                        height: CVPixelBufferGetHeight(directSurface.imageBuffer)
                    ))
                guard !bounds.isEmpty else {
                    return pixels
                }
                let converted = try imageConverter.bgraData(from: directSurface.imageBuffer, in: bounds)
                copyBlock(
                    of: Surface(width: converted.width, height: converted.height, bytesPerRow: converted.bytesPerRow, data: converted.data),
                    in: RDPFrameRect(left: 0, top: 0, right: UInt16(converted.width), bottom: UInt16(converted.height)),
                    to: &pixels
                )
            } else if let surface = surfaces[surfaceID], holdsColor(surfaceID) {
                copyBlock(of: surface, in: rect, to: &pixels)
            } else {
                return nil
            }
        }
        return pixels
    }

    /// Copies the part of `rect` inside `source` to `destination`'s origin.
    private func copyBlock(of source: Surface, in rect: RDPFrameRect, to destination: inout Surface) {
        let width = min(Int(rect.right), source.width) - Int(rect.left)
        let height = min(Int(rect.bottom), source.height) - Int(rect.top)
        guard width > 0, height > 0 else {
            return
        }
        copy(
            source: source.data,
            sourceBytesPerRow: source.bytesPerRow,
            destination: &destination.data,
            destinationBytesPerRow: destination.bytesPerRow,
            sourceX: Int(rect.left),
            sourceY: Int(rect.top),
            destinationX: 0,
            destinationY: 0,
            width: min(width, destination.width),
            height: min(height, destination.height)
        )
    }

    private func canPresentDirectly(
        _ frame: RDPGraphicsFrameSnapshot,
        surfaceRect: RDPFrameRect
    ) -> Bool {
        // The whole decoded picture would cover what the surface shows outside the regions.
        guard !surfacesApartFromVideo.contains(frame.surfaceID) else {
            return false
        }
        guard frame.codecID == RDPGFXCodecID.avc444 || frame.codecID == RDPGFXCodecID.avc444v2 else {
            return true
        }
        switch frame.avc444SubframeLayout {
        case .yuv420Only:
            return chromaEnhancedAVC444Surfaces.contains(frame.surfaceID) == false
                || regionsCoverSurface(frame.regionRects, frame: frame, surfaceRect: surfaceRect)
        case .yuv420AndChroma420:
            return regionsCoverSurface(frame.regionRects, frame: frame, surfaceRect: surfaceRect)
                || regionsCoverSurface(frame.auxiliaryRegionRects, frame: frame, surfaceRect: surfaceRect)
        case .chroma420Only:
            return regionsCoverSurface(frame.regionRects, frame: frame, surfaceRect: surfaceRect)
        case nil:
            return false
        }
    }

    /// Notes whether the surface still shows its video's whole picture with this update: it does
    /// from an update of all of it on, while all that each later one changed comes here.
    private func noteVideoSource(of frame: RDPGraphicsFrameSnapshot, surfaceRect: RDPFrameRect) {
        let source = VideoSource(stagingSurfaceID: frame.stagingSurfaceID, destinationRect: frame.destinationRect)
        let last = videoSources.updateValue(source, forKey: frame.surfaceID)
        if updateCoversSurface(frame, surfaceRect: surfaceRect) {
            surfacesApartFromVideo.remove(frame.surfaceID)
        } else if frame.isPartOfVideo || (last ?? source) != source {
            surfacesApartFromVideo.insert(frame.surfaceID)
        }
    }

    /// Whether the update writes the whole surface; no regions means its whole update rectangle.
    private func updateCoversSurface(_ frame: RDPGraphicsFrameSnapshot, surfaceRect: RDPFrameRect) -> Bool {
        let regions = frame.regionRects + frame.auxiliaryRegionRects
        guard !regions.isEmpty else {
            return frame.destinationRect.left == 0
                && frame.destinationRect.top == 0
                && frame.destinationRect.width >= surfaceRect.width
                && frame.destinationRect.height >= surfaceRect.height
        }
        return regionsCoverSurface(regions, frame: frame, surfaceRect: surfaceRect)
    }

    /// Copies `bitmap`'s pixels inside `regionRects` (output coordinates) into the surface and
    /// keeps its decoded video everywhere else. A surface with no colours yet takes the bitmap.
    private func merge(
        _ bitmap: Surface,
        regionRects: [RDPFrameRect],
        surfaceRect: RDPFrameRect,
        into surfaceID: UInt16
    ) -> Surface {
        guard holdsColor(surfaceID) else {
            surfacesWithoutColor.remove(surfaceID)
            surfaces[surfaceID] = bitmap
            return bitmap
        }
        var surface = takeSurface(for: surfaceID, width: bitmap.width, height: bitmap.height)
        for region in regionRects {
            let left = max(Int(region.left) - Int(surfaceRect.left), 0)
            let top = max(Int(region.top) - Int(surfaceRect.top), 0)
            let right = min(Int(region.right) - Int(surfaceRect.left), bitmap.width)
            let bottom = min(Int(region.bottom) - Int(surfaceRect.top), bitmap.height)
            guard right > left, bottom > top else {
                continue
            }
            copy(
                source: bitmap.data,
                sourceBytesPerRow: bitmap.bytesPerRow,
                destination: &surface.data,
                destinationBytesPerRow: surface.bytesPerRow,
                sourceX: left,
                sourceY: top,
                destinationX: left,
                destinationY: top,
                width: right - left,
                height: bottom - top
            )
        }
        surfaces[surfaceID] = surface
        return surface
    }

    private func regionsCoverSurface(
        _ regions: [RDPFrameRect],
        frame: RDPGraphicsFrameSnapshot,
        surfaceRect: RDPFrameRect
    ) -> Bool {
        let relative = frame.hasRelativeRegions
        return regions.contains {
            outputRegionRect($0, updateRect: frame.destinationRect, relative: relative, surfaceRect: surfaceRect) == surfaceRect
        }
    }

    private func recordAVC444ChromaUpdate(_ frame: RDPGraphicsFrameSnapshot) {
        let hasChromaUpdate = switch frame.avc444SubframeLayout {
        case .yuv420AndChroma420:
            frame.auxiliaryRegionRects.isEmpty == false
        case .chroma420Only:
            frame.regionRects.isEmpty == false
        case .yuv420Only, nil:
            false
        }
        if hasChromaUpdate {
            chromaEnhancedAVC444Surfaces.insert(frame.surfaceID)
        }
    }

    private func directPresentation(
        for frame: RDPGraphicsFrameSnapshot,
        decodedImageBuffer: CVImageBuffer,
        surfaceRect: RDPFrameRect
    ) -> RDPDecodedFramePresentation? {
        if let mapping = frame.windowMapping {
            return directWindowPresentation(for: frame, mapping: mapping, decodedImageBuffer: decodedImageBuffer, surfaceRect: surfaceRect)
        }
        guard let outputRect = frame.graphicsOutputRect,
              surfaceRect == outputRect,
              frame.mappedOutputRect == nil || frame.mappedOutputRect == surfaceRect,
              frame.destinationRect.left == 0,
              frame.destinationRect.top == 0,
              frame.destinationRect.width == surfaceRect.width,
              frame.destinationRect.height == surfaceRect.height,
              CVPixelBufferGetWidth(decodedImageBuffer) >= Int(surfaceRect.width),
              CVPixelBufferGetHeight(decodedImageBuffer) >= Int(surfaceRect.height)
        else {
            return nil
        }

        var outputFrame = frame
        outputFrame.surfaceRect = outputRect
        outputFrame.destinationRect = outputRect
        let relative = frame.hasRelativeRegions
        let regionRects = (frame.regionRects + frame.auxiliaryRegionRects).compactMap {
            outputRegionRect($0, updateRect: frame.destinationRect, relative: relative, surfaceRect: surfaceRect)
        }
        outputFrame.regionRects = regionRects.isEmpty ? [outputRect] : regionRects
        outputFrame.auxiliaryRegionRects = []
        return RDPDecodedFramePresentation(frame: outputFrame, imageBuffer: decodedImageBuffer)
    }

    /// The decoded picture itself as an opaque window's, when it holds the whole surface at the
    /// size the window shows. The window may show less of it, as the surface may be larger.
    private func directWindowPresentation(
        for frame: RDPGraphicsFrameSnapshot,
        mapping: RDPGraphicsWindowMapping,
        decodedImageBuffer: CVImageBuffer,
        surfaceRect: RDPFrameRect
    ) -> RDPDecodedFramePresentation? {
        guard !mapping.hasAlpha,
              !mapping.isScaled,
              frame.destinationRect == surfaceRect,
              CVPixelBufferGetWidth(decodedImageBuffer) >= Int(surfaceRect.width),
              CVPixelBufferGetHeight(decodedImageBuffer) >= Int(surfaceRect.height)
        else {
            return nil
        }
        var windowFrame = frame
        windowFrame.destinationRect = mapping.pictureRect
        let relative = frame.hasRelativeRegions
        let regionRects = (frame.regionRects + frame.auxiliaryRegionRects).compactMap {
            outputRegionRect($0, updateRect: frame.destinationRect, relative: relative, surfaceRect: mapping.mappedRect)
        }
        windowFrame.regionRects = regionRects.isEmpty ? [mapping.pictureRect] : regionRects
        windowFrame.auxiliaryRegionRects = []
        return RDPDecodedFramePresentation(frame: windowFrame, imageBuffer: decodedImageBuffer)
    }

    /// `surface`'s part in its window as that window's picture, scaled to its target size;
    /// `regionRects` are where the surface changed since the last one.
    private func windowPresentation(
        from frame: RDPGraphicsFrameSnapshot,
        mapping: RDPGraphicsWindowMapping,
        surface: Surface,
        regionRects: [RDPFrameRect]
    ) throws -> RDPDecodedFramePresentation {
        let width = Int(mapping.width)
        let height = Int(mapping.height)
        guard width > 0, height > 0, width <= surface.width, height <= surface.height else {
            throw RDPBitmapFrameDecodeError.invalidBitmapLayout
        }
        let picture = scaledSurface(
            Surface(width: width, height: height, bytesPerRow: surface.bytesPerRow, data: surface.data),
            width: Int(mapping.pictureWidth),
            height: Int(mapping.pictureHeight)
        )
        let imageBuffer = try rdpMakeBGRAPixelBuffer(
            width: picture.width,
            height: picture.height,
            copying: picture.data,
            bytesPerRow: picture.bytesPerRow,
            alpha: mapping.hasAlpha ? .copied : .opaque,
            pool: windowPicturePool(surfaceID: frame.surfaceID, mapping: mapping)
        )
        // The colours came premultiplied: WSLg sends the pixels of Wayland buffers, which are
        // (wl_surface.attach), unchanged beside their alpha (rdprail.c in
        // microsoft/weston-mirror), for Microsoft's own client to show. Core Animation and Core
        // Image take BGRA so too.
        if mapping.hasAlpha {
            CVBufferSetAttachment(
                imageBuffer,
                kCVImageBufferAlphaChannelModeKey,
                kCVImageBufferAlphaChannelMode_PremultipliedAlpha,
                .shouldPropagate
            )
        } else {
            CVBufferRemoveAttachment(imageBuffer, kCVImageBufferAlphaChannelModeKey)
        }

        let shownRegionRects = regionRects.compactMap { region in
            clippedOutputRect(region, outputRect: mapping.mappedRect).map {
                scaledOutputRegionRect($0, sourceRect: mapping.mappedRect, targetRect: mapping.pictureRect)
            }
        }
        return RDPDecodedFramePresentation(
            frame: RDPGraphicsFrameSnapshot(
                frameID: frame.frameID,
                surfaceID: frame.surfaceID,
                codecID: RDPGFXCodecID.uncompressed,
                codecName: "window-bgra",
                videoCodec: frame.videoCodec,
                pixelFormat: mapping.hasAlpha ? RDPGFXPixelFormat.argb8888 : RDPGFXPixelFormat.xrgb8888,
                graphicsOutputRect: frame.graphicsOutputRect,
                monitors: frame.monitors,
                monitorLayoutIssues: frame.monitorLayoutIssues,
                graphicsResetCount: frame.graphicsResetCount,
                windowMapping: mapping,
                destinationRect: mapping.pictureRect,
                regionRects: shownRegionRects.isEmpty ? [mapping.pictureRect] : shownRegionRects,
                encodedVideoData: Data(),
                contentKind: .bitmap
            ),
            imageBuffer: imageBuffer
        )
    }

    /// The buffers for a window's pictures, its own, as windows of several sizes take turns.
    /// The session bounds the pictures of the windows it has mapped; past that bound, some are of
    /// surfaces since unmapped, so all go but this one.
    private func windowPicturePool(surfaceID: UInt16, mapping: RDPGraphicsWindowMapping) -> RDPBGRAPixelBufferPool {
        var picture = windowPictures.removeValue(forKey: surfaceID)
            ?? WindowPicture(windowID: mapping.windowID, byteCount: 0, pool: RDPBGRAPixelBufferPool())
        picture.byteCount = mapping.pictureByteCount
        let otherByteCount = windowPictures.values.reduce(0) { $0 + $1.byteCount }
        if otherByteCount + picture.byteCount > maximumPictureByteCount {
            windowPictures.removeAll()
        }
        windowPictures[surfaceID] = picture
        return picture.pool
    }

    /// The pixels this compositor composes of surfaces, which the session bounds by its own.
    var surfaceByteCount: Int {
        surfaces.values.reduce(0) { $0 + $1.data.count }
    }

    /// How many windows' pictures this compositor keeps buffers for.
    var windowPictureCount: Int {
        windowPictures.count
    }

    private func materializeDirectSurface(surfaceID: UInt16) throws {
        guard let picture = directSurfaces.removeValue(forKey: surfaceID) else {
            return
        }
        surfaces[surfaceID] = try converted(picture)
    }

    private func converted(_ picture: DecodedPicture) throws -> Surface {
        let bounds = CGRect(
            x: 0,
            y: 0,
            width: min(picture.width, CVPixelBufferGetWidth(picture.imageBuffer)),
            height: min(picture.height, CVPixelBufferGetHeight(picture.imageBuffer))
        )
        let source = try imageConverter.bgraData(from: picture.imageBuffer, in: bounds)
        let bytesPerRow = picture.width * 4
        var surface = Surface(
            width: picture.width,
            height: picture.height,
            bytesPerRow: bytesPerRow,
            data: Data(count: bytesPerRow * picture.height)
        )
        copy(
            source: source.data,
            sourceBytesPerRow: source.bytesPerRow,
            destination: &surface.data,
            destinationBytesPerRow: surface.bytesPerRow,
            sourceX: 0,
            sourceY: 0,
            destinationX: 0,
            destinationY: 0,
            width: source.width,
            height: source.height
        )
        return surface
    }

    /// The surface, grown to at least `width` x `height`, taken out of `surfaces`: the caller
    /// owns its pixels and stores it back, so writing to them copies none of the rest.
    private func takeSurface(for surfaceID: UInt16, width: Int, height: Int) -> Surface {
        let existing = surfaces.removeValue(forKey: surfaceID)
        if let existing,
           existing.width >= width,
           existing.height >= height
        {
            return existing
        }

        let nextWidth = max(width, existing?.width ?? 0)
        let nextHeight = max(height, existing?.height ?? 0)
        let bytesPerRow = nextWidth * 4
        var surface = Surface(
            width: nextWidth,
            height: nextHeight,
            bytesPerRow: bytesPerRow,
            data: Data(repeating: 0, count: bytesPerRow * nextHeight)
        )

        if let existing {
            copy(
                source: existing.data,
                sourceBytesPerRow: existing.bytesPerRow,
                destination: &surface.data,
                destinationBytesPerRow: surface.bytesPerRow,
                sourceX: 0,
                sourceY: 0,
                destinationX: 0,
                destinationY: 0,
                width: existing.width,
                height: existing.height
            )
        }
        return surface
    }

    private func composedFrame(
        from frame: RDPGraphicsFrameSnapshot,
        displayedSurface: Surface,
        surfaceRect: RDPFrameRect
    ) -> RDPGraphicsFrameSnapshot {
        let destinationRect = frame.mappedOutputRect ?? surfaceRect
        let relative = frame.hasRelativeRegions
        var regionRects = (frame.regionRects + frame.auxiliaryRegionRects).compactMap {
            outputRegionRect($0, updateRect: frame.destinationRect, relative: relative, surfaceRect: surfaceRect)
        }
        if let mappedOutputRect = frame.mappedOutputRect {
            regionRects = regionRects.map {
                scaledOutputRegionRect($0, sourceRect: surfaceRect, targetRect: mappedOutputRect)
            }
        }
        return RDPGraphicsFrameSnapshot(
            frameID: frame.frameID,
            surfaceID: frame.surfaceID,
            codecID: RDPGFXCodecID.uncompressed,
            codecName: "surface-bgra",
            videoCodec: frame.videoCodec,
            pixelFormat: frame.pixelFormat,
            graphicsOutputRect: frame.graphicsOutputRect,
            monitors: frame.monitors,
            monitorLayoutIssues: frame.monitorLayoutIssues,
            graphicsResetCount: frame.graphicsResetCount,
            surfaceRect: surfaceRect,
            mappedOutputRect: frame.mappedOutputRect,
            destinationRect: destinationRect,
            regionRects: regionRects.isEmpty ? [destinationRect] : regionRects,
            encodedVideoData: Data(),
            contentKind: .bitmap
        )
    }

    private func presentation(
        from frame: RDPGraphicsFrameSnapshot,
        surface: Surface,
        surfaceRect: RDPFrameRect
    ) throws -> RDPDecodedFramePresentation {
        let destinationRect = frame.mappedOutputRect ?? surfaceRect
        let displayedSurface = scaledSurface(
            surface,
            width: Int(destinationRect.width),
            height: Int(destinationRect.height)
        )
        let frame = composedFrame(from: frame, displayedSurface: displayedSurface, surfaceRect: surfaceRect)
        return try graphicsOutputPresentation(from: frame, displayedSurface: displayedSurface)
    }

    private func graphicsOutputPresentation(
        from frame: RDPGraphicsFrameSnapshot,
        displayedSurface: Surface
    ) throws -> RDPDecodedFramePresentation {
        guard let outputRect = frame.graphicsOutputRect else {
            return RDPDecodedFramePresentation(
                frame: frame,
                imageBuffer: try makePixelBuffer(surface: displayedSurface)
            )
        }
        let outputWidth = Int(outputRect.width)
        let outputHeight = Int(outputRect.height)
        guard outputWidth > 0, outputHeight > 0 else {
            throw RDPBitmapFrameDecodeError.invalidBitmapLayout
        }

        let isCovered = RDPGFXRect16(frame.destinationRect).contains(RDPGFXRect16(outputRect))
        var output = try takeGraphicsOutput(width: outputWidth, height: outputHeight, isCovered: isCovered)
        blit(displayedSurface, destinationRect: frame.destinationRect, to: &output)
        graphicsOutput = .composed(output)

        let regionRects = frame.regionRects.compactMap { clippedOutputRect($0, outputRect: outputRect) }
        let outputFrame = RDPGraphicsFrameSnapshot(
            frameID: frame.frameID,
            surfaceID: frame.surfaceID,
            codecID: RDPGFXCodecID.uncompressed,
            codecName: "graphics-output-bgra",
            videoCodec: frame.videoCodec,
            pixelFormat: frame.pixelFormat,
            graphicsOutputRect: outputRect,
            monitors: frame.monitors,
            monitorLayoutIssues: frame.monitorLayoutIssues,
            graphicsResetCount: frame.graphicsResetCount,
            surfaceRect: outputRect,
            destinationRect: outputRect,
            regionRects: regionRects.isEmpty ? [outputRect] : regionRects,
            encodedVideoData: Data(),
            contentKind: .bitmap
        )
        // The pixels go out only in the image buffer: a frame holding the output's
        // pixels too would make the next blit copy all of them first.
        return RDPDecodedFramePresentation(
            frame: outputFrame,
            imageBuffer: try makePixelBuffer(surface: output)
        )
    }

    /// The graphics output, taken like a surface so the blit writes in place; a new, black
    /// one when its size changed. A decoded picture is converted only if some of it stays.
    private func takeGraphicsOutput(width: Int, height: Int, isCovered: Bool) throws -> Surface {
        defer {
            graphicsOutput = nil
        }
        switch graphicsOutput {
        case let .composed(output)? where output.width == width && output.height == height:
            return output
        case let .decoded(picture)? where picture.width == width && picture.height == height && !isCovered:
            return try converted(picture)
        case .composed?, .decoded?, nil:
            return Surface(width: width, height: height, bytesPerRow: width * 4, data: Data(count: width * height * 4))
        }
    }

    private func bitmapSurface(from frame: RDPGraphicsFrameSnapshot) -> Surface? {
        guard let data = frame.decodedBitmapData,
              let bytesPerRow = frame.decodedBitmapBytesPerRow,
              frame.width > 0,
              frame.height > 0,
              bytesPerRow >= Int(frame.width) * 4,
              data.count >= bytesPerRow * Int(frame.height)
        else {
            return nil
        }
        return Surface(
            width: Int(frame.width),
            height: Int(frame.height),
            bytesPerRow: bytesPerRow,
            data: data
        )
    }

    private func blit(_ source: Surface, destinationRect: RDPFrameRect, to output: inout Surface) {
        let destinationX = Int(destinationRect.left)
        let destinationY = Int(destinationRect.top)
        guard destinationX < output.width, destinationY < output.height else {
            return
        }
        let width = min(source.width, output.width - destinationX)
        let height = min(source.height, output.height - destinationY)
        guard width > 0, height > 0 else {
            return
        }
        copy(
            source: source.data,
            sourceBytesPerRow: source.bytesPerRow,
            destination: &output.data,
            destinationBytesPerRow: output.bytesPerRow,
            sourceX: 0,
            sourceY: 0,
            destinationX: destinationX,
            destinationY: destinationY,
            width: width,
            height: height
        )
    }

    private func scaledSurface(_ surface: Surface, width: Int, height: Int) -> Surface {
        guard width > 0,
              height > 0,
              width != surface.width || height != surface.height
        else {
            return surface
        }
        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        surface.data.withUnsafeBytes { sourceBuffer in
            data.withUnsafeMutableBytes { destinationBuffer in
                guard let source = sourceBuffer.baseAddress,
                      let destination = destinationBuffer.baseAddress
                else {
                    return
                }
                for targetY in 0 ..< height {
                    let sourceY = min(surface.height - 1, targetY * surface.height / height)
                    let sourceRow = source.advanced(by: sourceY * surface.bytesPerRow)
                    let targetRow = destination.advanced(by: targetY * bytesPerRow)
                    for targetX in 0 ..< width {
                        let sourceX = min(surface.width - 1, targetX * surface.width / width)
                        targetRow.advanced(by: targetX * 4).copyMemory(
                            from: sourceRow.advanced(by: sourceX * 4),
                            byteCount: 4
                        )
                    }
                }
            }
        }
        return Surface(width: width, height: height, bytesPerRow: bytesPerRow, data: data)
    }

    /// The desktop has no alpha, whatever its surfaces hold in theirs.
    private func makePixelBuffer(surface: Surface) throws -> CVPixelBuffer {
        try rdpMakeBGRAPixelBuffer(
            width: surface.width,
            height: surface.height,
            copying: surface.data,
            bytesPerRow: surface.bytesPerRow,
            alpha: .opaque,
            pool: pixelBufferPool
        )
    }
}

private extension RDPFrameRect {
    /// The part of this rectangle inside `rect`, in its coordinates.
    func relative(to rect: RDPFrameRect) -> RDPFrameRect? {
        clippedOutputRect(self, outputRect: rect).map {
            RDPFrameRect(
                left: $0.left - rect.left,
                top: $0.top - rect.top,
                right: $0.right - rect.left,
                bottom: $0.bottom - rect.top
            )
        }
    }
}

private struct RDPVideoCopyRegion {
    var sourceX: Int
    var sourceY: Int
    var destinationX: Int
    var destinationY: Int
    var width: Int
    var height: Int
}

private extension [RDPVideoCopyRegion] {
    /// The smallest block of the decoded picture holding every region's source.
    var sourceBounds: CGRect? {
        guard let first else {
            return nil
        }
        return dropFirst().reduce(CGRect(x: first.sourceX, y: first.sourceY, width: first.width, height: first.height)) {
            $0.union(CGRect(x: $1.sourceX, y: $1.sourceY, width: $1.width, height: $1.height))
        }
    }
}

private func inferredSurfaceRect(from updateRect: RDPFrameRect, minimumWidth: Int, minimumHeight: Int) -> RDPFrameRect {
    RDPFrameRect(
        left: 0,
        top: 0,
        right: max(updateRect.right, updateRect.width, UInt16(clamping: minimumWidth)),
        bottom: max(updateRect.bottom, updateRect.height, UInt16(clamping: minimumHeight))
    )
}

/// `relative` says whether `regionRects` are relative to `updateRect` or in surface
/// coordinates (``RDPGraphicsFrameSnapshot/hasRelativeRegions``).
private func videoCopyRegions(
    updateRect: RDPFrameRect,
    regionRects: [RDPFrameRect],
    relative: Bool,
    sourceWidth: Int,
    sourceHeight: Int,
    surfaceWidth: Int,
    surfaceHeight: Int
) -> [RDPVideoCopyRegion] {
    let regions = regionRects.isEmpty
        ? [RDPFrameRect(left: 0, top: 0, right: updateRect.width, bottom: updateRect.height)]
        : regionRects
    return regions.compactMap { region in
        let sourceLeft: Int
        let sourceTop: Int
        let destinationLeft: Int
        let destinationTop: Int
        if relative || regionRects.isEmpty {
            sourceLeft = Int(region.left)
            sourceTop = Int(region.top)
            destinationLeft = Int(updateRect.left) + sourceLeft
            destinationTop = Int(updateRect.top) + sourceTop
        } else {
            sourceLeft = Int(region.left) - Int(updateRect.left)
            sourceTop = Int(region.top) - Int(updateRect.top)
            destinationLeft = Int(region.left)
            destinationTop = Int(region.top)
        }

        return clippedVideoCopyRegion(
            sourceLeft: sourceLeft,
            sourceTop: sourceTop,
            destinationLeft: destinationLeft,
            destinationTop: destinationTop,
            width: Int(region.width),
            height: Int(region.height),
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            surfaceWidth: surfaceWidth,
            surfaceHeight: surfaceHeight
        )
    }
}

private func clippedVideoCopyRegion(
    sourceLeft: Int,
    sourceTop: Int,
    destinationLeft: Int,
    destinationTop: Int,
    width: Int,
    height: Int,
    sourceWidth: Int,
    sourceHeight: Int,
    surfaceWidth: Int,
    surfaceHeight: Int
) -> RDPVideoCopyRegion? {
    let shiftX = max(0, -sourceLeft, -destinationLeft)
    let shiftY = max(0, -sourceTop, -destinationTop)
    let sourceX = sourceLeft + shiftX
    let sourceY = sourceTop + shiftY
    let destinationX = destinationLeft + shiftX
    let destinationY = destinationTop + shiftY
    let clippedWidth = min(
        width - shiftX,
        sourceWidth - sourceX,
        surfaceWidth - destinationX
    )
    let clippedHeight = min(
        height - shiftY,
        sourceHeight - sourceY,
        surfaceHeight - destinationY
    )
    guard clippedWidth > 0, clippedHeight > 0 else {
        return nil
    }
    return RDPVideoCopyRegion(
        sourceX: sourceX,
        sourceY: sourceY,
        destinationX: destinationX,
        destinationY: destinationY,
        width: clippedWidth,
        height: clippedHeight
    )
}

private func outputRegionRect(
    _ region: RDPFrameRect,
    updateRect: RDPFrameRect,
    relative: Bool,
    surfaceRect: RDPFrameRect
) -> RDPFrameRect? {
    let outputLeft = relative
        ? Int(surfaceRect.left) + Int(updateRect.left) + Int(region.left)
        : Int(surfaceRect.left) + Int(region.left)
    let outputTop = relative
        ? Int(surfaceRect.top) + Int(updateRect.top) + Int(region.top)
        : Int(surfaceRect.top) + Int(region.top)
    let outputRight = outputLeft + Int(region.width)
    let outputBottom = outputTop + Int(region.height)
    let clippedLeft = min(max(outputLeft, Int(surfaceRect.left)), Int(surfaceRect.right))
    let clippedTop = min(max(outputTop, Int(surfaceRect.top)), Int(surfaceRect.bottom))
    let clippedRight = min(max(outputRight, Int(surfaceRect.left)), Int(surfaceRect.right))
    let clippedBottom = min(max(outputBottom, Int(surfaceRect.top)), Int(surfaceRect.bottom))
    guard clippedRight > clippedLeft, clippedBottom > clippedTop else {
        return nil
    }
    return RDPFrameRect(
        left: UInt16(clippedLeft),
        top: UInt16(clippedTop),
        right: UInt16(clippedRight),
        bottom: UInt16(clippedBottom)
    )
}

private func scaledOutputRegionRect(
    _ rect: RDPFrameRect,
    sourceRect: RDPFrameRect,
    targetRect: RDPFrameRect
) -> RDPFrameRect {
    let sourceWidth = Int(sourceRect.width)
    let sourceHeight = Int(sourceRect.height)
    let targetWidth = Int(targetRect.width)
    let targetHeight = Int(targetRect.height)
    let relativeLeft = Int(rect.left) - Int(sourceRect.left)
    let relativeTop = Int(rect.top) - Int(sourceRect.top)
    let relativeRight = Int(rect.right) - Int(sourceRect.left)
    let relativeBottom = Int(rect.bottom) - Int(sourceRect.top)
    return RDPFrameRect(
        left: UInt16(Int(targetRect.left) + relativeLeft * targetWidth / sourceWidth),
        top: UInt16(Int(targetRect.top) + relativeTop * targetHeight / sourceHeight),
        right: min(
            targetRect.right,
            UInt16(Int(targetRect.left) + (relativeRight * targetWidth + sourceWidth - 1) / sourceWidth)
        ),
        bottom: min(
            targetRect.bottom,
            UInt16(Int(targetRect.top) + (relativeBottom * targetHeight + sourceHeight - 1) / sourceHeight)
        )
    )
}

private func clippedOutputRect(_ rect: RDPFrameRect, outputRect: RDPFrameRect) -> RDPFrameRect? {
    let left = max(rect.left, outputRect.left)
    let top = max(rect.top, outputRect.top)
    let right = min(rect.right, outputRect.right)
    let bottom = min(rect.bottom, outputRect.bottom)
    guard right > left, bottom > top else {
        return nil
    }
    return RDPFrameRect(left: left, top: top, right: right, bottom: bottom)
}

/// Converted pixels of a decoded picture's `width` x `height` block at (`x`, `y`).
private struct RDPDecodedBGRAImage {
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    var bytesPerRow: Int
    var data: Data
}

private final class RDPDecodedImageBufferConverter {
    private let ciContext = CIContext()
    /// Reused between pictures; allocating a frame's worth of pixels costs more than filling them.
    private var pixels = Data()

    /// The pixels of `imageBuffer` inside `bounds` (top-left origin, the whole picture by
    /// default) as packed BGRA rows. They are valid until the next call.
    func bgraData(from imageBuffer: CVImageBuffer, in bounds: CGRect? = nil) throws -> RDPDecodedBGRAImage {
        let pictureWidth = CVPixelBufferGetWidth(imageBuffer)
        let pictureHeight = CVPixelBufferGetHeight(imageBuffer)
        let bounds = bounds ?? CGRect(x: 0, y: 0, width: pictureWidth, height: pictureHeight)
        let x = Int(bounds.minX)
        let y = Int(bounds.minY)
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        guard width > 0, height > 0, x >= 0, y >= 0, x + width <= pictureWidth, y + height <= pictureHeight else {
            throw RDPBitmapFrameDecodeError.invalidBitmapLayout
        }
        let bytesPerRow = width * 4
        if pixels.count < bytesPerRow * height {
            pixels = Data(count: bytesPerRow * height)
        }

        if CVPixelBufferGetPixelFormatType(imageBuffer) == kCVPixelFormatType_32BGRA {
            try copyBGRARows(from: imageBuffer, x: x, y: y, width: width, height: height)
        } else {
            pixels.withUnsafeMutableBytes { buffer in
                guard let baseAddress = buffer.baseAddress else {
                    return
                }
                // Core Image puts the origin at the bottom left.
                ciContext.render(
                    CIImage(cvImageBuffer: imageBuffer),
                    toBitmap: baseAddress,
                    rowBytes: bytesPerRow,
                    bounds: CGRect(x: x, y: pictureHeight - y - height, width: width, height: height),
                    format: .BGRA8,
                    colorSpace: CGColorSpaceCreateDeviceRGB()
                )
            }
        }
        return RDPDecodedBGRAImage(x: x, y: y, width: width, height: height, bytesPerRow: bytesPerRow, data: pixels)
    }

    private func copyBGRARows(from imageBuffer: CVImageBuffer, x: Int, y: Int, width: Int, height: Int) throws {
        CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly)
        }
        guard let source = CVPixelBufferGetBaseAddress(imageBuffer) else {
            throw RDPBitmapFrameDecodeError.missingBaseAddress
        }
        let sourceBytesPerRow = CVPixelBufferGetBytesPerRow(imageBuffer)
        pixels.withUnsafeMutableBytes { buffer in
            guard let destination = buffer.baseAddress else {
                return
            }
            for row in 0 ..< height {
                memcpy(
                    destination.advanced(by: row * width * 4),
                    source.advanced(by: (y + row) * sourceBytesPerRow + x * 4),
                    width * 4
                )
            }
        }
    }
}

private func copy(
    source: Data,
    sourceBytesPerRow: Int,
    destination: inout Data,
    destinationBytesPerRow: Int,
    sourceX: Int,
    sourceY: Int,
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

/// Decodes and composes graphics frames in arrival order on a background queue.
/// `submitAndWait` returns once the frame has been presented, so callers can acknowledge
/// frames (MS-RDPEGFX RDPGFX_FRAME_ACKNOWLEDGE_PDU) only after they were decoded.
public final class RDPFrameDecodeQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "RDPKit.FrameDecode", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    // The decoder and compositor are only used on `queue`.
    private let decoder = RDPVideoToolboxFrameDecoder()
    private let videoCompositor = RDPDecodedVideoSurfaceCompositor()
    private let lock = NSLock()
    private var isCancelled = false
    private let shouldCancel: @Sendable () -> Bool
    private let onDecoded: @Sendable (
        RDPDecodedFramePresentation,
        Date,
        Date,
        RDPFrameDecodeTiming
    ) -> Void
    private let onDecodeFailed: @Sendable (Date, String) -> Void

    /// The handlers run on the queue's own thread.
    public init(
        shouldCancel: @escaping @Sendable () -> Bool,
        onDecoded: @escaping @Sendable (
            RDPDecodedFramePresentation,
            Date,
            Date,
            RDPFrameDecodeTiming
        ) -> Void,
        onDecodeFailed: @escaping @Sendable (Date, String) -> Void
    ) {
        self.shouldCancel = shouldCancel
        self.onDecoded = onDecoded
        self.onDecodeFailed = onDecodeFailed
        queue.setSpecific(key: queueKey, value: ())
    }

    public func submitAndWait(
        _ frame: RDPGraphicsFrameSnapshot,
        receivedAt: Date,
        shouldContinue: @escaping @Sendable () -> Bool
    ) -> RDPFrameDecodeCompletion {
        let processed = DispatchSemaphore(value: 0)
        let waiter = RDPFrameDecodeCompletionWaiter()
        queue.async { [self] in
            waiter.store(decode(frame, receivedAt: receivedAt))
            processed.signal()
        }
        while processed.wait(timeout: .now() + 0.1) == .timedOut {
            guard shouldContinue() else {
                return .cancelled
            }
        }
        return waiter.load() ?? .cancelled
    }

    /// Once this returns, neither callback runs again: a frame still decoding, which
    /// `submitAndWait` may already have given up on, finishes first. Called from a
    /// callback, it stops only the frames after this one.
    public func cancel() {
        lock.withLock {
            isCancelled = true
        }
        if DispatchQueue.getSpecific(key: queueKey) == nil {
            queue.sync {}
        }
    }

    private func decode(_ frame: RDPGraphicsFrameSnapshot, receivedAt: Date) -> RDPFrameDecodeCompletion {
        guard lock.withLock({ isCancelled }) == false, shouldCancel() == false else {
            return .cancelled
        }
        return autoreleasepool {
            let decodeStartedAt = Date()
            // The session reports these only once, with this frame, whether or not it decodes.
            decoder.discardSurfaces(frame.deletedSurfaceIDs)
            videoCompositor.forgetDeletedState(before: frame)
            do {
                if frame.contentKind == .surfaceCopy || frame.contentKind == .alpha {
                    if let presentation = try videoCompositor.presentation(applying: frame) {
                        let presentedAt = Date()
                        onDecoded(presentation, receivedAt, presentedAt, RDPFrameDecodeTiming(
                            samplePreparationMilliseconds: 0,
                            videoToolboxMilliseconds: 0,
                            imageConversionMilliseconds: 0,
                            totalMilliseconds: presentedAt.timeIntervalSince(decodeStartedAt) * 1000,
                            decodedPixelFormat: nil,
                            usesHardwareAcceleration: nil
                        ))
                    }
                    return .decoded
                }
                let decodedFrame = try decoder.decodeDetailed(frame)
                let decodedAt = Date()
                guard let presentation = try videoCompositor.presentation(
                    for: frame,
                    decodedImageBuffer: decodedFrame.imageBuffer
                ) else {
                    return .decoded
                }
                onDecoded(
                    presentation,
                    receivedAt,
                    decodedAt,
                    RDPFrameDecodeTiming(
                        samplePreparationMilliseconds: decodedFrame.samplePreparationMilliseconds,
                        videoToolboxMilliseconds: decodedFrame.videoToolboxMilliseconds,
                        imageConversionMilliseconds: decodedFrame.imageConversionMilliseconds,
                        totalMilliseconds: decodedAt.timeIntervalSince(decodeStartedAt) * 1000,
                        decodedPixelFormat: decodedFrame.decodedPixelFormat,
                        usesHardwareAcceleration: decodedFrame.usesHardwareAcceleration
                    )
                )
                return .decoded
            } catch {
                let errorDescription = String(describing: error)
                onDecodeFailed(receivedAt, errorDescription)
                return .failed(errorDescription: errorDescription)
            }
        }
    }
}
