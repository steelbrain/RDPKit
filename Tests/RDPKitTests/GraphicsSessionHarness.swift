import CoreVideo
import Foundation
@testable import RDPKit
import Testing

// Runs RDPGFX PDUs through a session and its decode queue, and reads the pictures a client gets.

/// A picture the decoder presented, read pixel by pixel in BGRA.
struct ShownPicture: @unchecked Sendable {
    var presentation: RDPDecodedFramePresentation
    var frame: RDPGraphicsFrameSnapshot
    /// The part the frame shows, row by row.
    var pixels: [[UInt8]]
    var isMarkedPremultiplied: Bool

    var size: [Int] {
        [Int(frame.width), Int(frame.height)]
    }

    init(_ presentation: RDPDecodedFramePresentation, readsPixels: Bool = true) throws {
        self.presentation = presentation
        frame = presentation.frame
        pixels = readsPixels
            ? try Self.pixels(
                of: presentation.imageBuffer,
                width: Int(presentation.frame.width),
                height: Int(presentation.frame.height)
            )
            : []
        let mode = CVBufferCopyAttachment(presentation.imageBuffer, kCVImageBufferAlphaChannelModeKey, nil) as? String
        isMarkedPremultiplied = mode == kCVImageBufferAlphaChannelMode_PremultipliedAlpha as String
    }

    /// The bytes of a BGRA picture as they are, or a decoder's YUV one as Core Image shows it.
    private static func pixels(of imageBuffer: CVImageBuffer, width: Int, height: Int) throws -> [[UInt8]] {
        try #require(width <= CVPixelBufferGetWidth(imageBuffer) && height <= CVPixelBufferGetHeight(imageBuffer))
        guard CVPixelBufferGetPixelFormatType(imageBuffer) == kCVPixelFormatType_32BGRA else {
            let bytes = try coreImageBGRA(imageBuffer)
            let bytesPerRow = CVPixelBufferGetWidth(imageBuffer) * 4
            return pixels(width: width, height: height) { bytes[$1 * bytesPerRow + $0] }
        }
        CVPixelBufferLockBaseAddress(imageBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(imageBuffer))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(imageBuffer)
        return pixels(width: width, height: height) { base.load(fromByteOffset: $1 * bytesPerRow + $0, as: UInt8.self) }
    }

    private static func pixels(width: Int, height: Int, byteAt: (_ x: Int, _ row: Int) -> UInt8) -> [[UInt8]] {
        var pixels: [[UInt8]] = []
        for row in 0 ..< height {
            for column in 0 ..< width {
                pixels.append((0 ..< 4).map { byteAt(column * 4 + $0, row) })
            }
        }
        return pixels
    }

    /// Whether RDPKit made the picture, rather than the video decoder.
    var isComposed: Bool {
        CVPixelBufferGetPixelFormatType(presentation.imageBuffer) == kCVPixelFormatType_32BGRA
    }

    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
        pixels[y * Int(frame.width) + x]
    }

    /// Whether a pixel is video of a flat grey of this luma, as closely as H.264 keeps it.
    func isGrey(_ luma: Int, _ x: Int, _ y: Int) -> Bool {
        pixel(x, y).prefix(3).allSatisfy { abs(Int($0) - luma) <= 4 }
    }
}

struct ShownSession {
    var snapshots: [RDPGraphicsFrameSnapshot] = []
    var pictures: [ShownPicture] = []
    /// Why updates did not decode.
    var failures: [String] = []
    /// Whether the session asked for a keyframe, or found no layout to ask with.
    var asksForKeyframe = false
}

/// Runs a session whose server sends `frames`, RDPGFX frames 1 and on of these PDUs each, and
/// returns what its decode queue presents. The PDUs at the indices `outsideFrames` go without a
/// StartFrame and EndFrame; the last ones need theirs. Reading the pixels of pictures as large as a
/// desktop takes seconds.
func show(_ frames: [[Data]], outsideFrames: Set<Int> = [], readsPixels: Bool = true) throws -> ShownSession {
    let shown = Locked(ShownSession())
    let queue = RDPFrameDecodeQueue(
        shouldCancel: { false },
        onDecoded: { presentation, _, _, _ in
            do {
                let picture = try ShownPicture(presentation, readsPixels: readsPixels)
                shown.withLock { $0.pictures.append(picture) }
            } catch {
                Issue.record(error)
            }
        },
        onDecodeFailed: { _, reason in shown.withLock { $0.failures.append(reason) } }
    )
    defer { queue.cancel() }
    let packets = frames.enumerated().flatMap { index, messages in
        let id = UInt32(index + 1)
        let messages = messages.reduce(Data(), +)
        return graphicsPackets(outsideFrames.contains(index)
            ? messages
            : KRdpCapture.startFrame(id: id) + messages + KRdpCapture.endFrame(id: id))
    }
    let frameCount = frames.count - outsideFrames.count
    let displayControl = try displayControlPackets()
    let run = try KRdpCapture.run(prefix: 39, appending: [displayControl.channel, displayControl.caps] + packets, frameCaptureLimit: frameCount, onGraphicsFrame: { frame in
        shown.withLock { $0.snapshots.append(frame) }
        try queue.submitAndWait(frame, receivedAt: Date(), shouldContinue: { true }).requirePresented()
    })
    #expect(run.report.status == "success")
    #expect(run.report.rdpGraphicsFrameAcknowledgeCount == frameCount)
    var session = shown.value
    session.asksForKeyframe = run.report.rdpKeyframeRequestCount != nil
        || run.report.warnings.contains { $0.code == "keyframe-request-skipped" }
    return session
}

