import Foundation

/// The orders of an Orders update ([MS-RDPEGDI] 2.2.2.1, 2.2.2.2), in which the server of a
/// RemoteApp session describes its windows.
enum RDPDrawingOrders {
    /// Calls `body` with each windowing order (TS_ALTSEC_WINDOW, [MS-RDPERP] 2.2.1.3) among the
    /// `count` orders in `data`, header included.
    ///
    /// Orders have no length in common: windowing orders carry theirs, and so do secondary
    /// orders, which are skipped, but a primary or another alternate secondary order ends only
    /// where its own fields do. This client asks for none of those (its Order Capability Set has
    /// no order and no extra flags), so the first one, or a length that does not fit, throws, and
    /// the rest of the update is dropped: reading on from a guessed place could make windows out
    /// of other orders' bytes.
    static func forEachWindowingOrder(in data: Data, count: Int, _ body: (Data) throws -> Void) throws {
        var rest = data
        for _ in 0 ..< count {
            var header = ByteCursor(rest)
            let controlFlags = try header.readUInt8()
            let byteCount: Int
            switch controlFlags & 0x03 {
            case 0x02 where controlFlags >> 2 == 0x0B:
                byteCount = try Int(header.readLittleEndianUInt16())
            case 0x03:
                // orderLength is 13 less than the order's size ([MS-RDPEGDI] 2.2.2.2.1.2.1.1).
                byteCount = try Int(Int16(bitPattern: header.readLittleEndianUInt16())) + 13
            default:
                throw RDPDecodeError.invalidDrawingOrder
            }
            guard byteCount >= 6, byteCount <= rest.count else {
                throw RDPDecodeError.invalidDrawingOrder
            }
            if controlFlags & 0x03 == 0x02 {
                try body(rest.prefix(byteCount))
            }
            rest = rest.dropFirst(byteCount)
        }
    }
}

/// FieldsPresentFlags of the windowing orders ([MS-RDPERP] 2.2.1.3.1.2, 2.2.1.3.2.2, 2.2.1.3.3.2).
struct RDPWindowingOrderFields: OptionSet {
    let rawValue: UInt32

    static let window = RDPWindowingOrderFields(rawValue: 0x0100_0000)
    static let notificationIcon = RDPWindowingOrderFields(rawValue: 0x0200_0000)
    static let desktop = RDPWindowingOrderFields(rawValue: 0x0400_0000)

    // Windows and notification icons.
    static let new = RDPWindowingOrderFields(rawValue: 0x1000_0000)
    static let deleted = RDPWindowingOrderFields(rawValue: 0x2000_0000)
    static let icon = RDPWindowingOrderFields(rawValue: 0x4000_0000)
    static let cachedIcon = RDPWindowingOrderFields(rawValue: 0x8000_0000)

    // Windows.
    static let appBarEdge = RDPWindowingOrderFields(rawValue: 0x0000_0001)
    static let owner = RDPWindowingOrderFields(rawValue: 0x0000_0002)
    static let title = RDPWindowingOrderFields(rawValue: 0x0000_0004)
    static let style = RDPWindowingOrderFields(rawValue: 0x0000_0008)
    static let show = RDPWindowingOrderFields(rawValue: 0x0000_0010)
    static let appBarState = RDPWindowingOrderFields(rawValue: 0x0000_0040)
    static let resizeMarginX = RDPWindowingOrderFields(rawValue: 0x0000_0080)
    static let windowRects = RDPWindowingOrderFields(rawValue: 0x0000_0100)
    static let visibility = RDPWindowingOrderFields(rawValue: 0x0000_0200)
    static let windowSize = RDPWindowingOrderFields(rawValue: 0x0000_0400)
    static let windowOffset = RDPWindowingOrderFields(rawValue: 0x0000_0800)
    static let visibleOffset = RDPWindowingOrderFields(rawValue: 0x0000_1000)
    static let bigIcon = RDPWindowingOrderFields(rawValue: 0x0000_2000)
    static let clientAreaOffset = RDPWindowingOrderFields(rawValue: 0x0000_4000)
    static let clientDelta = RDPWindowingOrderFields(rawValue: 0x0000_8000)
    static let clientAreaSize = RDPWindowingOrderFields(rawValue: 0x0001_0000)
    static let renderPlugInContent = RDPWindowingOrderFields(rawValue: 0x0002_0000)
    static let rootParent = RDPWindowingOrderFields(rawValue: 0x0004_0000)
    static let enforceServerZOrder = RDPWindowingOrderFields(rawValue: 0x0008_0000)
    static let overlayIcon = RDPWindowingOrderFields(rawValue: 0x0010_0000)
    static let noOverlayIcon = RDPWindowingOrderFields(rawValue: 0x0020_0000)
    static let overlayDescription = RDPWindowingOrderFields(rawValue: 0x0040_0000)
    static let taskbarButton = RDPWindowingOrderFields(rawValue: 0x0080_0000)
    static let resizeMarginY = RDPWindowingOrderFields(rawValue: 0x0800_0000)

