import Foundation
@testable import RDPKit
import Testing

// Windowing orders ([MS-RDPERP] 2.2.1.3) and what they add up to. "Capture" is a network capture
// in its section 4.

/// The capture of a new window in 4.1.1.1. Its OrderSize and flags count one more byte than the
/// dump shows, that of EnforceServerZOrder, added here as 0.
private let newWindowCapture = hexData("""
2e 81 00 9e df 08 19 58 01 12 00 00 00 00 00 00
00 cf 14 00 01 00 00 05 1a 00 46 00 69 00 6c 00
65 00 20 00 45 00 78 00 70 00 6c 00 6f 00 72 00
65 00 72 00 1b 01 00 00 34 01 00 00 07 00 00 00
07 00 00 00 00 00 00 00 07 00 00 00 8d 00 00 00
9a 00 00 00 8e 00 00 00 9a 00 00 00 e6 05 00 00
42 03 00 00 01 00 00 00 00 00 e6 05 42 03 8d 00
00 00 9a 00 00 00 01 00 00 00 00 00 e6 05 42 03
00
""")

/// A windowing order of `flags`, then `body`: a window or notification icon order's IDs and fields.
private func order(_ flags: UInt32, _ body: Data = Data()) -> Data {
    var data = Data([0x2E])
    data.appendLittleEndianUInt16(UInt16(7 + body.count))
    data.appendLittleEndianUInt32(flags)
    data.append(body)
    return data
}

private func windowOrder(_ id: UInt32, flags: UInt32, _ body: Data = Data()) -> Data {
    order(0x0100_0000 | flags, uint32(id) + body)
}

private func newWindow(_ id: UInt32) -> Data {
    windowOrder(id, flags: 0x1000_0000)
}

private func uint32(_ values: UInt32...) -> Data {
    values.reduce(into: Data()) { $0.appendLittleEndianUInt32($1) }
}

private func unicodeString(_ string: String) -> Data {
    let text = utf16LittleEndian(string)
    var data = Data()
    data.appendLittleEndianUInt16(UInt16(text.count))
    return data + text
}

/// TS_ICON_INFO with these bitmaps.
private func iconInfo(
    entry: UInt16 = 0xFFFF,
    cache: UInt8 = 0xFF,
    bitsPerPixel: UInt8,
    width: UInt16,
    height: UInt16,
    colorTable: Data? = nil,
    mask: Data,
    color: Data
) -> Data {
    var data = Data()
    data.appendLittleEndianUInt16(entry)
    data.appendUInt8(cache)
    data.appendUInt8(bitsPerPixel)
    data.appendLittleEndianUInt16(width)
    data.appendLittleEndianUInt16(height)
    if let colorTable {
        data.appendLittleEndianUInt16(UInt16(colorTable.count))
    }
    data.appendLittleEndianUInt16(UInt16(mask.count))
    data.appendLittleEndianUInt16(UInt16(color.count))
    return data + mask + (colorTable ?? Data()) + color
}

/// A 1x1 opaque icon of one color.
private func pixelIcon(entry: UInt16 = 0xFFFF, cache: UInt8 = 0xFF, blue: UInt8) -> Data {
    iconInfo(
        entry: entry,
        cache: cache,
        bitsPerPixel: 32,
        width: 1,
        height: 1,
        mask: Data(),
        color: Data([blue, 0, 0, 0xFF])
    )
}

private func windowID(created event: RDPRemoteAppEvent) -> UInt32? {
    guard case let .windowCreated(window) = event else {
        return nil
    }
    return window.id
}

extension RDPRemoteAppWindowModel {
    var windows: [UInt32: RDPRemoteAppWindow] {
        entries.mapValues(\.window)
    }
}

// MARK: Windows

@Test func newWindowOrderMatchesTheSpecCapture() throws {
    var model = RDPRemoteAppWindowModel()
    let events = try model.apply(newWindowCapture)

    var window = RDPRemoteAppWindow(id: 0x0012_0158)
    window.style = 0x14CF_0000
    window.extendedStyle = 0x0000_0100
    window.showState = .normal
    window.title = "File Explorer"
    window.clientAreaOrigin = RDPRemoteAppPoint(x: 283, y: 308)
    window.resizeMargins = .init(left: 7, top: 0, right: 7, bottom: 7)
    window.origin = RDPRemoteAppPoint(x: 141, y: 154)
    window.clientAreaDelta = RDPRemoteAppPoint(x: 142, y: 154)
    window.size = RDPRemoteAppSize(width: 1_510, height: 834)
    window.visibleRegion = [RDPRemoteAppRect(left: 0, top: 0, right: 1_510, bottom: 834)]
    #expect(events == [.windowCreated(window)])
    #expect(window.ownerID == nil)
}

/// What Windows Server 2025 sent for a window with its client area at 201,151 on the desktop, and as
/// it was moved to 300,200. Neither field is what [MS-RDPERP] has it as, and both stay as they came.
@Test func clientAreaIsWhereWindowsSaysItIs() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(hexData("""
    2e 66 00 9e df 00 19 f4 00 02 00 00 00 00 00 00 00 0f 00 00 00 04 00 05 00 00
    8a 01 00 00 0f 01 00 00 07 00 00 00 07 00 00 00 00 00 00 00 07 00 00 00
    c8 00 00 00 78 00 00 00 c2 00 00 00 97 00 00 00 e2 01 00 00 60 01 00 00
    01 00 00 00 00 00 e2 01 60 01 c8 00 00 00 78 00 00 00 01 00 00 00 00 00 e2 01 60 01
    """))
    let window = try #require(model.window(0x0002_00F4))
    #expect(window.origin == .init(x: 200, y: 120))
    #expect(window.clientAreaDelta == .init(x: 194, y: 151))
    #expect(window.clientAreaOrigin == .init(x: 394, y: 271))

    _ = try model.apply(hexData("""
    2e 2b 00 00 d8 00 01 f4 00 02 00 52 02 00 00 af 01 00 00 2c 01 00 00 c8 00 00 00
    26 01 00 00 e7 00 00 00 2c 01 00 00 c8 00 00 00
    """))
    let moved = try #require(model.window(0x0002_00F4))
    #expect(moved.origin == .init(x: 300, y: 200))
    #expect(moved.clientAreaDelta == .init(x: 294, y: 231))
    #expect(moved.clientAreaOrigin == .init(x: 594, y: 431))
}

