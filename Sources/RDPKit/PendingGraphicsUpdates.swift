import Foundation

/// An update for the decoder, held until its RDPGFX frame ends.
enum RDPPendingGraphicsUpdate {
    case frame(RDPGraphicsFrameSnapshot)
    /// A frame mapped already: one for a surface deleted later in the frame, which shows nowhere.
    case resolved(RDPGraphicsFrameSnapshot)
    case deletedSurface(UInt16)
    /// One of the decoder's cache entries, evicted or refilled without it.
    case evictedCacheSlot(UInt16)

    var video: RDPGraphicsFrameSnapshot? {
        switch self {
        case let .frame(frame), let .resolved(frame):
            frame.contentKind == .video ? frame : nil
        case .deletedSurface, .evictedCacheSlot:
            nil
        }
    }

    /// The decoded pixels, encoded video and rectangles this holds: a copy holds a rectangle
    /// and a block for each of up to 65,535 destination points.
    var byteCount: Int {
        switch self {
        case let .frame(frame), let .resolved(frame):
            let bitmapBytes = frame.decodedBitmapData?.count ?? 0
            let videoBytes = frame.encodedVideoData.count
            let auxiliaryVideoBytes = frame.auxiliaryEncodedVideoData?.count ?? 0
            let regionRectCount = frame.regionRects.count + frame.auxiliaryRegionRects.count
            let regionBytes = regionRectCount * MemoryLayout<RDPFrameRect>.stride
            let copyBlockCount = frame.surfaceCopy?.blocks.count ?? 0
            let copyBlockBytes = copyBlockCount * MemoryLayout<RDPGraphicsSurfaceCopy.Block>.stride
            return bitmapBytes + videoBytes + auxiliaryVideoBytes + regionBytes + copyBlockBytes
        case .deletedSurface, .evictedCacheSlot:
            return 0
        }
    }

    /// Whether this is video for the surface that a staged copy can still take.
    func isVideo(surfaceID: UInt16) -> Bool {
        guard case let .frame(frame) = self else {
            return false
        }
        return frame.contentKind == .video && frame.surfaceID == surfaceID
    }

    /// The surface whose pixels this writes on the decoder.
    var writtenSurfaceID: UInt16? {
        switch self {
        case let .frame(frame), let .resolved(frame):
            guard let copy = frame.surfaceCopy else {
                return frame.surfaceID
            }
            guard case let .surface(surfaceID) = copy.destination else {
                return nil
            }
            return surfaceID
        case .deletedSurface, .evictedCacheSlot:
            return nil
        }
    }

    /// The surface whose pixels this copies on the decoder.
    var readSurfaceID: UInt16? {
        switch self {
        case let .frame(frame), let .resolved(frame):
            guard case let .surface(surfaceID)? = frame.surfaceCopy?.source else {
                return nil
            }
            return surfaceID
        case .deletedSurface, .evictedCacheSlot:
            return nil
        }
    }
}

/// The current RDPGFX frame's updates for the decoder. A frame can hold thousands of copies, so
/// what each of them asks about the others is counted once.
struct RDPPendingGraphicsUpdates {
    /// The copies of one surface's video that put it on another, with nothing else drawn there since.
    private struct Staging {
        var sourceID: UInt16
        var offset: RDPGFXOffset
        /// Where each access unit of the source is, and where its copy.
        var stagedIndices: [Int: Int] = [:]
    }