/// PDUs of any length on the graphics channel, in as many packets as they need.
func graphicsPackets(_ messages: Data) -> [Data] {
    // One uncompressed segment holds up to 65,535 bytes ([MS-RDPEGFX] 2.2.5.1), and a message of
    // the channel several ([MS-RDPEDYC] 2.2.3).
    var segments: [Data] = []
    var rest = messages[...]
    while !rest.isEmpty {
        segments.append(Data([0x04]) + rest.prefix(60_000))
        rest = rest.dropFirst(60_000)
    }
    var payload = Data()
    if segments.count == 1 {
        payload = Data([0xE0]) + segments[0]
    } else {
        payload.append(0xE1)
        payload.appendLittleEndianUInt16(UInt16(segments.count))
        payload.appendLittleEndianUInt32(UInt32(messages.count))
        for segment in segments {
            payload.appendLittleEndianUInt32(UInt32(segment.count))
            payload.append(segment)
        }
    }

    return RDPDynamicVirtualChannelDataPacketizer(channelID: KRdpCapture.graphicsChannelID, payload: payload)
        .encodedPDUs()
        .map { pdu in
            mcsSendDataIndication(
                channelID: KRdpCapture.drdynvcChannelID,
                userData: RDPStaticVirtualChannelPDU(payload: pdu).encodedUserData()
            )
        }
}

extension RDPGFXSurfaceCompositor {
    func apply(_ message: Data) throws {
        try process(graphicsHeader(message), clearCodec: RDPClearCodecDecoder())
    }

    /// Video as a session notes it when it arrives.
    func noteVideo(_ frame: RDPGraphicsFrameSnapshot) {
        var frame = frame
        #expect(receiveVideo(&frame))
    }
}

extension RDPGFXRect16 {
    static let square64 = RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64)
}

func whiteYUVPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
    var created: CVPixelBuffer?
    CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
        &created
    )
    let buffer = try #require(created)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for (plane, value) in [(0, Int32(255)), (1, 128)] {
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
        memset(base, value, CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane))
    }
    return buffer
}

// MARK: Server PDUs

func graphicsHeader(_ message: Data) -> RDPGFXHeader {
    do {
        return try RDPGFXHeader.parse(from: message)
    } catch {
        fatalError("not an RDPGFX PDU: \(error)")
    }
}

func resetGraphics(width: UInt32, height: UInt32) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt32(width)
    payload.appendLittleEndianUInt32(height)
    payload.append(Data(count: 324))
    return graphicsMessage(commandID: RDPGFXCommandID.resetGraphics, payload: payload)
}

func createSurface(_ id: UInt16, width: UInt16, height: UInt16, format: UInt8 = RDPGFXPixelFormat.argb8888) -> Data {
    var payload = Data()
    for value in [id, width, height] {
        payload.appendLittleEndianUInt16(value)
    }
    payload.appendUInt8(format)
    return graphicsMessage(commandID: RDPGFXCommandID.createSurface, payload: payload)
}

func deleteSurface(_ id: UInt16) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    return graphicsMessage(commandID: RDPGFXCommandID.deleteSurface, payload: payload)
}

func mapToOutput(_ id: UInt16, x: UInt32 = 0, y: UInt32 = 0) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    payload.appendLittleEndianUInt16(0)
    payload.appendLittleEndianUInt32(x)
    payload.appendLittleEndianUInt32(y)
    return graphicsMessage(commandID: RDPGFXCommandID.mapSurfaceToOutput, payload: payload)
}

func mapToScaledOutput(_ id: UInt16, x: UInt32 = 0, y: UInt32 = 0, target: (UInt32, UInt32)) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    payload.appendLittleEndianUInt16(0)
    for value in [x, y, target.0, target.1] {
        payload.appendLittleEndianUInt32(value)
    }
    return graphicsMessage(commandID: RDPGFXCommandID.mapSurfaceToScaledOutput, payload: payload)
}

/// MapSurfaceToWindow, or MapSurfaceToScaledWindow with a target.
func mapToWindow(
    surface: UInt16,
    window: UInt64,
    width: UInt32,
    height: UInt32,
    target: (UInt32, UInt32)? = nil
) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(surface)
    payload.appendLittleEndianUInt64(window)
    payload.appendLittleEndianUInt32(width)
    payload.appendLittleEndianUInt32(height)
    if let target {
        payload.appendLittleEndianUInt32(target.0)
        payload.appendLittleEndianUInt32(target.1)
    }
    let commandID = target == nil ? RDPGFXCommandID.mapSurfaceToWindow : RDPGFXCommandID.mapSurfaceToScaledWindow
    return graphicsMessage(commandID: commandID, payload: payload)
}

