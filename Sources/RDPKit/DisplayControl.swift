import Foundation
@preconcurrency import NIOCore

enum RDPDisplayControlChannel {
    static let name = "Microsoft::Windows::RDS::DisplayControl"
}

enum RDPDisplayControlPDUType {
    static let monitorLayout: UInt32 = 0x0000_0002
    static let caps: UInt32 = 0x0000_0005
}

enum RDPDisplayControlMonitorFlags {
    static let primary: UInt32 = 0x0000_0001
    static let supportedMask: UInt32 = primary
}

struct RDPDisplayControlHeader: Equatable, Sendable {
    var type: UInt32
    var length: UInt32

    static func parse(from cursor: inout ByteCursor) throws -> RDPDisplayControlHeader {
        try RDPDisplayControlHeader(
            type: cursor.readLittleEndianUInt32(),
            length: cursor.readLittleEndianUInt32()
        )
    }

    func encoded() -> Data {
        var data = Data()
        data.appendLittleEndianUInt32(type)
        data.appendLittleEndianUInt32(length)
        return data
    }
}

public struct RDPDisplayControlCapabilities: Encodable, Equatable, Sendable {
    public var maxNumMonitors: UInt32
    public var maxMonitorAreaFactorA: UInt32
    public var maxMonitorAreaFactorB: UInt32

    public init(
        maxNumMonitors: UInt32,
        maxMonitorAreaFactorA: UInt32,
        maxMonitorAreaFactorB: UInt32
    ) {
        self.maxNumMonitors = maxNumMonitors
        self.maxMonitorAreaFactorA = maxMonitorAreaFactorA
        self.maxMonitorAreaFactorB = maxMonitorAreaFactorB
    }
}

struct RDPDisplayControlCapsPDU: Equatable, Sendable {
    var capabilities: RDPDisplayControlCapabilities

    static func parseIfPresent(from data: Data) throws -> RDPDisplayControlCapsPDU? {
        guard data.count >= 8 else {
            return nil
        }

        var cursor = ByteCursor(data)
        let header = try RDPDisplayControlHeader.parse(from: &cursor)
        guard header.type == RDPDisplayControlPDUType.caps else {
            return nil
        }
        guard Int(header.length) == data.count,
              header.length == 20
        else {
            throw RDPDecodeError.invalidDynamicVirtualChannelPDU
        }

        return try RDPDisplayControlCapsPDU(capabilities: RDPDisplayControlCapabilities(
            maxNumMonitors: cursor.readLittleEndianUInt32(),
            maxMonitorAreaFactorA: cursor.readLittleEndianUInt32(),
            maxMonitorAreaFactorB: cursor.readLittleEndianUInt32()
        ))
    }
}

public struct RDPDisplayControlMonitorLayout: Equatable, Sendable {
    public var flags: UInt32
    public var left: Int32
    public var top: Int32
    public var width: UInt32
    public var height: UInt32
    /// The monitor's width in millimeters; 0 when it is not known. Unless this and
    /// ``physicalHeight`` are both 10 to 10,000, a layout sent through Display Control carries a
    /// size of 96 dpi at 100 % instead of the two, 339 by 191 mm for 1280x720.
    public var physicalWidth: UInt32
    /// The monitor's height in millimeters, which goes with ``physicalWidth``.
    public var physicalHeight: UInt32
    public var orientation: UInt32
    public var desktopScaleFactor: UInt32
    public var deviceScaleFactor: UInt32

    public init(
        flags: UInt32 = 0,
        left: Int32 = 0,
        top: Int32 = 0,
        width: UInt32,
        height: UInt32,
        physicalWidth: UInt32 = 0,
        physicalHeight: UInt32 = 0,
        orientation: UInt32 = 0,
        desktopScaleFactor: UInt32 = 100,
        deviceScaleFactor: UInt32 = 100
    ) {
        self.flags = flags
        self.left = left
        self.top = top
        self.width = width
        self.height = height
        self.physicalWidth = physicalWidth
        self.physicalHeight = physicalHeight
        self.orientation = orientation
        self.desktopScaleFactor = desktopScaleFactor
        self.deviceScaleFactor = deviceScaleFactor
    }

    /// Whether ``flags`` has DISPLAYCONTROL_MONITOR_PRIMARY: the primary monitor, whose top-left
    /// is 0,0.
    public var isPrimary: Bool {
        get {
            flags & RDPDisplayControlMonitorFlags.primary != 0
        }
        set {
            flags = newValue
                ? flags | RDPDisplayControlMonitorFlags.primary
                : flags & ~RDPDisplayControlMonitorFlags.primary
        }
    }

    public static func singlePrimary(
        width: UInt32,
        height: UInt32,
        desktopScaleFactor: UInt32 = 100,
        deviceScaleFactor: UInt32 = 100
    ) -> RDPDisplayControlMonitorLayout {
        RDPDisplayControlMonitorLayout(
            flags: RDPDisplayControlMonitorFlags.primary,
            width: evenDisplayWidth(width),
            height: clampedDisplayDimension(height),
            desktopScaleFactor: clampedDesktopScaleFactor(desktopScaleFactor),
            deviceScaleFactor: nearestDeviceScaleFactor(deviceScaleFactor)
        )
    }

