import Foundation

/// Graphics output: the RDPGFX channel ([MS-RDPEGFX] 3.2.5) and fast-path or
/// slow-path updates to the primary surface ([MS-RDPBCGR] 3.2.5.9).
///
/// ZGFX and segment errors break the decompressor history and end the session.
/// A PDU that fails to decode ends a capture run; a live session records it,
/// skips it and still acknowledges the frame so the server keeps sending.
extension RDPClientConnection {
    /// Video updates one frame may hold before its EndFrame; past this the
    /// server is not ending its frames.
    static let maximumPendingVideoFrameCount = 64
    /// The same for copies, which servers send one per rectangle, and for the access units a
    /// frame's staged video copies carry.
    static let maximumPendingGraphicsUpdateCount = 4_096
    /// The bytes they may hold, in desktops of 32-bit pixels: a copy can list 65,535 points and
    /// holds six times their bytes on the wire. A Demand Active can set a desktop of 1 GiB
    /// (`acceptsDesktopSize`), so they also hold no more than all RDPGFX surfaces may.
    static let maximumPendingGraphicsDesktopCount = 16

    func openGraphicsPipeline(channelID: UInt32) throws {
        graphicsChannelID = channelID
        graphicsDecoder = RDPGFXServerTransportDecoder()
        // A new pipeline starts without surfaces or cache; the previous one's are gone.
        discardPendingGraphicsUpdates()
        deletedGraphicsSurfaceIDs.formUnion(graphicsCompositor?.surfaceIDs ?? [])
        evictedGraphicsCacheSlots.formUnion(graphicsCompositor?.decoderCacheSlots ?? [])
        graphicsCompositor = nil
        // Its ClearCodec streams start over too: from sequence number 0, without the old
        // glyphs and V-Bars ([MS-RDPEGFX] 2.2.4.1).
        clearCodec = RDPClearCodecDecoder()
        graphicsFrameTracker = RDPGFXLogicalFrameTracker()
        // totalFramesDecoded counts from the channel's creation ([MS-RDPEGFX] 2.2.2.13).
        graphicsFramesDecoded = 0
        graphicsFramesCaptured = 0
        startPhase()
        let advertise = RDPGFXCapsAdvertisePDU(capabilitySets: configuration.graphicsCapabilityProfile.capabilitySets)
        report.rdpGraphicsCapsAdvertiseHex = try sendDynamicChannelData(advertise.encoded(), channelID: channelID)
            .rdpHexString
    }

    func handleGraphicsMessage(_ payload: Data, packet: Data) throws {
        let messages: [RDPGFXHeader]
        do {
            messages = try graphicsDecoder.decodeGraphicsMessages(from: payload)
        } catch {
            recordGraphicsFailure(packet: packet, payload: payload, messages: [], index: nil)
            throw error
        }
        if report.rdpGraphicsResponseType == nil, let first = messages.first {
            report.rdpGraphicsResponseHex = packet.rdpHexString
            report.rdpGraphicsResponseType = first.typeName
        }
        if graphicsCompositor != nil {
            recordGraphicsUpdatePacket(packet)
        }

        for (index, message) in messages.enumerated() where !sessionEnded {
            // A cancelled session stops between PDUs, not only at the next receive: a debug
            // build can take seconds over one message.
            try callbacks.throwIfCancelledWithoutPolling()
            if message.commandID == RDPGFXCommandID.capsConfirm {
                try confirmGraphicsCapabilities(message)
                continue
            }
            // Nothing but CapsConfirm is valid before it ([MS-RDPEGFX] 3.2.5.2).
            guard let compositor = graphicsCompositor else {
                continue
            }
            var endedFrameID: UInt32?
            var isMappedOutsideFrame = false
            do {
                endedFrameID = try processGraphicsMessage(message, compositor: compositor)
                isMappedOutsideFrame = message.mapsSurface && graphicsFrameTracker.activeFrameID == nil
            } catch {
                // A decode cancelling stopped is no decode error.
                try callbacks.throwIfCancelledWithoutPolling()
                recordGraphicsFailure(packet: packet, payload: payload, messages: messages, index: index)
                if targetFrameCount != nil {
                    throw error
                }
                appendWarning(code: "graphics-decode-error", message: "\(message.typeName): \(error)")
                if message.commandID == RDPGFXCommandID.endFrame {
                    endedFrameID = try? RDPGFXEndFramePDU.parse(from: message).frameID
                }
            }
            if let endedFrameID {
                try finishGraphicsFrame(endedFrameID)
            } else if isMappedOutsideFrame {
                try showMappedSurfaces()
            }
        }
    }

    private func confirmGraphicsCapabilities(_ message: RDPGFXHeader) throws {
        guard let confirm = try RDPGFXCapsConfirmPDU.parse(from: message) else {
            return
        }
        report.rdpGraphicsSelectedCapabilityVersion = confirm.capabilitySet.version
        report.rdpGraphicsSelectedCapabilityFlags = confirm.capabilitySet.flags
        let advertised = configuration.graphicsCapabilityProfile.capabilitySets.map(\.version)
        guard advertised.contains(confirm.capabilitySet.version) else {
            throw RDPConnectionError.protocolViolation(
                "server confirmed an RDPGFX capability version that the client did not advertise"
            )
        }
        deletedGraphicsSurfaceIDs.formUnion(graphicsCompositor?.surfaceIDs ?? [])
        evictedGraphicsCacheSlots.formUnion(graphicsCompositor?.decoderCacheSlots ?? [])
        graphicsCompositor = RDPGFXSurfaceCompositor(
            capabilitySet: confirm.capabilitySet,
            outputWidth: desktopWidth,
            outputHeight: desktopHeight,
            isCancelled: callbacks.isCancelledWithoutPolling
        )
        startPhase(awaitingFrame: true)
    }