/// Fills `rect`, or the whole of a surface no larger than 64x64.
func fill(_ id: UInt16, _ color: [UInt8], _ rect: RDPGFXRect16? = nil) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    payload.append(contentsOf: color)
    payload.appendLittleEndianUInt16(1)
    payload.append(rectangleData(rect ?? RDPGFXRect16(left: 0, top: 0, right: 64, bottom: 64)))
    return graphicsMessage(commandID: RDPGFXCommandID.solidFill, payload: payload)
}

func wireToSurface(_ id: UInt16, codec: UInt16, rect: RDPGFXRect16, _ stream: Data) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(id)
    payload.appendLittleEndianUInt16(codec)
    payload.appendUInt8(RDPGFXPixelFormat.argb8888)
    payload.append(rectangleData(rect))
    payload.appendLittleEndianUInt32(UInt32(stream.count))
    payload.append(stream)
    return graphicsMessage(commandID: RDPGFXCommandID.wireToSurface1, payload: payload)
}

func uncompressed(_ id: UInt16, width: UInt16, height: UInt16, x: UInt16 = 0, y: UInt16 = 0, _ pixels: [[UInt8]]) -> Data {
    let rect = RDPGFXRect16(left: x, top: y, right: x + width, bottom: y + height)
    return wireToSurface(id, codec: RDPGFXCodecID.uncompressed, rect: rect, Data(pixels.flatMap(\.self)))
}

/// An uncompressed Alpha codec stream ([MS-RDPEGFX] 2.2.4.3).
func alpha(_ id: UInt16, width: UInt16, height: UInt16, x: UInt16 = 0, y: UInt16 = 0, _ values: [UInt8]) -> Data {
    var stream = Data()
    stream.appendLittleEndianUInt16(0x414C)
    stream.appendLittleEndianUInt16(0)
    stream.append(contentsOf: values)
    let rect = RDPGFXRect16(left: x, top: y, right: x + width, bottom: y + height)
    return wireToSurface(id, codec: RDPGFXCodecID.alpha, rect: rect, stream)
}

/// Access units of one H.264 stream of flat 64x64 greys, only the first of which is a keyframe.
func greys(_ lumas: UInt8..., size: Int = 64) throws -> [Data] {
    try encodeH264AnnexB(frames: lumas.map { (luma: $0, chroma: 128) }, width: size, height: size, usingSoftwareEncoder: true)
}

/// An AVC420 update of `rect`, of which it changes `region`, relative to it: by default all.
func video(_ id: UInt16, _ accessUnit: Data, _ rect: RDPGFXRect16 = .square64, region: RDPGFXRect16? = nil) -> Data {
    let region = region ?? RDPGFXRect16(left: 0, top: 0, right: rect.width, bottom: rect.height)
    return wireToSurface(id, codec: RDPGFXCodecID.avc420, rect: rect, avc420Stream(accessUnit, region: region))
}

/// An access unit for one region ([MS-RDPEGFX] 2.2.4.4).
func avc420Stream(_ accessUnit: Data, region: RDPGFXRect16 = .square64) -> Data {
    var stream = Data()
    stream.appendLittleEndianUInt32(1)
    stream.append(rectangleData(region))
    stream.append(contentsOf: [22, 100])
    stream.append(accessUnit)
    return stream
}

func copySurface(_ source: UInt16, to destination: UInt16, _ rect: RDPGFXRect16, at points: [(UInt16, UInt16)]) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(source)
    payload.appendLittleEndianUInt16(destination)
    payload.append(rectangleData(rect))
    payload.append(pointsData(points))
    return graphicsMessage(commandID: RDPGFXCommandID.surfaceToSurface, payload: payload)
}

func cache(_ surface: UInt16, slot: UInt16, _ rect: RDPGFXRect16) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(surface)
    payload.appendLittleEndianUInt64(UInt64(slot))
    payload.appendLittleEndianUInt16(slot)
    payload.append(rectangleData(rect))
    return graphicsMessage(commandID: RDPGFXCommandID.surfaceToCache, payload: payload)
}

func restore(slot: UInt16, to surface: UInt16, at points: [(UInt16, UInt16)]) -> Data {
    var payload = Data()
    payload.appendLittleEndianUInt16(slot)
    payload.appendLittleEndianUInt16(surface)
    payload.append(pointsData(points))
    return graphicsMessage(commandID: RDPGFXCommandID.cacheToSurface, payload: payload)
}

func pointsData(_ points: [(UInt16, UInt16)]) -> Data {
    var data = Data()
    data.appendLittleEndianUInt16(UInt16(points.count))
    for point in points {
        data.appendLittleEndianUInt16(point.0)
        data.appendLittleEndianUInt16(point.1)
    }
    return data
}