    /// The physical size a PDU carries: the monitor's own, or else one of 96 dpi at 100 %, of 192 dpi at
    /// 200 %.
    ///
    /// A server must ignore a size out of range ([MS-RDPEDISP] 2.2.2.2.1), and FreeRDP 3.33 does. The
    /// FreeRDP that WSLg's Weston is built with refuses the whole layout for it
    /// (disp_server_is_monitor_layout_valid in channels/disp/server/disp_main.c), and then takes no
    /// other layout in that session (observed live). Windows Server 2025 scales programs by the desktop
    /// scale factor alone, with a size and without (observed live).
    private var sentPhysicalSize: RDPDisplayPhysicalSize {
        let size = RDPDisplayPhysicalSize(widthMillimeters: physicalWidth, heightMillimeters: physicalHeight)
        guard !size.isValid else {
            return size
        }
        // An inch, 25.4 mm, has 96 pixels at 100 %. In range for every monitor a layout can have: 11 mm for
        // 200 pixels at 500 %, 2,167 mm for 8192 at 100 %.
        let pixelsPer2540Millimeters = 96 * UInt64(clampedDesktopScaleFactor(desktopScaleFactor))
        func millimeters(_ pixels: UInt32) -> UInt32 {
            let rounded = (UInt64(pixels) * 2540 + pixelsPer2540Millimeters / 2) / pixelsPer2540Millimeters
            return UInt32(min(10_000, max(10, rounded)))
        }
        return RDPDisplayPhysicalSize(widthMillimeters: millimeters(width), heightMillimeters: millimeters(height))
    }

    func encoded() -> Data {
        let physicalSize = sentPhysicalSize
        var data = Data()
        data.appendLittleEndianUInt32(flags)
        data.appendLittleEndianUInt32(UInt32(bitPattern: left))
        data.appendLittleEndianUInt32(UInt32(bitPattern: top))
        data.appendLittleEndianUInt32(width)
        data.appendLittleEndianUInt32(height)
        data.appendLittleEndianUInt32(physicalSize.widthMillimeters)
        data.appendLittleEndianUInt32(physicalSize.heightMillimeters)
        data.appendLittleEndianUInt32(orientation)
        data.appendLittleEndianUInt32(desktopScaleFactor)
        data.appendLittleEndianUInt32(deviceScaleFactor)
        return data
    }

    static func parse(from cursor: inout ByteCursor) throws -> RDPDisplayControlMonitorLayout {
        guard cursor.remaining >= 40 else {
            throw RDPDecodeError.invalidDynamicVirtualChannelPDU
        }

        return try RDPDisplayControlMonitorLayout(
            flags: cursor.readLittleEndianUInt32(),
            left: Int32(bitPattern: cursor.readLittleEndianUInt32()),
            top: Int32(bitPattern: cursor.readLittleEndianUInt32()),
            width: cursor.readLittleEndianUInt32(),
            height: cursor.readLittleEndianUInt32(),
            physicalWidth: cursor.readLittleEndianUInt32(),
            physicalHeight: cursor.readLittleEndianUInt32(),
            orientation: cursor.readLittleEndianUInt32(),
            desktopScaleFactor: cursor.readLittleEndianUInt32(),
            deviceScaleFactor: cursor.readLittleEndianUInt32()
        )
    }
}

struct RDPDisplayControlMonitorLayoutPDU: Equatable, Sendable {
    var monitors: [RDPDisplayControlMonitorLayout]

    init(monitors: [RDPDisplayControlMonitorLayout]) {
        precondition(monitors.isEmpty == false)
        self.monitors = monitors
    }

    static func singlePrimary(
        width: UInt32,
        height: UInt32,
        desktopScaleFactor: UInt32 = 100,
        deviceScaleFactor: UInt32 = 100
    ) -> RDPDisplayControlMonitorLayoutPDU {
        RDPDisplayControlMonitorLayoutPDU(
            monitors: [
                .singlePrimary(
                    width: width,
                    height: height,
                    desktopScaleFactor: desktopScaleFactor,
                    deviceScaleFactor: deviceScaleFactor
                ),
            ]
        )
    }

    func encoded() -> Data {
        var body = Data()
        body.appendLittleEndianUInt32(40)
        body.appendLittleEndianUInt32(UInt32(monitors.count))
        for monitor in monitors {
            body.append(monitor.encoded())
        }

        let length = UInt32(8 + body.count)
        var data = RDPDisplayControlHeader(
            type: RDPDisplayControlPDUType.monitorLayout,
            length: length
        ).encoded()
        data.append(body)
        return data
    }

    static func parseIfPresent(from data: Data) throws -> RDPDisplayControlMonitorLayoutPDU? {
        guard data.count >= 8 else {
            return nil
        }

        var cursor = ByteCursor(data)
        let header = try RDPDisplayControlHeader.parse(from: &cursor)
        guard header.type == RDPDisplayControlPDUType.monitorLayout else {
            return nil
        }
        guard Int(header.length) == data.count,
              data.count >= 16
        else {
            throw RDPDecodeError.invalidDynamicVirtualChannelPDU
        }

        let monitorLayoutSize = try cursor.readLittleEndianUInt32()
        let monitorCount = try Int(cursor.readLittleEndianUInt32())
        guard monitorLayoutSize == 40,
              monitorCount > 0,
              cursor.remaining == monitorCount * 40
        else {
            throw RDPDecodeError.invalidDynamicVirtualChannelPDU
        }

        var monitors: [RDPDisplayControlMonitorLayout] = []
        monitors.reserveCapacity(monitorCount)
        for _ in 0 ..< monitorCount {
            try monitors.append(RDPDisplayControlMonitorLayout.parse(from: &cursor))
        }

        return RDPDisplayControlMonitorLayoutPDU(monitors: monitors)
    }

    func isValid(for capabilities: RDPDisplayControlCapabilities) -> Bool {
        (try? RDPMonitorLayout(monitors: monitors).validate(for: capabilities)) != nil
    }
}

/// Why ``RDPMonitorLayout`` or ``RDPDisplayControlSession`` refused a layout. A monitor is
/// named by its index in ``RDPMonitorLayout/monitors``.
public enum RDPMonitorLayoutError: Error, Equatable, CustomStringConvertible, Sendable {
    case noMonitors
    /// More monitors than a layout holds, or than the server's
    /// ``RDPDisplayControlCapabilities/maxNumMonitors``.
    case tooManyMonitors(count: Int, maximum: Int)
    case invalidWidth(monitor: Int)
    case invalidHeight(monitor: Int)
    /// A flag besides DISPLAYCONTROL_MONITOR_PRIMARY.
    case unsupportedFlags(monitor: Int)
    case invalidOrientation(monitor: Int)
    case invalidScaleFactors(monitor: Int)
    /// This many monitors are primary, rather than one.
    case primaryMonitorCount(Int)
    case primaryMonitorNotAtOrigin
    case overlappingMonitors(Int, Int)
    /// The monitor touches no other.
    case detachedMonitor(monitor: Int)
    /// The monitors' bounding box is wider or taller than `maximum` pixels.
    case desktopTooLarge(maximum: Int)
    /// The monitors cover more pixels than the server's capabilities allow.
    case areaTooLarge(area: UInt64, maximum: UInt64)

