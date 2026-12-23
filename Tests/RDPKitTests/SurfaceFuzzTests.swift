import Foundation
@testable import RDPKit
import Testing

// Random surfaces, mappings, drawing, copies and video through a session and the decode queue,
// against a model that does to its own pixels what the server's PDUs say. Each surface has an
// H.264 stream of its own, with one keyframe.

/// Each seed runs `SurfaceFuzz.frameCount` RDPGFX frames; a failure names its seed and what the
/// server sent. Set SURFACE_FUZZ_SEEDS to run more of them: 300 take some four minutes.
@Test(arguments: SurfaceFuzz.Desktop.allCases, SurfaceFuzz.Drawing.allCases)
private func randomSurfacesShowWhatTheServerDrew(desktop: SurfaceFuzz.Desktop, drawing: SurfaceFuzz.Drawing) throws {
    for seed in SurfaceFuzz.seeds {
        var fuzz = try SurfaceFuzz(seed: seed, desktop: desktop, drawing: drawing)
        if let difference = try autoreleasepool(invoking: { try fuzz.run() }) {
            Issue.record("seed \(seed): \(difference)")
        }
    }
}

private struct SurfaceFuzz {
    enum Desktop: CaseIterable {
        /// One surface can fill the desktop, so its video shows as decoded.
        case oneSurface
        /// Each surface has a place of its own, so what one leaves behind stays.
        case manySurfaces
    }

    enum Drawing: CaseIterable {
        /// Anything, a few PDUs a frame.
        case anything
        /// Mostly video and copies, with more of them in a frame.
        case videoCopies
        /// Mostly video as gnome-remote-desktop sends it: on a surface that shows nowhere, then
        /// copied piece by piece to the same place on one that has none of its own.
        case stagedVideo
    }

    static let seeds = 1 ... (ProcessInfo.processInfo.environment["SURFACE_FUZZ_SEEDS"].flatMap(UInt64.init) ?? 3)
    static let frameCount = 24
    /// The largest surface, and each one's place on the desktop.
    private static let maximumSize = 32
    private static let surfaceIDs: ClosedRange<UInt16> = 1 ... 6
    private static let videoSize = 16
    /// A hidden surface's stream is held for this many updates, so none has more.
    private static let streamLength = RDPGFXSurfaceCompositor.maximumHeldVideoCount
    /// Access units, and the luma each one's picture has: the encoder can keep a frame as the last.
    private static let encodedStreams = Result {
        try (0 ..< 4).map { index in
            var random = SplitMix64(state: UInt64(1_000 + index))
            let frames = (0 ..< streamLength).map { _ in (luma: UInt8.random(in: 1 ... 7, using: &random) * 30, chroma: UInt8(128)) }
            let units = try encodeH264AnnexB(frames: frames, width: videoSize, height: videoSize, usingSoftwareEncoder: true)
            let rect = Rect(x: 0, y: 0, width: videoSize, height: videoSize).wire
            let size = UInt16(videoSize)
            let surface = [createSurface(1, width: size, height: size), RDPKitTests.mapToWindow(surface: 1, window: 1, width: UInt32(size), height: UInt32(size))]
            let pictures = try show([surface] + units.map { [video(1, $0, rect)] }).pictures
            try #require(pictures.count == units.count)
            return zip(units, pictures).map { (unit: $0, luma: $1.pixel(8, 8)[0]) }
        }
    }
    /// The server fills this window in each of its frames, so that pictures between two show as such.
    private static let marker: (surface: UInt16, window: UInt64) = (9, 99)

    /// BGRA pixels.
    private struct Picture {
        var width: Int
        var height: Int
        var pixels: [UInt32]

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            pixels = Array(repeating: 0xFF00_0000, count: width * height)
        }

        /// Writes the channels in `mask` of a block at (`x`, `y`).
        mutating func write(_ block: Picture, x: Int, y: Int, mask: UInt32 = 0xFFFF_FFFF) {
            for row in 0 ..< block.height {
                for column in 0 ..< block.width {
                    let index = (y + row) * width + x + column
                    pixels[index] = pixels[index] & ~mask | block.pixels[row * block.width + column] & mask
                }
            }
        }

