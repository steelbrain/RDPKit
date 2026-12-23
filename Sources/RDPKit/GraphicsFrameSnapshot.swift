import Foundation

public enum RDPVideoCodec: String, Encodable, Equatable, Sendable {
    case h264
    case hevc

    public var displayName: String {
        switch self {
        case .h264:
            "H.264"
        case .hevc:
            "HEVC"
        }
    }

    public func nalUnitTypes(from data: Data) -> [UInt8] {
        switch self {
        case .h264:
            RDPH264AnnexB.nalUnitTypes(from: data)
        case .hevc:
            RDPHEVCAnnexB.nalUnitTypes(from: data)
        }
    }

    /// Whether NAL units of these types hold a random-access picture, which decodes without the
    /// pictures before it: an H.264 IDR picture (ITU-T H.264 Table 7-1, type 5) or an HEVC IRAP
    /// picture (ITU-T H.265 Table 7-1, types 16-23: BLA, IDR, CRA, and two reserved types).
    func holdsRandomAccessPicture(_ nalUnitTypes: [UInt8]) -> Bool {
        switch self {
        case .h264:
            nalUnitTypes.contains(5)
        case .hevc:
            nalUnitTypes.contains { (16 ... 23).contains($0) }
        }
    }
}

public enum RDPGraphicsFrameContentKind: String, Encodable, Equatable, Sendable {
    case video
    case bitmap
    /// A copy among the decoder's own surfaces and cache, in ``RDPGraphicsFrameSnapshot/surfaceCopy``.
    case surfaceCopy
    /// Alpha ([MS-RDPEGFX] 2.2.4.3) for pixels only the decoder holds: in each of
    /// ``RDPGraphicsFrameSnapshot/regionRects`` the decoder's pixels take the alpha channel of
    /// ``RDPGraphicsFrameSnapshot/decodedBitmapData``, the BGRA pixels of
    /// ``RDPGraphicsFrameSnapshot/destinationRect``; both are in surface coordinates.
    case alpha
}

/// A copy the decoder makes itself ([MS-RDPEGFX] 2.2.2.6-2.2.2.8) because the copied area
/// holds pixels only the decoder has: video it decoded, or pixels such a copy put there.
/// The session copies every other area itself and sends it in bitmap snapshots.
public struct RDPGraphicsSurfaceCopy: Encodable, Equatable, Sendable {
    public enum Location: Encodable, Hashable, Sendable {
        case surface(UInt16)
        case cacheSlot(UInt16)
        /// A ClearCodec glyph storage slot ([MS-RDPEGFX] 2.2.4.1): a glyph drawn over such
        /// pixels keeps those it does not cover.
        case clearCodecGlyph(UInt16)
    }

    /// A rectangle of the source, in its coordinates, and where it goes, in the destination's.
    public struct Block: Encodable, Equatable, Sendable {
        public var source: RDPFrameRect
        public var destination: RDPFrameRect

        public init(source: RDPFrameRect, destination: RDPFrameRect) {
            self.source = source
            self.destination = destination
        }
    }

    public var source: Location
    public var destination: Location
    /// Every block copies the source as it was before the copy, so blocks may overlap. A copy
    /// of a surface to itself with none only shows the surface again, where it is mapped now.
    public var blocks: [Block]

    public init(source: Location, destination: Location, blocks: [Block]) {
        self.source = source
        self.destination = destination
        self.blocks = blocks
    }
}

public struct RDPFrameRect: Encodable, Equatable, Sendable {
    public var left: UInt16
    public var top: UInt16
    public var right: UInt16
    public var bottom: UInt16

    public init(left: UInt16, top: UInt16, right: UInt16, bottom: UInt16) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    init(_ rect: RDPGFXRect16) {
        self.init(left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom)
    }

    public var width: UInt16 {
        right >= left ? right - left : 0
    }

    public var height: UInt16 {
        bottom >= top ? bottom - top : 0
    }
}

extension [RDPFrameRect] {
    /// The smallest rectangle holding all of these; nil when there are none.
    var boundingRect: RDPFrameRect? {
        guard let first else {
            return nil
        }
        return dropFirst().reduce(first) { bounds, rect in
            RDPFrameRect(
                left: Swift.min(bounds.left, rect.left),
                top: Swift.min(bounds.top, rect.top),
                right: Swift.max(bounds.right, rect.right),
                bottom: Swift.max(bounds.bottom, rect.bottom)
            )
        }
    }
}