    /// Applies one RDPGFX PDU; returns the frame ID when it ends a frame.
    private func processGraphicsMessage(_ message: RDPGFXHeader, compositor: RDPGFXSurfaceCompositor) throws -> UInt32? {
        try graphicsFrameTracker.track(message)
        let messageLimit = recordedGraphicsMessageLimit(targetFrameCount: targetFrameCount)
        if report.rdpGraphicsUpdateMessages.hasRoom(limit: messageLimit),
           let summary = try? RDPGFXMessageSummary.summarize(message, includeVideoDetails: targetFrameCount != nil)
        {
            report.rdpGraphicsUpdateMessages.appendIfRoom(summary, limit: messageLimit)
        }
        if message.commandID == RDPGFXCommandID.deleteSurface {
            try settlePendingGraphicsUpdates(
                beforeDeleting: RDPGFXDeleteSurfacePDU.parse(from: message).surfaceID,
                compositor: compositor
            )
        }
        try giveDecoderVideo(copiedBy: message, compositor: compositor)
        let decoderUpdate = try compositor.process(message, clearCodec: clearCodec)
        // No PDU both evicts one of the decoder's cache entries and copies.
        for slot in compositor.takeEvictedDecoderCacheSlots() {
            try appendPendingGraphicsUpdate(.evictedCacheSlot(slot))
        }
        if var decoderUpdate {
            decoderUpdate.frameID = graphicsFrameTracker.activeFrameID
            try appendPendingGraphicsUpdate(.frame(decoderUpdate))
        }

        switch message.commandID {
        case RDPGFXCommandID.wireToSurface1:
            // Video the decoder drops leaves the surface's pixels as they were, on both sides.
            if let frame = try videoFrame(RDPGFXWireToSurface1PDU.parse(from: message), compositor: compositor),
               !compositor.decoderDropsVideo(frame)
            {
                try appendPendingGraphicsUpdate(.frame(frame))
                compositor.noteVideo(frame)
            }
        case RDPGFXCommandID.deleteSurface:
            // A surface created later with the same ID must not inherit its decoder state.
            try appendPendingGraphicsUpdate(.deletedSurface(RDPGFXDeleteSurfacePDU.parse(from: message).surfaceID))
        case RDPGFXCommandID.surfaceToSurface:
            let copy = try RDPGFXSurfaceToSurfacePDU.parse(from: message)
            let copiesStagedVideo = !compositor.isOnDecoder(surfaceID: copy.sourceSurfaceID)
                && copy.sourceSurfaceID != copy.destinationSurfaceID
                && pendingGraphicsUpdates.hasVideo(ofSurface: copy.sourceSurfaceID)
            if copiesStagedVideo {
                try appendPendingGraphicsUpdate(.stagedVideoCopy(copy))
            }
        case RDPGFXCommandID.endFrame:
            return try RDPGFXEndFramePDU.parse(from: message).frameID
        case RDPGFXCommandID.resetGraphics:
            displayLayouts.noteResetGraphics(
                outputRect: compositor.outputRect(),
                monitors: compositor.monitors,
                issues: compositor.monitorLayoutIssues
            )
            try updateRemoteAppPrimaryPlace()
        default:
            break
        }
        return nil
    }

    /// The decoder gets a surface it did not need so far when the server copies video out of it
    /// that no staged copy brings.
    private func giveDecoderVideo(copiedBy message: RDPGFXHeader, compositor: RDPGFXSurfaceCompositor) throws {
        let surfaceID: UInt16
        let rect: RDPGFXRect16
        var copy: RDPGFXSurfaceToSurfacePDU?
        switch message.commandID {
        case RDPGFXCommandID.surfaceToSurface:
            let surfaceCopy = try RDPGFXSurfaceToSurfacePDU.parse(from: message)
            (surfaceID, rect) = (surfaceCopy.sourceSurfaceID, surfaceCopy.sourceRect)
            copy = surfaceCopy
        case RDPGFXCommandID.surfaceToCache:
            let cacheCopy = try RDPGFXSurfaceToCachePDU.parse(from: message)
            (surfaceID, rect) = (cacheCopy.surfaceID, cacheCopy.sourceRect)
        default:
            return
        }
        guard !compositor.isOnDecoder(surfaceID: surfaceID) else {
            return
        }
        let video = pendingGraphicsUpdates.video(ofSurface: surfaceID)
        let isStaged = copy.map { isStaged($0, video: video) } == true
        compositor.giveDecoderVideo(
            copiedFrom: surfaceID,
            in: rect,
            stagedRegions: isStaged ? pendingGraphicsUpdates.videoRegions(ofSurface: surfaceID) : [],
            pendingVideo: video + pendingGraphicsUpdates.stagedVideo(copiedTo: surfaceID)
        )
    }