        func block(_ rect: Rect) -> Picture {
            var block = Picture(width: rect.width, height: rect.height)
            for row in 0 ..< rect.height {
                for column in 0 ..< rect.width {
                    block.pixels[row * rect.width + column] = pixels[(rect.y + row) * width + rect.x + column]
                }
            }
            return block
        }
    }

    private struct Rect {
        var x: Int
        var y: Int
        var width: Int
        var height: Int

        var wire: RDPGFXRect16 {
            RDPGFXRect16(left: UInt16(x), top: UInt16(y), right: UInt16(x + width), bottom: UInt16(y + height))
        }
    }

    private enum Mapping: Equatable {
        case nowhere
        case output
        case window(UInt64, width: Int, height: Int, pictureWidth: Int, pictureHeight: Int)
    }

    private struct Surface {
        var picture: Picture
        var hasAlpha: Bool
        var mapping = Mapping.nowhere
        var isDrawn = false
        /// The stream of its video, and how much of it came.
        var stream: Int?
        var updateCount = 0
        /// The alpha channel, if the server can write it.
        var alphaMask: UInt32 {
            hasAlpha ? 0xFF00_0000 : 0
        }
    }

    private var random: SplitMix64
    private let desktop: Desktop
    private let drawing: Drawing
    private let streams: [[(unit: Data, luma: UInt8)]]
    private var streamCount = 0
    private let desktopSize: (width: Int, height: Int)
    private var surfaces: [UInt16: Surface] = [:]
    private var cached: [UInt16: Picture] = [:]
    private var shownDesktop: [UInt32]
    private var sent: [String] = []
    /// The current frame's video updates for each surface, with those its copies bring.
    private var videoCounts: [UInt16: Int] = [:]

    init(seed: UInt64, desktop: Desktop, drawing: Drawing) throws {
        random = SplitMix64(state: seed)
        self.desktop = desktop
        self.drawing = drawing
        let size = Self.maximumSize
        desktopSize = desktop == .oneSurface ? (size, size) : (3 * size, 2 * size)
        shownDesktop = Array(repeating: 0xFF00_0000, count: desktopSize.width * desktopSize.height)
        streams = try Self.encodedStreams.get()
    }

    private mutating func number(_ count: Int) -> Int {
        Int.random(in: 0 ..< count, using: &random)
    }

    /// A part of a surface.
    private mutating func rect(in picture: Picture) -> Rect {
        guard number(4) > 0 else {
            return Rect(x: 0, y: 0, width: picture.width, height: picture.height)
        }
        let width = 1 + number(picture.width)
        let height = 1 + number(picture.height)
        return Rect(x: number(picture.width - width + 1), y: number(picture.height - height + 1), width: width, height: height)
    }

    private func origin(_ surfaceID: UInt16) -> (x: Int, y: Int) {
        let index = Int(surfaceID - Self.surfaceIDs.lowerBound)
        return desktop == .oneSurface ? (0, 0) : (index % 3 * Self.maximumSize, index / 3 * Self.maximumSize)
    }

    // MARK: Drawing

    /// Changes the model at random and returns the PDU that does the same; nil when the choice
    /// does not fit.
    private mutating func step() -> Data? {
        guard let surfaceID = surfaces.keys.sorted().randomElement(using: &random) else {
            return create()
        }
        let choice = switch drawing {
        case .anything: number(20)
        case .videoCopies: [0, 2, 3, 6, 8, 13, 13, 13, 13, 15, 16, 16, 17, 17, 17, 17, 17, 17][number(18)]
        case .stagedVideo: [0, 2, 3, 6, 8, 10, 12, 13, 13, 15, 16, 16, 20, 20, 20, 20, 20, 20][number(18)]
        }
        switch choice {
        case 0, 1: return create()
        case 2: return delete(surfaceID)
        case 3 ... 5: return mapToWindow(surfaceID)
        case 6, 7: return mapToOutput(surfaceID)
        case 8, 9: return drawBitmap(surfaceID)
        case 10, 11: return drawAlpha(surfaceID)
        case 12: return fill(surfaceID)
        case 13, 14: return copy(surfaceID)
        case 15: return store(surfaceID)
        case 16: return restore(to: surfaceID)
        case 20: return drawStagedVideo(surfaceID)
        default: return drawVideo(surfaceID)
        }
    }

    /// A mapping, which a server can also send between its frames.
    private mutating func mapping() -> Data? {
        surfaces.keys.sorted().randomElement(using: &random).flatMap { number(2) == 0 ? mapToWindow($0) : mapToOutput($0) }
    }

    private mutating func create() -> Data? {
        guard let surfaceID = Self.surfaceIDs.first(where: { surfaces[$0] == nil }) else {
            return nil
        }
        let sizes = [8, 16, Self.maximumSize, Self.maximumSize]
        return create(surfaceID, width: sizes[number(4)], height: sizes[number(4)], hasAlpha: number(4) > 0)
    }

    private mutating func create(_ surfaceID: UInt16, width: Int, height: Int, hasAlpha: Bool) -> Data {
        let picture = Picture(width: width, height: height)
        surfaces[surfaceID] = Surface(picture: picture, hasAlpha: hasAlpha)
        sent.append("create \(surfaceID) \(picture.width)x\(picture.height)\(hasAlpha ? " with alpha" : "")")
        return createSurface(
            surfaceID,
            width: UInt16(picture.width),
            height: UInt16(picture.height),
            format: hasAlpha ? RDPGFXPixelFormat.argb8888 : RDPGFXPixelFormat.xrgb8888
        )
    }

    private mutating func delete(_ surfaceID: UInt16) -> Data? {
        surfaces[surfaceID] = nil
        sent.append("delete \(surfaceID)")
        return deleteSurface(surfaceID)
    }

    private mutating func mapToWindow(_ surfaceID: UInt16) -> Data? {
        guard let picture = surfaces[surfaceID]?.picture else {
            return nil
        }
        let window = UInt64(1 + number(3))
        let isPart = number(3) == 0
        let width = isPart ? number(picture.width + 1) : picture.width
        let height = isPart ? number(picture.height + 1) : picture.height
        // The surface's own size, as Windows sends it, scales nothing.
        let targets: [(Int, Int)?] = [nil, nil, (picture.width, picture.height), (1 + number(40), 1 + number(40))]
        let target = targets[number(targets.count)]
        for (id, surface) in surfaces {
            if case .window(window, _, _, _, _) = surface.mapping {
                surfaces[id]?.mapping = .nowhere
            }
        }
        surfaces[surfaceID]?.mapping = width == 0 || height == 0
            ? .nowhere
            : .window(
                window,
                width: width,
                height: height,
                pictureWidth: target.map { Self.scaled(width, by: Double($0.0) / Double(picture.width)) } ?? width,
                pictureHeight: target.map { Self.scaled(height, by: Double($0.1) / Double(picture.height)) } ?? height
            )
        sent.append("map \(surfaceID) to window \(window) \(width)x\(height)" + (target.map { " as \($0.0)x\($0.1)" } ?? ""))
        return RDPKitTests.mapToWindow(
            surface: surfaceID,
            window: window,
            width: UInt32(width),
            height: UInt32(height),
            target: target.map { (UInt32($0.0), UInt32($0.1)) }
        )
    }

    private static func scaled(_ length: Int, by scale: Double) -> Int {
        max(1, Int((Double(length) * scale).rounded()))
    }

    private mutating func mapToOutput(_ surfaceID: UInt16) -> Data? {
        let size = surfaces[surfaceID].map { ($0.picture.width, $0.picture.height) } ?? (0, 0)
        guard Self.surfaceIDs.contains(surfaceID), desktop == .manySurfaces || surfaceID == 1 && size == desktopSize else {
            return nil
        }
        surfaces[surfaceID]?.mapping = .output
        let origin = origin(surfaceID)
        sent.append("map \(surfaceID) to the output")
        return RDPKitTests.mapToOutput(surfaceID, x: UInt32(origin.x), y: UInt32(origin.y))
    }

    private mutating func drawBitmap(_ surfaceID: UInt16) -> Data? {
        guard let surface = surfaces[surfaceID] else {
            return nil
        }
        let rect = rect(in: surface.picture)
        let first = UInt32.random(in: 0 ... .max, using: &random)
        var block = Picture(width: rect.width, height: rect.height)
        for index in block.pixels.indices {
            block.pixels[index] = first &+ UInt32(index) &* 0x0301_0001
        }
        surfaces[surfaceID]?.picture.write(block, x: rect.x, y: rect.y, mask: 0x00FF_FFFF)
        surfaces[surfaceID]?.isDrawn = true
        sent.append("bitmap \(surfaceID) \(rect)")
        return uncompressed(
            surfaceID,
            width: UInt16(rect.width),
            height: UInt16(rect.height),
            x: UInt16(rect.x),
            y: UInt16(rect.y),
            block.pixels.map { pixel in (0 ..< 4).map { UInt8(truncatingIfNeeded: pixel >> ($0 * 8)) } }
        )
    }

    private mutating func drawAlpha(_ surfaceID: UInt16) -> Data? {
        guard let surface = surfaces[surfaceID] else {
            return nil
        }
        let rect = rect(in: surface.picture)
        let first = number(256)
        let isOpaque = number(3) == 0
        let values = (0 ..< rect.width * rect.height).map { isOpaque ? 0xFF : UInt8(truncatingIfNeeded: first + $0) }
        var block = Picture(width: rect.width, height: rect.height)
        block.pixels = values.map { UInt32($0) << 24 }
        surfaces[surfaceID]?.picture.write(block, x: rect.x, y: rect.y, mask: surface.alphaMask)
        sent.append("\(isOpaque ? "opaque " : "")alpha \(surfaceID) \(rect)")
        return alpha(surfaceID, width: UInt16(rect.width), height: UInt16(rect.height), x: UInt16(rect.x), y: UInt16(rect.y), values)
    }

    private mutating func fill(_ surfaceID: UInt16) -> Data? {
        guard let surface = surfaces[surfaceID] else {
            return nil
        }
        let rect = rect(in: surface.picture)
        let color = (0 ..< 3).map { _ in UInt8(number(256)) } + [[0xFF, 0xFF, 0, 0x80][number(4)]]
        var block = Picture(width: rect.width, height: rect.height)
        let pixel = color.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        block.pixels = block.pixels.map { _ in pixel }
        surfaces[surfaceID]?.picture.write(block, x: rect.x, y: rect.y, mask: 0x00FF_FFFF | surface.alphaMask)
        surfaces[surfaceID]?.isDrawn = true
        sent.append("fill \(surfaceID) \(rect) \(color)")
        return RDPKitTests.fill(surfaceID, color, rect.wire)
    }

    // MARK: Copies

    /// Copies `block` to `point` on a surface, or to one or two places, and returns them.
    private mutating func paste(_ block: Picture, to surfaceID: UInt16, at point: (Int, Int)? = nil) -> [(UInt16, UInt16)]? {
        guard let surface = surfaces[surfaceID], block.width <= surface.picture.width, block.height <= surface.picture.height else {
            return nil
        }
        let points = point.map { [$0] } ?? (0 ... number(2)).map { _ in
            (number(surface.picture.width - block.width + 1), number(surface.picture.height - block.height + 1))
        }
        for point in points {
            surfaces[surfaceID]?.picture.write(block, x: point.0, y: point.1, mask: 0x00FF_FFFF | surface.alphaMask)
        }
        surfaces[surfaceID]?.isDrawn = true
        return points.map { (UInt16($0.0), UInt16($0.1)) }
    }

    private mutating func copy(_ surfaceID: UInt16) -> Data? {
        guard let source = surfaces[surfaceID],
              let destinationID = surfaces.keys.sorted().randomElement(using: &random)
        else {
            return nil
        }
        return copy(rect(in: source.picture), of: surfaceID, to: destinationID)
    }

    private mutating func copy(_ rect: Rect, of surfaceID: UInt16, to destinationID: UInt16, at point: (Int, Int)? = nil) -> Data? {
        guard let source = surfaces[surfaceID],
              let points = paste(source.picture.block(rect), to: destinationID, at: point)
        else {
            return nil
        }
        videoCounts[destinationID, default: 0] += videoCounts[surfaceID] ?? 0
        sent.append("copy \(surfaceID) \(rect) to \(destinationID) at \(points)")
        return copySurface(surfaceID, to: destinationID, rect.wire, at: points)
    }

    private mutating func store(_ surfaceID: UInt16) -> Data? {
        guard let source = surfaces[surfaceID] else {
            return nil
        }
        let rect = rect(in: source.picture)
        let slot = UInt16(1 + number(3))
        cached[slot] = source.picture.block(rect)
        sent.append("cache \(surfaceID) \(rect) in \(slot)")
        return cache(surfaceID, slot: slot, rect.wire)
    }

    private mutating func restore(to surfaceID: UInt16) -> Data? {
        let slot = UInt16(1 + number(3))
        guard let block = cached[slot], let points = paste(block, to: surfaceID) else {
            return nil
        }
        sent.append("restore \(slot) to \(surfaceID) at \(points)")
        return RDPKitTests.restore(slot: slot, to: surfaceID, at: points)
    }

    // MARK: Video

    /// Video on a surface of its own for `surfaceID`, and copies of pieces of it there, with
    /// anything between them.
    private mutating func drawStagedVideo(_ surfaceID: UInt16) -> Data? {
        let stagingID = surfaceID + 100
        guard Self.surfaceIDs.contains(surfaceID), let surface = surfaces[surfaceID], surface.stream == nil,
              surface.picture.width >= Self.videoSize, surface.picture.height >= Self.videoSize
        else {
            return nil
        }
        var messages: [Data?] = []
        if let staging = surfaces[stagingID],
           staging.updateCount == Self.streamLength || staging.picture.pixels.count != surface.picture.pixels.count
           || staging.picture.width != surface.picture.width
        {
            messages.append(delete(stagingID))
        }
        if surfaces[stagingID] == nil {
            messages.append(create(stagingID, width: surface.picture.width, height: surface.picture.height, hasAlpha: false))
        }
        let rect = Rect(
            x: number(surface.picture.width - Self.videoSize + 1),
            y: number(surface.picture.height - Self.videoSize + 1),
            width: Self.videoSize,
            height: Self.videoSize
        )
        messages.append(drawVideo(stagingID, at: rect))
        for _ in 0 ... number(4) {
            if number(4) == 0 {
                messages.append(number(2) == 0 ? copy(surfaceID) : step())
            }
            var piece = self.rect(in: Picture(width: rect.width, height: rect.height))
            piece.x += rect.x
            piece.y += rect.y
            if let staging = surfaces[stagingID]?.picture, staging.width >= piece.x + piece.width, staging.height >= piece.y + piece.height,
               let picture = surfaces[surfaceID]?.picture, picture.width >= piece.x + piece.width, picture.height >= piece.y + piece.height
            {
                messages.append(copy(piece, of: stagingID, to: surfaceID, at: (piece.x, piece.y)))
            }
        }
        return messages.compactMap(\.self).reduce(Data(), +)
    }

    private mutating func drawVideo(_ surfaceID: UInt16, at rect: Rect? = nil) -> Data? {
        let size = Self.videoSize
        guard let surface = surfaces[surfaceID],
              surface.picture.width >= size, surface.picture.height >= size,
              surface.updateCount < Self.streamLength
        else {
            return nil
        }
        let stream = surface.stream ?? streamCount % streams.count
        streamCount += surface.stream == nil ? 1 : 0
        let update = streams[stream][surface.updateCount]
        let rect = rect
            ?? Rect(x: number(surface.picture.width - size + 1), y: number(surface.picture.height - size + 1), width: size, height: size)
        var block = Picture(width: size, height: size)
        block.pixels = block.pixels.map { _ in UInt32(update.luma) * 0x0001_0101 }
        surfaces[surfaceID]?.picture.write(block, x: rect.x, y: rect.y, mask: 0x00FF_FFFF)
        surfaces[surfaceID]?.isDrawn = true
        surfaces[surfaceID]?.stream = stream
        surfaces[surfaceID]?.updateCount += 1
        videoCounts[surfaceID, default: 0] += 1
        sent.append("video \(surfaceID) \(rect) \(surface.updateCount): \(update.luma)")
        return video(surfaceID, update.unit, rect.wire)
    }

    // MARK: Pictures

    /// What a frame leaves showing: the desktop, once anything shows there, and each window.
    private struct Shown {
        var desktop: [UInt32]?
        var windows: [(id: UInt64, picture: Picture, videoCount: Int)]
        var sent: Int
    }

    private mutating func endFrame(desktopShows: inout Bool) -> Shown {
        defer {
            videoCounts = [:]
        }
        var windows: [(id: UInt64, picture: Picture, videoCount: Int)] = []
        for (surfaceID, surface) in surfaces where surface.isDrawn {
            switch surface.mapping {
            case .nowhere:
                break
            case .output:
                desktopShows = true
                let origin = origin(surfaceID)
                for (index, pixel) in surface.picture.pixels.enumerated() {
                    let (row, column) = index.quotientAndRemainder(dividingBy: surface.picture.width)
                    shownDesktop[(origin.y + row) * desktopSize.width + origin.x + column] = pixel | 0xFF00_0000
                }
            case let .window(id, width, height, pictureWidth, pictureHeight):
                var picture = Picture(width: pictureWidth, height: pictureHeight)
                for row in 0 ..< pictureHeight {
                    for column in 0 ..< pictureWidth {
                        picture.pixels[row * pictureWidth + column] = surface.picture.pixels[
                            row * height / pictureHeight * surface.picture.width + column * width / pictureWidth
                        ]
                    }
                }
                windows.append((id, picture, videoCounts[surfaceID] ?? 0))
            }
        }
        return Shown(desktop: desktopShows ? shownDesktop : nil, windows: windows, sent: sent.count)
    }

    /// Returns the first difference between the model and the pictures.
    mutating func run() throws -> String? {
        var frames: [[Data]] = []
        var expected: [Shown] = []
        var desktopShows = false
        var outsideFrames: Set<Int> = []
        for index in 0 ..< Self.frameCount {
            if index > 0, index < Self.frameCount - 1, !outsideFrames.contains(index - 1), number(5) == 0 {
                sent.append("\nbetween frames:")
                outsideFrames.insert(index)
                frames.append([mapping()].compactMap(\.self))
            } else {
                sent.append("\nframe \(index + 1):")
                frames.append((0 ... number(drawing == .anything ? 6 : 12)).compactMap { _ in step() } + [
                    RDPKitTests.fill(Self.marker.surface, [0, 0, 0, 0xFF], RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1)),
                ])
            }
            expected.append(endFrame(desktopShows: &desktopShows))
        }
        frames[0] = [
            resetGraphics(width: UInt32(desktopSize.width), height: UInt32(desktopSize.height)),
            createSurface(Self.marker.surface, width: 1, height: 1),
            RDPKitTests.mapToWindow(surface: Self.marker.surface, window: Self.marker.window, width: 1, height: 1),
        ] + frames[0]
        let session = try show(frames, outsideFrames: outsideFrames)
        guard session.failures.isEmpty, !session.asksForKeyframe else {
            return "\(session.failures), or a keyframe request, of" + sent.joined(separator: " ")
        }
        var rest = session.pictures[...]
        var desktopPicture: ShownPicture?
        var windowPictures: [UInt64: ShownPicture] = [:]
        for (index, expected) in expected.enumerated() {
            let frameID = outsideFrames.contains(index) ? nil : UInt32(index + 1)
            let pictures = rest.prefix { $0.frame.frameID == frameID }
            rest = rest.dropFirst(pictures.count)
            desktopPicture = pictures.last { $0.frame.windowMapping == nil } ?? desktopPicture
            var difference: String?
            if let desktop = expected.desktop {
                difference = differs(desktopPicture, from: desktop, width: desktopSize.width).map { "the desktop \($0)" }
            }
            for (id, picture, videoCount) in expected.windows {
                let shown = pictures.filter { $0.frame.windowMapping?.windowID == id }
                windowPictures[id] = shown.last ?? windowPictures[id]
                // Video may fail to decode, so what comes before it shows by itself.
                difference = difference ?? (shown.count > 1 + videoCount ? "window \(id) shows \(shown.count) pictures" : nil)
                    ?? differs(windowPictures[id], from: picture.pixels, width: picture.width).map { "window \(id) \($0)" }
            }
            if let difference {
                return "after frame \(index + 1) \(difference):" + sent.prefix(expected.sent).joined(separator: " ")
            }
        }
        return nil
    }

    private func differs(_ shown: ShownPicture?, from expected: [UInt32], width: Int) -> String? {
        guard let shown else {
            return "does not show"
        }
        guard shown.size == [width, expected.count / width] else {
            return "is \(shown.size)"
        }
        for (index, pixel) in expected.enumerated() {
            let bytes = (0 ..< 4).map { UInt8(truncatingIfNeeded: pixel >> ($0 * 8)) }
            // Video keeps colours only so closely.
            let isEqual = zip(shown.pixels[index], bytes).allSatisfy { abs(Int($0) - Int($1)) <= 6 }
            if !isEqual || shown.pixels[index][3] != bytes[3] {
                return "has \(shown.pixels[index]), not \(bytes), at \(index % width),\(index / width)"
            }
        }
        return nil
    }
}