/// A monitor of the remote desktop, from the server's monitor layout ([MS-RDPEGFX] 2.2.2.14,
/// [MS-RDPBCGR] 2.2.12.1). A client shows one monitor by drawing only its rectangle of the
/// graphics output.
public struct RDPRemoteMonitor: Encodable, Equatable, Sendable {
    /// Where the monitor is in the graphics output, or without RDPGFX on the desktop.
    public var rect: RDPFrameRect
    /// Whether this is the primary monitor, whose top-left is the desktop's origin.
    public var isPrimary: Bool
    /// The monitor's place in the server's list, from 0. RDPKit leaves out a monitor with
    /// nothing in the graphics output, so this can differ from its place among the monitors
    /// kept; numbering displays by it matches the server's numbers.
    public var index: Int

    public init(rect: RDPFrameRect, isPrimary: Bool, index: Int = 0) {
        self.rect = rect
        self.isPrimary = isPrimary
        self.index = index
    }
}

/// How the server lays out its graphics as of a frame: its monitors, what is off about them,
/// and its ResetGraphics count, which changes each time it lays them out again with RDPGFX.
public struct RDPServerLayout: Equatable, Sendable {
    /// The frame's ``RDPGraphicsFrameSnapshot/monitors``.
    public var monitors: [RDPRemoteMonitor]
    /// The frame's ``RDPGraphicsFrameSnapshot/monitorLayoutIssues``.
    public var monitorLayoutIssues: RDPRemoteMonitorLayoutIssues
    /// The frame's ``RDPGraphicsFrameSnapshot/graphicsResetCount``.
    public var graphicsResetCount: UInt32
    /// The frame's ``RDPGraphicsFrameSnapshot/graphicsOutputRect``, the desktop when a server
    /// lists no monitors. nil without RDPGFX, where each frame is the whole desktop.
    public var graphicsOutputRect: RDPFrameRect?

    public init(
        monitors: [RDPRemoteMonitor],
        monitorLayoutIssues: RDPRemoteMonitorLayoutIssues = [],
        graphicsResetCount: UInt32,
        graphicsOutputRect: RDPFrameRect? = nil
    ) {
        self.monitors = monitors
        self.monitorLayoutIssues = monitorLayoutIssues
        self.graphicsResetCount = graphicsResetCount
        self.graphicsOutputRect = graphicsOutputRect
    }

    public init(_ frame: RDPGraphicsFrameSnapshot) {
        self.init(
            monitors: frame.monitors,
            monitorLayoutIssues: frame.monitorLayoutIssues,
            graphicsResetCount: frame.graphicsResetCount,
            graphicsOutputRect: frame.graphicsOutputRect
        )
    }
}

/// What is off about a server's monitor layout once its monitors are placed in the graphics
/// output, or without RDPGFX on the desktop; empty for a layout RDPKit took as sent that covers
/// the output with one primary monitor and no overlap.
public struct RDPRemoteMonitorLayoutIssues: OptionSet, Encodable, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// A monitor reached past the graphics output and was cut to it, or was left out with none
    /// of it inside. A right or bottom edge on the output's own edge does not count: KRdp 6.8
    /// sends its one monitor's right and bottom exclusive, one pixel past the inclusive edges
    /// the spec asks for, and cutting it leaves the monitor it means.
    public static let clipped = Self(rawValue: 1 << 0)
    /// Two monitors overlap, such as monitors side by side sent with exclusive right edges.
    public static let overlapping = Self(rawValue: 1 << 1)
    /// No monitor is primary.
    public static let noPrimary = Self(rawValue: 1 << 2)
    /// More than one monitor is primary.
    public static let multiplePrimaries = Self(rawValue: 1 << 3)
    /// Part of the graphics output is on no monitor, as with monitors of different sizes or
    /// apart from each other.
    public static let uncoveredOutput = Self(rawValue: 1 << 4)

    private static let names: [(issue: Self, name: String)] = [
        (.clipped, "clipped"),
        (.overlapping, "overlapping"),
        (.noPrimary, "noPrimary"),
        (.multiplePrimaries, "multiplePrimaries"),
        (.uncoveredOutput, "uncoveredOutput"),
    ]

    /// The issues' names, for reports.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Self.names.filter { contains($0.issue) }.map(\.name))
    }
}

public enum RDPAVC444SubframeLayout: String, Encodable, Equatable, Sendable {
    case yuv420AndChroma420
    case yuv420Only
    case chroma420Only
}