    /// By their places in wire order. What a deletion drops is gone at once: a frame can draw a
    /// surface, delete it and make it again any number of times.
    private var updates: [Int: RDPPendingGraphicsUpdate] = [:]
    private var nextIndex = 0
    /// The places of each surface's updates, and of the copies out of it to elsewhere.
    private var writes: [UInt16: [Int]] = [:]
    private var reads: [UInt16: Set<Int>] = [:]
    /// Video held from earlier frames for surfaces deleted in this one, which comes before the rest.
    private(set) var settledHeldVideo: [RDPPendingGraphicsUpdate] = []
    /// The video updates the server sent.
    private(set) var videoCount = 0
    private(set) var byteCount = 0
    /// Where the video of each surface is that a staged copy can still take.
    private var videoIndices: [UInt16: [Int]] = [:]
    /// The regions of that video, once asked for.
    private var videoRegions: [UInt16: [RDPGFXRect16]] = [:]
    private var stagings: [UInt16: Staging] = [:]
    /// The staged video that may lack some of the regions of the video it copies, and where that is.
    private var partIndices: [Int: Int] = [:]
    /// The access units the staged copies have carried so far.
    private var stagedUnitCount = 0

    var inWireOrder: [RDPPendingGraphicsUpdate] {
        (0 ..< nextIndex).compactMap { updates[$0] }
    }

    var count: Int {
        updates.count
    }

    mutating func append(_ update: RDPPendingGraphicsUpdate) {
        if let video = update.video, update.isVideo(surfaceID: video.surfaceID) {
            videoIndices[video.surfaceID, default: []].append(nextIndex)
            videoRegions[video.surfaceID] = nil
        }
        let writtenSurfaceID = update.writtenSurfaceID
        if let writtenSurfaceID {
            stagings[writtenSurfaceID] = nil
            writes[writtenSurfaceID, default: []].append(nextIndex)
        }
        if let surfaceID = update.readSurfaceID, surfaceID != writtenSurfaceID {
            // What a later copy added to the staged video before this one, this one would read too.
            stagings[surfaceID] = nil
            reads[surfaceID, default: []].insert(nextIndex)
        }
        add(update, 1)
        updates[nextIndex] = update
        nextIndex += 1
    }

    private mutating func add(_ update: RDPPendingGraphicsUpdate, _ sign: Int) {
        // Staged video shares its bytes with the server's.
        guard update.video?.stagingSurfaceID == nil else {
            return
        }
        videoCount += update.video == nil ? 0 : sign
        byteCount += sign * update.byteCount
    }

    func hasVideo(ofSurface surfaceID: UInt16) -> Bool {
        videoIndices[surfaceID] != nil
    }

    /// The areas of a surface its video writes.
    mutating func videoRegions(ofSurface surfaceID: UInt16) -> [RDPGFXRect16] {
        if let regions = videoRegions[surfaceID] {
            return regions
        }
        let regions = (videoIndices[surfaceID] ?? []).flatMap { updates[$0]?.video?.videoSurfaceRegions ?? [] }.map(RDPGFXRect16.init)
        videoRegions[surfaceID] = regions
        return regions
    }

    // MARK: Staged video