    // Notification icons.
    static let notifyTip = RDPWindowingOrderFields(rawValue: 0x0000_0001)
    static let notifyInfoTip = RDPWindowingOrderFields(rawValue: 0x0000_0002)
    static let notifyState = RDPWindowingOrderFields(rawValue: 0x0000_0004)
    static let notifyVersion = RDPWindowingOrderFields(rawValue: 0x0000_0008)

    // The desktop.
    static let desktopNone = RDPWindowingOrderFields(rawValue: 0x0000_0001)
    static let desktopHooked = RDPWindowingOrderFields(rawValue: 0x0000_0002)
    static let desktopSyncCompleted = RDPWindowingOrderFields(rawValue: 0x0000_0004)
    static let desktopSyncBegan = RDPWindowingOrderFields(rawValue: 0x0000_0008)
    static let desktopZOrder = RDPWindowingOrderFields(rawValue: 0x0000_0010)
    static let desktopActiveWindow = RDPWindowingOrderFields(rawValue: 0x0000_0020)
}

/// Where the server last said a window is, from which its visible region counts: the client's own
/// moves change ``RDPRemoteAppWindow/origin`` alone.
struct RDPRemoteAppServerPlacement: Equatable, Sendable {
    /// WindowOffsetX and WindowOffsetY, from where the server counts.
    var origin = RDPRemoteAppPoint(x: 0, y: 0)
    /// VisibleOffsetX and VisibleOffsetY, where the server's visibility rectangles count from. Only
    /// Windows Vista, 7, Server 2008 and Server 2008 R2 ([MS-RDPERP] notes 6 and 7) and Weston let
    /// it differ from ``origin``.
    var visibleOffset = RDPRemoteAppPoint(x: 0, y: 0)
    /// How far the region kept is from the rectangles as they came.
    var regionShift = RDPRemoteAppPoint(x: 0, y: 0)
    /// What the server last said of the window's size, while it has the size of a move of the
    /// client's.
    var beforeMove: Size?

    struct Size: Equatable, Sendable {
        var size: RDPRemoteAppSize
        var visibleRegion: [RDPRemoteAppRect]
        var regionShift: RDPRemoteAppPoint
    }

    /// Where the visible offset is, counted from the window's corner.
    var visibleShift: RDPRemoteAppPoint {
        visibleOffset - origin
    }
}

extension RDPRemoteAppWindow {
    /// What Weston calls the desktop, as the owner of windows without one and as the active window
    /// when none is (RDP_RAIL_DESKTOP_WINDOW_ID in rdprail.c).
    static let westonDesktopID: UInt32 = 0xFFFF_FFFF