/// The RemoteApp window a surface shows in ([MS-RDPEGFX] 2.2.2.20, 2.2.2.23): the surface's
/// top-left ``width`` x ``height`` pixels are the window's whole content, whatever covers it on
/// the server. The window's place, order and visibility come in its window orders ([MS-RDPERP]
/// 2.2.1.3.1), under the same ID.
public struct RDPGraphicsWindowMapping: Encodable, Equatable, Sendable {
    public var windowID: UInt64
    /// The part of the surface the window shows, from the surface's top-left.
    public var width: UInt16
    public var height: UInt16
    /// The size of the whole surface, which can be larger: Windows makes a window's surface a
    /// multiple of 64 pixels wide and high.
    public var surfaceWidth: UInt16
    public var surfaceHeight: UInt16
    /// The size the server has the whole surface scaled to ([MS-RDPEGFX] 3.3.5.23), nil when it
    /// sent none. The window shows its part of that: its picture is ``pictureWidth`` x
    /// ``pictureHeight``. Windows Server 2025 sends the surface's own size with every window, such
    /// as 960x512 for a 946x512 window, which is no scaling.
    public var targetWidth: UInt16?
    public var targetHeight: UInt16?
    /// Whether some of the window's pixels may not be opaque, such as a shadow's or a rounded
    /// corner's. The colours of its picture are then premultiplied by its alpha. An opaque
    /// window's picture can be video as it was decoded.
    public var hasAlpha: Bool

    public init(
        windowID: UInt64,
        width: UInt16,
        height: UInt16,
        surfaceWidth: UInt16? = nil,
        surfaceHeight: UInt16? = nil,
        targetWidth: UInt16? = nil,
        targetHeight: UInt16? = nil,
        hasAlpha: Bool = false
    ) {
        self.windowID = windowID
        self.width = width
        self.height = height
        self.surfaceWidth = surfaceWidth ?? width
        self.surfaceHeight = surfaceHeight ?? height
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.hasAlpha = hasAlpha
    }

    /// The size of the window's picture: the mapped part at the scale of the target to the whole
    /// surface, to the nearest pixel.
    public var pictureWidth: UInt16 {
        Self.pictureLength(width, surface: surfaceWidth, target: targetWidth)
    }

    public var pictureHeight: UInt16 {
        Self.pictureLength(height, surface: surfaceHeight, target: targetHeight)
    }

    /// FreeRDP scales the mapped part itself to the target (`gdi_MapSurfaceToScaledWindow` in
    /// libfreerdp/gdi/gfx.c), which stretches Windows' windows. The two are the same for
    /// microsoft/weston-mirror, which maps the whole surface (rdprail.c).
    private static func pictureLength(_ length: UInt16, surface: UInt16, target: UInt16?) -> UInt16 {
        guard let target, target != surface else {
            return length
        }
        guard length > 0, target > 0, surface > 0 else {
            return 0
        }
        let scaled = (2 * Int(length) * Int(target) + Int(surface)) / (2 * Int(surface))
        return UInt16(clamping: max(1, scaled))
    }

    var isScaled: Bool {
        pictureWidth != width || pictureHeight != height
    }

    /// The mapped part of the surface.
    var mappedRect: RDPFrameRect {
        RDPFrameRect(left: 0, top: 0, right: width, bottom: height)
    }

    var pictureRect: RDPFrameRect {
        RDPFrameRect(left: 0, top: 0, right: pictureWidth, bottom: pictureHeight)
    }

    var pictureByteCount: Int {
        Int(pictureWidth) * Int(pictureHeight) * 4
    }
}

/// A video update's place in the stream of the surface the server sent it for. The decoder has a
/// stream for each surface it holds, and can go on with one from another surface: a copy takes a
/// staging surface's updates to its destination.
struct RDPVideoUpdate: Equatable, Sendable {
    /// Counts the updates for all surfaces.
    var number: Int
    /// The update before it for the same surface, whose picture it refers to unless it is a keyframe.
    var previousNumber: Int?
    /// Whether it starts a stream; left false for a surface that shows, whose video the decoder gets
    /// whatever it is.
    var isKeyframe = false
    /// Whether the decoder can decode it on the surface of its snapshot, after what it got there before.
    var isDecodable = true

    /// Whether a stream whose last update is `number` goes on with this one.
    func continuesStream(after number: Int?) -> Bool {
        isKeyframe || previousNumber != nil && previousNumber == number
    }
}