/// Every field, each with a value of its own, so a field read out of turn shows.
@Test func windowOrderFieldsAreReadInWireOrder() throws {
    var body = uint32(0x0101) // OWNER
    body += uint32(0x0202, 0x0303) // STYLE
    body += Data([0x03]) // SHOW
    body += unicodeString("Title\0")
    body += uint32(UInt32(bitPattern: -5), 6) // CLIENTAREAOFFSET
    body += uint32(70, 80) // CLIENTAREASIZE
    body += uint32(1, 2) // RESIZE_MARGIN_X
    body += uint32(3, 4) // RESIZE_MARGIN_Y
    body += Data([0x01]) // RPCONTENT
    body += uint32(0x0404) // ROOTPARENT
    body += uint32(UInt32(bitPattern: -10), 11) // WNDOFFSET
    body += uint32(12, 13) // CLIENTDELTA
    body += uint32(140, 150) // WNDSIZE
    body += hexData("02 00 01 00 02 00 03 00 04 00 05 00 06 00 07 00 08 00") // WNDRECTS
    body += uint32(16, 17) // VISOFFSET
    body += hexData("01 00 01 00 02 00 03 00 04 00") // VISIBILITY
    body += unicodeString("Badge") // OVERLAY_DESCRIPTION
    body += Data([0x01]) // TASKBAR_BUTTON
    body += Data([0x01]) // ENFORCE_SERVER_ZORDER
    body += Data([0x01]) // APPBAR_STATE
    body += Data([0x03]) // APPBAR_EDGE

    var model = RDPRemoteAppWindowModel()
    let events = try model.apply(windowOrder(9, flags: 0x10EF_DFDF | 0x0800_0000, body))

    var window = RDPRemoteAppWindow(id: 9)
    window.ownerID = 0x0101
    window.style = 0x0202
    window.extendedStyle = 0x0303
    window.showState = .maximized
    window.title = "Title"
    window.clientAreaOrigin = RDPRemoteAppPoint(x: -5, y: 6)
    window.clientAreaSize = RDPRemoteAppSize(width: 70, height: 80)
    window.resizeMargins = .init(left: 1, top: 3, right: 2, bottom: 4)
    window.isDrawnByPlugIn = true
    window.rootParentID = 0x0404
    window.origin = RDPRemoteAppPoint(x: -10, y: 11)
    window.clientAreaDelta = RDPRemoteAppPoint(x: 12, y: 13)
    window.size = RDPRemoteAppSize(width: 140, height: 150)
    // 26,6 from the window's corner, where the visible offset is.
    window.visibleRegion = [RDPRemoteAppRect(left: 27, top: 8, right: 29, bottom: 10)]
    window.overlayDescription = "Badge"
    window.hasTaskbarButton = false
    window.enforcesServerOrder = true
    window.isAppBar = true
    window.appBarEdge = .bottom
    #expect(events == [.windowCreated(window)])
}

/// AppKit raises an exception for a window whose frame passes 2^31, and an app can make one as the
/// server says.
@Test func aWindowsPlaceAndSizeHaveABound() throws {
    let lowest = UInt32(bitPattern: Int32.min)
    var model = RDPRemoteAppWindowModel()
    var body = uint32(.max, 5, .max, .max) // RESIZE_MARGIN_X, RESIZE_MARGIN_Y
    body += uint32(lowest, UInt32(bitPattern: Int32.max)) // WNDOFFSET
    body += uint32(.max, 0x8000_0000) // WNDSIZE
    var window = RDPRemoteAppWindow(id: 1)
    window.resizeMargins = .init(left: 32_767, top: 32_767, right: 5, bottom: 32_767)
    window.origin = RDPRemoteAppPoint(x: -1_000_000, y: 1_000_000)
    window.size = RDPRemoteAppSize(width: 32_767, height: 32_767)
    #expect(try model.apply(windowOrder(1, flags: 0x1800_0C80, body)) == [.windowCreated(window)])

    // Where the server has the primary monitor.
    window.origin = RDPRemoteAppPoint(x: 0, y: 2_000_000)
    #expect(model.setPrimaryPlace(RDPRemoteAppPoint(x: .min, y: .min)) == [.windowUpdated(window)])

    // Windows', minimized at 200 %.
    window.origin = RDPRemoteAppPoint(x: -64_000 + 1_000_000, y: -64_000 + 1_000_000)
    let minimized = UInt32(bitPattern: -64_000)
    #expect(try model.apply(windowOrder(1, flags: 0x0800, uint32(minimized, minimized))) == [.windowUpdated(window)])
}

@Test func windowUpdatesMergeIntoTheStateSoFar() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindowCapture)
    var window = try #require(model.windows[0x0012_0158])

    // A title alone.
    window.title = "Downloads"
    #expect(try model.apply(windowOrder(window.id, flags: 0x04, unicodeString("Downloads"))) == [.windowUpdated(window)])
    // Minimized, then moved.
    window.showState = .minimized
    #expect(try model.apply(windowOrder(window.id, flags: 0x10, Data([0x02]))) == [.windowUpdated(window)])
    window.origin = RDPRemoteAppPoint(x: 1, y: 2)
    window.visibleRegion = []
    #expect(try model.apply(windowOrder(window.id, flags: 0x0A00, uint32(1, 2) + hexData("00 00")))
        == [.windowUpdated(window)])

    // Orders for a window the client does not know are ignored ([MS-RDPERP] 3.2.5.1.6).
    #expect(try model.apply(windowOrder(5, flags: 0x04, unicodeString("x"))).isEmpty)
    #expect(try model.apply(windowOrder(5, flags: 0x2000_0000)).isEmpty)
    #expect(Array(model.windows.keys) == [window.id])
}

@Test func malformedWindowOrderLeavesTheWindowAsItWas() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindowCapture)
    let window = model.windows[0x0012_0158]
    let malformed = [
        windowOrder(0x0012_0158, flags: 0x14, Data([0x02]) + hexData("08 00 41 00")), // title past the order
        windowOrder(0x0012_0158, flags: 0x0100, hexData("ff ff 00 00")), // 65,535 rectangles
        order(0x0000_0000, uint32(0x0012_0158)), // neither a window, an icon nor the desktop
        order(0x0100_0000), // no WindowId
    ]
    for bytes in malformed {
        #expect(throws: RDPDecodeError.self, "\(bytes.rdpHexString)") { try model.apply(bytes) }
        #expect(model.windows == window.map { [$0.id: $0] })
    }
    #expect(throws: RDPDecodeError.self) { try model.apply(windowOrder(6, flags: 0x1000_0004, hexData("02"))) }
    #expect(model.windows.count == 1)
    // Any cut of a valid order.
    for count in 0 ..< newWindowCapture.count {
        var model = RDPRemoteAppWindowModel()
        #expect(throws: RDPDecodeError.self) { try model.apply(newWindowCapture.prefix(count)) }
        #expect(model.windows.isEmpty)
    }
}