    public var description: String {
        switch self {
        case .noMonitors:
            "A monitor layout needs a monitor."
        case let .tooManyMonitors(count, maximum):
            "The layout has \(count) monitors; at most \(maximum) are allowed."
        case let .invalidWidth(monitor):
            "Monitor \(monitor) must be 200 to 8192 pixels wide, an even number."
        case let .invalidHeight(monitor):
            "Monitor \(monitor) must be 200 to 8192 pixels high."
        case let .unsupportedFlags(monitor):
            "Monitor \(monitor) has a flag other than primary."
        case let .invalidOrientation(monitor):
            "Monitor \(monitor) must be turned 0, 90, 180 or 270 degrees."
        case let .invalidScaleFactors(monitor):
            "Monitor \(monitor) needs a desktop scale factor of 100 to 500 and a device scale factor of 100, 140 or 180."
        case let .primaryMonitorCount(count):
            "A monitor layout needs one primary monitor, not \(count)."
        case .primaryMonitorNotAtOrigin:
            "The primary monitor's top-left must be at 0,0."
        case let .overlappingMonitors(first, second):
            "Monitors \(first) and \(second) overlap."
        case let .detachedMonitor(monitor):
            "Monitor \(monitor) must touch another monitor along an edge or at a corner."
        case let .desktopTooLarge(maximum):
            "The monitors must fit in \(maximum) by \(maximum) pixels."
        case let .areaTooLarge(area, maximum):
            "The monitors cover \(area) pixels; the server allows \(maximum)."
        }
    }
}

/// The monitors of a remote desktop: what ``RDPDisplayControlSession`` asks the server for
/// ([MS-RDPEDISP] 2.2.2.2), and what a connection can start with
/// (``RDPConnectionConfiguration/monitorLayout``, [MS-RDPBCGR] 2.2.1.3.6) when they form one
/// group. A monitor's left and top are pixels from the primary monitor's top-left, so one left
/// of or above it has negative ones.
public struct RDPMonitorLayout: Equatable, Sendable {
    /// The most Client Monitor Data, a Monitor Layout PDU and ResetGraphics hold
    /// ([MS-RDPBCGR] 2.2.1.3.6, 2.2.12.1, [MS-RDPEGFX] 2.2.2.14).
    static let maximumMonitorCount = 16
    /// The widest and tallest graphics output ResetGraphics describes ([MS-RDPEGFX] 2.2.2.14).
    static let maximumDesktopDimension = 32766

    /// In the order the server receives them.
    public let monitors: [RDPDisplayControlMonitorLayout]

    /// Throws ``RDPMonitorLayoutError`` unless the monitors follow [MS-RDPEDISP] 2.2.2.2.1:
    /// - 1 to 16 of them, the most Client Monitor Data and ResetGraphics hold;
    /// - each 200 to 8192 pixels wide, an even number, and 200 to 8192 high, with no flag but
    ///   the primary one, an orientation of 0, 90, 180 or 270, a desktop scale factor of 100 to
    ///   500 and a device scale factor of 100, 140 or 180;
    /// - one primary monitor, at 0,0;
    /// - none overlapping another, and each touching another along an edge or at a corner;
    /// - all within 32,766 by 32,766 pixels, the largest desktop RDPGFX describes
    ///   ([MS-RDPEGFX] 2.2.2.14).
    public init(monitors: [RDPDisplayControlMonitorLayout]) throws {
        try Self.validate(monitors)
        self.monitors = monitors
    }

    init(validated monitors: [RDPDisplayControlMonitorLayout]) {
        self.monitors = monitors
    }

    /// The layout of the server's monitors, such as a frame's
    /// ``RDPGraphicsFrameSnapshot/monitors`` or the report's
    /// ``RDPConnectionReport/rdpMonitorLayout``, each at `scaleFactors`: their left and top
    /// become pixels from the primary monitor's top-left. Sending it asks the server to keep
    /// its monitors as they are. Throws ``RDPMonitorLayoutError`` for monitors that are not
    /// one valid layout, such as ones with no primary, or a monitor of an odd width, which
    /// Display Control cannot ask for.
    public init(remoteMonitors: [RDPRemoteMonitor], scaleFactors: RDPDisplayScaleFactors) throws {
        guard !remoteMonitors.isEmpty else {
            throw RDPMonitorLayoutError.noMonitors
        }
        let primaryMonitors = remoteMonitors.filter(\.isPrimary)
        guard primaryMonitors.count == 1 else {
            throw RDPMonitorLayoutError.primaryMonitorCount(primaryMonitors.count)
        }
        let origin = primaryMonitors[0].rect
        try self.init(monitors: remoteMonitors.map { monitor in
            RDPDisplayControlMonitorLayout(
                flags: monitor.isPrimary ? RDPDisplayControlMonitorFlags.primary : 0,
                left: Int32(monitor.rect.left) - Int32(origin.left),
                top: Int32(monitor.rect.top) - Int32(origin.top),
                width: UInt32(monitor.rect.width),
                height: UInt32(monitor.rect.height),
                desktopScaleFactor: scaleFactors.desktopScaleFactor,
                deviceScaleFactor: scaleFactors.deviceScaleFactor
            )
        })
    }

