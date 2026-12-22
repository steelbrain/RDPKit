import Foundation
@testable import RDPKit
import Testing

// Random surfaces, mappings, drawing, copies and video through a session and the decode queue,
// against a model that does to its own pixels what the server's PDUs say.

/// Each seed runs `SurfaceFuzz.frameCount` RDPGFX frames; a failure names its seed and what the
/// server sent. Set SURFACE_FUZZ_SEEDS to run more of them, about two a second.
@Test(arguments: SurfaceFuzz.Desktop.allCases)
private func randomSurfacesShowWhatTheServerDrew(desktop: SurfaceFuzz.Desktop) throws {
    for seed in SurfaceFuzz.seeds {
        var fuzz = try SurfaceFuzz(seed: seed, desktop: desktop)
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

    static let seeds = 1 ... (ProcessInfo.processInfo.environment["SURFACE_FUZZ_SEEDS"].flatMap(UInt64.init) ?? 3)
    static let frameCount = 24
    /// The largest surface, and each one's place on the desktop.
    private static let maximumSize = 32
    private static let surfaceIDs: ClosedRange<UInt16> = 1 ... 6
    private static let videoSize = 16
    private static let lumas: [UInt8] = [30, 90, 150, 210]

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
        /// The alpha channel, if the server can write it.
        var alphaMask: UInt32 {
            hasAlpha ? 0xFF00_0000 : 0
        }
    }

    private var random: SplitMix64
    private let desktop: Desktop
    private let units: [Data]
    private let desktopSize: (width: Int, height: Int)
    private var surfaces: [UInt16: Surface] = [:]
    private var cached: [UInt16: Picture] = [:]
    /// What the desktop shows; nil where a surface deleted in the frame that drew it may have left
    /// something or not.
    private var shownDesktop: [UInt32?]
    private var sent: [String] = []
    /// The surfaces the current frame has video for, once for each update.
    private var videoSurfaceIDs: [UInt16] = []

    init(seed: UInt64, desktop: Desktop) throws {
        random = SplitMix64(state: seed)
        self.desktop = desktop
        let size = Self.maximumSize
        desktopSize = desktop == .oneSurface ? (size, size) : (3 * size, 2 * size)
        shownDesktop = Array(repeating: 0xFF00_0000, count: desktopSize.width * desktopSize.height)
        // Each one a keyframe, as any may come first.
        units = try Self.lumas.map { try greys($0, size: Self.videoSize)[0] }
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
        switch number(20) {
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
        default: return drawVideo(surfaceID)
        }
    }

    private mutating func create() -> Data? {
        guard let surfaceID = Self.surfaceIDs.first(where: { surfaces[$0] == nil }) else {
            return nil
        }
        let sizes = [8, 16, Self.maximumSize, Self.maximumSize]
        let picture = Picture(width: sizes[number(4)], height: sizes[number(4)])
        let hasAlpha = number(4) > 0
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
        if let surface = surfaces.removeValue(forKey: surfaceID), surface.mapping == .output {
            let origin = origin(surfaceID)
            for row in 0 ..< surface.picture.height {
                for column in 0 ..< surface.picture.width {
                    let index = (origin.y + row) * desktopSize.width + origin.x + column
                    if shownDesktop[index] != surface.picture.pixels[row * surface.picture.width + column] | 0xFF00_0000 {
                        shownDesktop[index] = nil
                    }
                }
            }
        }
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
        guard desktop == .manySurfaces || surfaceID == 1 && size == desktopSize else {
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

    /// Copies `block` to one or two places on a surface, and returns them.
    private mutating func paste(_ block: Picture, to surfaceID: UInt16) -> [(UInt16, UInt16)]? {
        guard let surface = surfaces[surfaceID], block.width <= surface.picture.width, block.height <= surface.picture.height else {
            return nil
        }
        let points = (0 ... number(2)).map { _ in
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
        let rect = rect(in: source.picture)
        guard let points = paste(source.picture.block(rect), to: destinationID) else {
            return nil
        }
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

    private mutating func drawVideo(_ surfaceID: UInt16) -> Data? {
        let size = Self.videoSize
        guard let picture = surfaces[surfaceID]?.picture, picture.width >= size, picture.height >= size else {
            return nil
        }
        let index = number(units.count)
        let rect = Rect(x: number(picture.width - size + 1), y: number(picture.height - size + 1), width: size, height: size)
        var block = Picture(width: size, height: size)
        block.pixels = block.pixels.map { _ in UInt32(Self.lumas[index]) * 0x0001_0101 }
        surfaces[surfaceID]?.picture.write(block, x: rect.x, y: rect.y, mask: 0x00FF_FFFF)
        surfaces[surfaceID]?.isDrawn = true
        videoSurfaceIDs.append(surfaceID)
        sent.append("video \(surfaceID) \(rect) \(Self.lumas[index])")
        return video(surfaceID, units[index], rect.wire)
    }

    // MARK: Pictures

    /// What a frame leaves showing: the desktop, once anything shows there, and each window.
    private struct Shown {
        var desktop: [UInt32?]?
        var windows: [(id: UInt64, picture: Picture, videoCount: Int)]
        var sent: Int
    }

    private mutating func endFrame(desktopShows: inout Bool) -> Shown {
        defer {
            videoSurfaceIDs = []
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
                windows.append((id, picture, videoSurfaceIDs.count { $0 == surfaceID }))
            }
        }
        return Shown(desktop: desktopShows ? shownDesktop : nil, windows: windows, sent: sent.count)
    }

    /// Returns the first difference between the model and the pictures.
    mutating func run() throws -> String? {
        var frames: [[Data]] = []
        var expected: [Shown] = []
        var desktopShows = false
        for frame in 1 ... Self.frameCount {
            sent.append("\nframe \(frame):")
            let reset = frame == 1 ? [resetGraphics(width: UInt32(desktopSize.width), height: UInt32(desktopSize.height))] : []
            frames.append(reset + (0 ... number(6)).compactMap { _ in step() })
            expected.append(endFrame(desktopShows: &desktopShows))
        }
        let session = try show(frames)
        guard session.failures.isEmpty else {
            return "\(session.failures) of" + sent.joined(separator: " ")
        }
        var desktopPicture: ShownPicture?
        var windowPictures: [UInt64: ShownPicture] = [:]
        for (index, expected) in expected.enumerated() {
            let pictures = session.pictures.filter { $0.frame.frameID == UInt32(index + 1) }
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

    private func differs(_ shown: ShownPicture?, from expected: [UInt32?], width: Int) -> String? {
        guard let shown else {
            return "does not show"
        }
        guard shown.size == [width, expected.count / width] else {
            return "is \(shown.size)"
        }
        for (index, pixel) in expected.enumerated() {
            guard let pixel else {
                continue
            }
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