public struct RDPGraphicsFrameSnapshot: Encodable, Equatable, Sendable {
    public var frameID: UInt32?
    public var surfaceID: UInt16
    public var codecID: UInt16
    public var codecName: String
    public var videoCodec: RDPVideoCodec
    public var pixelFormat: UInt8
    public var graphicsOutputRect: RDPFrameRect?
    /// The server's monitors in the graphics output, as its last ResetGraphics laid them out
    /// ([MS-RDPEGFX] 2.2.2.14). In an update outside RDPGFX, where they are on the desktop, which
    /// the frame shows all of, as the Monitor Layout PDU after the last Demand Active has them
    /// ([MS-RDPBCGR] 2.2.12.1).
    ///
    /// Empty when the server named none: before a ResetGraphics; without RDPGFX from a server that
    /// knows no such PDU, or for a client that asked for none, which takes
    /// ``RDPConnectionConfiguration/monitorLayout``,
    /// ``RDPConnectionConfiguration/receivesServerMonitorLayout`` or
    /// ``RDPConnectionConfiguration/remoteApp``. Take the desktop for one monitor
    /// then, whatever layout was asked for, as a server that knows no several monitors makes it
    /// that.
    public var monitors: [RDPRemoteMonitor]
    /// What is off about ``monitors`` as the server laid them out.
    public var monitorLayoutIssues: RDPRemoteMonitorLayoutIssues
    /// How many ResetGraphics PDUs the connection had when it handed out this frame, wrapping:
    /// a frame whose count differs from the previous one's comes after the server laid out its
    /// graphics again, even to the same size and monitors. 0 before one, as without RDPGFX.
    public var graphicsResetCount: UInt32
    /// Where the surface is in the graphics output. Nil with a ``graphicsOutputRect`` for a
    /// surface not mapped to the output: a decoder keeps the update for later copies out of
    /// the surface and presents nothing, unless ``windowMapping`` maps it to a window.
    public var surfaceRect: RDPFrameRect?
    public var mappedOutputRect: RDPFrameRect?
    /// The RemoteApp window the surface shows in, nil for the graphics output. RDPKit has a
    /// surface show where it was mapped last and nowhere else, and a window show the surface last
    /// mapped to it: [MS-RDPEGFX] 3.3.1.8 and 3.3.1.15 keep a list of each kind of mapping and
    /// say nothing of a surface in both. So ``surfaceRect`` is nil for such a surface, and
    /// ``destinationRect`` and ``regionRects`` are in the surface's own coordinates;
    /// ``graphicsOutputRect`` and ``monitors`` still tell the server's desktop. A decoded
    /// presentation of the frame is the window's whole picture and nothing of the desktop's, so
    /// a client keeps the pictures apart by window, one view and one frame pacer each. Windows
    /// Server 2025 sends none for a window that was opened while no client was connected, which
    /// Microsoft's own client shows black, until the window is minimized and restored.
    public var windowMapping: RDPGraphicsWindowMapping?
    public var destinationRect: RDPFrameRect
    public var regionRects: [RDPFrameRect]
    public var encodedVideoData: Data
    public var auxiliaryEncodedVideoData: Data?
    public var auxiliaryRegionRects: [RDPFrameRect]
    public var avc444SubframeLayout: RDPAVC444SubframeLayout?
    public var contentKind: RDPGraphicsFrameContentKind
    /// BGRA pixels. Their alpha means something only for a ``windowMapping`` that has alpha, and
    /// for ``RDPGraphicsFrameContentKind/alpha``: the output is opaque.
    public var decodedBitmapData: Data?
    public var decodedBitmapBytesPerRow: Int?
    /// Surfaces the server deleted ([MS-RDPEGFX] 2.2.2.10) since the previous
    /// snapshot. A decoder drops what it kept for them before using this frame,
    /// whose surface ID may name a new surface.
    public var deletedSurfaceIDs: [UInt16]
    /// The copy to make when ``contentKind`` is ``RDPGraphicsFrameContentKind/surfaceCopy``.
    public var surfaceCopy: RDPGraphicsSurfaceCopy?
    /// Cache slots a ``surfaceCopy`` stored into that the server has since evicted or
    /// refilled without one. A decoder drops them before using this frame.
    public var evictedCacheSlots: [UInt16]
    /// The whole surface in its own coordinates, however little of it this update or its mapping
    /// covers; nil when the session did not make the snapshot.
    var wholeSurfaceRect: RDPFrameRect?
    /// Where this is among the video updates of the RDPGFX session, nil for anything else.
    var videoUpdate: RDPVideoUpdate?
    /// The surface this video was sent for, when copies brought it here from one the decoder
    /// does not hold.
    var stagingSurfaceID: UInt16?
    /// Whether those copies left out some of what the video changed there: the rest of the
    /// decoded picture is then not what this surface shows.
    var isPartOfVideo = false
    /// Whether a later update of the same RDPGFX frame, one that always applies, completes the
    /// surface's picture: this one's alone would show for an instant, such as video without its
    /// alpha, and cost a picture.
    var isCompletedLaterInFrame = false