    /// One primary monitor, its size and scale factors moved into range as
    /// ``RDPDisplayControlMonitorLayout/singlePrimary(width:height:desktopScaleFactor:deviceScaleFactor:)``
    /// moves them.
    public static func singlePrimary(
        width: UInt32,
        height: UInt32,
        desktopScaleFactor: UInt32 = 100,
        deviceScaleFactor: UInt32 = 100
    ) -> RDPMonitorLayout {
        RDPMonitorLayout(validated: [
            .singlePrimary(
                width: width,
                height: height,
                desktopScaleFactor: desktopScaleFactor,
                deviceScaleFactor: deviceScaleFactor
            ),
        ])
    }

    /// The width of the monitors' bounding box: the desktop the server makes of them.
    public var desktopWidth: UInt32 {
        UInt32(bounds.width)
    }

    /// The height of the monitors' bounding box.
    public var desktopHeight: UInt32 {
        UInt32(bounds.height)
    }

    /// Throws ``RDPMonitorLayoutError`` unless the server's DisplayControl capabilities allow
    /// the layout ([MS-RDPEDISP] 2.2.2.1): at most MaxNumMonitors monitors, covering at most
    /// MaxNumMonitors × MaxMonitorAreaFactorA × MaxMonitorAreaFactorB pixels.
    public func validate(for capabilities: RDPDisplayControlCapabilities) throws {
        guard monitors.count <= Int(capabilities.maxNumMonitors) else {
            throw RDPMonitorLayoutError.tooManyMonitors(
                count: monitors.count,
                maximum: Int(capabilities.maxNumMonitors)
            )
        }
        // At most 16 monitors of 8192 by 8192 pixels: no overflow.
        let area = monitors.reduce(UInt64(0)) { $0 + UInt64($1.width) * UInt64($1.height) }
        let maximumArea = cappedAreaProduct(
            capabilities.maxNumMonitors,
            capabilities.maxMonitorAreaFactorA,
            capabilities.maxMonitorAreaFactorB
        )
        guard area <= maximumArea else {
            throw RDPMonitorLayoutError.areaTooLarge(area: area, maximum: maximumArea)
        }
    }

    /// Whether every monitor reaches every other through monitors that touch, along an edge or
    /// at a corner, as [MS-RDPEDISP] 3.1.5.2 counts touching. That section asks only that each
    /// monitor touch another, and Windows 11 applies separate groups through Display Control,
    /// but a connection drops them (``RDPConnectionConfiguration/monitorLayout``).
    public var formsOneGroup: Bool {
        let rectangles = monitors.map(RDPDisplayControlMonitorRect.init)
        var reached: Set<Int> = [0]
        var unvisited = [0]
        while let index = unvisited.popLast() {
            for other in rectangles.indices where !reached.contains(other)
                && rectangles[index].isAdjacent(to: rectangles[other])
            {
                reached.insert(other)
                unvisited.append(other)
            }
        }
        return reached.count == rectangles.count
    }

    private var bounds: RDPDisplayControlMonitorRect {
        RDPDisplayControlMonitorRect(bounding: monitors)
    }

    private static func validate(_ monitors: [RDPDisplayControlMonitorLayout]) throws {
        guard monitors.isEmpty == false else {
            throw RDPMonitorLayoutError.noMonitors
        }
        guard monitors.count <= maximumMonitorCount else {
            throw RDPMonitorLayoutError.tooManyMonitors(count: monitors.count, maximum: maximumMonitorCount)
        }
        for (index, monitor) in monitors.enumerated() {
            try validate(monitor, at: index)
        }
        let primaryMonitors = monitors.filter(\.isPrimary)
        guard primaryMonitors.count == 1 else {
            throw RDPMonitorLayoutError.primaryMonitorCount(primaryMonitors.count)
        }
        guard primaryMonitors[0].left == 0, primaryMonitors[0].top == 0 else {
            throw RDPMonitorLayoutError.primaryMonitorNotAtOrigin
        }
        try validateArrangement(monitors.map(RDPDisplayControlMonitorRect.init))
        let bounds = RDPDisplayControlMonitorRect(bounding: monitors)
        guard bounds.width <= maximumDesktopDimension, bounds.height <= maximumDesktopDimension else {
            throw RDPMonitorLayoutError.desktopTooLarge(maximum: maximumDesktopDimension)
        }
    }

    private static func validate(_ monitor: RDPDisplayControlMonitorLayout, at index: Int) throws {
        guard monitor.flags & ~RDPDisplayControlMonitorFlags.supportedMask == 0 else {
            throw RDPMonitorLayoutError.unsupportedFlags(monitor: index)
        }
        guard (200 ... 8192).contains(monitor.width), monitor.width.isMultiple(of: 2) else {
            throw RDPMonitorLayoutError.invalidWidth(monitor: index)
        }
        guard (200 ... 8192).contains(monitor.height) else {
            throw RDPMonitorLayoutError.invalidHeight(monitor: index)
        }
        guard [0, 90, 180, 270].contains(monitor.orientation) else {
            throw RDPMonitorLayoutError.invalidOrientation(monitor: index)
        }
        guard (100 ... 500).contains(monitor.desktopScaleFactor),
              [100, 140, 180].contains(monitor.deviceScaleFactor)
        else {
            throw RDPMonitorLayoutError.invalidScaleFactors(monitor: index)
        }
    }

    /// No monitor overlaps another, and each touches another.
    private static func validateArrangement(_ rectangles: [RDPDisplayControlMonitorRect]) throws {
        var hasAdjacentMonitor = Array(repeating: rectangles.count == 1, count: rectangles.count)
        for leftIndex in rectangles.indices {
            for rightIndex in rectangles.indices where rightIndex > leftIndex {
                guard rectangles[leftIndex].overlaps(rectangles[rightIndex]) == false else {
                    throw RDPMonitorLayoutError.overlappingMonitors(leftIndex, rightIndex)
                }
                if rectangles[leftIndex].isAdjacent(to: rectangles[rightIndex]) {
                    hasAdjacentMonitor[leftIndex] = true
                    hasAdjacentMonitor[rightIndex] = true
                }
            }
        }
        if let detached = hasAdjacentMonitor.firstIndex(of: false) {
            throw RDPMonitorLayoutError.detachedMonitor(monitor: detached)
        }
    }
}