/// xrdp sends titles of any length (rail_win_get_text in chansrv/rail.c), past the 520 bytes that
/// [MS-RDPERP] 2.2.1.2.1 allows.
@Test(arguments: [261, 300, 32_000]) func longTitleIsCutAndCostsNoWindow(length: Int) throws {
    var model = RDPRemoteAppWindowModel()
    let title = String(repeating: "t", count: length)
    // SHOW, TITLE and WNDOFFSET: the fields after the title still count.
    let body = Data([0x05]) + unicodeString(title) + uint32(30, 40)
    guard case let .windowCreated(window) = try model.apply(windowOrder(6, flags: 0x1000_0814, body)).first else {
        Issue.record("no window")
        return
    }
    #expect(window.title == String(title.prefix(260)))
    #expect(window.origin == RDPRemoteAppPoint(x: 30, y: 40))
    #expect(try model.apply(windowOrder(6, flags: 0x04, unicodeString("Short"))).count == 1)
    #expect(model.windows[6]?.title == "Short")

    // A character outside the Basic Multilingual Plane at the cut goes whole.
    _ = try model.apply(windowOrder(6, flags: 0x04, unicodeString(String(repeating: "t", count: 259) + "😀 and on")))
    #expect(model.windows[6]?.title == String(repeating: "t", count: 259))
    _ = try model.apply(windowOrder(6, flags: 0x04, unicodeString(String(repeating: "t", count: 258) + "😀 and on")))
    #expect(model.windows[6]?.title == String(repeating: "t", count: 258) + "😀")
}

@Test func unknownShowStateAndEdgeCostNoWindow() throws {
    var model = RDPRemoteAppWindowModel()
    var window = RDPRemoteAppWindow(id: 6)
    window.showState = .normal
    window.title = "App"
    // SW_SHOWNORMAL, and an edge there is not.
    let body = Data([0x01]) + unicodeString("App") + Data([0x04])
    #expect(try model.apply(windowOrder(6, flags: 0x1000_0015, body)) == [.windowCreated(window)])
}

/// TaskbarButton 1 has the client remove the tab ([MS-RDPERP] 2.2.1.3.1.2.1). Weston sends 0 for a
/// main window and 1 for its dialog.
@Test func taskbarButtonIsTheServersToRemove() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindow(1))
    #expect(model.windows[1]?.hasTaskbarButton == true)
    _ = try model.apply(windowOrder(1, flags: 0x0080_0000, Data([1])))
    #expect(model.windows[1]?.hasTaskbarButton == false)
    _ = try model.apply(windowOrder(1, flags: 0x0080_0000, Data([0])))
    #expect(model.windows[1]?.hasTaskbarButton == true)
}

@Test func deletedWindowOrderMatchesTheSpecCapture() throws {
    var model = RDPRemoteAppWindowModel()
    // 4.1.1.2
    let deleted = hexData("2e 0b 00 00 00 00 21 24 00 03 00")
    #expect(try model.apply(deleted).isEmpty)
    _ = try model.apply(newWindow(0x0003_0024))
    #expect(try model.apply(deleted) == [.windowDeleted(id: 0x0003_0024)])
    #expect(model.windows.isEmpty)
}

@Test func windowSentAsNewAgainStartsOverButForWhatOtherOrdersBring() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindowCapture)
    _ = try model.apply(windowOrder(0x0012_0158, flags: 0x4000_0000, pixelIcon(blue: 0xFF)))
    _ = try model.apply(windowOrder(0x0012_0158, flags: 0x4000_2000, pixelIcon(blue: 0xFE)))
    _ = try model.apply(windowOrder(0x0012_0158, flags: 0x4010_0000, pixelIcon(blue: 0xFD)))
    _ = model.setApplication("App", processID: 7, processImageName: "app.exe", ofWindow: 0x0012_0158)
    _ = model.setCloaked(true, window: 0x0012_0158)
    let limits = RDPRemoteAppWindow.SizeLimits(
        maximizedOrigin: .init(x: 0, y: 0),
        maximizedSize: .init(width: 1, height: 2),
        minimumSize: .init(width: 3, height: 4),
        maximumSize: .init(width: 5, height: 6)
    )
    _ = model.setSizeLimits(limits, ofWindow: 0x0012_0158)

    let events = try model.apply(windowOrder(0x0012_0158, flags: 0x1000_0004, unicodeString("Again")))
    var window = RDPRemoteAppWindow(id: 0x0012_0158)
    window.title = "Again"
    window.smallIcon = RDPRemoteAppIcon(width: 1, height: 1, pixels: Data([0, 0, 0xFF, 0xFF]))
    window.largeIcon = RDPRemoteAppIcon(width: 1, height: 1, pixels: Data([0, 0, 0xFE, 0xFF]))
    window.overlayIcon = RDPRemoteAppIcon(width: 1, height: 1, pixels: Data([0, 0, 0xFD, 0xFF]))
    window.isCloaked = true
    window.sizeLimits = limits
    window.applicationID = "App"
    window.processID = 7
    window.processImageName = "app.exe"
    #expect(events == [.windowUpdated(window)])
}

@Test func windowAndNotificationIconCountsAreBounded() throws {
    var model = RDPRemoteAppWindowModel()
    for id in 1 ... UInt32(RDPRemoteAppWindowModel.maximumWindowCount) {
        _ = try model.apply(newWindow(id))
        _ = try model.apply(order(0x1200_0000, uint32(1, id)))
    }
    #expect(throws: RDPRemoteAppWindowModelError.tooManyWindows) { try model.apply(newWindow(0xFFFF)) }
    #expect(throws: RDPRemoteAppWindowModelError.tooManyNotificationIcons) {
        try model.apply(order(0x1200_0000, uint32(1, 0xFFFF)))
    }
    // One that is there can still be sent again, and another once one has gone.
    #expect(try model.apply(newWindow(1)).count == 1)
    _ = try model.apply(windowOrder(1, flags: 0x2000_0000))
    #expect(try model.apply(newWindow(0xFFFF)).compactMap(windowID(created:)) == [0xFFFF])
}

// MARK: Icons

@Test func windowIconsSmallLargeAndOverlay() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindow(1))
    _ = try model.apply(windowOrder(1, flags: 0x4000_0000, pixelIcon(blue: 1)))
    // An icon order's NEW flag does not start the window over.
    _ = try model.apply(windowOrder(1, flags: 0x5000_2000, pixelIcon(blue: 2)))
    _ = try model.apply(windowOrder(1, flags: 0x4010_0000, pixelIcon(blue: 3)))
    var window = try #require(model.windows[1])
    #expect(window.smallIcon?.pixels == Data([0, 0, 1, 0xFF]))
    #expect(window.largeIcon?.pixels == Data([0, 0, 2, 0xFF]))
    #expect(window.overlayIcon?.pixels == Data([0, 0, 3, 0xFF]))
    _ = try model.apply(windowOrder(1, flags: 0x0040_0000, unicodeString("3 unread")))
    #expect(model.windows[1]?.overlayDescription == "3 unread")
    // ICON_OVERLAY_NULL takes the badge away, and what it said.
    _ = try model.apply(windowOrder(1, flags: 0x0020_0000))
    window.overlayIcon = nil
    #expect(model.windows[1] == window)
}

