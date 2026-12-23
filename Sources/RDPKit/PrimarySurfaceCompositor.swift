import Foundation

final class RDPPrimarySurfaceCompositor {
    private static let maximumCompletedFrameIDCount = 256
    /// Past this many rectangles the changed areas collapse into their bounding box, which
    /// bounds them however long a server keeps a frame open.
    private static let maximumDirtyRectCount = 1_024

    private let width: Int
    private let height: Int
    private var data: Data
    private var palette: [UInt32]?
    private var dirtyRects: [RDPFrameRect] = []
    private var activeFrameID: UInt32?
    private var completedFrameIDs: [UInt32] = []
    private let remoteFX: RDPRemoteFXDecoder
    private let isCancelled: @Sendable () -> Bool

    private var bytesPerRow: Int {
        width * 4
    }

    /// `isCancelled` stops a bitmap update between rectangles and a RemoteFX decode between
    /// tiles, throwing `RDPConnectionError.cancelled`.
    init(width: UInt16, height: UInt16, isCancelled: @escaping @Sendable () -> Bool = { false }) {
        self.width = Int(width)
        self.height = Int(height)
        data = Data(count: Int(width) * Int(height) * 4)
        // Black, and as opaque as all that is drawn over it.
        data.withUnsafeMutableBytes { pixels in
            if let start = pixels.baseAddress {
                memset_pattern4(start, [0, 0, 0, 0xFF] as [UInt8], pixels.count)
            }
        }
        remoteFX = RDPRemoteFXDecoder(isCancelled: isCancelled)
        self.isCancelled = isCancelled
    }

    /// Applies the commands in order. A surface bits command that fails to
    /// decode is skipped so later frame markers still end their frames (each
    /// needs its acknowledgement); the first error is thrown afterwards, and
    /// the changes it would have delivered go into the next snapshot.
    func process(_ commands: [RDPSurfaceCommand]) throws -> [RDPGraphicsFrameSnapshot] {
        var frames: [RDPGraphicsFrameSnapshot] = []
        var firstError: Error?
        for command in commands {
            switch command {
            case .setSurfaceBits(let bits),
                 .streamSurfaceBits(let bits):
                do {
                    try blit(bits)
                } catch {
                    firstError = firstError ?? error
                }
            case .frameMarker(let marker):
                if marker.frameAction == 0 {
                    if activeFrameID == nil,
                       let frame = makeFrame(frameID: nil)
                    {
                        frames.append(frame)
                    }
                    activeFrameID = marker.frameID
                } else {
                    if let frame = makeFrame(frameID: marker.frameID) {
                        frames.append(frame)
                    }
                    activeFrameID = nil
                    if completedFrameIDs.count == Self.maximumCompletedFrameIDCount {
                        completedFrameIDs.removeFirst()
                    }
                    completedFrameIDs.append(marker.frameID)
                }
            }
        }
        if let firstError {
            dirtyRects = frames.flatMap(\.regionRects) + dirtyRects
            boundDirtyRects()
            throw firstError
        }
        if activeFrameID == nil,
           let frame = makeFrame(frameID: nil)
        {
            frames.append(frame)
        }
        return frames
    }

    /// Returns and forgets the IDs of frames whose end marker (TS_FRAME_MARKER, MS-RDPBCGR
    /// 2.2.9.2.3) has been processed, including frames that changed no pixels and so produced no
    /// snapshot. Each needs a TS_FRAME_ACKNOWLEDGE_PDU (MS-RDPRFX 2.2.3.3); only the most recent
    /// `maximumCompletedFrameIDCount` are kept between calls.
    func takeCompletedFrameIDs() -> [UInt32] {
        defer { completedFrameIDs.removeAll() }
        return completedFrameIDs
    }

    func process(_ update: RDPBitmapUpdate) throws -> [RDPGraphicsFrameSnapshot] {
        for rectangle in update.rectangles {
            guard !isCancelled() else {
                throw RDPConnectionError.cancelled
            }
            try blit(rectangle)
        }
        if let frame = makeFrame(frameID: nil) {
            return [frame]
        }
        return []
    }