/// A monitor's rectangle, right and bottom exclusive, in 64 bits so that no sum overflows.
private struct RDPDisplayControlMonitorRect {
    var left: Int64
    var top: Int64
    var right: Int64
    var bottom: Int64

    init(_ monitor: RDPDisplayControlMonitorLayout) {
        left = Int64(monitor.left)
        top = Int64(monitor.top)
        right = left + Int64(monitor.width)
        bottom = top + Int64(monitor.height)
    }

    /// The bounding box of `monitors`, which must not be empty.
    init(bounding monitors: [RDPDisplayControlMonitorLayout]) {
        self = monitors.dropFirst().map(Self.init).reduce(Self(monitors[0])) { bounds, rect in
            var bounds = bounds
            bounds.left = min(bounds.left, rect.left)
            bounds.top = min(bounds.top, rect.top)
            bounds.right = max(bounds.right, rect.right)
            bounds.bottom = max(bounds.bottom, rect.bottom)
            return bounds
        }
    }

    var width: Int64 {
        right - left
    }

    var height: Int64 {
        bottom - top
    }

    func overlaps(_ other: RDPDisplayControlMonitorRect) -> Bool {
        max(left, other.left) < min(right, other.right)
            && max(top, other.top) < min(bottom, other.bottom)
    }

    func isAdjacent(to other: RDPDisplayControlMonitorRect) -> Bool {
        let horizontalRangesTouch = max(left, other.left) <= min(right, other.right)
        let verticalRangesTouch = max(top, other.top) <= min(bottom, other.bottom)
        return (right == other.left || other.right == left) && verticalRangesTouch
            || (bottom == other.top || other.bottom == top) && horizontalRangesTouch
    }
}

extension RDPMonitorLayout {
    /// Whether `other` has the same monitors in the same places, in any order and at any
    /// scale. A layout's primary monitor is the one at its origin, so it is the same one too.
    func placesTheSameMonitors(as other: RDPMonitorLayout) -> Bool {
        func placements(_ layout: RDPMonitorLayout) -> [[Int64]] {
            layout.monitors
                .map { [Int64($0.left), Int64($0.top), Int64($0.width), Int64($0.height)] }
                .sorted { $0.lexicographicallyPrecedes($1) }
        }
        return placements(self) == placements(other)
    }

    func hasDesktopSize(width: UInt16, height: UInt16) -> Bool {
        desktopWidth == width && desktopHeight == height
    }

    /// Where the primary monitor, whose own top left is 0,0, is from the desktop's.
    var primaryRect: RDPFrameRect? {
        monitors.first(where: \.isPrimary).map { primary in
            RDPFrameRect(
                left: UInt16(clamping: -bounds.left),
                top: UInt16(clamping: -bounds.top),
                right: UInt16(clamping: Int64(primary.width) - bounds.left),
                bottom: UInt16(clamping: Int64(primary.height) - bounds.top)
            )
        }
    }
}

private func cappedAreaProduct(_ lhs: UInt32, _ rhs: UInt32, _ other: UInt32) -> UInt64 {
    let first = UInt64(lhs).multipliedReportingOverflow(by: UInt64(rhs))
    guard first.overflow == false else {
        return UInt64.max
    }
    let second = first.partialValue.multipliedReportingOverflow(by: UInt64(other))
    return second.overflow ? UInt64.max : second.partialValue
}