    /// Takes over the fields a New or Existing Window order has ([MS-RDPERP] 2.2.1.3.1.2.1), in
    /// the order they are sent. `primaryPlace` is where the server has the primary monitor.
    mutating func merge(
        _ fields: RDPWindowingOrderFields,
        placement: inout RDPRemoteAppServerPlacement,
        primaryPlace: RDPRemoteAppPoint,
        from cursor: inout ByteCursor
    ) throws {
        if fields.contains(.windowOffset) || fields.contains(.windowSize) {
            // Windows Server 2025 sends only what differs from what it said before (observed live): a
            // window moved but not sized as the client asked comes without its size.
            origin = placement.origin - primaryPlace
            if let before = placement.beforeMove {
                size = before.size
                visibleRegion = before.visibleRegion
                placement.regionShift = before.regionShift
                placement.beforeMove = nil
            }
        }
        if fields.contains(.owner) {
            let owner = try cursor.readLittleEndianUInt32()
            ownerID = owner == 0 || owner == Self.westonDesktopID ? nil : owner
        }
        if fields.contains(.style) {
            style = try cursor.readLittleEndianUInt32()
            extendedStyle = try cursor.readLittleEndianUInt32()
        }
        if fields.contains(.show) {
            // [MS-RDPERP] has only 0x05 besides these, for a window shown. Any other is taken as that:
            // none is worth losing the window.
            showState = switch try cursor.readUInt8() {
            case 0x00: .hidden
            case 0x02: .minimized
            case 0x03: .maximized
            default: .normal
            }
        }
        if fields.contains(.title) {
            title = try cursor.readRemoteAppString()
        }
        if fields.contains(.clientAreaOffset) {
            clientAreaOrigin = try cursor.readRemoteAppPoint()
        }
        if fields.contains(.clientAreaSize) {
            clientAreaSize = try cursor.readRemoteAppSize()
        }
        if fields.contains(.resizeMarginX) {
            resizeMargins.left = try cursor.readRemoteAppExtent()
            resizeMargins.right = try cursor.readRemoteAppExtent()
        }
        if fields.contains(.resizeMarginY) {
            resizeMargins.top = try cursor.readRemoteAppExtent()
            resizeMargins.bottom = try cursor.readRemoteAppExtent()
        }
        if fields.contains(.renderPlugInContent) {
            isDrawnByPlugIn = try cursor.readUInt8() != 0
        }
        if fields.contains(.rootParent) {
            rootParentID = try cursor.readLittleEndianUInt32()
        }
        if fields.contains(.windowOffset) {
            placement.origin = try cursor.readRemoteAppPoint()
            origin = placement.origin - primaryPlace
        }
        if fields.contains(.clientDelta) {
            clientAreaDelta = try cursor.readRemoteAppPoint()
        }
        if fields.contains(.windowSize) {
            size = try cursor.readRemoteAppSize()
        }
        if fields.contains(.windowRects) {
            // The window's shape, not kept: the visible region is within it.
            _ = try cursor.readRemoteAppRects()
        }
        if fields.contains(.visibleOffset) {
            placement.visibleOffset = try cursor.readRemoteAppPoint()
        }
        if fields.contains(.visibility) {
            visibleRegion = try cursor.readRemoteAppRects()
            placement.regionShift = RDPRemoteAppPoint(x: 0, y: 0)
        }
        if fields.contains(.visibleOffset) || fields.contains(.visibility) {
            // [MS-RDPERP] 2.2.1.3.1.2.1 calls the rectangles window coordinates, but FreeRDP's X11
            // client counts them from the visible offset. That holds for xrdp 0.10.1, which sends
            // 0,0,480,320 with the window's own offset, and for Weston (rdprail.c), which sends
            // desktop coordinates with a visible offset of 0,0. Either can come without the other.
            let shift = placement.visibleShift
            visibleRegion = visibleRegion.moved(by: shift - placement.regionShift)
            placement.regionShift = shift
            if fields.contains(.visibility) {
                placement.beforeMove?.visibleRegion = visibleRegion
            } else if let before = placement.beforeMove {
                placement.beforeMove?.visibleRegion = before.visibleRegion.moved(by: shift - before.regionShift)
            }
            placement.beforeMove?.regionShift = shift
        }
        if fields.contains(.noOverlayIcon) {
            overlayIcon = nil
            overlayDescription = ""
        }
        if fields.contains(.overlayDescription) {
            overlayDescription = try cursor.readRemoteAppString()
        }
        if fields.contains(.taskbarButton) {
            // 1 has the client remove the window's tab. Weston sends it for a dialog, and 0 for a
            // main window.
            hasTaskbarButton = try cursor.readUInt8() == 0
        }
        if fields.contains(.enforceServerZOrder) {
            enforcesServerOrder = try cursor.readUInt8() != 0
        }
        if fields.contains(.appBarState) {
            isAppBar = try cursor.readUInt8() != 0
        }
        if fields.contains(.appBarEdge) {
            appBarEdge = try Edge(rawValue: cursor.readUInt8())
        }
    }
}

extension RDPRemoteAppPoint {
    /// Not farther from the desktop than any window is, for the same reason as a size has a bound.
    /// Windows Server 2025 has minimized windows at -64,000 on a desktop at 200 % (observed live).
    var bounded: RDPRemoteAppPoint {
        let places = Int32(-1_000_000) ... 1_000_000
        return RDPRemoteAppPoint(
            x: min(max(x, places.lowerBound), places.upperBound),
            y: min(max(y, places.lowerBound), places.upperBound)
        )
    }
}

/// How many rectangles the client keeps of a window's visible region.
private let maximumRegionRectCount = 256

