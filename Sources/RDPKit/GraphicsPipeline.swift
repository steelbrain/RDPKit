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

        // Shows the surfaces mapped between frames once, for all of them: a server can map
        // thousands in one message, and showing any goes over every surface there is.
        var isMappedOutsideFrame = false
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
            if isMappedOutsideFrame, message.commandID == RDPGFXCommandID.startFrame {
                isMappedOutsideFrame = false
                try showRedrawnSurfaces()
            }
            var endedFrameID: UInt32?
            do {
                endedFrameID = try processGraphicsMessage(message, compositor: compositor)
                if message.mapsSurface, graphicsFrameTracker.activeFrameID == nil {
                    isMappedOutsideFrame = true
                }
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
            }
        }
        if isMappedOutsideFrame, !sessionEnded {
            try showRedrawnSurfaces()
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
            let surfaceID = try RDPGFXDeleteSurfacePDU.parse(from: message).surfaceID
            settlePendingGraphicsUpdates(beforeDeleting: surfaceID, compositor: compositor)
        }
        let stagedCopy = try stagedVideoCopy(by: message, compositor: compositor)
        let decoderUpdate = try compositor.process(message, clearCodec: clearCodec, isStagedCopy: stagedCopy != nil)
        if let stagedCopy {
            compositor.noteStagedVideo(on: stagedCopy.surfaceID, upTo: stagedCopy.lastUpdate)
            pendingGraphicsUpdates.place(stagedCopy)
        }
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
            if var frame = try videoFrame(RDPGFXWireToSurface1PDU.parse(from: message), compositor: compositor),
               compositor.receiveVideo(&frame)
            {
                try appendPendingGraphicsUpdate(.frame(frame))
            }
        case RDPGFXCommandID.deleteSurface:
            // A surface created later with the same ID must not inherit its decoder state.
            try appendPendingGraphicsUpdate(.deletedSurface(RDPGFXDeleteSurfacePDU.parse(from: message).surfaceID))
        case RDPGFXCommandID.endFrame:
            return try RDPGFXEndFramePDU.parse(from: message).frameID
        case RDPGFXCommandID.resetGraphics:
            displayLayouts.noteResetGraphics(
                outputRect: compositor.outputRect(),
                monitors: compositor.monitors,
                issues: compositor.monitorLayoutIssues
            )
            try updateRemoteAppPrimaryPlace()
            updateRemoteAppWorkArea()
        default:
            break
        }
        return nil
    }

    /// Has the decoder get the video a copy takes along, which the session cannot decode. When all
    /// of it is the current frame's, as gnome-remote-desktop copies its staging surface, it goes
    /// to the copy's destination by itself: returns that. Else the decoder gets the copy's source,
    /// which it did not need so far, if it can decode what the server sent there.
    private func stagedVideoCopy(by message: RDPGFXHeader, compositor: RDPGFXSurfaceCompositor) throws -> RDPStagedVideoCopy? {
        switch message.commandID {
        case RDPGFXCommandID.surfaceToSurface:
            let copy = try RDPGFXSurfaceToSurfacePDU.parse(from: message)
            let surfaceID = copy.sourceSurfaceID
            guard !compositor.isOnDecoder(surfaceID: surfaceID) else {
                return nil
            }
            if compositor.canStageVideo(on: copy.destinationSurfaceID),
               !compositor.hasVideo(in: copy.sourceRect, of: surfaceID, beside: pendingGraphicsUpdates.videoRegions(ofSurface: surfaceID)),
               let staged = try pendingGraphicsUpdates.stagedCopy(copy, after: compositor.decoderUpdate(surfaceID: copy.destinationSurfaceID))
            {
                return staged
            }
            compositor.giveDecoderVideo(of: surfaceID, in: copy.sourceRect)
        case RDPGFXCommandID.surfaceToCache:
            let copy = try RDPGFXSurfaceToCachePDU.parse(from: message)
            compositor.giveDecoderVideo(of: copy.surfaceID, in: copy.sourceRect)
        default:
            break
        }
        return nil
    }

    func appendPendingGraphicsUpdate(_ update: RDPPendingGraphicsUpdate) throws {
        if update.video != nil {
            guard pendingGraphicsUpdates.videoCount < Self.maximumPendingVideoFrameCount else {
                throw RDPConnectionError.protocolViolation(
                    "server sent more than \(Self.maximumPendingVideoFrameCount) video updates without ending the frame"
                )
            }
        }
        guard pendingGraphicsUpdates.count < Self.maximumPendingGraphicsUpdateCount else {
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

    /// Settles what is queued for a surface the server is deleting, while it is still there. The
    /// updates writing it that no later copy reads have nowhere to go; the others only give the
    /// copies their pixels, as the frame ends without the surface.
    private func settlePendingGraphicsUpdates(beforeDeleting surfaceID: UInt16, compositor: RDPGFXSurfaceCompositor) {
        let held = heldVideo(ofSurfaces: [surfaceID], frameID: graphicsFrameTracker.activeFrameID, compositor: compositor)
        pendingGraphicsUpdates.settle(beforeDeleting: surfaceID, held: held) { update in
            guard case var .resolved(frame)? = mapped(update, compositor: compositor) else {
                return nil
            }
            frame.surfaceRect = nil
            frame.mappedOutputRect = nil
            frame.windowMapping = nil
            return .resolved(frame)
        }
    }

    /// Drops the queued updates, keeping the deletions and evictions for the next snapshot.
    private func discardPendingGraphicsUpdates() {
        for update in pendingGraphicsUpdates.inWireOrder {
            switch update {
            case let .deletedSurface(surfaceID):
                deletedGraphicsSurfaceIDs.insert(surfaceID)
            case let .evictedCacheSlot(slot):
                evictedGraphicsCacheSlots.insert(slot)
            case .frame, .resolved:
                break
            }
        }
        pendingGraphicsUpdates = RDPPendingGraphicsUpdates()
    }

    /// The ended frame's snapshots: the decoder's updates in wire order, then the bitmap
    /// snapshots, as other codecs' updates follow the video they were drawn over. Each one
    /// names the surfaces deleted and the decoder's cache entries evicted before it.
    private func endedFrameSnapshots(frameID: UInt32?) -> [RDPGraphicsFrameSnapshot] {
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
        pendingGraphicsUpdates.notePartsOfStagedVideo()
        let heldVideo = heldVideo(ofSurfaces: compositor.surfaceIDs, frameID: frameID, compositor: compositor)
        // Alpha follows the video it is for; `makeFrames` hands out the rest with its colour.
        let alphaUpdates = compositor.takeAlphaFrames(frameID: frameID).map(RDPPendingGraphicsUpdate.frame)
        for update in heldVideo + pendingGraphicsUpdates.settledHeldVideo + pendingGraphicsUpdates.inWireOrder + alphaUpdates {
            switch mapped(update, compositor: compositor) {
            case let .resolved(frame)?:
                append(frame)
            case let .deletedSurface(surfaceID)?:
                deletedGraphicsSurfaceIDs.insert(surfaceID)
            case let .evictedCacheSlot(slot)?:
                evictedGraphicsCacheSlots.insert(slot)
            case .frame?, nil:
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
            if frame.contentKind != .video, frame.changesSurface {
                completedSurfaceIDs.insert(frame.surfaceID)
            }
        }
        return frames
    }

    /// The video from before the decoder held these surfaces that it gets now, ahead of the
    /// current frame's. Only the last picture of each surface's video shows.
    private func heldVideo(
        ofSurfaces surfaceIDs: [UInt16],
        frameID: UInt32?,
        compositor: RDPGFXSurfaceCompositor
    ) -> [RDPPendingGraphicsUpdate] {
        var heldVideo: [RDPPendingGraphicsUpdate] = []
        for surfaceID in surfaceIDs {
            var held = compositor.takeHeldVideo(surfaceID: surfaceID)
            for index in held.indices {
                held[index].frameID = frameID
                held[index].isCompletedLaterInFrame = index < held.count - 1
                    || pendingGraphicsUpdates.hasVideo(ofSurface: surfaceID)
            }
            heldVideo += held.map(RDPPendingGraphicsUpdate.frame)
        }
        return heldVideo
    }

    /// A queued frame mapped to the output, or to a window, as the surfaces are now; nil for
    /// video the decoder does not take, which waits until it holds the surface if it can. Anything
    /// else stays as it is.
    private func mapped(_ update: RDPPendingGraphicsUpdate, compositor: RDPGFXSurfaceCompositor) -> RDPPendingGraphicsUpdate? {
        guard case let .frame(frame) = update else {
            return update
        }
        guard frame.contentKind != .video || compositor.decoderTakesVideo(frame) else {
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
    /// draw it for long after. The server sent no frame, so a capture run goes on waiting for one.
    private func showRedrawnSurfaces() throws {
        if try deliverEndedFrame(nil), targetFrameCount == nil {
            startPhase(awaitingFrame: true)
        }
    }

    /// Hands the app the picture of a RemoteApp window that was just created, if it has dropped
    /// the one it had because the window was deleted. When a client joins its session, Windows
    /// Server 2025 can list and draw the windows, delete them as it changes desktops, and list
    /// them again seconds later on the same surfaces, which it draws no more (observed live).
    /// Within an RDPGFX frame, the frame's end shows them, with all it draws.
    func showForgottenPictures(ofWindows windowIDs: Set<UInt64>) throws {
        guard !windowIDs.isEmpty,
              graphicsCompositor?.redrawForgottenPictures(ofWindows: windowIDs) == true,
              graphicsFrameTracker.activeFrameID == nil
        else {
            return
        }
        // An Orders update can create thousands of windows.
        try callbacks.throwIfCancelledWithoutPolling()
        try showRedrawnSurfaces()
    }

    /// Hands the application the ended frame's snapshots and returns whether it showed any. Asks
    /// for a keyframe for a surface that shows now without video too old to be held.
    private func deliverEndedFrame(_ frameID: UInt32?) throws -> Bool {
        let frames = endedFrameSnapshots(frameID: frameID)
        pendingGraphicsUpdates = RDPPendingGraphicsUpdates()
        let isShown = try deliver(frames, areServerFrames: frameID != nil)
        setAsideHiddenSurfaces()
        for surfaceID in graphicsCompositor?.takeSurfacesLackingVideo() ?? [] {
            videoFrameWasNotPresented(surfaceID: surfaceID)
        }
        return isShown
    }

    /// Records the snapshots, then calls the application; returns whether it
    /// showed any. A throwing handler ends the session and the frame is not
    /// acknowledged, unless it throws `RDPGraphicsFrameNotPresented`. A capture run
    /// records what the server's frames bring, and none of what shows between them.
    private func deliver(_ frames: [RDPGraphicsFrameSnapshot], areServerFrames: Bool = true) throws -> Bool {
        let resetCount = displayLayouts.graphicsResetCount
        let frames = frames.map { frame in
            var frame = frame
            frame.graphicsResetCount = resetCount
            return frame
        }
        for frame in frames where targetFrameCount == nil || areServerFrames && countsFramesForCapture {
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
        for (index, frame) in frames.enumerated() {
            framesHandedOver += 1
            keyframeRequests.surfacesDeleted(frame.deletedSurfaceIDs)
            let isWindowPicture = frame.windowMapping != nil && frame.changesSurface
            do {
                try callbacks.onGraphicsFrame?(frame)
                presented = true
                report.presentedFrameCount = (report.presentedFrameCount ?? 0) + 1
                report.runPresentedFrameCount = (report.runPresentedFrameCount ?? 0) + 1
                noteKeyframeRecovery(byPresenting: frame)
                if isWindowPicture {
                    graphicsCompositor?.notePicture(ofSurface: frame.surfaceID, isShown: true)
                }
            } catch let notPresented as RDPGraphicsFrameNotPresented {
                frameNotPresentedReason = notPresented.reason
                if isWindowPicture {
                    graphicsCompositor?.notePicture(ofSurface: frame.surfaceID, isShown: false)
                }
                if frame.contentKind == .video {
                    let isCopied = frames[index...].contains { $0.surfaceCopy?.source == .surface(frame.surfaceID) }
                    videoFrameWasNotPresented(surfaceID: frame.surfaceID, isCopied: isCopied)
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