/// The layouts one connection asked its server for, and the monitors the server laid out,
/// shared by the display control sessions it hands out; read and written from any thread.
package final class RDPDisplayLayoutRecord: @unchecked Sendable {
    let connectLayout: RDPMonitorLayout
    private let onSent: (@Sendable (RDPMonitorLayout) -> Void)?
    private let lock = NSLock()
    private var sentLayout: RDPMonitorLayout?
    /// The layouts sent that the server has not answered yet, oldest first.
    private var unansweredLayouts: [RDPMonitorLayout] = []
    private var resetCount: UInt32 = 0
    /// The monitors of the latest ResetGraphics, in its graphics output.
    private var outputLayout = RDPOutputMonitorLayout()
    private var outputRect: RDPFrameRect?
    /// The monitors of the latest Monitor Layout PDU, on the desktop: those of the pictures outside
    /// RDPGFX.
    private var desktopLayout = RDPOutputMonitorLayout()
    /// Whether a Demand Active has set the desktop and nothing has shown its monitors since.
    private var isDesktopNew = false
    /// How many of ``unansweredLayouts`` went out after that, which it cannot answer.
    private var layoutsSinceDesktop = 0
    private var primaryRect: RDPFrameRect?

    /// `onSent` is told of each layout a session sends, as `RDPDisplayControlTestServer`
    /// records them.
    package init(connectLayout: RDPMonitorLayout, onSent: (@Sendable (RDPMonitorLayout) -> Void)? = nil) {
        self.connectLayout = connectLayout
        self.onSent = onSent
    }

    /// Where the primary monitor is on the server's desktop, from the desktop's top left; nil when
    /// nothing says, which leaves a desktop of one monitor to go by.
    var primaryMonitorRect: RDPFrameRect? {
        lock.withLock { primaryRect }
    }

    var lastSentLayout: RDPMonitorLayout? {
        lock.withLock { sentLayout }
    }

    /// Whether the server has not answered ``lastSentLayout`` yet.
    var isLastSentLayoutPending: Bool {
        lock.withLock { !unansweredLayouts.isEmpty }
    }

    /// The ResetGraphics PDUs the connection's graphics pipelines have handled, wrapping.
    var graphicsResetCount: UInt32 {
        lock.withLock { resetCount }
    }

    /// The ResetGraphics' monitors once there has been one: KRdp 6.8.1 streams another desktop than
    /// its Monitor Layout PDU has (observed live).
    var serverLayout: RDPOutputMonitorLayout {
        lock.withLock { latestLayout }
    }

    /// To be called with the lock held.
    private var latestLayout: RDPOutputMonitorLayout {
        resetCount == 0 ? desktopLayout : outputLayout
    }

    /// Records a layout sent. One with the same monitors as the layout before it, still
    /// unanswered, takes its place: the server's monitors cannot tell them apart, and a resend
    /// that changes nothing may get no ResetGraphics of its own.
    func noteSent(_ layout: RDPMonitorLayout) {
        lock.withLock {
            sentLayout = layout
            if unansweredLayouts.last?.placesTheSameMonitors(as: layout) == true {
                unansweredLayouts.removeLast()
            } else {
                layoutsSinceDesktop += 1
            }
            unansweredLayouts.append(layout)
            if unansweredLayouts.count > Self.unansweredLayoutLimit {
                unansweredLayouts.removeFirst()
            }
        }
        onSent?(layout)
    }

    /// How many unanswered layouts are kept; a window resized for long against a server that
    /// answers none sends many.
    private static let unansweredLayoutLimit = 16

    /// The layout that asks the server for a keyframe and keeps its desktop as it is: the one
    /// last sent while the server has not answered it. Otherwise the layout last sent, or the
    /// connect layout, when the server's monitors are the ones it asked for, so each keeps the
    /// scale it asked for; or the server's one monitor at the scale that layout asked for its
    /// primary monitor. A ResetGraphics that lists no monitors, as [MS-RDPEGFX] 2.2.2.14 allows
    /// (it bounds monitorCount only from above), has a desktop of the graphics output's size,
    /// one monitor. nil before the server names any monitor, for several other than the ones last
    /// asked for, whose scales the server never says and a guess could change, or when Display
    /// Control cannot ask for them exactly, such as for a monitor of odd width.
    func keyframeRequestLayout() -> RDPMonitorLayout? {
        let (sent, isPending, latest, outputRect) = lock.withLock {
            (sentLayout, !unansweredLayouts.isEmpty, latestLayout, self.outputRect)
        }
        if isPending, let sent {
            return sent
        }
        let asked = sent ?? connectLayout
        let primary = asked.monitors.first { $0.flags & RDPDisplayControlMonitorFlags.primary != 0 } ?? asked.monitors.first
        let scaleFactors = RDPDisplayScaleFactors(
            desktopScaleFactor: primary?.desktopScaleFactor ?? 100,
            deviceScaleFactor: primary?.deviceScaleFactor ?? 100
        )
        guard let server = Self.monitorLayout(latest, outputRect: outputRect, scaleFactors: scaleFactors) else {
            return nil
        }
        if server.placesTheSameMonitors(as: asked) {
            return asked
        }
        return server.monitors.count == 1 ? server : nil
    }

    /// Records a ResetGraphics, its graphics output and the monitors it laid out, and returns
    /// the ResetGraphics count it made. It answers the first unanswered layout with its
    /// monitors and every one sent before that, which the server took in turn; one with the
    /// monitors of none answers the oldest, which the server changed or took after resetting
    /// for a reason of its own. Either way, a later layout stays unanswered until its own.
    @discardableResult
    package func noteResetGraphics(
        outputRect: RDPFrameRect?,
        monitors: [RDPRemoteMonitor],
        issues: RDPRemoteMonitorLayoutIssues
    ) -> UInt32 {
        let layout = RDPOutputMonitorLayout(monitors: monitors, issues: issues)
        let laidOut = Self.monitorLayout(layout, outputRect: outputRect)
        return lock.withLock {
            self.outputRect = outputRect
            outputLayout = layout
            resetCount &+= 1
            notePrimaryMonitor(of: layout)
            answerLayout { laidOut?.placesTheSameMonitors(as: $0) == true }
            return resetCount
        }
    }

    /// Records the monitors of a Monitor Layout PDU, where they are on the desktop. Without RDPGFX
    /// it answers a layout as a ResetGraphics does, unless a picture has: Windows 11 and xrdp 0.10.1
    /// send one right after each Demand Active, with which they answer a layout then (observed live).
    func noteMonitorLayout(_ layout: RDPOutputMonitorLayout) {
        guard !layout.isEmpty else {
            return
        }
        let laidOut = Self.monitorLayout(layout, outputRect: nil)
        lock.withLock {
            desktopLayout = layout
            notePrimaryMonitor(of: layout)
            if resetCount == 0, isDesktopNew {
                answerLayout { laidOut?.placesTheSameMonitors(as: $0) == true }
            }
            isDesktopNew = false
        }
    }

    /// Records the desktop size a Demand Active sets. The Monitor Layout PDU or picture that follows
    /// says which monitors are on it: ``desktopLayoutOfPicture(width:height:)``.
    ///
    /// Until then, ``primaryMonitorRect`` is that of the latest layout asked for whose desktop has
    /// that size, or else nil.
    func noteDesktopSize(width: UInt16, height: UInt16) {
        lock.withLock {
            isDesktopNew = true
            layoutsSinceDesktop = 0
            guard resetCount == 0 else {
                return
            }
            let asked = unansweredLayouts.reversed() + [sentLayout, connectLayout].compactMap { $0 }
            primaryRect = asked.first { $0.hasDesktopSize(width: width, height: height) }?.primaryRect
        }
    }

    /// The server's monitors on a picture of the desktop outside RDPGFX; none when no Monitor Layout
    /// PDU has named them since the Demand Active, which then answers a layout by its size. That the
    /// size is one asked for with several monitors does not say that the server has them: one that
    /// knows no Client Monitor Data makes one monitor of it.
    func desktopLayoutOfPicture(width: UInt16, height: UInt16) -> RDPOutputMonitorLayout {
        lock.withLock {
            if isDesktopNew {
                isDesktopNew = false
                desktopLayout = RDPOutputMonitorLayout()
                if resetCount == 0 {
                    answerLayout { $0.hasDesktopSize(width: width, height: height) }
                }
            }
            return desktopLayout
        }
    }

    /// To be called with the lock held. The server answers the first unanswered layout that
    /// `isAnswered` says it laid out, or else the oldest; without RDPGFX, only one sent before its
    /// Demand Active.
    private func answerLayout(_ isAnswered: (RDPMonitorLayout) -> Bool) {
        let layouts = unansweredLayouts.dropLast(resetCount == 0 ? layoutsSinceDesktop : 0)
        if let answered = layouts.firstIndex(where: isAnswered) {
            unansweredLayouts.removeFirst(answered + 1)
        } else if !layouts.isEmpty {
            unansweredLayouts.removeFirst()
        }
    }

    /// To be called with the lock held. Monitors none of which is the primary say nothing; a
    /// ResetGraphics that lists none has one, of the size of its graphics output.
    private func notePrimaryMonitor(of layout: RDPOutputMonitorLayout) {
        if let primary = layout.monitors.first(where: \.isPrimary) {
            primaryRect = primary.rect
        } else if layout.isEmpty {
            primaryRect = outputRect
        }
    }

    /// The server's desktop as a layout at `scaleFactors`: its monitors or, when it listed
    /// none rather than RDPKit leaving them all out, one of its graphics output's size. nil
    /// when Display Control cannot ask for it exactly.
    private static func monitorLayout(
        _ layout: RDPOutputMonitorLayout,
        outputRect: RDPFrameRect?,
        scaleFactors: RDPDisplayScaleFactors = RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100)
    ) -> RDPMonitorLayout? {
        let monitors = if layout.isEmpty, let outputRect {
            [RDPRemoteMonitor(rect: outputRect, isPrimary: true)]
        } else {
            layout.monitors
        }
        return try? RDPMonitorLayout(remoteMonitors: monitors, scaleFactors: scaleFactors)
    }
}