extension ByteCursor {
    /// UNICODE_STRING ([MS-RDPERP] 2.2.1.2.1). A window title is at most 520 bytes, but xrdp sends
    /// one of any length (rail_win_get_text in chansrv/rail.c): it is cut there, between
    /// characters. It can come with its terminator.
    mutating func readRemoteAppString() throws -> String {
        let maximumByteCount = 520
        let byteCount = try Int(readLittleEndianUInt16())
        var text = try ByteCursor(readData(count: byteCount).prefix(maximumByteCount))
        var codeUnits: [UInt16] = []
        while text.remaining >= 2 {
            try codeUnits.append(text.readLittleEndianUInt16())
        }
        if byteCount > maximumByteCount, let last = codeUnits.last, UTF16.isLeadSurrogate(last) {
            codeUnits.removeLast()
        }
        return String(decoding: codeUnits.prefix { $0 != 0 }, as: UTF16.self)
    }

    fileprivate mutating func readRemoteAppPoint() throws -> RDPRemoteAppPoint {
        try RDPRemoteAppPoint(
            x: Int32(bitPattern: readLittleEndianUInt32()),
            y: Int32(bitPattern: readLittleEndianUInt32())
        ).bounded
    }

    fileprivate mutating func readRemoteAppSize() throws -> RDPRemoteAppSize {
        try RDPRemoteAppSize(width: readRemoteAppExtent(), height: readRemoteAppExtent())
    }

    /// A width, a height or a margin. No desktop reaches 32,768 pixels, so none is more: an app that
    /// makes a window as large as a server says could not take it. AppKit raises an exception for a
    /// frame that passes 2^31.
    fileprivate mutating func readRemoteAppExtent() throws -> UInt32 {
        try min(readLittleEndianUInt32(), 0x7FFF)
    }

    /// A 16-bit count and as many TS_RECTANGLE_16, which the order's own 16-bit size bounds.
    /// [MS-RDPERP] 2.2.1.2.2 has unsigned edges, but Weston's wrap for a window that sticks out of
    /// the desktop: `0b 00 f9 ff 37 02 9a 01` for one at 11,-7. No desktop reaches 32,768 pixels,
    /// so every edge reads as signed.
    ///
    /// Up to 8,190 fit in an order. Past ``maximumRegionRectCount``, which bounds what a server can
    /// make the client keep, the rectangle around them all takes their place.
    fileprivate mutating func readRemoteAppRects() throws -> [RDPRemoteAppRect] {
        let count = try Int(readLittleEndianUInt16())
        guard count * 8 <= remaining else {
            throw RDPDecodeError.truncated(needed: count * 8, remaining: remaining)
        }
        let rects = try (0 ..< count).map { _ in
            try RDPRemoteAppRect(
                left: readRemoteAppEdge(),
                top: readRemoteAppEdge(),
                right: readRemoteAppEdge(),
                bottom: readRemoteAppEdge()
            )
        }
        guard count > maximumRegionRectCount else {
            return rects
        }
        return [rects.dropFirst().reduce(rects[0]) { bounds, rect in
            RDPRemoteAppRect(
                left: min(bounds.left, rect.left),
                top: min(bounds.top, rect.top),
                right: max(bounds.right, rect.right),
                bottom: max(bounds.bottom, rect.bottom)
            )
        }]
    }

    private mutating func readRemoteAppEdge() throws -> Int32 {
        try Int32(Int16(bitPattern: readLittleEndianUInt16()))
    }
}

/// Where the server wants an icon kept, to show it again without sending it
/// ([MS-RDPERP] 2.2.1.2.4).
struct RDPRemoteAppIconCacheKey: Hashable {
    var entry: UInt16
    var cache: UInt8

    init(from cursor: inout ByteCursor) throws {
        entry = try cursor.readLittleEndianUInt16()
        cache = try cursor.readUInt8()
    }
}

extension RDPRemoteAppIcon {
    /// What TS_RAIL_CLIENTSTATUS_HIGH_DPI_ICONS_SUPPORTED announces ([MS-RDPERP] 2.2.2.2.2).
    static let maximumDimension = 96