    /// Whether a staged copy brings the frame's `video` everywhere `copy` puts it: the decoder of
    /// another surface can place an access unit at one offset, and at none left of or above it.
    private func isStaged(_ copy: RDPGFXSurfaceToSurfacePDU, video: [RDPGraphicsFrameSnapshot]) -> Bool {
        guard copy.sourceSurfaceID != copy.destinationSurfaceID,
              let point = copy.destinationPoints.first,
              copy.destinationPoints.allSatisfy({ $0 == point }),
              video.allSatisfy({ $0.destinationRect.moved(copying: copy.sourceRect, to: point) != nil })
        else {
            return false
        }
        for case let .stagedVideoCopy(first) in pendingGraphicsUpdates.inWireOrder
            where first.sourceSurfaceID == copy.sourceSurfaceID && first.destinationSurfaceID == copy.destinationSurfaceID
        {
            // All of them so far are at the first one's offset.
            guard let firstPoint = first.destinationPoints.first else {
                continue
            }
            return Int(firstPoint.x) - Int(first.sourceRect.left) == Int(point.x) - Int(copy.sourceRect.left)
                && Int(firstPoint.y) - Int(first.sourceRect.top) == Int(point.y) - Int(copy.sourceRect.top)
        }
        return true
    }

    func appendPendingGraphicsUpdate(_ update: RDPPendingGraphicsUpdate) throws {
        if update.video != nil {
            guard pendingGraphicsUpdates.videoCount < Self.maximumPendingVideoFrameCount else {
                throw RDPConnectionError.protocolViolation(
                    "server sent more than \(Self.maximumPendingVideoFrameCount) video updates without ending the frame"
                )
            }
        }
        guard pendingGraphicsUpdates.inWireOrder.count < Self.maximumPendingGraphicsUpdateCount else {
            throw RDPConnectionError.protocolViolation(
                "server sent more than \(Self.maximumPendingGraphicsUpdateCount) updates without ending the frame"
            )
        }
        let byteCount = pendingGraphicsUpdates.byteCount + update.byteCount
        let desktopsByteCount = Self.maximumPendingGraphicsDesktopCount * Int(desktopWidth) * Int(desktopHeight) * 4
        let maximumByteCount = min(desktopsByteCount, RDPGFXSurfaceCompositor.maximumSurfaceByteCount)
        guard byteCount <= maximumByteCount else {
            let bound = maximumByteCount < desktopsByteCount
                ? "\(maximumByteCount) bytes"
                : "\(Self.maximumPendingGraphicsDesktopCount) desktops"
            throw RDPConnectionError.protocolViolation("server sent more than \(bound) of updates without ending the frame")
        }
        pendingGraphicsUpdates.append(update)
    }

    /// Settles what is queued for a surface the server is deleting, while it is still there.
    /// Staged copies to or from it take their video now. The updates writing it that no
    /// later copy reads have nowhere to go; the others are mapped as the surface is now.
    private func settlePendingGraphicsUpdates(beforeDeleting surfaceID: UInt16, compositor: RDPGFXSurfaceCompositor) throws {
        let updates = try expandingStagedVideoCopies(pendingGraphicsUpdates.inWireOrder) {
            $0.sourceSurfaceID == surfaceID || $0.destinationSurfaceID == surfaceID
        }
        var settled = heldVideo(
            ofSurfaces: [surfaceID],
            before: updates,
            frameID: graphicsFrameTracker.activeFrameID,
            compositor: compositor
        ) + updates
        var isReadLater = false
        for index in settled.indices.reversed() {
            let update = settled[index]
            if update.writes(surfaceID: surfaceID) {
                if isReadLater, let mapped = mapped(update, compositor: compositor) {
                    settled[index] = mapped
                } else {
                    settled.remove(at: index)
                }
            } else if update.reads(surfaceID: surfaceID) {
                isReadLater = true
            }
        }
        pendingGraphicsUpdates = RDPPendingGraphicsUpdates(settled)
    }

    /// Drops the queued updates, keeping the deletions and evictions for the next snapshot.
    private func discardPendingGraphicsUpdates() {
        for update in pendingGraphicsUpdates.inWireOrder {
            switch update {
            case let .deletedSurface(surfaceID):
                deletedGraphicsSurfaceIDs.insert(surfaceID)
            case let .evictedCacheSlot(slot):
                evictedGraphicsCacheSlots.insert(slot)
            case .frame, .resolved, .stagedVideoCopy:
                break
            }
        }
        pendingGraphicsUpdates = RDPPendingGraphicsUpdates()
        stagedVideoExpansionCount = 0
    }

    /// The ended frame's snapshots: the decoder's updates in wire order, then the bitmap
    /// snapshots, as other codecs' updates follow the video they were drawn over. Each one
    /// names the surfaces deleted and the decoder's cache entries evicted before it.
    private func endedFrameSnapshots(frameID: UInt32?) throws -> [RDPGraphicsFrameSnapshot] {
        guard let compositor = graphicsCompositor else {
            return []
        }
        var frames: [RDPGraphicsFrameSnapshot] = []
        func append(_ frame: RDPGraphicsFrameSnapshot) {
            var frame = frame
            frame.deletedSurfaceIDs = deletedGraphicsSurfaceIDs.sorted()
            frame.evictedCacheSlots = evictedGraphicsCacheSlots.sorted()
            deletedGraphicsSurfaceIDs = []
            evictedGraphicsCacheSlots = []
            frames.append(frame)
        }
        let updates = try expandingStagedVideoCopies(pendingGraphicsUpdates.inWireOrder)
        let heldVideo = heldVideo(ofSurfaces: compositor.surfaceIDs, before: updates, frameID: frameID, compositor: compositor)
        // Alpha follows the video it is for; `makeFrames` hands out the rest with its colour.
        let alphaUpdates = compositor.takeAlphaFrames(frameID: frameID).map(RDPPendingGraphicsUpdate.frame)
        for update in heldVideo + updates + alphaUpdates {
            switch mapped(update, compositor: compositor) {
            case let .resolved(frame)?:
                append(frame)
            case let .deletedSurface(surfaceID)?:
                deletedGraphicsSurfaceIDs.insert(surfaceID)
            case let .evictedCacheSlot(slot)?:
                evictedGraphicsCacheSlots.insert(slot)
            case .frame?, .stagedVideoCopy?, nil:
                break
            }
        }
        compositor.makeFrames(frameID: frameID).forEach(append)
        for redraw in compositor.takeRedrawFrames(frameID: frameID) {
            if case let .resolved(frame)? = mapped(.frame(redraw), compositor: compositor) {
                append(frame)
            }
        }
        // A surface shows once with all the frame drew on it ([MS-RDPEGFX] 3.3.5.12), as each of
        // up to thousands of copies would else compose a picture. Video completes none, as it may
        // fail to decode, and the desktop's shows by itself, as the decoder's own picture.
        var completedSurfaceIDs: Set<UInt16> = []
        for index in frames.indices.reversed() {
            let frame = frames[index]
            if frame.contentKind != .video || frame.windowMapping != nil, completedSurfaceIDs.contains(frame.surfaceID) {
                frames[index].isCompletedLaterInFrame = true
            }
            if frame.contentKind != .video, frame.surfaceCopy.map({ $0.destination == .surface(frame.surfaceID) }) ?? true {
                completedSurfaceIDs.insert(frame.surfaceID)
            }
            // What came before it was drawn on another surface.
            completedSurfaceIDs.subtract(frame.deletedSurfaceIDs)
        }
        return frames
    }