    /// Keeps the TS_PALETTE_ENTRY (red, green, blue) colors as BGRA pixels for 8 bpp bitmaps.
    func updatePalette(_ update: RDPPaletteUpdate) {
        let entries = [UInt8](update.entries)
        palette = stride(from: 0, to: entries.count - 2, by: 3).map {
            UInt32(entries[$0 + 2]) | UInt32(entries[$0 + 1]) << 8 | UInt32(entries[$0]) << 16 | 0xFF00_0000
        }
    }

    private func blit(_ command: RDPSurfaceBitsCommand) throws {
        let bitmap = command.bitmapData
        let x = Int(command.destinationLeft)
        let y = Int(command.destinationTop)
        let width = Int(bitmap.width)
        let height = Int(bitmap.height)
        // RemoteFX tiles are clipped to the desktop; the other codecs fill the bitmap rectangle,
        // which is validated before decoding sizes a buffer from it.
        guard bitmap.codecID == 3 || (x + width <= self.width && y + height <= self.height) else {
            throw RDPDecodeError.invalidGraphicsUpdatePDU
        }
        switch bitmap.codecID {
        case 0:
            let bitsPerPixel = Int(bitmap.bitsPerPixel)
            let sourceBytesPerRow = try alignedBytesPerRow(width: width, bitsPerPixel: bitsPerPixel)
            guard bitmap.bitmapData.count == sourceBytesPerRow * height else {
                throw RDPDecodeError.invalidGraphicsUpdatePDU
            }
            try paint(bitmap.bitmapData, bitsPerPixel: bitsPerPixel, x: x, y: y, width: width, height: height) {
                $0 * sourceBytesPerRow
            }
        case 1:
            // NSCodec surface bits store rows bottom-up, which [MS-RDPNSC] 2.2.2 leaves unsaid.
            // FreeRDP's gdi_surface_bits (libfreerdp/gdi/gdi.c) flips them (FREERDP_FLIP_VERTICAL),
            // as xf_gdi_surface_bits (client/X11/xf_gdi.c) did in FreeRDP 1.0, which had no NSCodec
            // encoder; its encoder now, nsc_encode_argb_to_aycocg (libfreerdp/codec/nsc_encode.c),
            // reads the last row first. The ClearCodec NSCodec subcodec stays top-down, as in
            // clear_decompress_nscodec (libfreerdp/codec/clear.c, FREERDP_FLIP_NONE).
            let decoded = try RDPNSCodecDecoder.decode(bitmap.bitmapData, width: width, height: height)
            try paint(decoded, bitsPerPixel: 32, x: x, y: y, width: width, height: height) {
                (height - 1 - $0) * width * 4
            }
        case 3:
            try paintRemoteFXTiles(bitmap.bitmapData, command: command)
        default:
            return
        }
    }

    private func paintRemoteFXTiles(_ encoded: Data, command: RDPSurfaceBitsCommand) throws {
        let originX = Int(command.destinationLeft)
        let originY = Int(command.destinationTop)
        // Tiles are painted only in the region rects, clipped to the bitmap and the desktop.
        let clipWidth = min(Int(command.bitmapData.width), width - originX)
        let clipHeight = min(Int(command.bitmapData.height), height - originY)
        let frame: RDPRemoteFXDecodedFrame
        do {
            frame = try remoteFX.decode(encoded, clipSize: (width: clipWidth, height: clipHeight))
        } catch {
            throw RDPDecodeError.invalidGraphicsUpdatePDU
        }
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
        // A region lists up to 65,535 rectangles, each as large as the desktop. As on an
        // RDPGFX surface, more than sixteen times its pixels (or 16M) is refused.
        guard regions.reduce(0, { $0 + Int($1.width) * Int($1.height) }) <= max(16 * width * height, 1 << 24) else {
            throw RDPDecodeError.invalidGraphicsUpdatePDU
        }
        for region in regions {
            for yIndex in Int(region.top) / 64 ... (Int(region.bottom) - 1) / 64 {
                for xIndex in Int(region.left) / 64 ... (Int(region.right) - 1) / 64 {
                    guard let tile = tiles[yIndex << 16 | xIndex] else {
                        continue
                    }
                    let left = max(tile.x, Int(region.left))
                    let top = max(tile.y, Int(region.top))
                    try paint(
                        tile.bgraData,
                        bitsPerPixel: 32,
                        x: originX + left,
                        y: originY + top,
                        width: min(tile.x + 64, Int(region.right)) - left,
                        height: min(tile.y + 64, Int(region.bottom)) - top
                    ) {
                        (top - tile.y + $0) * tile.bytesPerRow + (left - tile.x) * 4
                    }
                }
            }
        }
    }