@Test func cachedIconsStayWithinTheNegotiatedSize() throws {
    var model = RDPRemoteAppWindowModel()
    model.iconCacheSize = RDPRemoteAppIconCacheSize(caches: 3, entries: 12)
    _ = try model.apply(newWindow(1))
    // The order that fills the cache can be for a window the client does not know.
    #expect(try model.apply(windowOrder(9, flags: 0x4000_0000, pixelIcon(entry: 11, cache: 2, blue: 7))).isEmpty)
    _ = try model.apply(windowOrder(1, flags: 0x8000_0000, hexData("0b 00 02")))
    #expect(model.windows[1]?.smallIcon?.pixels == Data([0, 0, 7, 0xFF]))
    // It outlives the windows, as a resynchronization can name it.
    _ = try model.apply(order(0x0400_000A))
    _ = try model.apply(newWindow(2))
    _ = try model.apply(windowOrder(2, flags: 0x8000_2000, hexData("0b 00 02")))
    #expect(model.windows[2]?.largeIcon?.pixels == Data([0, 0, 7, 0xFF]))

    for (entry, cache) in [(UInt16(12), UInt8(0)), (0, 3), (0xFFFF, 0xFF)] {
        _ = try model.apply(windowOrder(2, flags: 0x4000_0000, pixelIcon(entry: entry, cache: cache, blue: 8)))
        #expect(model.windows[2]?.smallIcon?.pixels == Data([0, 0, 8, 0xFF]))
        var key = Data()
        key.appendLittleEndianUInt16(entry)
        key.appendUInt8(cache)
        #expect(throws: RDPRemoteAppWindowModelError.iconNotCached) {
            try model.apply(windowOrder(2, flags: 0x8000_0000, key))
        }
    }
}

/// The marker window's orders fill the cache like any other's, which other windows then name.
@Test func iconSentForTheMarkerWindowIsCached() throws {
    var model = RDPRemoteAppWindowModel()
    model.iconCacheSize = .maximum
    _ = model.setMarkerWindow(9)
    _ = try model.apply(newWindow(1))
    #expect(try model.apply(windowOrder(9, flags: 0x4000_0000, pixelIcon(entry: 0, cache: 0, blue: 7))).isEmpty)
    #expect(try model.apply(hexData("2e 0e 00 00 00 00 81 01 00 00 00 00 00 00")).count == 1)
    #expect(model.windows[1]?.smallIcon?.pixels == Data([0, 0, 7, 0xFF]))
}

private func decodedIcon(_ info: Data) throws -> RDPRemoteAppIcon {
    var cursor = ByteCursor(info)
    _ = try RDPRemoteAppIconCacheKey(from: &cursor)
    let icon = try RDPRemoteAppIcon(from: &cursor)
    #expect(cursor.remaining == 0)
    return icon
}

@Test func iconsDecodeAtEveryDepth() throws {
    // Two pixels wide and high: red, green on top, blue and a masked pixel below. Rows come from
    // the bottom, padded to 4 bytes.
    let mask = hexData("40 00 00 00 00 00 00 00")
    let expected = Data([
        0xFF, 0, 0, 0xFF, 0, 0xFF, 0, 0xFF,
        0, 0, 0xFF, 0xFF, 0, 0, 0, 0,
    ])
    let table = hexData("ff 00 00 00 00 ff 00 00 00 00 ff 00 12 34 56 00") // blue, green, red, other
    let depths: [(UInt8, Data?, Data)] = [
        (4, table, hexData("03 00 00 00 21 00 00 00")),
        (8, table, hexData("00 03 00 00 02 01 00 00")),
        (16, nil, hexData("1f 00 ff 7f 00 7c e0 03")),
        (24, nil, hexData("ff 00 00 12 34 56 00 00 00 00 ff 00 ff 00 00 00")),
        // No alpha at all, so the mask counts.
        (32, nil, hexData("ff 00 00 00 12 34 56 00 00 00 ff 00 00 ff 00 00")),
    ]
    for (bitsPerPixel, colorTable, color) in depths {
        let icon = try decodedIcon(iconInfo(
            bitsPerPixel: bitsPerPixel,
            width: 2,
            height: 2,
            colorTable: colorTable,
            mask: mask,
            color: color
        ))
        #expect(icon.width == 2 && icon.height == 2 && icon.bytesPerRow == 8)
        #expect(icon.pixels == expected, "\(bitsPerPixel) bpp")
    }
    // 1 bpp: the two entries of its table.
    let monochrome = try decodedIcon(iconInfo(
        bitsPerPixel: 1,
        width: 2,
        height: 1,
        colorTable: hexData("00 00 00 00 ff ff ff 00"),
        mask: Data(),
        color: hexData("40 00 00 00")
    ))
    #expect(monochrome.pixels == Data([0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
}

@Test func iconAlphaDecidesOverTheMaskAndMultipliesTheColors() throws {
    let icon = try decodedIcon(iconInfo(
        bitsPerPixel: 32,
        width: 2,
        height: 1,
        mask: hexData("c0 00 00 00"),
        color: hexData("00 00 ff 80 18 36 80 00")
    ))
    #expect(icon.pixels == Data([0x80, 0, 0, 0x80, 0, 0, 0, 0]))
    #expect(icon.cgImage?.width == 2)
}

@Test func malformedIconsAreRejected() {
    let color = Data(count: 8)
    let malformed = [
        iconInfo(bitsPerPixel: 2, width: 1, height: 1, mask: Data(), color: color),
        iconInfo(bitsPerPixel: 32, width: 0, height: 1, mask: Data(), color: color),
        iconInfo(bitsPerPixel: 32, width: 1, height: 0, mask: Data(), color: color),
        iconInfo(bitsPerPixel: 1, width: 97, height: 1, colorTable: Data(), mask: Data(), color: Data(count: 16)),
        iconInfo(bitsPerPixel: 1, width: 1, height: 97, colorTable: Data(), mask: Data(), color: Data(count: 400)),
        iconInfo(bitsPerPixel: 32, width: 2, height: 2, mask: Data(), color: color), // half its colors
        iconInfo(bitsPerPixel: 32, width: 1, height: 1, mask: Data(count: 2), color: color), // half its mask
        iconInfo(bitsPerPixel: 32, width: 1, height: 1, mask: Data(), color: color).dropLast(),
    ]
    for info in malformed {
        #expect(throws: RDPDecodeError.self) {
            var cursor = ByteCursor(info)
            _ = try RDPRemoteAppIconCacheKey(from: &cursor)
            _ = try RDPRemoteAppIcon(from: &cursor)
        }
    }
    // An index past the color table is black, not a crash.
    #expect(throws: Never.self) {
        let icon = try decodedIcon(iconInfo(
            bitsPerPixel: 8,
            width: 1,
            height: 1,
            colorTable: Data(count: 4),
            mask: Data(),
            color: hexData("ff 00 00 00")
        ))
        #expect(icon.pixels == Data([0, 0, 0, 0xFF]))
    }
}

// MARK: Notification icons