    /// The video from before the decoder held these surfaces that it gets now, ahead of
    /// `updates`. Only the last picture of each surface's video shows.
    private func heldVideo(
        ofSurfaces surfaceIDs: [UInt16],
        before updates: [RDPPendingGraphicsUpdate],
        frameID: UInt32?,
        compositor: RDPGFXSurfaceCompositor
    ) -> [RDPPendingGraphicsUpdate] {
        var heldVideo: [RDPPendingGraphicsUpdate] = []
        for surfaceID in surfaceIDs {
            var held = compositor.takeHeldVideo(surfaceID: surfaceID)
            for index in held.indices {
                held[index].frameID = frameID
                held[index].isCompletedLaterInFrame = index < held.count - 1
                    || updates.contains { $0.isVideo(surfaceID: surfaceID) }
            }
            heldVideo += held.map(RDPPendingGraphicsUpdate.frame)
        }
        return heldVideo
    }

    /// A queued frame mapped to the output, or to a window, as the surfaces are now; nil for
    /// video its surface's decoder does not take, which waits until it does if it can. Anything
    /// else stays as it is.
    private func mapped(_ update: RDPPendingGraphicsUpdate, compositor: RDPGFXSurfaceCompositor) -> RDPPendingGraphicsUpdate? {
        guard case let .frame(frame) = update else {
            return update
        }
        guard frame.contentKind != .video || compositor.decoderTakesVideo(frame) else {
            compositor.holdVideo(frame)
            return nil
        }
        var mapped = frame
        mapped.graphicsOutputRect = compositor.outputRect()
        mapped.monitors = compositor.monitors
        mapped.monitorLayoutIssues = compositor.monitorLayoutIssues
        mapped.wholeSurfaceRect = compositor.wholeSurfaceRect(surfaceID: frame.surfaceID)
        mapped.surfaceRect = compositor.surfaceRect(surfaceID: frame.surfaceID)
        mapped.mappedOutputRect = compositor.mappedOutputRect(surfaceID: frame.surfaceID)
        mapped.windowMapping = compositor.windowMapping(surfaceID: frame.surfaceID)
        return .resolved(mapped)
    }