    /// What puts the source's video on the copy's destination by itself: each access unit once,
    /// with the regions of all its copies. Nil when that does not do. The decoder decodes a unit at
    /// one offset, and none left of or above the surface, after the one before it: `update` is the
    /// last it gets there.
    ///
    /// A frame can hold thousands of copies, each over 64 access units of 1,024 regions, so they
    /// carry at most `maximumPendingGraphicsUpdateCount` units in all, whether they place a unit or
    /// add regions to one: past that, thousands of copies to one surface or to thousands held the
    /// session thread for minutes and their regions took gigabytes.
    mutating func stagedCopy(_ copy: RDPGFXSurfaceToSurfacePDU, after update: Int?) throws -> RDPStagedVideoCopy? {
        guard copy.sourceSurfaceID != copy.destinationSurfaceID,
              let indices = videoIndices[copy.sourceSurfaceID],
              let point = copy.destinationPoints.first,
              copy.destinationPoints.allSatisfy({ $0 == point })
        else {
            return nil
        }
        let offset = RDPGFXOffset(x: Int(point.x) - Int(copy.sourceRect.left), y: Int(point.y) - Int(copy.sourceRect.top))
        var staging = Staging(sourceID: copy.sourceSurfaceID, offset: offset)
        if let last = stagings[copy.destinationSurfaceID], last.sourceID == staging.sourceID, last.offset == offset {
            staging = last
        }
        var staged = RDPStagedVideoCopy(surfaceID: copy.destinationSurfaceID, sourceID: copy.sourceSurfaceID, offset: offset)
        var lastUpdate = update
        for index in indices {
            guard case let .frame(video)? = updates[index], let place = video.videoUpdate else {
                return nil
            }
            // Not even a keyframe decodes twice, at another offset or over what was drawn since.
            let isPlaced = staging.stagedIndices[index] != nil
            guard isPlaced || place.number > lastUpdate ?? 0 && place.continuesStream(after: lastUpdate) else {
                return nil
            }
            guard stagedUnitCount < RDPClientConnection.maximumPendingGraphicsUpdateCount else {
                throw RDPConnectionError.protocolViolation(
                    "server sent staged video copies of more than \(RDPClientConnection.maximumPendingGraphicsUpdateCount) access units without ending the frame"
                )
            }
            stagedUnitCount += 1
            if var unit = stagedVideoCopy(of: video, sourceRect: copy.sourceRect, offset: offset, surfaceID: copy.destinationSurfaceID) {
                unit.videoUpdate?.isDecodable = true
                let isWhole = video.stagingSurfaceID == nil && copy.sourceRect.contains(RDPGFXRect16(video.destinationRect))
                staged.units.append(.init(index: index, stagedIndex: staging.stagedIndices[index], frame: unit, isWhole: isWhole))
            } else if !isPlaced {
                // The decoder would miss this one.
                return nil
            }
            lastUpdate = place.number
        }
        staged.lastUpdate = lastUpdate ?? 0
        return staged
    }

    /// Puts the video of a staged copy among the updates.
    mutating func place(_ copy: RDPStagedVideoCopy) {
        var staging = stagings[copy.surfaceID] ?? Staging(sourceID: copy.sourceID, offset: copy.offset)
        if staging.sourceID != copy.sourceID || staging.offset != copy.offset {
            staging = Staging(sourceID: copy.sourceID, offset: copy.offset)
        }
        for unit in copy.units {
            let stagedIndex = unit.stagedIndex ?? nextIndex
            var frame = unit.frame
            frame.isPartOfVideo = !unit.isWhole
            if unit.stagedIndex == nil {
                append(.frame(frame))
                staging.stagedIndices[unit.index] = stagedIndex
            } else if case var .frame(first)? = updates[stagedIndex] {
                first.regionRects = (first.regionRects + frame.regionRects)
                    .boundedVideoRegions(within: first.destinationRect)
                first.auxiliaryRegionRects = (first.auxiliaryRegionRects + frame.auxiliaryRegionRects)
                    .boundedVideoRegions(within: first.destinationRect)
                first.isPartOfVideo = first.isPartOfVideo && frame.isPartOfVideo
                frame = first
                updates[stagedIndex] = .frame(first)
                videoRegions[copy.surfaceID] = nil
            }
            partIndices[stagedIndex] = frame.isPartOfVideo ? unit.index : nil
        }
        stagings[copy.surfaceID] = staging
    }

    /// Notes which staged video has all the regions of the video it copies, once the frame ends. If
    /// that is gone with its surface, it stays noted as a part, which is only slower to show.
    mutating func notePartsOfStagedVideo() {
        for (stagedIndex, index) in partIndices.sorted(by: { $0.key < $1.key }) {
            guard case var .frame(staged)? = updates[stagedIndex], case let .frame(video)? = updates[index] else {
                continue
            }
            staged.isPartOfVideo = video.isPartOfVideo || isPart(staged, of: video)
            updates[stagedIndex] = .frame(staged)
        }
    }

    // MARK: Deletion