    public init(
        frameID: UInt32?,
        surfaceID: UInt16,
        codecID: UInt16,
        codecName: String,
        videoCodec: RDPVideoCodec = .h264,
        pixelFormat: UInt8,
        graphicsOutputRect: RDPFrameRect? = nil,
        monitors: [RDPRemoteMonitor] = [],
        monitorLayoutIssues: RDPRemoteMonitorLayoutIssues = [],
        graphicsResetCount: UInt32 = 0,
        surfaceRect: RDPFrameRect? = nil,
        mappedOutputRect: RDPFrameRect? = nil,
        windowMapping: RDPGraphicsWindowMapping? = nil,
        destinationRect: RDPFrameRect,
        regionRects: [RDPFrameRect],
        encodedVideoData: Data,
        auxiliaryEncodedVideoData: Data? = nil,
        auxiliaryRegionRects: [RDPFrameRect] = [],
        avc444SubframeLayout: RDPAVC444SubframeLayout? = nil,
        contentKind: RDPGraphicsFrameContentKind = .video,
        decodedBitmapData: Data? = nil,
        decodedBitmapBytesPerRow: Int? = nil,
        deletedSurfaceIDs: [UInt16] = [],
        surfaceCopy: RDPGraphicsSurfaceCopy? = nil,
        evictedCacheSlots: [UInt16] = []
    ) {
        self.frameID = frameID
        self.surfaceID = surfaceID
        self.codecID = codecID
        self.codecName = codecName
        self.videoCodec = videoCodec
        self.pixelFormat = pixelFormat
        self.graphicsOutputRect = graphicsOutputRect
        self.monitors = monitors
        self.monitorLayoutIssues = monitorLayoutIssues
        self.graphicsResetCount = graphicsResetCount
        self.surfaceRect = surfaceRect
        self.mappedOutputRect = mappedOutputRect
        self.windowMapping = windowMapping
        self.destinationRect = destinationRect
        self.regionRects = regionRects
        self.encodedVideoData = encodedVideoData
        self.auxiliaryEncodedVideoData = auxiliaryEncodedVideoData
        self.auxiliaryRegionRects = auxiliaryRegionRects
        self.avc444SubframeLayout = avc444SubframeLayout
        self.contentKind = contentKind
        self.decodedBitmapData = decodedBitmapData
        self.decodedBitmapBytesPerRow = decodedBitmapBytesPerRow
        self.deletedSurfaceIDs = deletedSurfaceIDs
        self.surfaceCopy = surfaceCopy
        self.evictedCacheSlots = evictedCacheSlots
    }

    public var width: UInt16 {
        destinationRect.width
    }

    public var height: UInt16 {
        destinationRect.height
    }

    public var videoByteCount: Int {
        guard contentKind == .video else {
            return 0
        }
        return encodedVideoData.count + (auxiliaryEncodedVideoData?.count ?? 0)
    }

    public var videoNalUnitTypes: [UInt8] {
        guard contentKind == .video else {
            return []
        }
        var types = videoCodec.nalUnitTypes(from: encodedVideoData)
        if let auxiliaryEncodedVideoData {
            types.append(contentsOf: videoCodec.nalUnitTypes(from: auxiliaryEncodedVideoData))
        }
        return types
    }

    public var bitmapByteCount: Int {
        decodedBitmapData?.count ?? 0
    }

    public var payloadByteCount: Int {
        contentKind == .video ? videoByteCount : bitmapByteCount
    }