    private func blit(_ rectangle: RDPBitmapUpdateRectangle) throws {
        let sourceWidth = Int(rectangle.width)
        let sourceHeight = Int(rectangle.height)
        let bitsPerPixel = Int(rectangle.bitsPerPixel)
        let x = Int(rectangle.destinationLeft)
        let y = Int(rectangle.destinationTop)
        // destRight and destBottom are inclusive, and the bitmap may be larger than the destination:
        // Windows and xrdp pad its width to a multiple of four pixels (the TS_CD_HEADER cbScanWidth
        // rule). As in rdesktop and FreeRDP, only the top-left destination area is painted. The
        // bitmap itself must still fit the desktop (its width rounded up to four pixels).
        let width = Int(rectangle.destinationRight) - x + 1
        let height = Int(rectangle.destinationBottom) - y + 1
        guard sourceWidth >= width,
              sourceHeight >= height,
              sourceWidth <= (self.width + 3) & ~3,
              sourceHeight <= self.height,
              x + width <= self.width,
              y + height <= self.height
        else {
            throw RDPDecodeError.invalidGraphicsUpdatePDU
        }

        let sourceData: Data
        let sourceBytesPerRow: Int
        if rectangle.isCompressed {
            if bitsPerPixel == 32 {
                sourceData = try RDP6BitmapDecoder.decode(
                    rectangle.bitmapDataStream,
                    width: sourceWidth,
                    height: sourceHeight
                )
            } else {
                sourceData = try RDPInterleavedBitmapDecoder.decode(
                    rectangle.bitmapDataStream,
                    width: sourceWidth,
                    height: sourceHeight,
                    bitsPerPixel: bitsPerPixel
                )
            }
            sourceBytesPerRow = try sourceWidth * bytesPerPixel(for: bitsPerPixel)
            if let compressedHeader = rectangle.compressedHeader {
                let declaredUncompressedSize = Int(compressedHeader[6])
                    | Int(compressedHeader[7]) << 8
                guard declaredUncompressedSize == sourceData.count else {
                    throw RDPDecodeError.invalidGraphicsUpdatePDU
                }
            }
        } else {
            guard rectangle.compressedHeader == nil else {
                throw RDPDecodeError.invalidGraphicsUpdatePDU
            }
            sourceData = rectangle.bitmapDataStream
            sourceBytesPerRow = try alignedBytesPerRow(width: sourceWidth, bitsPerPixel: bitsPerPixel)
        }
        guard sourceData.count == sourceBytesPerRow * sourceHeight else {
            throw RDPDecodeError.invalidGraphicsUpdatePDU
        }

        // Bitmap update rows are stored bottom-up (MS-RDPBCGR 2.2.9.1.1.3.1.2.2).
        try paint(sourceData, bitsPerPixel: bitsPerPixel, x: x, y: y, width: width, height: height) {
            (sourceHeight - 1 - $0) * sourceBytesPerRow
        }
    }

    private func bytesPerPixel(for bitsPerPixel: Int) throws -> Int {
        switch bitsPerPixel {
        case 8:
            1
        case 15, 16:
            2
        case 24:
            3
        case 32:
            4
        default:
            throw RDPDecodeError.invalidGraphicsUpdatePDU
        }
    }

    private func alignedBytesPerRow(width: Int, bitsPerPixel: Int) throws -> Int {
        let bytesPerRow = try width * bytesPerPixel(for: bitsPerPixel)
        return (bytesPerRow + 3) & ~3
    }