    /// `updates` with the staged copies `isExpanded` picks replaced by the video they copy:
    /// each access unit once per destination surface, with the regions of all its copies.
    /// A frame can hold thousands of copies, each over 64 access units of 1,024 regions, so a
    /// cancelled session stops between copies, and a frame's copies carry at most
    /// `maximumPendingGraphicsUpdateCount` units in all, whether they place a unit or add
    /// regions to one: past that, thousands of copies to one surface or to thousands held the
    /// session thread for minutes and their regions took gigabytes.
    func expandingStagedVideoCopies(
        _ updates: [RDPPendingGraphicsUpdate],
        where isExpanded: (RDPGFXSurfaceToSurfacePDU) -> Bool = { _ in true }
    ) throws -> [RDPPendingGraphicsUpdate] {
        var expanded: [RDPPendingGraphicsUpdate] = []
        var stagedIndices: [StagedVideoKey: Int] = [:]
        var wholeCopies: Set<StagedVideoKey> = []
        // Where each surface's video is in `updates`, so a copy looks at its source's alone.
        var videoIndices: [UInt16: [Int]] = [:]
        for (index, update) in updates.enumerated() {
            guard case let .stagedVideoCopy(copy) = update, isExpanded(copy) else {
                if case let .frame(frame) = update, frame.contentKind == .video {
                    videoIndices[frame.surfaceID, default: []].append(index)
                }
                expanded.append(update)
                continue
            }
            try callbacks.throwIfCancelledWithoutPolling()
            // The decoder decodes an access unit at one offset, and a copy can list 65,535 points:
            // the unit goes where the first copy's first point puts it, and a later copy adds
            // its regions when one of its points puts the unit there too, looked up in a set.
            // gnome-remote-desktop copies each rectangle to its own corner with one point
            // (blit_surface_to_surface in grd-rdp-dvc-graphics-pipeline.c; the gnome fixtures).
            // Either point is checked before any region is worked out.
            var points: Set<RDPGFXPoint16>?
            for videoIndex in videoIndices[copy.sourceSurfaceID] ?? [] {
                guard case let .frame(video) = updates[videoIndex] else {
                    continue
                }
                let key = StagedVideoKey(videoIndex: videoIndex, surfaceID: copy.destinationSurfaceID)
                guard let stagedIndex = stagedIndices[key] else {
                    guard let point = copy.destinationPoints.first else {
                        continue
                    }
                    try countStagedVideoExpansion()
                    if let staged = stagedVideoCopy(of: video, sourceRect: copy.sourceRect, to: point, surfaceID: copy.destinationSurfaceID) {
                        stagedIndices[key] = expanded.count
                        expanded.append(.frame(staged))
                        if copy.sourceRect.contains(RDPGFXRect16(video.destinationRect)) {
                            wholeCopies.insert(key)
                        }
                    }
                    continue
                }
                // A second offset would decode the access unit twice; the first one wins.
                let copyPoints = points ?? Set(copy.destinationPoints)
                points = copyPoints
                guard case var .frame(first) = expanded[stagedIndex],
                      let point = video.destinationRect.point(copying: copy.sourceRect, to: first.destinationRect),
                      copyPoints.contains(point)
                else {
                    continue
                }
                try countStagedVideoExpansion()
                guard let copied = stagedVideoCopy(of: video, sourceRect: copy.sourceRect, surfaceID: copy.destinationSurfaceID) else {
                    continue
                }
                first.regionRects = (first.regionRects + copied.regionRects)
                    .boundedVideoRegions(within: first.destinationRect)
                first.auxiliaryRegionRects = (first.auxiliaryRegionRects + copied.auxiliaryRegionRects)
                    .boundedVideoRegions(within: first.destinationRect)
                expanded[stagedIndex] = .frame(first)
            }
        }
        for (key, stagedIndex) in stagedIndices where !wholeCopies.contains(key) {
            guard case let .frame(video) = updates[key.videoIndex], case var .frame(staged) = expanded[stagedIndex] else {
                continue
            }
            staged.isPartOfVideo = isPart(staged, of: video)
            expanded[stagedIndex] = .frame(staged)
        }
        return expanded
    }

    /// Counts an access unit a staged copy carries, before its regions are worked out.
    private func countStagedVideoExpansion() throws {
        guard stagedVideoExpansionCount < Self.maximumPendingGraphicsUpdateCount else {
            throw RDPConnectionError.protocolViolation(
                "server sent staged video copies of more than \(Self.maximumPendingGraphicsUpdateCount) access units without ending the frame"
            )
        }
        stagedVideoExpansionCount += 1
    }

    private func videoFrame(
        _ wire: RDPGFXWireToSurface1PDU,
        compositor: RDPGFXSurfaceCompositor
    ) throws -> RDPGraphicsFrameSnapshot? {
        let primary: RDPGFXAVC420BitmapStream
        var auxiliary: RDPGFXAVC420BitmapStream?
        var layout: RDPAVC444SubframeLayout?
        switch wire.codecID {
        case RDPGFXCodecID.avc420:
            primary = try RDPGFXAVC420BitmapStream.parse(from: wire.bitmapData)
        case RDPGFXCodecID.avc444, RDPGFXCodecID.avc444v2:
            let avc444 = try RDPGFXAVC444BitmapStream.parse(from: wire.bitmapData)
            primary = avc444.firstStream
            auxiliary = avc444.secondStream
            layout = switch avc444.layoutCode {
            case .yuv420AndChroma420: .yuv420AndChroma420
            case .yuv420Only: .yuv420Only
            case .chroma420Only: .chroma420Only
            }
        default:
            return nil
        }
        let destinationRect = RDPFrameRect(wire.destinationRect)
        return RDPGraphicsFrameSnapshot(
            frameID: graphicsFrameTracker.activeFrameID,
            surfaceID: wire.surfaceID,
            codecID: wire.codecID,
            codecName: RDPGFXCodecID.name(for: wire.codecID),
            videoCodec: .h264,
            pixelFormat: wire.pixelFormat,
            graphicsOutputRect: compositor.outputRect(),
            monitors: compositor.monitors,
            monitorLayoutIssues: compositor.monitorLayoutIssues,
            surfaceRect: compositor.surfaceRect(surfaceID: wire.surfaceID),
            mappedOutputRect: compositor.mappedOutputRect(surfaceID: wire.surfaceID),
            windowMapping: compositor.windowMapping(surfaceID: wire.surfaceID),
            destinationRect: destinationRect,
            regionRects: primary.regionRects.map(RDPFrameRect.init).boundedVideoRegions(within: destinationRect),
            encodedVideoData: primary.encodedBitstream,
            auxiliaryEncodedVideoData: auxiliary?.encodedBitstream,
            auxiliaryRegionRects: (auxiliary?.regionRects.map(RDPFrameRect.init) ?? [])
                .boundedVideoRegions(within: destinationRect),
            avc444SubframeLayout: layout
        )
    }

    /// Hands the frame's snapshots to the application, then sends the
    /// RDPGFX_FRAME_ACKNOWLEDGE_PDU ([MS-RDPEGFX] 3.2.5.4) for every EndFrame.
    private func finishGraphicsFrame(_ frameID: UInt32) throws {
        let countsFrame = countsFramesForCapture
        let isShown = try deliverEndedFrame(frameID)
        // A capture run counts every frame, once there is something to capture; a live session's
        // first frame is one it shows.
        if targetFrameCount == nil ? isShown : countsFrame {
            startPhase(awaitingFrame: true)
        }
        guard let graphicsChannelID else {
            return
        }
        graphicsFramesDecoded &+= 1
        let acknowledge = RDPGFXFrameAcknowledgePDU(frameID: frameID, totalFramesDecoded: graphicsFramesDecoded)
        let packet = try sendDynamicChannelData(acknowledge.encoded(), channelID: graphicsChannelID)
        recordFrameAcknowledge(packet)
        graphicsFramesCaptured += countsFrame ? 1 : 0
        if let targetFrameCount, graphicsFramesCaptured >= targetFrameCount {
            disconnect()
        }
    }