    /// Drops the updates writing a surface that is about to go, unless a later copy reads them:
    /// those become what `resolve` makes of them. `held` is its video from before the frame.
    mutating func settle(
        beforeDeleting surfaceID: UInt16,
        held: [RDPPendingGraphicsUpdate],
        resolve: (RDPPendingGraphicsUpdate) -> RDPPendingGraphicsUpdate?
    ) {
        let lastRead = reads.removeValue(forKey: surfaceID)?.max()
        for index in writes.removeValue(forKey: surfaceID) ?? [] {
            guard let update = updates.removeValue(forKey: index) else {
                continue
            }
            add(update, -1)
            if let lastRead, index < lastRead, let settled = resolve(update) {
                add(settled, 1)
                updates[index] = settled
            } else if let sourceID = update.readSurfaceID {
                reads[sourceID]?.remove(index)
            }
        }
        if lastRead != nil {
            settledHeldVideo += held.compactMap(resolve)
        }
        videoIndices[surfaceID] = nil
        videoRegions[surfaceID] = nil
        stagings[surfaceID] = nil
    }
}

struct RDPGFXOffset: Equatable {
    var x: Int
    var y: Int
}

/// A copy of a staging surface's video, as updates of the surface it goes to.
struct RDPStagedVideoCopy {
    struct Unit {
        /// Where the access unit is among the frame's updates, and where an earlier copy put it.
        var index: Int
        var stagedIndex: Int?
        /// The part this copy takes along.
        var frame: RDPGraphicsFrameSnapshot
        var isWhole: Bool
    }

    var surfaceID: UInt16
    var sourceID: UInt16
    var offset: RDPGFXOffset
    var units: [Unit] = []
    /// The last video update the decoder has on the surface then.
    var lastUpdate = 0
}

/// The most region rectangles a video update keeps; see `boundedVideoRegions(within:)`.
let rdpMaximumVideoRegionCount = 1_024

extension [RDPFrameRect] {
    /// These regions of a video update at `destinationRect`, or their bounding box when there
    /// are more than `rdpMaximumVideoRegionCount` of them or they cover the update more than
    /// four times over. Applying regions takes time in their count and in the area they cover,
    /// which a server could otherwise make as large as a PDU allows; servers' regions cover
    /// each pixel about once. Regions relative to the update and regions in surface
    /// coordinates both end within its right and bottom edges.
    func boundedVideoRegions(within destinationRect: RDPFrameRect) -> [RDPFrameRect] {
        let right = Int(destinationRect.right)
        let bottom = Int(destinationRect.bottom)
        let coveredArea = reduce(0) { area, region in
            area + Swift.max(0, Swift.min(Int(region.right), right) - Int(region.left))
                * Swift.max(0, Swift.min(Int(region.bottom), bottom) - Int(region.top))
        }
        let updateArea = Int(destinationRect.width) * Int(destinationRect.height)
        guard count > rdpMaximumVideoRegionCount || coveredArea > 4 * updateArea, let bounds = boundingRect else {
            return self
        }
        return [bounds]
    }
}

/// `video`'s regions inside `sourceRect`, as an update of another surface, moved by `offset`.
/// gnome-remote-desktop encodes video into an unmapped staging surface, then copies each
/// region rectangle to the mapped surface with a SurfaceToSurface of its own (gnome fixture,
/// sequence 143-144; blit_surface_to_surface in grd-rdp-dvc-graphics-pipeline.c). The
/// decoder never gets the staging surface, so the destination's decoder gets the access
/// unit instead, and with every one of them stays in step with the staging surface's.
func stagedVideoCopy(
    of video: RDPGraphicsFrameSnapshot,
    sourceRect: RDPGFXRect16,
    offset: RDPGFXOffset,
    surfaceID: UInt16
) -> RDPGraphicsFrameSnapshot? {
    guard let destinationRect = video.destinationRect.moved(by: offset),
          var staged = stagedVideoCopy(of: video, sourceRect: sourceRect, surfaceID: surfaceID)
    else {
        return nil
    }
    staged.destinationRect = destinationRect
    return staged
}