@Test func newNotificationIconMatchesTheSpecCapture() throws {
    // 4.1.1.3, which stops at 0x120 of 0x49D bytes. The rest is zeros here, which the icon's
    // bottom rows, the first sent, show nothing of.
    var capture = hexData("""
    2e 9d 04 01 00 00 52 8e 00 01 00 d2 9c 00 00 40
    00 2a 20 0e 20 43 00 6f 00 6d 00 6d 00 75 00 6e
    00 69 00 63 00 61 00 74 00 6f 00 72 00 20 00 2d
    00 20 00 4e 00 6f 00 74 00 20 00 73 00 69 00 67
    00 6e 00 65 00 64 00 20 00 69 00 6e 00 0e 20 2c
    20 00 00 02 20 10 00 10 00 40 00 00 04 fe 03 00
    00 fc 01 00 00 fc 01 00 00 c0 01 00 00 80 00 00
    00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
    00 00 00 00 00 00 00 00 00 00 00 00 00 80 00 00
    00 80 01 00 00 f0 3f 00 00 f8 7f 00 00 00 00 00
    00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00
    00 00 00 00 00 00 00 00 00 18 36 80 18 1e 38 7f
    9c 19 35 96 ef 1a 3c b5 fe 1e 3e ad ee 15 34 8c
    8d 14 30 77 1b 00 00 00 00 00 00 00 00 00 00 00
    """)
    capture.append(Data(count: 0x049D - capture.count))
    var model = RDPRemoteAppWindowModel()
    let events = try model.apply(capture)
    guard case let .notificationIconCreated(icon) = events.first, events.count == 1 else {
        Issue.record("\(events)")
        return
    }
    #expect(icon.id == .init(windowID: 0x0001_008E, iconID: 0x9CD2))
    #expect(icon.toolTip == "\u{202A}\u{200E}Communicator - Not signed in\u{200E}\u{202C}")
    #expect(icon.isHidden == false)
    let image = try #require(icon.icon)
    #expect(image.width == 16 && image.height == 16)
    // The bottom row's eighth pixel, 18 36 80 18: blue, green, red and alpha.
    let pixel = (15 * 16 + 7) * 4
    #expect(Array(image.pixels[pixel ..< pixel + 8]) == [
        12, 5, 2, 0x18,
        78, 34, 18, 0x9C,
    ])
    #expect(image.pixels.prefix(15 * 16 * 4).allSatisfy { $0 == 0 })

    // 4.1.1.4: a deletion that sets the flags of fields it does not have.
    _ = try model.apply(order(0x1200_0000, uint32(0x0003_01F4, 0)))
    #expect(try model.apply(hexData("2e 0f 00 01 00 00 62 f4 01 03 00 00 00 00 00"))
        == [.notificationIconDeleted(id: .init(windowID: 0x0003_01F4, iconID: 0))])
}

@Test func notificationIconUpdatesAndMessages() throws {
    var model = RDPRemoteAppWindowModel()
    var icon = RDPRemoteAppNotificationIcon(id: .init(windowID: 1, iconID: 2))
    icon.version = 4
    icon.toolTip = "Tip"
    #expect(try model.apply(order(0x1200_0009, uint32(1, 2, 4) + unicodeString("Tip"))) == [.notificationIconCreated(icon)])

    icon.isHidden = true
    #expect(try model.apply(order(0x0200_0004, uint32(1, 2, 1))) == [.notificationIconUpdated(icon)])
    let message = uint32(1, 2, 10_000, 0x12) + unicodeString("Disk full") + unicodeString("Warning")
    #expect(try model.apply(order(0x0200_0002, message)) == [
        .notificationIconUpdated(icon),
        .notificationShown(RDPRemoteAppNotification(
            iconID: icon.id,
            title: "Warning",
            text: "Disk full",
            symbol: .warning,
            playsSound: false,
            timeoutMilliseconds: 10_000
        )),
    ])
    // The same icon ID of another window is another icon, here one the client does not know.
    #expect(try model.apply(order(0x0200_0004, uint32(9, 2, 1))).isEmpty)
    #expect(try model.apply(order(0x2200_0000, uint32(9, 2))).isEmpty)
    #expect(throws: RDPDecodeError.self) { try model.apply(order(0x0200_0001, uint32(1, 2) + hexData("ff ff"))) }
}

/// State, then the message, as 2.2.1.3.2.2.1 does not have them: InfoTip comes first on the wire.
@Test func notificationIconFieldsAreReadInWireOrder() throws {
    var model = RDPRemoteAppWindowModel()
    model.iconCacheSize = .maximum
    _ = try model.apply(windowOrder(9, flags: 0x4000_0000, pixelIcon(entry: 3, cache: 1, blue: 7)))
    var icon = RDPRemoteAppNotificationIcon(id: .init(windowID: 1, iconID: 2))
    icon.version = 3
    icon.toolTip = "Tip"
    icon.isHidden = true
    icon.icon = RDPRemoteAppIcon(width: 1, height: 1, pixels: Data([0, 0, 7, 0xFF]))
    var body = uint32(1, 2, 3) + unicodeString("Tip")
    body += uint32(5_000, 0x01) + unicodeString("Text") + unicodeString("Title")
    body += uint32(1) // STATE
    body += hexData("03 00 01") // CACHED_ICON
    #expect(try model.apply(order(0x9200_000F, body)) == [
        .notificationIconCreated(icon),
        .notificationShown(RDPRemoteAppNotification(
            iconID: icon.id,
            title: "Title",
            text: "Text",
            symbol: .information,
            playsSound: true,
            timeoutMilliseconds: 5_000
        )),
    ])
    // NIS_HIDDEN and NIS_SHAREDICON are flags.
    for (state, isHidden) in [(UInt32(2), false), (3, true), (0, false)] {
        icon.isHidden = isHidden
        #expect(try model.apply(order(0x0200_0004, uint32(1, 2, state))) == [.notificationIconUpdated(icon)])
    }
}

@Test func notificationIconOutlivesABadPicture() throws {
    let tooWide = iconInfo(bitsPerPixel: 1, width: 97, height: 1, colorTable: Data(), mask: Data(), color: Data(count: 16))
    let pictures: [(UInt32, Data)] = [
        (0x8000_0000, hexData("03 00 01")), // not cached
        (0x4000_0000, tooWide),
        (0x4000_0000, pixelIcon(blue: 1).dropLast()),
    ]
    for (flag, picture) in pictures {
        var model = RDPRemoteAppWindowModel()
        model.iconCacheSize = .maximum
        var icon = RDPRemoteAppNotificationIcon(id: .init(windowID: 1, iconID: 2))
        icon.toolTip = "Tip"
        #expect(try model.apply(order(flag | 0x1200_0001, uint32(1, 2) + unicodeString("Tip") + picture))
            == [.notificationIconCreated(icon)])
        #expect(model.pictureError != nil)
        // Later orders count, and one with a bad picture leaves the last good one.
        _ = try model.apply(order(0x4200_0000, uint32(1, 2) + pixelIcon(blue: 5)))
        #expect(model.pictureError == nil)
        icon.icon = RDPRemoteAppIcon(width: 1, height: 1, pixels: Data([0, 0, 5, 0xFF]))
        icon.toolTip = "Other"
        #expect(try model.apply(order(flag | 0x0200_0001, uint32(1, 2) + unicodeString("Other") + picture))
            == [.notificationIconUpdated(icon)])
    }
}