    /// Shows a surface mapped between frames where it is now. Weston maps a window's surface so
    /// when only its scale changes (rdprail.c:2941-2978 in microsoft/weston-mirror), and may not
    /// draw it for long after.
    private func showMappedSurfaces() throws {
        if try deliverEndedFrame(nil) {
            startPhase(awaitingFrame: true)
        }
    }

    /// Hands the application the ended frame's snapshots and returns whether it showed any. Asks
    /// for a keyframe for a surface that shows now without video too old to be held.
    private func deliverEndedFrame(_ frameID: UInt32?) throws -> Bool {
        let frames = try endedFrameSnapshots(frameID: frameID)
        pendingGraphicsUpdates = RDPPendingGraphicsUpdates()
        stagedVideoExpansionCount = 0
        let isShown = try deliver(frames)
        graphicsCompositor?.takeSurfacesLackingVideo().forEach(videoFrameWasNotPresented)
        return isShown
    }

    /// Records the snapshots, then calls the application; returns whether it
    /// showed any. A throwing handler ends the session and the frame is not
    /// acknowledged, unless it throws `RDPGraphicsFrameNotPresented`.
    private func deliver(_ frames: [RDPGraphicsFrameSnapshot]) throws -> Bool {
        let resetCount = displayLayouts.graphicsResetCount
        let frames = frames.map { frame in
            var frame = frame
            frame.graphicsResetCount = resetCount
            return frame
        }
        for frame in frames where targetFrameCount == nil || countsFramesForCapture {
            if report.rdpGraphicsFirstFrame == nil {
                report.rdpGraphicsFirstFrame = frame
            }
            report.rdpGraphicsFrames.appendCapped(frame, limit: recordedGraphicsFrameLimit(targetFrameCount: targetFrameCount))
        }
        // The server's video has started, whether or not the handler can show it: a layout
        // sent now gets a keyframe from Windows and gnome-remote-desktop, so the session goes
        // out before the handler, which may ask for one when the first frame fails to decode.
        if !frames.isEmpty {
            announceDisplayControl()
        }
        var presented = false
        for frame in frames {
            framesHandedOver += 1
            keyframeRequests.surfacesDeleted(frame.deletedSurfaceIDs)
            do {
                try callbacks.onGraphicsFrame?(frame)
                presented = true
                report.presentedFrameCount = (report.presentedFrameCount ?? 0) + 1
                report.runPresentedFrameCount = (report.runPresentedFrameCount ?? 0) + 1
                noteKeyframeRecovery(byPresenting: frame)
            } catch let notPresented as RDPGraphicsFrameNotPresented {
                frameNotPresentedReason = notPresented.reason
                if frame.contentKind == .video {
                    videoFrameWasNotPresented(surfaceID: frame.surfaceID)
                }
            } catch {
                throw RDPConnectionError.graphicsFrameHandler(error)
            }
        }
        hasPresentedFrame = hasPresentedFrame || presented
        return presented
    }

    private func recordGraphicsUpdatePacket(_ packet: Data) {
        report.rdpGraphicsUpdateResponseCount = (report.rdpGraphicsUpdateResponseCount ?? 0) + 1
        report.rdpGraphicsUpdateResponseHexes.appendIfRoom(packet.rdpHexString, limit: RDPRecordLimit.packets)
    }

    private func recordFrameAcknowledge(_ packet: Data) {
        report.rdpGraphicsFrameAcknowledgeCount = (report.rdpGraphicsFrameAcknowledgeCount ?? 0) + 1
        report.rdpGraphicsFrameAcknowledgeHexes.appendIfRoom(
            packet.rdpHexString,
            limit: recordedGraphicsAcknowledgeLimit(targetFrameCount: targetFrameCount)
        )
    }

    /// Keeps the start of the first failing update, for diagnosing the server's bytes.
    private func recordGraphicsFailure(packet: Data, payload: Data, messages: [RDPGFXHeader], index: Int?) {
        guard report.rdpGraphicsFailureUpdatePayloadHex == nil else {
            return
        }
        report.rdpGraphicsFailureUpdateResponseHex = packet.rdpHexString
        // A reassembled message can be megabytes, kept for the rest of a live session.
        report.rdpGraphicsFailureUpdatePayloadHex = payload.prefix(RDPRecordLimit.failurePayloadByteCount).rdpHexString
        // It can also hold millions of PDUs of 8 bytes each: only those around the failing one
        // are summarized.
        let first = max(0, min((index ?? 0) - RDPRecordLimit.messages / 2, messages.count - RDPRecordLimit.messages))
        report.rdpGraphicsFailureUpdateMessages = messages[first...].prefix(RDPRecordLimit.messages).map { message in
            (try? RDPGFXMessageSummary.summarize(message, includeVideoDetails: false))
                ?? RDPGFXMessageSummary(typeName: message.typeName)
        }
        report.rdpGraphicsFailureUpdateMessageIndex = index
        // An update that did not decode into PDUs has none to count.
        if !messages.isEmpty {
            report.rdpGraphicsFailureUpdateFirstMessageIndex = first
            report.rdpGraphicsFailureUpdateMessageCount = messages.count
        }
    }