    /// TS_ICON_INFO after its cache key ([MS-RDPERP] 2.2.1.2.3). The bitmaps are those of a
    /// Windows DIB: rows from the bottom padded to 4 bytes (the 16-pixel mask in the capture in
    /// 4.1.1.3 has 64 bytes), color tables of blue, green, red and an unused byte, 16 bpp as
    /// RGB555, which FreeRDP reads too (freerdp_image_copy_from_icon_data).
    init(from cursor: inout ByteCursor) throws {
        let bitsPerPixel = try Int(cursor.readUInt8())
        let width = try Int(cursor.readLittleEndianUInt16())
        let height = try Int(cursor.readLittleEndianUInt16())
        let hasColorTable = [1, 4, 8].contains(bitsPerPixel)
        let colorTableByteCount = hasColorTable ? try Int(cursor.readLittleEndianUInt16()) : 0
        let maskByteCount = try Int(cursor.readLittleEndianUInt16())
        let colorByteCount = try Int(cursor.readLittleEndianUInt16())
        let mask = try [UInt8](cursor.readData(count: maskByteCount))
        let colorTable = try [UInt8](cursor.readData(count: colorTableByteCount))
        let color = try [UInt8](cursor.readData(count: colorByteCount))

        let maskRowByteCount = (width + 31) / 32 * 4
        let colorRowByteCount = (width * bitsPerPixel + 31) / 32 * 4
        guard hasColorTable || [16, 24, 32].contains(bitsPerPixel),
              (1 ... Self.maximumDimension).contains(width),
              (1 ... Self.maximumDimension).contains(height),
              mask.isEmpty || mask.count >= maskRowByteCount * height,
              color.count >= colorRowByteCount * height
        else {
            throw RDPDecodeError.invalidDrawingOrder
        }

        // An icon without an alpha channel can still come at 32 bpp, with every alpha 0.
        let pixelBytes = color.prefix(colorRowByteCount * height)
        let usesAlpha = bitsPerPixel == 32 && stride(from: 3, to: pixelBytes.count, by: 4).contains { color[$0] != 0 }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0 ..< height {
            let colorRow = (height - 1 - row) * colorRowByteCount
            let maskRow = (height - 1 - row) * maskRowByteCount
            for column in 0 ..< width {
                let isMasked = !mask.isEmpty && mask[maskRow + column / 8] & (0x80 >> (column % 8)) != 0
                if isMasked, !usesAlpha {
                    continue
                }
                let source = Self.color(in: color, row: colorRow, column: column, bitsPerPixel: bitsPerPixel, table: colorTable)
                // The colors come as they are, not multiplied by alpha: the capture in 4.1.1.3 has
                // some above their alpha.
                let alpha = usesAlpha ? source.alpha : 0xFF
                let pixel = (row * width + column) * 4
                pixels[pixel] = RDPRemotePointerBitmap.premultiplied(source.red, by: alpha)
                pixels[pixel + 1] = RDPRemotePointerBitmap.premultiplied(source.green, by: alpha)
                pixels[pixel + 2] = RDPRemotePointerBitmap.premultiplied(source.blue, by: alpha)
                pixels[pixel + 3] = alpha
            }
        }
        self.init(width: width, height: height, pixels: Data(pixels))
    }

    private struct Color {
        var red: UInt8 = 0
        var green: UInt8 = 0
        var blue: UInt8 = 0
        var alpha: UInt8 = 0xFF
    }

    private static func color(
        in bytes: [UInt8],
        row: Int,
        column: Int,
        bitsPerPixel: Int,
        table: [UInt8]
    ) -> Color {
        switch bitsPerPixel {
        case 16:
            let value = Int(bytes[row + column * 2]) | Int(bytes[row + column * 2 + 1]) << 8
            return Color(
                red: UInt8(((value >> 10 & 0x1F) * 255 + 15) / 31),
                green: UInt8(((value >> 5 & 0x1F) * 255 + 15) / 31),
                blue: UInt8(((value & 0x1F) * 255 + 15) / 31)
            )
        case 24, 32:
            let offset = row + column * bitsPerPixel / 8
            return Color(
                red: bytes[offset + 2],
                green: bytes[offset + 1],
                blue: bytes[offset],
                alpha: bitsPerPixel == 32 ? bytes[offset + 3] : 0xFF
            )
        default:
            // The leftmost pixel is in the byte's high bits.
            let bit = column * bitsPerPixel
            let shift = 8 - bitsPerPixel - bit % 8
            let index = Int(bytes[row + bit / 8]) >> shift & (1 << bitsPerPixel - 1)
            guard index * 4 + 2 < table.count else {
                return Color()
            }
            return Color(red: table[index * 4 + 2], green: table[index * 4 + 1], blue: table[index * 4])
        }
    }
}

private extension [RDPRemoteAppRect] {
    func moved(by change: RDPRemoteAppPoint) -> [RDPRemoteAppRect] {
        map { rect in
            RDPRemoteAppRect(
                left: rect.left &+ change.x,
                top: rect.top &+ change.y,
                right: rect.right &+ change.x,
                bottom: rect.bottom &+ change.y
            )
        }
    }
}