// MARK: The desktop

@Test func desktopOrdersMatchTheSpecCaptures() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindow(0x0001_00A0))
    _ = try model.apply(newWindow(3))
    _ = try model.apply(order(0x1200_0000, uint32(3, 1)))
    // 4.1.1.5, with the window ID the dump leaves out and its explanation has.
    #expect(try model.apply(hexData("2e 14 00 30 00 00 04 a0 00 01 00 02 66 00 02 00 a0 00 01 00")) == [
        .windowOrderChanged([0x0002_0066, 0x0001_00A0]),
        .activeWindowChanged(id: 0x0001_00A0),
    ])
    // 4.1.1.6: nothing the server had shows any more.
    let notMonitored = hexData("2e 07 00 01 00 00 04")
    #expect(try model.apply(notMonitored) == [
        .windowDeleted(id: 3),
        .windowDeleted(id: 0x0001_00A0),
        .notificationIconDeleted(id: .init(windowID: 3, iconID: 1)),
        .desktopMonitoringChanged(isMonitored: false),
    ])
    #expect(try model.apply(notMonitored).isEmpty)
}

@Test func resynchronizationLeavesNoStaleWindow() throws {
    var model = RDPRemoteAppWindowModel()
    #expect(try model.apply(order(0x0400_0002)) == [.desktopMonitoringChanged(isMonitored: true)])
    _ = try model.apply(newWindow(1))
    _ = try model.apply(newWindow(2))
    #expect(try model.apply(order(0x0400_000A)) == [
        .windowDeleted(id: 1),
        .windowDeleted(id: 2),
        .synchronizationBegan,
    ])
    #expect(model.isSynchronizing)
    #expect(try model.apply(newWindow(2)).compactMap(windowID(created:)) == [2])
    #expect(try model.apply(order(0x0400_0004)) == [.synchronizationCompleted])
    #expect(!model.isSynchronizing)
    #expect(Array(model.windows.keys) == [2])
}

@Test func desktopChangesEndASynchronizationAndTheOrderOfItsWindows() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(order(0x0400_000A))
    _ = try model.apply(order(0x0400_0001))
    #expect(!model.isSynchronizing)

    // Window 1 is behind the marker, until the server starts over.
    _ = model.setMarkerWindow(3)
    _ = try model.apply(newWindow(1))
    #expect(try model.apply(order(0x0400_0030, uint32(1) + [2] + uint32(3, 1))).last == .activeWindowChanged(id: nil))
    _ = try model.apply(order(0x0400_000A))
    _ = try model.apply(newWindow(1))
    #expect(try model.apply(order(0x0400_0020, uint32(1))) == [.activeWindowChanged(id: 1)])
}

@Test func activeWindowIsNamedOnceTheAppKnowsIt() throws {
    var model = RDPRemoteAppWindowModel()
    #expect(try model.apply(order(0x0400_0020, uint32(7))) == [.activeWindowChanged(id: nil)])
    #expect(try model.apply(newWindow(6)) == [.windowCreated(RDPRemoteAppWindow(id: 6))])
    let created = try model.apply(newWindow(7))
    #expect(created == [.windowCreated(RDPRemoteAppWindow(id: 7)), .activeWindowChanged(id: 7)])
    // Sent as new again, or deleted and made anew, it is not activated a second time.
    #expect(try model.apply(newWindow(7)) == [.windowUpdated(RDPRemoteAppWindow(id: 7))])
    _ = try model.apply(windowOrder(7, flags: 0x2000_0000))
    #expect(try model.apply(newWindow(7)) == [.windowCreated(RDPRemoteAppWindow(id: 7))])
    // Nor when the server sends its windows anew, until it says so again.
    _ = try model.apply(order(0x0400_0020, uint32(7)))
    _ = try model.apply(order(0x0400_000A))
    #expect(try model.apply(newWindow(7)) == [.windowCreated(RDPRemoteAppWindow(id: 7))])
    #expect(try model.apply(order(0x0400_0020, uint32(7))) == [.activeWindowChanged(id: 7)])
}

// MARK: What xrdp 0.10.1 and Weston in WSL sent

@Test func xrdpWindowIsShownThoughItsShowOrderComesFirst() throws {
    var model = RDPRemoteAppWindowModel()
    #expect(try model.apply(hexData("2e 0c 00 10 00 00 01 03 00 80 00 05")).isEmpty)
    let events = try model.apply(hexData("""
    2e 74 00 1e df 05 11 03 00 80 00 21 02 00 00 00 00 cf 00 00 00 04 00 05
    12 00 52 00 41 00 49 00 4c 00 20 00 4d 00 61 00 69 00 6e 00
    00 00 00 00 00 00 00 00 e0 01 00 00 40 01 00 00 21 02 00 00 00 00 00 00 00 00 00 00
    00 00 00 00 00 00 00 00 e0 01 00 00 40 01 00 00 01 00 00 00 00 00 e0 01 40 01
    00 00 00 00 00 00 00 00 01 00 00 00 00 00 e0 01 40 01
    """))
    let window = try #require(model.windows[0x0080_0003])
    #expect(events == [.windowCreated(window)])
    #expect(window.showState == .normal)
    #expect(window.title == "RAIL Main")
    #expect(window.size == RDPRemoteAppSize(width: 480, height: 320))
    #expect(window.visibleRegion == [RDPRemoteAppRect(left: 0, top: 0, right: 480, bottom: 320)])
}

@Test func westonRectanglesCountFromTheDesktopAndCanBeNegative() throws {
    var model = RDPRemoteAppWindowModel()
    // At 11,-7.
    _ = try model.apply(hexData("""
    2e 5d 00 1a df 81 11 01 00 00 00 ff ff ff ff 00 00 c7 94 00 00 08 00 00 00 00 00 00 00 00 00 00
    2c 02 00 00 a1 01 00 00 0b 00 00 00 f9 ff ff ff 00 00 00 00 00 00 00 00 2c 02 00 00 a1 01 00 00
    01 00 0b 00 f9 ff 37 02 9a 01 00 00 00 00 00 00 00 00 01 00 0b 00 f9 ff 37 02 9a 01 01
    """))
    var window = try #require(model.windows[1])
    #expect(window.showState == .hidden)
    #expect(window.origin == RDPRemoteAppPoint(x: 11, y: -7))
    // Whole, in the window's own coordinates.
    let whole = [RDPRemoteAppRect(left: 0, top: 0, right: 556, bottom: 417)]
    #expect(window.visibleRegion == whole)
    // Its owner is Weston's name for the desktop.
    #expect(window.ownerID == nil)

    // Moved, with the rectangles at the new place: 362,303.
    _ = try model.apply(hexData("""
    2e 4e 00 04 0f 81 01 01 00 00 00 14 00 52 00 41 00 49 00 4c 00 20 00 4d 00 61 00 69 00 6e 00 00 00
    2c 02 00 00 99 01 00 00 6a 01 00 00 2f 01 00 00 2c 02 00 00 a1 01 00 00
    01 00 6a 01 2f 01 96 03 d0 02 01 00 6a 01 2f 01 96 03 d0 02 00
    """))
    window = try #require(model.windows[1])
    #expect(window.origin == RDPRemoteAppPoint(x: 362, y: 303))
    #expect(window.visibleRegion == whole)

    // Moved, without them (rdprail.c sends them with a new size alone): it takes its region along.
    _ = try model.apply(windowOrder(1, flags: 0x0800, uint32(20, 30)))
    window = try #require(model.windows[1])
    #expect(window.origin == RDPRemoteAppPoint(x: 20, y: 30))
    #expect(window.visibleRegion == whole)
}