    // MARK: Primary surface

    func handleFastPath(_ packet: Data) throws {
        let pdu = try RDPFastPathOutputPDU.parse(packet)
        recordGraphicsUpdatePacket(packet)
        let messageLimit = recordedGraphicsMessageLimit(targetFrameCount: nil)
        if report.rdpFastPathUpdateMessages.hasRoom(limit: messageLimit) {
            for summary in pdu.summaries {
                report.rdpFastPathUpdateMessages.appendIfRoom(summary, limit: messageLimit)
            }
        }
        for fragment in pdu.updates where !sessionEnded {
            try callbacks.throwIfCancelledWithoutPolling()
            guard let update = try fastPathReassembler.append(fragment) else {
                continue
            }
            if let pointer = update.pointerUpdate {
                applyPointer(pointer)
            } else if let error = update.pointerDecodeError {
                appendWarning(code: "pointer-error", message: String(describing: error))
            } else if let commands = update.surfaceCommands {
                try updatePrimarySurface { try primarySurface.process(commands) }
                try acknowledgeCompletedFrames()
            } else if let bitmap = update.bitmapUpdate {
                try updatePrimarySurface { try primarySurface.process(bitmap) }
            } else if let palette = update.paletteUpdate {
                primarySurface.updatePalette(palette)
            } else if let orders = update.orders {
                try handleDrawingOrders(orders, isSlowPath: false)
            }
        }
    }

    func handleSlowPathGraphics(_ update: RDPSlowPathGraphicsUpdate, packet: Data) throws {
        recordGraphicsUpdatePacket(packet)
        switch update {
        case let .bitmap(bitmap):
            try updatePrimarySurface { try primarySurface.process(bitmap) }
        case let .palette(palette):
            primarySurface.updatePalette(palette)
        case let .orders(orders):
            try handleDrawingOrders(orders, isSlowPath: true)
        case .synchronize:
            break
        }
    }

    private func updatePrimarySurface(_ update: () throws -> [RDPGraphicsFrameSnapshot]) throws {
        var frames: [RDPGraphicsFrameSnapshot]
        do {
            frames = try update()
        } catch {
            try callbacks.throwIfCancelledWithoutPolling()
            if targetFrameCount != nil {
                throw error
            }
            appendWarning(code: "graphics-decode-error", message: String(describing: error))
            return
        }
        guard !frames.isEmpty else {
            return
        }
        let layout = displayLayouts.desktopLayoutOfPicture(width: desktopWidth, height: desktopHeight)
        for index in frames.indices {
            frames[index].monitors = layout.monitors
            frames[index].monitorLayoutIssues = layout.issues
        }
        let countsFrames = countsFramesForCapture
        let isShown = try deliver(frames)
        if targetFrameCount == nil ? isShown : countsFrames {
            startPhase(awaitingFrame: true)
        }
        primaryFramesCaptured += countsFrames ? frames.count : 0
        if let targetFrameCount, primaryFramesCaptured >= targetFrameCount {
            disconnect()
        }
    }

    /// One Frame Acknowledge per frame marker End, empty frames included, when
    /// both sides advertised the capability ([MS-RDPBCGR] 2.2.12.1, [MS-RDPRFX] 2.2.3.3).
    private func acknowledgeCompletedFrames() throws {
        let frameIDs = primarySurface.takeCompletedFrameIDs()
        guard let share, share.acknowledgesFrames else {
            return
        }
        for frameID in frameIDs {
            let packet = RDPClientFrameAcknowledgePDU(shareID: share.shareID, frameID: frameID)
                .encodedTPKT(userChannelID: userChannelID, ioChannelID: ioChannelID)
            recordFrameAcknowledge(packet)
            try send(packet)
        }
    }

    func applyPointer(_ update: RDPServerPointerUpdate) {
        do {
            callbacks.onRemotePointer?(try pointerState.apply(update))
        } catch {
            appendWarning(code: "pointer-error", message: String(describing: error))
        }
    }
}

private extension RDPGFXHeader {
    var mapsSurface: Bool {
        switch commandID {
        case RDPGFXCommandID.mapSurfaceToOutput, RDPGFXCommandID.mapSurfaceToScaledOutput,
             RDPGFXCommandID.mapSurfaceToWindow, RDPGFXCommandID.mapSurfaceToScaledWindow:
            true
        default:
            false
        }
    }
}

/// An update for the decoder, held until its RDPGFX frame ends.
enum RDPPendingGraphicsUpdate {
    case frame(RDPGraphicsFrameSnapshot)
    /// A frame mapped already: one for a surface deleted later in the frame is mapped as the
    /// surface was.
    case resolved(RDPGraphicsFrameSnapshot)
    /// A SurfaceToSurface out of a surface the decoder does not hold, after video for it.
    case stagedVideoCopy(RDPGFXSurfaceToSurfacePDU)
    case deletedSurface(UInt16)
    /// One of the decoder's cache entries, evicted or refilled without it.
    case evictedCacheSlot(UInt16)