public final class RDPDisplayControlSession: Sendable {
    public let dynamicChannelID: UInt32
    public let capabilities: RDPDisplayControlCapabilities
    /// The connection this session belongs to.
    public let connectionContext: RDPConnectionContext
    private let userChannelID: UInt16
    private let staticChannelID: UInt16
    private let channel: Channel
    private let layouts: RDPDisplayLayoutRecord
    private let cutoff = RDPSendCutoff()

    package init(
        dynamicChannelID: UInt32,
        capabilities: RDPDisplayControlCapabilities,
        userChannelID: UInt16,
        staticChannelID: UInt16,
        channel: Channel,
        layouts: RDPDisplayLayoutRecord,
        connectionContext: RDPConnectionContext = RDPConnectionContext()
    ) {
        self.dynamicChannelID = dynamicChannelID
        self.capabilities = capabilities
        self.connectionContext = connectionContext
        self.userChannelID = userChannelID
        self.staticChannelID = staticChannelID
        self.channel = channel
        self.layouts = layouts
    }

    /// The layout the connection started with: its ``RDPConnectionConfiguration/monitorLayout``
    /// when the server took one, otherwise one primary monitor of its desktop size, scale
    /// factors and physical size, the width made even as Display Control needs.
    public var connectLayout: RDPMonitorLayout {
        layouts.connectLayout
    }

    /// The layout this connection last sent through Display Control, by this session or an
    /// earlier one; nil until one is sent. A server may have refused or changed it.
    public var lastSentLayout: RDPMonitorLayout? {
        layouts.lastSentLayout
    }

    /// The server's monitors in the graphics output, as its latest ResetGraphics laid them out
    /// ([MS-RDPEGFX] 2.2.2.14), or in a session without RDPGFX on the desktop, as its latest
    /// Monitor Layout PDU has them ([MS-RDPBCGR] 2.2.12.1). The frames after it carry them as
    /// ``RDPGraphicsFrameSnapshot/monitors``, which says when there are none. When
    /// `onDisplayControlReady` hands out the session they are already the first frame's, so a
    /// client can choose between one monitor and the server's several before sending a layout.
    /// Read from any thread.
    public var serverMonitors: [RDPRemoteMonitor] {
        layouts.serverLayout.monitors
    }

    /// What is off about ``serverMonitors``, as a frame's
    /// ``RDPGraphicsFrameSnapshot/monitorLayoutIssues`` says.
    public var serverMonitorLayoutIssues: RDPRemoteMonitorLayoutIssues {
        layouts.serverLayout.issues
    }

    /// Whether ``lastSentLayout`` went out and the server has not answered it yet, for a
    /// client that waits for the server to take a layout before it sends the next, or that
    /// must not count the server's monitors as the answer yet. A ResetGraphics answers the
    /// first layout still unanswered whose monitors it lays out, and every one sent before
    /// that; one that lays out the monitors of none answers the oldest, as a server that
    /// changed the layout asked for or reset graphics on its own. So a ResetGraphics for an
    /// earlier layout, sent before the server took the last one, leaves the last one pending.
    /// A server that ignores layouts, as KRdp 6.8.1 does, leaves them pending until it resets
    /// graphics for other reasons, once for each.
    ///
    /// Without RDPGFX the server answers with a Demand Active, and the layout is answered with the
    /// Monitor Layout PDU that follows, or, when none does, with the first picture, by its size.
    /// xrdp 0.10.1 ignores a layout whose desktop has the size of the one there is, and Windows one
    /// whose monitors touch only at a corner (both observed live). Read from any thread.
    public var isLastSentLayoutPending: Bool {
        layouts.isLastSentLayoutPending
    }

    /// How many ResetGraphics PDUs ([MS-RDPEGFX] 2.2.2.14) the connection has had, as frames'
    /// ``RDPGraphicsFrameSnapshot/graphicsResetCount`` say: a change shows the server laid out
    /// its graphics again, also to the same size and monitors. 0 without RDPGFX. Read from any
    /// thread.
    public var graphicsResetCount: UInt32 {
        layouts.graphicsResetCount
    }

