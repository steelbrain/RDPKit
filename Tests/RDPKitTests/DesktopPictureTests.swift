import Foundation
@testable import RDPKit
import Testing

// What the desktop's picture shows as surfaces with decoded video come, go and overlap, from
// the server's PDUs through a session and the decode queue.

private let red: [UInt8] = [0, 0, 0xFF, 0xFF]

/// A surface keeps its size when it gets part of a larger update, and so its scale and its
/// place when it is mapped later.
@Test func aSurfaceKeepsItsSizeUnderPartOfALargerUpdate() throws {
    let units = try greys(200)
    let session = try show([
        [
            resetGraphics(width: 128, height: 64),
            createSurface(1, width: 40, height: 40),
            fill(1, red),
            mapToWindow(surface: 1, window: 5, width: 40, height: 40),
        ],
        [
            createSurface(9, width: 64, height: 64),
            video(9, units[0]),
            copySurface(9, to: 1, RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16), at: [(20, 20)]),
        ],
        [mapToOutput(1, x: 64)],
    ])

    #expect(session.pictures.map(\.size) == [[40, 40], [40, 40], [128, 64]])
    for (picture, x) in zip(session.pictures.dropFirst(), [0, 64]) {
        #expect(picture.isGrey(200, x + 20, 20) && picture.isGrey(200, x + 35, 35))
        for (column, row) in [(0, 0), (19, 20), (36, 20), (39, 39)] {
            #expect(picture.pixel(x + column, row) == red)
        }
    }
}

/// A few bytes of video for a corner of a large surface, copied to small ones, do not make the
/// decoder hold pictures of the large one's size.
@Test func surfacesTakeNoMoreMemoryThanTheirSize() throws {
    let cell = RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 16)
    let windows: ClosedRange<UInt16> = 10 ... 12
    let unmapped: ClosedRange<UInt16> = 20 ... 22
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            video(1, try greys(100)[0]),
            createSurface(9, width: 2_048, height: 1_024),
        ]
            + windows.flatMap { [createSurface($0, width: 16, height: 16), mapToWindow(surface: $0, window: UInt64($0), width: 16, height: 16)] }
            // The decoder holds these for its own copy of the video.
            + unmapped.flatMap { [createSurface($0, width: 16, height: 16), copySurface(1, to: $0, cell, at: [(0, 0)])] },
        [video(9, try greys(200)[0], RDPGFXRect16(left: 0, top: 0, right: 2_048, bottom: 1_024), region: cell)]
            + (Array(windows) + Array(unmapped)).map { copySurface(9, to: $0, cell, at: [(0, 0)]) }
            + [fill(1, red, cell)],
    ])
    #expect(session.failures == [])

    let compositor = RDPDecodedVideoSurfaceCompositor()
    let decoded = try whiteYUVPixelBuffer(width: 64, height: 64)
    var updatedSurfaceIDs: Set<UInt16> = []
    for snapshot in session.snapshots {
        switch snapshot.contentKind {
        case .video, .bitmap:
            _ = try compositor.presentation(for: snapshot, decodedImageBuffer: decoded)
        case .surfaceCopy, .alpha:
            _ = try compositor.presentation(applying: snapshot)
        }
        updatedSurfaceIDs.insert(snapshot.surfaceID)
    }
    #expect(updatedSurfaceIDs == Set([1] + windows + unmapped))
    #expect(compositor.surfaceByteCount == (64 * 64 + 6 * 16 * 16) * 4)
}