@Test func westonDesktopIsNoActiveWindow() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindow(1))
    // As the synchronization begins, before the marker window is known.
    #expect(try model.apply(hexData("2e 10 00 30 00 00 04 ff ff ff ff 01 fe ff ff ff")).last
        == .activeWindowChanged(id: nil))
}

@Test func rectanglesFarOffDoNotOverflow() throws {
    var model = RDPRemoteAppWindowModel()
    let body = uint32(0x7FFF_FFFF, 0x7FFF_FFFF, 0x8000_0000, 0x8000_0000) + hexData("01 00 ff ff ff ff 00 80 ff 7f")
    #expect(try model.apply(windowOrder(1, flags: 0x1000_1A00, body)).count == 1)
}

/// The visible offset and the rectangles that count from it can come one without the other.
@Test func visibleOffsetAloneMovesTheRegion() throws {
    var model = RDPRemoteAppWindowModel()
    // At 100,100, with 10,10,50,60 of its visible offset 100,100 to see.
    let body = uint32(100, 100, 100, 100) + hexData("01 00 0a 00 0a 00 32 00 3c 00")
    _ = try model.apply(windowOrder(1, flags: 0x1000_1A00, body))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 10, top: 10, right: 50, bottom: 60)])
    _ = try model.apply(windowOrder(1, flags: 0x1000, uint32(105, 90)))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 15, top: 0, right: 55, bottom: 50)])
    // The window and its visible offset move together.
    _ = try model.apply(windowOrder(1, flags: 0x1800, uint32(205, 190, 210, 180)))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 15, top: 0, right: 55, bottom: 50)])
    // The offset sent last is what new rectangles count from.
    _ = try model.apply(windowOrder(1, flags: 0x0200, hexData("01 00 0a 00 0a 00 32 00 3c 00")))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 15, top: 0, right: 55, bottom: 50)])
}

@Test func visibleRegionOfManyRectanglesIsTheOneAroundThem() throws {
    var model = RDPRemoteAppWindowModel()
    func region(_ count: Int) -> Data {
        var data = Data()
        data.appendLittleEndianUInt16(UInt16(count))
        for index in 0 ..< count {
            for edge in [index % 100, index, index % 100 + 1, index + 1] {
                data.appendLittleEndianUInt16(UInt16(edge))
            }
        }
        return data
    }
    _ = try model.apply(windowOrder(1, flags: 0x1000_0200, region(256)))
    #expect(model.windows[1]?.visibleRegion.count == 256)
    // As many as an order holds, and the fields after them.
    _ = try model.apply(windowOrder(1, flags: 0x0008_0200, region(8_188) + [1]))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 0, top: 0, right: 100, bottom: 8_188)])
    #expect(model.windows[1]?.enforcesServerOrder == true)
}

// MARK: Moves of the client's own

/// The server counts its rectangles from where it last said the window is, not from where the
/// client's own move put it.
@Test func visibleRegionAfterAnOwnMoveCountsFromTheServersPlace() throws {
    var model = RDPRemoteAppWindowModel()
    let region = hexData("01 00 00 00 00 00 c8 00 c8 00")
    let whole = [RDPRemoteAppRect(left: 0, top: 0, right: 200, bottom: 200)]
    _ = try model.apply(windowOrder(1, flags: 0x1000_1E00, uint32(100, 100, 200, 200, 100, 100) + region))
    #expect(model.windows[1]?.visibleRegion == whole)
    let size = RDPRemoteAppSize(width: 200, height: 200)
    _ = model.moveWindow(.init(windowID: 1, serverOrigin: .init(x: 150, y: 100), size: size))
    _ = try model.apply(windowOrder(1, flags: 0x0200, region))
    #expect(model.windows[1]?.visibleRegion == whole)
    #expect(model.windows[1]?.origin == RDPRemoteAppPoint(x: 150, y: 100))

    // At a size of the client's own it shows whole, wherever its visible offset was before.
    _ = try model.apply(windowOrder(1, flags: 0x1800, uint32(100, 100, 110, 100)))
    _ = try model.apply(windowOrder(1, flags: 0x0800, uint32(130, 100)))
    _ = model.moveWindow(.init(windowID: 1, serverOrigin: .init(x: 150, y: 100), size: .init(width: 300, height: 200)))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 0, top: 0, right: 300, bottom: 200)])
    // The server moved it, but left its size and region alone. Its two places are 20 apart there.
    _ = try model.apply(windowOrder(1, flags: 0x1800, uint32(150, 100, 130, 100)))
    #expect(model.windows[1]?.size == size)
    #expect(model.windows[1]?.visibleRegion == [.init(left: -20, top: 0, right: 180, bottom: 200)])

    // A region sent while the window has the client's size counts after that, too.
    _ = model.moveWindow(.init(windowID: 1, serverOrigin: .init(x: 0, y: 0), size: .init(width: 300, height: 200)))
    _ = try model.apply(windowOrder(1, flags: 0x1200, uint32(150, 100) + hexData("01 00 00 00 00 00 64 00 64 00")))
    _ = try model.apply(windowOrder(1, flags: 0x0800, uint32(150, 100)))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 0, top: 0, right: 100, bottom: 100)])
    _ = try model.apply(windowOrder(1, flags: 0x1000, uint32(160, 100)))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 10, top: 0, right: 110, bottom: 100)])

    // Nor is the place the client's once the server says only the size.
    _ = model.moveWindow(.init(windowID: 1, serverOrigin: .init(x: 0, y: 0), size: .init(width: 300, height: 200)))
    _ = try model.apply(windowOrder(1, flags: 0x0400, uint32(250, 200)))
    #expect(model.windows[1]?.origin == RDPRemoteAppPoint(x: 150, y: 100))
    #expect(model.windows[1]?.size == RDPRemoteAppSize(width: 250, height: 200))

    // A visible offset sent alone counts for the server's region, not for the client's.
    _ = model.moveWindow(.init(windowID: 1, serverOrigin: .init(x: 0, y: 0), size: .init(width: 300, height: 200)))
    _ = try model.apply(windowOrder(1, flags: 0x1000, uint32(170, 100)))
    _ = try model.apply(windowOrder(1, flags: 0x0800, uint32(150, 100)))
    #expect(model.windows[1]?.size == RDPRemoteAppSize(width: 250, height: 200))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 20, top: 0, right: 120, bottom: 100)])
    // A move that keeps the size keeps that too.
    _ = model.moveWindow(.init(windowID: 1, serverOrigin: .init(x: 0, y: 0), size: .init(width: 250, height: 200)))
    #expect(model.windows[1]?.visibleRegion == [.init(left: 20, top: 0, right: 120, bottom: 100)])
}