    /// Whether this session sends nothing more: the server closed its channel or opened
    /// another DisplayControl channel, whose session `onDisplayControlReady` hands out, or the
    /// connection has closed. Read from any thread.
    public var isEnded: Bool {
        cutoff.isCutOff || !channel.isActive
    }

    /// Sends ``RDPMonitorLayout/singlePrimary(width:height:desktopScaleFactor:deviceScaleFactor:)``,
    /// or nothing when the server's ``capabilities`` do not allow it; `send(_:)` with that
    /// layout says which.
    public func sendSingleMonitorLayout(
        width: UInt32,
        height: UInt32,
        desktopScaleFactor: UInt32 = 100,
        deviceScaleFactor: UInt32 = 100
    ) {
        _ = try? send(RDPMonitorLayout.singlePrimary(
            width: width,
            height: height,
            desktopScaleFactor: desktopScaleFactor,
            deviceScaleFactor: deviceScaleFactor
        ))
    }

    /// Sends the request's one monitor and returns whether it went to the connection, as
    /// `send(_:)` with its ``RDPDisplayRequest/monitorLayout`` does; false, without the reason
    /// that one throws, when the server's ``capabilities`` do not allow it.
    @discardableResult
    public func send(_ request: RDPDisplayRequest) -> Bool {
        (try? send(request.monitorLayout)) ?? false
    }

    /// Asks the server for `layout` ([MS-RDPEDISP] 2.2.2.2). Throws ``RDPMonitorLayoutError``
    /// when the server's ``capabilities`` do not allow it. Returns whether the layout went to
    /// the connection: once the session ``isEnded`` it sends nothing and returns false, and the
    /// layout is for the session `onDisplayControlReady` hands out next. True is best-effort:
    /// a session that ends before the connection's event loop writes the layout drops it.
    @discardableResult
    public func send(_ layout: RDPMonitorLayout) throws -> Bool {
        try layout.validate(for: capabilities)
        guard !isEnded else {
            return false
        }
        layouts.noteSent(layout)

        let dynamicPayload = RDPDynamicVirtualChannelDataPDU(
            channelID: dynamicChannelID,
            payload: RDPDisplayControlMonitorLayoutPDU(monitors: layout.monitors).encoded()
        ).encoded()
        let packet = RDPStaticVirtualChannelPDU(
            payload: dynamicPayload,
            flags: RDPStaticVirtualChannelFlags.complete
        )
            .encodedTPKT(initiator: userChannelID, channelID: staticChannelID)
        channel.eventLoop.execute {
            guard !self.isEnded else {
                return
            }
            var buffer = self.channel.allocator.buffer(capacity: packet.count)
            buffer.writeBytes(packet)
            self.channel.writeAndFlush(buffer, promise: nil)
        }
        return true
    }

    /// Sends ``lastSentLayout`` again, or ``connectLayout`` before one, the way `send(_:)`
    /// sends a layout; for a fresh picture from the server. For a keyframe after video fails to
    /// decode (``RDPVideoDecodeError/awaitingKeyframe(surfaceID:)``), ``requestKeyframe()`` does
    /// not ask again for a layout the server has since replaced, and the session sends it itself.
    ///
    /// Windows 11 and gnome-remote-desktop 51 send no keyframe of their own after a decoder
    /// loses its pictures, but answer a layout sent again, even unchanged, with one, for two
    /// monitors as for one: Windows 11 within about 0.3 s, gnome-remote-desktop 51 by
    /// resetting graphics, within about 0.3 s while video plays and about 2.5 s on an idle
    /// desktop. A Refresh Rect or Suppress Output does not get one from Windows 11, which
    /// repaints into the same stream.
    /// KRdp 6.8.1 streaming an existing monitor did not answer a layout at all; its H.264 has a
    /// keyframe every 100 frames and forces none. FreeRDP 3.32's shadow server has no Display
    /// Control but sends a keyframe about every 17 s. (All observed live.)
    @discardableResult
    public func resendLayout() throws -> Bool {
        try send(lastSentLayout ?? connectLayout)
    }

    /// Asks the server for a keyframe with a layout that keeps its desktop as it is:
    /// ``lastSentLayout`` while ``isLastSentLayoutPending``. Otherwise ``lastSentLayout``, or
    /// ``connectLayout``, when ``serverMonitors`` are the monitors it asked for, or the server's
    /// one monitor at the scale it asked for its primary monitor; a server that lists no
    /// monitors has one of its graphics output's size. Unlike ``resendLayout()``, it
    /// never asks again for a layout the server has since replaced, such as after the user
    /// changed its resolution there. Returns false when there is no such layout, as without
    /// monitors, for several monitors other than the ones asked for, whose scales the server
    /// never says, or for a monitor of odd width, or once the session ``isEnded``; throws as
    /// `send(_:)` does. The session sends one itself after video fails
    /// to decode unless ``RDPConnectionConfiguration/recoversVideoWithLayoutResend`` is off.
    @discardableResult
    public func requestKeyframe() throws -> Bool {
        guard let layout = layouts.keyframeRequestLayout() else {
            return false
        }
        return try send(layout)
    }

    package func end() {
        cutoff.cut()
    }
}

private func clampedDisplayDimension(_ value: UInt32) -> UInt32 {
    min(8192, max(200, value))
}

private func evenDisplayWidth(_ value: UInt32) -> UInt32 {
    let clamped = clampedDisplayDimension(value)
    return clamped.isMultiple(of: 2) ? clamped : clamped - 1
}

func clampedDesktopScaleFactor(_ value: UInt32) -> UInt32 {
    min(500, max(100, value))
}

func nearestDeviceScaleFactor(_ value: UInt32) -> UInt32 {
    if value < 120 {
        return 100
    }
    if value < 160 {
        return 140
    }
    return 180
}