    var video: RDPGraphicsFrameSnapshot? {
        switch self {
        case let .frame(frame), let .resolved(frame):
            frame.contentKind == .video ? frame : nil
        case .stagedVideoCopy, .deletedSurface, .evictedCacheSlot:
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
        case let .stagedVideoCopy(copy):
            return copy.destinationPoints.count * MemoryLayout<RDPGFXPoint16>.stride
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

    /// Whether this writes the surface's pixels on the decoder.
    func writes(surfaceID: UInt16) -> Bool {
        switch self {
        case let .frame(frame), let .resolved(frame):
            frame.surfaceCopy.map { $0.destination == .surface(surfaceID) } ?? (frame.surfaceID == surfaceID)
        case let .stagedVideoCopy(copy):
            copy.destinationSurfaceID == surfaceID
        case .deletedSurface, .evictedCacheSlot:
            false
        }
    }

    /// Whether this copies the surface's pixels.
    func reads(surfaceID: UInt16) -> Bool {
        switch self {
        case let .frame(frame), let .resolved(frame):
            frame.surfaceCopy?.source == .surface(surfaceID)
        case let .stagedVideoCopy(copy):
            copy.sourceSurfaceID == surfaceID
        case .deletedSurface, .evictedCacheSlot:
            false
        }
    }
}

/// The current RDPGFX frame's updates for the decoder. A frame can hold thousands of copies, so
/// what each of them asks about the others is counted once.
struct RDPPendingGraphicsUpdates {
    private(set) var inWireOrder: [RDPPendingGraphicsUpdate] = []
    private(set) var videoCount = 0
    private(set) var byteCount = 0
    /// Where the video of each surface is that a staged copy can still take.
    private var videoIndices: [UInt16: [Int]] = [:]
    /// The regions of that video, once asked for.
    private var videoRegions: [UInt16: [RDPGFXRect16]] = [:]

    init(_ updates: [RDPPendingGraphicsUpdate] = []) {
        updates.forEach { append($0) }
    }

    mutating func append(_ update: RDPPendingGraphicsUpdate) {
        if let video = update.video {
            videoCount += 1
            if update.isVideo(surfaceID: video.surfaceID) {
                videoIndices[video.surfaceID, default: []].append(inWireOrder.count)
                videoRegions[video.surfaceID] = nil
            }
        }
        byteCount += update.byteCount
        inWireOrder.append(update)
    }

    func hasVideo(ofSurface surfaceID: UInt16) -> Bool {
        videoIndices[surfaceID] != nil
    }

    func video(ofSurface surfaceID: UInt16) -> [RDPGraphicsFrameSnapshot] {
        videoIndices[surfaceID]?.compactMap { inWireOrder[$0].video } ?? []
    }

    /// The areas of the surface the video writes.
    mutating func videoRegions(ofSurface surfaceID: UInt16) -> [RDPGFXRect16] {
        if let regions = videoRegions[surfaceID] {
            return regions
        }
        let regions = video(ofSurface: surfaceID).flatMap(\.videoSurfaceRegions).map(RDPGFXRect16.init)
        videoRegions[surfaceID] = regions
        return regions
    }

    /// The video that the staged copies so far bring to a surface.
    func stagedVideo(copiedTo surfaceID: UInt16) -> [RDPGraphicsFrameSnapshot] {
        let sourceIDs = Set(inWireOrder.compactMap { update -> UInt16? in
            guard case let .stagedVideoCopy(copy) = update, copy.destinationSurfaceID == surfaceID else {
                return nil
            }
            return copy.sourceSurfaceID
        })
        return sourceIDs.sorted().flatMap(video)
    }
}

private struct StagedVideoKey: Hashable {
    var videoIndex: Int
    var surfaceID: UInt16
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

/// `video`'s regions inside `sourceRect`, as an update of another surface at `point`.
/// gnome-remote-desktop encodes video into an unmapped staging surface, then copies each
/// region rectangle to the mapped surface with a SurfaceToSurface of its own (gnome fixture,
/// sequence 143-144; blit_surface_to_surface in grd-rdp-dvc-graphics-pipeline.c). The
/// decoder never gets the staging surface, so the destination's decoder gets the access
/// unit instead, and with every one of them stays in step with the staging surface's.
func stagedVideoCopy(
    of video: RDPGraphicsFrameSnapshot,
    sourceRect: RDPGFXRect16,
    to point: RDPGFXPoint16,
    surfaceID: UInt16
) -> RDPGraphicsFrameSnapshot? {
    guard let destinationRect = video.destinationRect.moved(copying: sourceRect, to: point),
          var staged = stagedVideoCopy(of: video, sourceRect: sourceRect, surfaceID: surfaceID)
    else {
        return nil
    }
    staged.destinationRect = destinationRect
    return staged
}

/// The same, still where `video` is: the regions do not depend on the point.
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
    /// This rectangle moved as a copy of `sourceRect` to `point` moves it; nil when that takes
    /// it out of 16-bit coordinates.
    func moved(copying sourceRect: RDPGFXRect16, to point: RDPGFXPoint16) -> RDPFrameRect? {
        let xOffset = Int(point.x) - Int(sourceRect.left)
        let yOffset = Int(point.y) - Int(sourceRect.top)
        guard let left = UInt16(exactly: Int(self.left) + xOffset),
              let top = UInt16(exactly: Int(self.top) + yOffset),
              let right = UInt16(exactly: Int(self.right) + xOffset),
              let bottom = UInt16(exactly: Int(self.bottom) + yOffset)
        else {
            return nil
        }
        return RDPFrameRect(left: left, top: top, right: right, bottom: bottom)
    }

    /// The point a copy of `sourceRect` goes to that moves this rectangle to `destination`.
    func point(copying sourceRect: RDPGFXRect16, to destination: RDPFrameRect) -> RDPGFXPoint16? {
        guard let x = Int16(exactly: Int(sourceRect.left) + Int(destination.left) - Int(left)),
              let y = Int16(exactly: Int(sourceRect.top) + Int(destination.top) - Int(top))
        else {
            return nil
        }
        return RDPGFXPoint16(x: x, y: y)
    }
}