@Test func ownMoveIsTheWindowsPlaceUntilTheServerSaysOtherwise() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindowCapture)
    var window = try #require(model.windows[0x0012_0158])
    // Moved alone, it keeps its visible region.
    window.origin = RDPRemoteAppPoint(x: -20, y: 40)
    let move = RDPRemoteAppWindowMove(windowID: window.id, serverOrigin: window.origin, size: window.size)
    #expect(model.moveWindow(move) == [.windowUpdated(window)])
    #expect(model.moveWindow(move).isEmpty)
    // An order about something else leaves it there.
    window.title = "Downloads"
    #expect(try model.apply(windowOrder(window.id, flags: 0x04, unicodeString("Downloads"))) == [.windowUpdated(window)])
    // At a new size, all of it shows, until the server says where the window is. What it leaves out is
    // as it last said.
    let server = window
    window.size = RDPRemoteAppSize(width: 800, height: 600)
    window.visibleRegion = [RDPRemoteAppRect(left: 0, top: 0, right: 800, bottom: 600)]
    #expect(model.moveWindow(.init(windowID: window.id, serverOrigin: window.origin, size: window.size))
        == [.windowUpdated(window)])
    _ = model.moveWindow(.init(windowID: window.id, serverOrigin: .init(x: 5, y: 5), size: .init(width: 900, height: 700)))
    // The server put it elsewhere.
    window = server
    window.origin = RDPRemoteAppPoint(x: 0, y: 25)
    #expect(try model.apply(windowOrder(window.id, flags: 0x0800, uint32(0, 25))) == [.windowUpdated(window)])
    #expect(model.moveWindow(.init(windowID: 5, serverOrigin: window.origin, size: window.size)).isEmpty)
}

@Test func markerWindowIsNoWindowAndDecidesActivation() throws {
    var model = RDPRemoteAppWindowModel()
    for id: UInt32 in 1 ... 3 {
        _ = try model.apply(newWindow(id))
    }
    // Windows Server 2016 and later send the marker as a window ([MS-RDPERP] note 35).
    #expect(model.setMarkerWindow(3) == [.windowDeleted(id: 3)])
    #expect(try model.apply(newWindow(3)).isEmpty)
    #expect(try model.apply(windowOrder(3, flags: 0x2000_0000)).isEmpty)

    func desktop(active: UInt32, order windows: [UInt32]) -> Data {
        order(0x0400_0030, windows.reduce(into: uint32(active) + [UInt8(windows.count)]) { $0 += uint32($1) })
    }
    // In front of the marker, a window is to be activated; behind it, a window of this device is
    // active ([MS-RDPERP] 3.2.5.2.9.2).
    #expect(try model.apply(desktop(active: 1, order: [1, 3, 2])) == [
        .windowOrderChanged([1, 2]),
        .activeWindowChanged(id: 1),
    ])
    #expect(try model.apply(desktop(active: 2, order: [1, 3, 2])).last == .activeWindowChanged(id: nil))
    #expect(try model.apply(desktop(active: 3, order: [3, 1, 2])).last == .activeWindowChanged(id: nil))
    // The order sent last still counts for an active window sent on its own.
    #expect(try model.apply(order(0x0400_0020, uint32(1))) == [.activeWindowChanged(id: nil)])
    #expect(try model.apply(order(0x0400_0020, uint32(0))) == [.activeWindowChanged(id: nil)])
    #expect(throws: RDPDecodeError.self) { try model.apply(order(0x0400_0010, Data([2]) + uint32(1))) }
}

@Test func channelPDUsChangeOnlyKnownWindows() throws {
    var model = RDPRemoteAppWindowModel()
    _ = try model.apply(newWindow(1))
    let limits = RDPRemoteAppWindow.SizeLimits(
        maximizedOrigin: .init(x: 0, y: 0),
        maximizedSize: .init(width: 1, height: 2),
        minimumSize: .init(width: 3, height: 4),
        maximumSize: .init(width: 5, height: 6)
    )
    var window = RDPRemoteAppWindow(id: 1)
    window.sizeLimits = limits
    #expect(model.setSizeLimits(limits, ofWindow: 1) == [.windowUpdated(window)])
    window.isCloaked = true
    #expect(model.setCloaked(true, window: 1) == [.windowUpdated(window)])
    #expect(model.setSizeLimits(limits, ofWindow: 2).isEmpty)
    #expect(model.setCloaked(true, window: 2).isEmpty)
    #expect(model.setApplication("a", processID: nil, processImageName: nil, ofWindow: 2).isEmpty)
}

// MARK: Orders updates

/// The windowing orders among `count` orders, and whether the rest could be read.
private func windowingOrders(in data: Data, count: Int) -> (orders: [Data], isWhole: Bool) {
    var orders: [Data] = []
    do {
        try RDPDrawingOrders.forEachWindowingOrder(in: data, count: count) { orders.append(Data($0)) }
        return (orders, true)
    } catch {
        return (orders, false)
    }
}

@Test func secondaryOrdersAreSkippedByTheirLength() {
    // A 21-byte secondary order (TS_STANDARD | TS_SECONDARY): orderLength is 13 less.
    let secondary = hexData("03 08 00 00 00 00") + Data(repeating: 0x2E, count: 15)
    let first = newWindow(1)
    let second = newWindow(2)
    #expect(windowingOrders(in: first + secondary + second, count: 3) == ([first, second], true))
    // orderLength is signed: a 12-byte order has -1.
    let short = hexData("03 ff ff 00 00 00") + Data(count: 6)
    #expect(windowingOrders(in: short + second, count: 2) == ([second], true))
    // Only as many orders as the update counts.
    #expect(windowingOrders(in: first + second, count: 1) == ([first], true))
    #expect(windowingOrders(in: Data(), count: 0) == ([], true))
}

@Test func orderThatCannotBeSkippedEndsItsUpdate() {
    let window = newWindow(1)
    let unskippable = [
        hexData("09 00 00 00"), // a primary order
        hexData("36 00 00 00 00"), // TS_ALTSEC_FRAME_MARKER
        hexData("00 00 00 00"), // no class at all
        hexData("2e 05 00 00 00 00 01"), // a windowing order shorter than its header
        hexData("2e ff ff 00 00 00 01"), // a windowing order longer than the update
        hexData("03 00 80 00 00 00"), // a secondary order of negative size
        hexData("2e"), // half a header
        Data(), // fewer orders than counted
    ]
    for bytes in unskippable {
        #expect(windowingOrders(in: window + bytes + window, count: 3) == ([window], false)
            || bytes.isEmpty && windowingOrders(in: window + window, count: 3) == ([window, window], false))
    }
}