    enum CodingKeys: String, CodingKey {
        case frameID
        case surfaceID
        case codecID
        case codecName
        case contentKind
        case videoCodec
        case videoCodecName
        case pixelFormat
        case graphicsOutputRect
        case monitors
        case monitorLayoutIssues
        case graphicsResetCount
        case surfaceRect
        case mappedOutputRect
        case windowMapping
        case destinationRect
        case regionRects
        case videoByteCount
        case videoNalUnitTypes
        case bitmapByteCount
        case decodedBitmapBytesPerRow
        case surfaceCopy
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(frameID, forKey: .frameID)
        try container.encode(surfaceID, forKey: .surfaceID)
        try container.encode(codecID, forKey: .codecID)
        try container.encode(codecName, forKey: .codecName)
        try container.encode(contentKind, forKey: .contentKind)
        try container.encode(videoCodec, forKey: .videoCodec)
        try container.encode(videoCodec.displayName, forKey: .videoCodecName)
        try container.encode(pixelFormat, forKey: .pixelFormat)
        try container.encodeIfPresent(graphicsOutputRect, forKey: .graphicsOutputRect)
        if !monitors.isEmpty {
            try container.encode(monitors, forKey: .monitors)
        }
        if !monitorLayoutIssues.isEmpty {
            try container.encode(monitorLayoutIssues, forKey: .monitorLayoutIssues)
        }
        if graphicsResetCount != 0 {
            try container.encode(graphicsResetCount, forKey: .graphicsResetCount)
        }
        try container.encodeIfPresent(surfaceRect, forKey: .surfaceRect)
        try container.encodeIfPresent(mappedOutputRect, forKey: .mappedOutputRect)
        try container.encodeIfPresent(windowMapping, forKey: .windowMapping)
        try container.encode(destinationRect, forKey: .destinationRect)
        try container.encode(regionRects, forKey: .regionRects)
        try container.encode(videoByteCount, forKey: .videoByteCount)
        try container.encode(videoNalUnitTypes, forKey: .videoNalUnitTypes)
        try container.encode(bitmapByteCount, forKey: .bitmapByteCount)
        try container.encodeIfPresent(decodedBitmapBytesPerRow, forKey: .decodedBitmapBytesPerRow)
        try container.encodeIfPresent(surfaceCopy, forKey: .surfaceCopy)
    }
}

extension RDPGraphicsFrameSnapshot {
    /// Whether a video update's region rectangles are relative to `destinationRect`.
    /// Servers send them so or in surface coordinates; all of them fitting the
    /// destination's size reads as relative.
    var hasRelativeRegions: Bool {
        (regionRects + auxiliaryRegionRects).allSatisfy {
            $0.right <= destinationRect.width && $0.bottom <= destinationRect.height
        }
    }

    /// `region`, one of this update's, in surface coordinates. A relative region ends within
    /// the update, so moving it stays in 16-bit coordinates; an inverted one becomes empty.
    func surfaceRegion(_ region: RDPFrameRect, relative: Bool) -> RDPFrameRect {
        guard relative else {
            return region
        }
        return RDPFrameRect(
            left: destinationRect.left + Swift.min(region.left, region.right),
            top: destinationRect.top + Swift.min(region.top, region.bottom),
            right: destinationRect.left + region.right,
            bottom: destinationRect.top + region.bottom
        )
    }

    /// Whether a video update starts its stream afresh: an H.264 IDR or HEVC IRAP picture
    /// with its parameter sets, which decodes without any update before it.
    var isVideoResyncFrame: Bool {
        guard contentKind == .video else {
            return false
        }
        if avc444SubframeLayout == .chroma420Only {
            return false
        }

        let types = videoNalUnitTypes
        guard videoCodec.holdsRandomAccessPicture(types) else {
            return false
        }
        switch videoCodec {
        case .h264:
            return types.contains(7) && types.contains(8)
        case .hevc:
            return types.contains(32) && types.contains(33) && types.contains(34)
        }
    }

    /// Whether the update is one of ``surfaceID``'s pixels, not a copy of them to the cache.
    var changesSurface: Bool {
        surfaceCopy.map { $0.destination == .surface(surfaceID) } ?? true
    }

    /// Whether H.264 video has a sequence parameter set at its start, where a keyframe has its
    /// own: a quick look that rules out most other video.
    var startsWithParameterSet: Bool {
        contentKind == .video && videoCodec == .h264
            && RDPH264AnnexB.nalUnitTypes(from: encodedVideoData.prefix(256)).contains(7)
    }

    /// The surface areas a video update writes: its region rectangles that are none too small or
    /// inverted, or the whole destination when it lists none.
    var videoSurfaceRegions: [RDPFrameRect] {
        let regions = regionRects + auxiliaryRegionRects
        guard !regions.isEmpty else {
            return [destinationRect]
        }
        let relative = hasRelativeRegions
        return regions.filter { $0.width > 0 && $0.height > 0 }.map { surfaceRegion($0, relative: relative) }
    }
}