/// The same, still where `video` is: the regions do not depend on the offset.
private func stagedVideoCopy(
    of video: RDPGraphicsFrameSnapshot,
    sourceRect: RDPGFXRect16,
    surfaceID: UInt16
) -> RDPGraphicsFrameSnapshot? {
    let update = video.destinationRect
    let relative = video.hasRelativeRegions
    // The copied part of each region, relative to the update, which moves with it.
    func copied(_ regions: [RDPFrameRect]) -> [RDPFrameRect] {
        regions.compactMap { region in
            let region = video.surfaceRegion(region, relative: relative)
            let left = max(Int(region.left), Int(sourceRect.left), Int(update.left)) - Int(update.left)
            let top = max(Int(region.top), Int(sourceRect.top), Int(update.top)) - Int(update.top)
            let right = min(Int(region.right), Int(sourceRect.right), Int(update.right)) - Int(update.left)
            let bottom = min(Int(region.bottom), Int(sourceRect.bottom), Int(update.bottom)) - Int(update.top)
            guard right > left, bottom > top else {
                return nil
            }
            return RDPFrameRect(left: UInt16(left), top: UInt16(top), right: UInt16(right), bottom: UInt16(bottom))
        }
    }
    let regions = copied(video.regionRects.isEmpty && video.auxiliaryRegionRects.isEmpty
        ? [RDPFrameRect(left: 0, top: 0, right: update.width, bottom: update.height)]
        : video.regionRects)
    let auxiliaryRegions = copied(video.auxiliaryRegionRects)
    guard !(regions + auxiliaryRegions).isEmpty else {
        return nil
    }
    var staged = video
    staged.surfaceID = surfaceID
    staged.stagingSurfaceID = video.surfaceID
    staged.surfaceRect = nil
    staged.mappedOutputRect = nil
    staged.windowMapping = nil
    staged.regionRects = regions
    staged.auxiliaryRegionRects = auxiliaryRegions
    return staged
}

/// Whether `staged`, copied out of `video`, lacks some of its regions.
private func isPart(_ staged: RDPGraphicsFrameSnapshot, of video: RDPGraphicsFrameSnapshot) -> Bool {
    let updateRect = RDPGFXRect16(video.destinationRect)
    guard let whole = stagedVideoCopy(of: video, sourceRect: updateRect, surfaceID: staged.surfaceID) else {
        return false
    }
    func lacks(_ regions: [RDPFrameRect], of wholeRegions: [RDPFrameRect]) -> Bool {
        guard regions != wholeRegions else {
            return false
        }
        // Servers copy each region by itself, or several in one. Cutting a thousand rectangles
        // out of a thousand, for each of thousands of copies, would take minutes.
        guard regions.count * wholeRegions.count <= 1 << 14 else {
            return true
        }
        let left = wholeRegions.map(RDPGFXRect16.init).subtracting(regions.map(RDPGFXRect16.init), limit: 1 << 10)
        return left?.isEmpty != true
    }
    return lacks(staged.regionRects, of: whole.regionRects)
        || lacks(staged.auxiliaryRegionRects, of: whole.auxiliaryRegionRects)
}

private extension RDPFrameRect {
    /// Nil when that takes it out of 16-bit coordinates.
    func moved(by offset: RDPGFXOffset) -> RDPFrameRect? {
        guard let left = UInt16(exactly: Int(left) + offset.x),
              let top = UInt16(exactly: Int(top) + offset.y),
              let right = UInt16(exactly: Int(right) + offset.x),
              let bottom = UInt16(exactly: Int(bottom) + offset.y)
        else {
            return nil
        }
        return RDPFrameRect(left: left, top: top, right: right, bottom: bottom)
    }
}