    /// Converts `width` x `height` source pixels to BGRA at (`x`, `y`) and marks the area dirty.
    /// Source row `row` starts at byte offset `sourceRowOffset(row)` of `source`.
    private func paint(
        _ source: Data,
        bitsPerPixel: Int,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        sourceRowOffset: (Int) -> Int
    ) throws {
        let sourceRowByteCount = try width * bytesPerPixel(for: bitsPerPixel)
        let sourceRowOffsets = (0 ..< max(0, height)).map(sourceRowOffset)
        guard x >= 0,
              y >= 0,
              width >= 0,
              height >= 0,
              x + width <= self.width,
              y + height <= self.height,
              sourceRowOffsets.allSatisfy({ $0 >= 0 && $0 + sourceRowByteCount <= source.count })
        else {
            throw RDPDecodeError.invalidGraphicsUpdatePDU
        }

        let palette = palette
        let bytesPerRow = bytesPerRow
        try source.withUnsafeBytes { sourceBuffer in
            try data.withUnsafeMutableBytes { destinationBuffer in
                for (row, sourceOffset) in sourceRowOffsets.enumerated() {
                    let destinationOffset = (y + row) * bytesPerRow + x * 4
                    try Self.convertRow(
                        UnsafeRawBufferPointer(
                            rebasing: sourceBuffer[sourceOffset ..< sourceOffset + sourceRowByteCount]
                        ),
                        to: UnsafeMutableRawBufferPointer(
                            rebasing: destinationBuffer[destinationOffset ..< destinationOffset + width * 4]
                        ),
                        width: width,
                        bitsPerPixel: bitsPerPixel,
                        palette: palette
                    )
                }
            }
        }
        dirtyRects.append(RDPFrameRect(
            left: UInt16(x),
            top: UInt16(y),
            right: UInt16(x + width),
            bottom: UInt16(y + height)
        ))
        boundDirtyRects()
    }

    private func boundDirtyRects() {
        if dirtyRects.count > Self.maximumDirtyRectCount, let bounds = dirtyRects.boundingRect {
            dirtyRects = [bounds]
        }
    }

    private static func convertRow(
        _ source: UnsafeRawBufferPointer,
        to destination: UnsafeMutableRawBufferPointer,
        width: Int,
        bitsPerPixel: Int,
        palette: [UInt32]?
    ) throws {
        switch bitsPerPixel {
        case 32:
            destination.copyMemory(from: source)
            // Servers leave the fourth byte 0, or anything else.
            for alphaOffset in stride(from: 3, to: destination.count, by: 4) {
                destination[alphaOffset] = 0xFF
            }
        case 24:
            for column in 0 ..< width {
                destination[column * 4] = source[column * 3]
                destination[column * 4 + 1] = source[column * 3 + 1]
                destination[column * 4 + 2] = source[column * 3 + 2]
                destination[column * 4 + 3] = 0xFF
            }
        case 15, 16:
            let greenBitCount = bitsPerPixel == 15 ? 5 : 6
            let greenMaximum = (1 << greenBitCount) - 1
            for column in 0 ..< width {
                let pixel = Int(source[column * 2]) | Int(source[column * 2 + 1]) << 8
                let blue = pixel & 0x1F
                let green = (pixel >> 5) & greenMaximum
                let red = (pixel >> (5 + greenBitCount)) & 0x1F
                destination[column * 4] = UInt8((blue * 255 + 15) / 31)
                destination[column * 4 + 1] = UInt8((green * 255 + greenMaximum / 2) / greenMaximum)
                destination[column * 4 + 2] = UInt8((red * 255 + 15) / 31)
                destination[column * 4 + 3] = 0xFF
            }
        case 8:
            guard let palette, palette.count == 256 else {
                throw RDPDecodeError.invalidGraphicsUpdatePDU
            }
            for column in 0 ..< width {
                destination.storeBytes(
                    of: palette[Int(source[column])].littleEndian,
                    toByteOffset: column * 4,
                    as: UInt32.self
                )
            }
        default:
            throw RDPDecodeError.invalidGraphicsUpdatePDU
        }
    }

    private func makeFrame(frameID: UInt32?) -> RDPGraphicsFrameSnapshot? {
        guard !dirtyRects.isEmpty else {
            return nil
        }

        let destinationRect = RDPFrameRect(
            left: 0,
            top: 0,
            right: UInt16(width),
            bottom: UInt16(height)
        )
        let frame = RDPGraphicsFrameSnapshot(
            frameID: activeFrameID ?? frameID,
            surfaceID: 0,
            codecID: 0,
            codecName: "surface-bgra",
            pixelFormat: 0x20,
            destinationRect: destinationRect,
            regionRects: dirtyRects,
            encodedVideoData: Data(),
            contentKind: .bitmap,
            decodedBitmapData: data,
            decodedBitmapBytesPerRow: bytesPerRow
        )
        dirtyRects.removeAll()
        return frame
    }
}
