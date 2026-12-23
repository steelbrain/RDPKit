import CoreGraphics
import Foundation
@testable import RDPKit
import Testing

// What the desktop's picture shows as surfaces with decoded video come, go and overlap, from
// the server's PDUs through a session and the decode queue.

private let red: [UInt8] = [0, 0, 0xFF, 0xFF]

/// Video that filled the desktop, as the decoder presented it, stays under what other surfaces
/// draw after it, whatever became of its own surface.
@Test(arguments: ["a bitmap", "a bitmap as large", "video", "a bitmap after deletion", "video after deletion"])
func theDesktopKeepsVideoAroundAnotherSurface(drawing: String) throws {
    let small = RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 32)
    let isLarge = drawing.hasSuffix("as large")
    let session = try show([
        [resetGraphics(width: 64, height: 64), createSurface(1, width: 64, height: 64), mapToOutput(1), video(1, try greys(100)[0])],
        (drawing.hasSuffix("deletion") ? [deleteSurface(1)] : []) + [
            createSurface(2, width: isLarge ? 64 : 32, height: isLarge ? 64 : 32),
            mapToOutput(2, x: 16, y: 16),
            drawing.hasPrefix("video") ? video(2, try greys(200, size: 32)[0], small) : fill(2, [200, 200, 200, 0xFF]),
        ],
    ])

    #expect(session.failures == [])
    #expect(session.pictures.count == 2)
    let desktop = try #require(session.pictures.last)
    #expect(desktop.isGrey(200, 16, 16) && desktop.isGrey(200, 47, 47))
    #expect(desktop.isGrey(100, 0, 0) && desktop.isGrey(100, 15, 30) && desktop.isGrey(isLarge ? 200 : 100, 63, 63))
}

/// gnome-remote-desktop encodes video on a surface that shows nowhere and copies what changed
/// to the desktop's. A copy that takes less than the video changed shows no more of it, then
/// and after later video that leaves the rest alone, and neither does one that takes all the
/// video changed onto a surface showing something else.
@Test(arguments: [false, true], [RDPGFXRect16.square64, RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 32)])
func aPartOfStagedVideoShowsOnlyWhereItIsCopied(inWindow: Bool, changed: RDPGFXRect16) throws {
    let corner = RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 32)
    let staged = try greys(200, 150)
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            inWindow ? mapToWindow(surface: 1, window: 5, width: 64, height: 64) : mapToOutput(1),
            video(1, try greys(100)[0]),
            createSurface(9, width: 64, height: 64),
        ],
        [video(9, staged[0], region: changed), copySurface(9, to: 1, corner, at: [(0, 0)])],
        [video(9, staged[1], region: corner), copySurface(9, to: 1, corner, at: [(0, 0)])],
    ])

    #expect(session.failures == [])
    #expect(session.pictures.count == 3)
    for (picture, luma) in zip(session.pictures.dropFirst(), [200, 150]) {
        #expect(picture.isGrey(luma, 0, 0) && picture.isGrey(luma, 31, 31))
        #expect(picture.isGrey(100, 32, 0) && picture.isGrey(100, 0, 32) && picture.isGrey(100, 63, 63))
    }
}

/// Copies that take all the video changed keep the decoder's picture on the screen as it is,
/// with nothing converted or copied.
@Test func stagedVideoCopiedWholeShowsAsDecoded() throws {
    let units = try greys(100, 150, 200)
    let left = RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 64)
    let right = RDPGFXRect16(left: 32, top: 0, right: 64, bottom: 64)
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            createSurface(9, width: 64, height: 64),
            video(9, units[0]),
            copySurface(9, to: 1, .square64, at: [(0, 0)]),
        ],
        [video(9, units[1], region: left), copySurface(9, to: 1, left, at: [(0, 0)])],
        // In two copies, neither of which is the region.
        [video(9, units[2]), copySurface(9, to: 1, left, at: [(0, 0)]), copySurface(9, to: 1, right, at: [(32, 0)])],
        // From a new surface under its ID, in the frame that had video on the old one too.
        [
            video(9, try greys(100)[0]),
            deleteSurface(9),
            createSurface(9, width: 64, height: 64),
            video(9, try greys(50)[0]),
            copySurface(9, to: 1, .square64, at: [(0, 0)]),
        ],
    ])

    #expect(session.failures == [] && !session.asksForKeyframe)
    #expect(session.pictures.map(\.frame.contentKind) == [.video, .video, .video, .video])
    #expect(session.pictures.last?.isGrey(50, 0, 0) == true)
}

/// Once a staging surface's video shows as decoded, a copy of part of what its next update changed
/// changes no more than that, also by way of another surface; nor does a copy of all that the first
/// update of a new surface under its ID changed, whose picture lacks the rest.
@Test(arguments: ["a part", "a part by way of another", "a new surface's"])
func stagedVideoLeavesWhatEarlierVideoShows(copied: String) throws {
    let units = try greys(100, 200)
    let corner = RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 32)
    func copy(_ rect: RDPGFXRect16) -> [Data] {
        copied == "a part by way of another"
            ? [copySurface(9, to: 8, rect, at: [(0, 0)]), copySurface(8, to: 1, rect, at: [(0, 0)])]
            : [copySurface(9, to: 1, rect, at: [(0, 0)])]
    }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            createSurface(8, width: 64, height: 64),
            createSurface(9, width: 64, height: 64),
            video(9, units[0]),
        ] + copy(.square64),
        (copied == "a new surface's"
            ? [deleteSurface(9), createSurface(9, width: 64, height: 64), video(9, try greys(200)[0], region: corner)]
            : [video(9, units[1])]) + copy(corner),
    ])

    #expect(session.failures == [])
    let desktop = try #require(session.pictures.last)
    #expect(desktop.isGrey(200, 0, 0) && desktop.isGrey(200, 31, 31))
    #expect(desktop.isGrey(100, 32, 0) && desktop.isGrey(100, 0, 32) && desktop.isGrey(100, 63, 63))
}

/// A frame's video covers what was drawn between the copies that bring it.
@Test func stagedVideoCopiedLaterCoversWhatWasDrawnSince() throws {
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            createSurface(8, width: 64, height: 64),
            video(8, try greys(50)[0]),
            createSurface(9, width: 64, height: 64),
        ],
        [
            video(9, try greys(200)[0]),
            copySurface(9, to: 1, RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 64), at: [(0, 0)]),
            copySurface(8, to: 1, RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8), at: [(48, 48)]),
            copySurface(9, to: 1, RDPGFXRect16(left: 32, top: 0, right: 64, bottom: 64), at: [(32, 0)]),
        ],
    ])

    #expect(session.failures == [])
    let desktop = try #require(session.pictures.last)
    #expect([0, 31, 32, 48, 55, 63].allSatisfy { desktop.isGrey(200, $0, $0) })
}

/// What reads a surface between two copies that bring a frame's video to it gets what the first
/// brought, not the second, whose pixels come later.
@Test(arguments: ["a window", "the cache", "itself"])
func aSurfaceReadBetweenStagedCopiesHasTheFirstsPixels(reader: String) throws {
    let units = try greys(100, 200)
    let left = RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 64)
    let rest = RDPGFXRect16(left: 8, top: 0, right: 64, bottom: 64)
    let part = RDPGFXRect16(left: 16, top: 0, right: 32, bottom: 64)
    let read = switch reader {
    case "a window": [copySurface(1, to: 3, part, at: [(16, 0)])]
    case "the cache": [cache(1, slot: 5, part), restore(slot: 5, to: 3, at: [(16, 0)])]
    default: [copySurface(1, to: 1, part, at: [(0, 0)])]
    }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            createSurface(3, width: 64, height: 64),
            mapToWindow(surface: 3, window: 5, width: 64, height: 64),
            fill(3, [10, 10, 10, 0xFF]),
            createSurface(9, width: 64, height: 64),
            video(9, units[0]),
            copySurface(9, to: 1, .square64, at: [(0, 0)]),
        ],
        [video(9, units[1]), copySurface(9, to: 1, left, at: [(0, 0)])] + read + [copySurface(9, to: 1, rest, at: [(8, 0)])],
    ])

    #expect(session.failures == [])
    let desktop = try #require(session.pictures.last { $0.frame.windowMapping == nil })
    #expect(desktop.isGrey(200, 24, 32) && desktop.isGrey(200, 48, 32))
    #expect(desktop.isGrey(reader == "itself" ? 100 : 200, 4, 32))
    if reader != "itself" {
        let window = try #require(session.pictures.last { $0.frame.windowMapping != nil })
        #expect(window.isGrey(100, 24, 32) && window.isGrey(10, 48, 32))
    }
}

/// gnome-remote-desktop's frames, each of the rectangles that changed in a copy of its own, for
/// longer than a surface's video is held: the decoder gets them all as the desktop's video, and
/// nothing asks for a keyframe.
@Test func stagedVideoGoesOnWithoutAKeyframe() throws {
    let count = RDPGFXSurfaceCompositor.maximumHeldVideoCount * 2 + 8
    let lumas = (0 ..< count).map { UInt8(40 + $0 % 5 * 40) }
    let units = try encodeH264AnnexB(frames: lumas.map { (luma: $0, chroma: 128) }, width: 64, height: 64, usingSoftwareEncoder: true)
    // Every frame changes the first of these, and others too.
    let corners = [
        RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 32),
        RDPGFXRect16(left: 32, top: 0, right: 64, bottom: 32),
        RDPGFXRect16(left: 0, top: 32, right: 32, bottom: 64),
        RDPGFXRect16(left: 32, top: 32, right: 64, bottom: 64),
    ]
    var wanted = Array(repeating: UInt8(0), count: corners.count)
    var pictures: [[UInt8]] = []
    var frames: [[Data]] = []
    for (index, unit) in units.enumerated() {
        var messages: [Data] = []
        if index == 0 {
            messages = [resetGraphics(width: 64, height: 64), createSurface(1, width: 64, height: 64), mapToOutput(1)]
            messages.append(createSurface(9, width: 64, height: 64))
        }
        messages.append(video(9, unit))
        for (number, corner) in corners.enumerated() where index % (number + 1) == 0 {
            wanted[number] = lumas[index]
            messages.append(copySurface(9, to: 1, corner, at: [(corner.left, corner.top)]))
        }
        pictures.append(wanted)
        frames.append(messages)
    }
    let session = try show(frames)

    #expect(session.failures == [] && !session.asksForKeyframe)
    #expect(session.snapshots.count == count)
    #expect(session.snapshots.allSatisfy { $0.contentKind == .video && $0.surfaceID == 1 })
    #expect(session.pictures.count == count)
    for (index, (picture, wanted)) in zip(session.pictures, pictures).enumerated() {
        let isRight = zip(corners, wanted).allSatisfy { picture.isGrey(Int($1), Int($0.left) + 16, Int($0.top) + 16) }
        #expect(isRight, "frame \(index)")
    }
}

/// Staged video goes to a second surface too once that has a keyframe to go on from. When the last
/// one is older than the video held, the copy asks for another, and shows what the next brings.
@Test func stagedVideoCopiedToAnotherSurfaceAfterTooMuchOfItAsksForAKeyframe() throws {
    let count = RDPGFXSurfaceCompositor.maximumHeldVideoCount + 4
    let units = try encodeH264AnnexB(
        frames: (0 ..< count).map { (luma: UInt8(60 + $0 * 5), chroma: 128) },
        width: 64,
        height: 64,
        usingSoftwareEncoder: true
    )
    let toDesktop = copySurface(9, to: 1, .square64, at: [(0, 0)])
    let toWindow = copySurface(9, to: 3, .square64, at: [(0, 0)])
    var frames = [[
        resetGraphics(width: 64, height: 64),
        createSurface(1, width: 64, height: 64),
        mapToOutput(1),
        createSurface(3, width: 64, height: 64),
        mapToWindow(surface: 3, window: 5, width: 64, height: 64),
        createSurface(9, width: 64, height: 64),
    ]]
    frames += units.map { [video(9, $0), toDesktop] }
    #expect(try !show(frames).asksForKeyframe)

    frames[count].append(toWindow)
    let late = try show(frames)
    #expect(late.failures == [] && late.asksForKeyframe)
    #expect(late.pictures.last { $0.frame.windowMapping == nil }?.isGrey(60 + (count - 1) * 5, 32, 32) == true)

    frames.append([video(9, try greys(200)[0]), toDesktop, toWindow])
    let answered = try show(frames)
    #expect(answered.failures == [])
    #expect(answered.pictures.last { $0.frame.windowMapping == nil }?.isGrey(200, 32, 32) == true)
    #expect(answered.pictures.last { $0.frame.windowMapping != nil }?.isGrey(200, 32, 32) == true)
}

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

/// The desktop shows no alpha, whatever the server writes to it.
@Test(arguments: ["alpha", "fill", "copy", "video"])
func theDesktopsPictureIsOpaque(source: String) throws {
    let alphaUpdate = alpha(1, width: 2, height: 1, [0, 0x40])
    let drawing: [Data] = switch source {
    case "alpha": [fill(1, red), alphaUpdate]
    case "fill": [fill(1, [0, 0, 0xFF, 0x40])]
    case "copy": [
            createSurface(2, width: 64, height: 64),
            fill(2, red),
            alpha(2, width: 64, height: 1, Array(repeating: 0x40, count: 64)),
            copySurface(2, to: 1, .square64, at: [(0, 0)]),
        ]
    default: [video(1, try greys(100)[0]), alphaUpdate, fill(1, red, RDPGFXRect16(left: 0, top: 0, right: 1, bottom: 1))]
    }
    let session = try show([
        [resetGraphics(width: 64, height: 64), createSurface(1, width: 64, height: 64), mapToOutput(1)] + drawing,
    ])

    let desktop = try #require(session.pictures.last)
    #expect(desktop.pixel(0, 0) == red)
    #expect(desktop.pixels.allSatisfy { $0[3] == 0xFF })
    // A frame's own image shows its bitmap the same.
    let image = try RDPVideoToolboxFrameDecoder().decode(try #require(session.snapshots.last))
    var pixel: [UInt8] = [0, 0, 0, 0]
    let context = try #require(CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ))
    context.draw(image, in: CGRect(x: 0, y: 1 - image.height, width: image.width, height: image.height))
    #expect(pixel[3] == 0xFF)
}

/// Video that comes a frame or more before its surface is mapped shows once it is, only the last of
/// it, and the video after it has a keyframe to go on from.
@Test(arguments: [false, true])
func videoSentBeforeItsSurfaceIsMappedShows(inWindow: Bool) throws {
    let units = try greys(20, 60, 100, 140)
    let map = inWindow ? mapToWindow(surface: 1, window: 5, width: 64, height: 64) : mapToOutput(1)
    let corner = RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)
    let session = try show([
        [resetGraphics(width: 64, height: 64), createSurface(1, width: 64, height: 64), video(1, units[0])],
        [video(1, units[1]), fill(1, red, corner)],
        [map],
        [video(1, units[2], region: RDPGFXRect16(left: 0, top: 32, right: 64, bottom: 64))],
        [video(1, units[3])],
    ])

    #expect(session.failures == [])
    #expect(session.pictures.map(\.frame.frameID) == (inWindow ? [3, 4, 5] : [3, 3, 4, 5]))
    #expect(session.pictures.last.map { $0.isGrey(140, 0, 0) && $0.isGrey(140, 63, 63) } == true)
    let mapped = try #require(session.pictures.last { $0.frame.frameID == 3 })
    #expect(mapped.pixel(7, 7) == red)
    #expect(mapped.isGrey(60, 8, 8) && mapped.isGrey(60, 63, 63))
    let next = try #require(session.pictures.last { $0.frame.frameID == 4 })
    #expect(next.pixel(7, 7) == red)
    #expect(next.isGrey(60, 8, 8) && next.isGrey(100, 63, 63))
}

/// The frame that maps a surface shows its own video, and none of what came before that.
@Test(arguments: [false, true])
func videoSentBeforeItsSurfaceIsMappedShowsOnceWithMore(inWindow: Bool) throws {
    let units = try greys(20, 60)
    let session = try show([
        [resetGraphics(width: 64, height: 64), createSurface(1, width: 64, height: 64), video(1, units[0])],
        [inWindow ? mapToWindow(surface: 1, window: 5, width: 64, height: 64) : mapToOutput(1), video(1, units[1])],
    ])

    #expect(session.failures == [])
    #expect(session.pictures.map { $0.isGrey(60, 0, 0) } == [true])
}

/// Video on a surface that shows nowhere stays there: a later frame's copies bring it, as do
/// copies of more than their own frame's video changed, to several places, further left than the
/// video was, through the cache, within the surface, and over another one that shows nowhere. The
/// decoder can have a stream of the desktop's own or not.
@Test(arguments: [
    "later", "later, then deleted",
    "with newer video", "with newer video, then deleted", "with newer video in part", "with a newer keyframe in part",
    "twice", "in two copies", "left", "from the cache", "within the surface",
    "over another", "over another and the cache", "over another, later", "onto a new desktop",
], [false, true])
func videoOfAHiddenSurfaceShowsWhereItIsCopied(how: String, ontoVideo: Bool) throws {
    let units = try greys(150, 200)
    let corner = RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 32)
    let strip = RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 16)
    let copies: [[Data]] = switch how {
    case "later": [[video(9, units[0])], [copySurface(9, to: 1, corner, at: [(16, 16)])]]
    case "later, then deleted": [[video(9, units[0])], [copySurface(9, to: 1, corner, at: [(16, 16)]), deleteSurface(9)]]
    case "with newer video in part", "with a newer keyframe in part": [
            [video(9, units[0])],
            [
                video(
                    9,
                    how == "with newer video in part" ? units[1] : try greys(200)[0],
                    region: RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)
                ),
                copySurface(9, to: 1, corner, at: [(16, 16)]),
            ],
        ]
    case "with newer video": [[video(9, units[0])], [video(9, units[1]), copySurface(9, to: 1, corner, at: [(16, 16)])]]
    case "with newer video, then deleted": [[
            video(9, units[0]),
            copySurface(9, to: 9, corner, at: [(32, 32)]),
            video(9, units[1]),
            copySurface(9, to: 1, corner, at: [(16, 16)]),
            deleteSurface(9),
        ]]
    case "twice": [[video(9, units[0]), copySurface(9, to: 1, strip, at: [(16, 16), (16, 32)])]]
    case "in two copies": [[
            video(9, units[0]),
            copySurface(9, to: 1, strip, at: [(16, 16)]),
            copySurface(9, to: 1, strip, at: [(16, 32)]),
        ]]
    case "left": [[video(9, units[0]), copySurface(9, to: 1, RDPGFXRect16(left: 32, top: 32, right: 64, bottom: 64), at: [(16, 16)])]]
    case "from the cache": [[video(9, units[0]), cache(9, slot: 1, corner), restore(slot: 1, to: 1, at: [(16, 16)])]]
    case "onto a new desktop": [[
            video(9, units[0]),
            copySurface(9, to: 1, corner, at: [(16, 16)]),
            deleteSurface(1),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            fill(1, [100, 100, 100, 0xFF]),
            copySurface(9, to: 1, corner, at: [(16, 16)]),
        ]]
    case "over another": [[
            video(9, units[0]),
            copySurface(9, to: 8, .square64, at: [(0, 0)]),
            copySurface(8, to: 1, corner, at: [(16, 16)]),
        ]]
    case "over another and the cache": [[
            video(9, units[0]),
            copySurface(9, to: 8, .square64, at: [(0, 0)]),
            cache(8, slot: 1, corner),
            restore(slot: 1, to: 1, at: [(16, 16)]),
        ]]
    case "over another, later": [
            [video(9, units[0]), copySurface(9, to: 8, .square64, at: [(0, 0)])],
            [copySurface(8, to: 1, corner, at: [(16, 16)])],
        ]
    default: [
            [video(9, units[0], region: corner), copySurface(9, to: 9, corner, at: [(32, 32)])],
            [copySurface(9, to: 1, RDPGFXRect16(left: 32, top: 32, right: 64, bottom: 64), at: [(16, 16)])],
        ]
    }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            ontoVideo ? video(1, try greys(100)[0]) : fill(1, [100, 100, 100, 0xFF]),
            createSurface(8, width: 64, height: 64),
            createSurface(9, width: 64, height: 64),
        ],
    ] + copies)

    #expect(session.failures == [])
    let desktop = try #require(session.pictures.last)
    let isNewer = how.hasPrefix("with ")
    let rest = isNewer && !how.hasSuffix("in part") ? 200 : 150
    #expect(desktop.isGrey(isNewer ? 200 : 150, 16, 16))
    #expect(desktop.isGrey(rest, 24, 24) && desktop.isGrey(rest, 47, 47))
    #expect(desktop.isGrey(100, 15, 15) && desktop.isGrey(100, 48, 48))
}

/// A surface its frame deletes shows nothing, though a copy out of it does, without which the
/// decoder gets nothing of it.
@Test(arguments: [false, true])
func aSurfaceDeletedInTheFrameThatDrewItDoesNotShow(inWindow: Bool) throws {
    let corner = RDPGFXRect16(left: 0, top: 0, right: 32, bottom: 32)
    let session = try show([
        [resetGraphics(width: 64, height: 64), createSurface(1, width: 64, height: 64), mapToOutput(1), video(1, try greys(100)[0])],
        [
            createSurface(2, width: 64, height: 64),
            inWindow ? mapToWindow(surface: 2, window: 5, width: 64, height: 64) : mapToOutput(2),
            video(2, try greys(200)[0]),
            copySurface(2, to: 1, corner, at: [(0, 0)]),
            deleteSurface(2),
        ],
        [createSurface(2, width: 64, height: 64), mapToOutput(2), video(2, try greys(200)[0]), deleteSurface(2)],
    ])

    #expect(session.failures == [])
    #expect(session.snapshots.map(\.frameID) == [1, 2, 2])
    #expect(session.pictures.map(\.frame.surfaceID) == [1, 1])
    let desktop = try #require(session.pictures.last)
    #expect(desktop.isGrey(200, 0, 0) && desktop.isGrey(200, 31, 31))
    #expect(desktop.isGrey(100, 32, 0) && desktop.isGrey(100, 0, 32) && desktop.isGrey(100, 63, 63))
}

/// A surface shown nowhere gets a keyframe and the video that goes on from it in one frame, and the
/// decoder has both, from whichever update on it holds the surface.
@Test(arguments: [
    "from a copy out of it", "from a copy into it", "from a copy out of the cache", "from an earlier copy into it",
    "from a copy after video without a keyframe", "while it shows in a window",
])
func videoGoesOnFromItsFramesKeyframe(decoderHoldsIt: String) throws {
    let units = try greys(150, 180, 60)
    let corner = RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)
    let copy = copySurface(1, to: 1, corner, at: [(16, 16)])
    let frame: [Data] = switch decoderHoldsIt {
    case "from a copy out of it": [video(1, units[0]), copy, video(1, units[1])]
    case "from a copy into it": [video(1, units[0]), copySurface(2, to: 1, corner, at: [(0, 0)]), video(1, units[1])]
    case "from a copy out of the cache": [video(1, units[0]), restore(slot: 1, to: 1, at: [(0, 0)]), video(1, units[1])]
    case "from an earlier copy into it": [video(1, units[0]), video(1, units[1])]
    case "while it shows in a window": [
            video(1, units[0]),
            mapToWindow(surface: 1, window: 6, width: 64, height: 64),
            mapToWindow(surface: 3, window: 6, width: 64, height: 64),
            video(1, units[1]),
        ]
    default: [video(1, try greys(20, 40)[1]), video(1, units[0]), copy, video(1, units[1])]
    }
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(2, width: 64, height: 64),
            mapToOutput(2),
            video(2, try greys(100)[0]),
            cache(2, slot: 1, corner),
            createSurface(1, width: 64, height: 64),
            createSurface(3, width: 64, height: 64),
        ],
        decoderHoldsIt == "from an earlier copy into it" ? [copySurface(2, to: 1, corner, at: [(0, 0)])] : [],
        frame,
        [mapToWindow(surface: 1, window: 5, width: 64, height: 64)],
        [video(1, units[2])],
    ])

    #expect(session.failures == [])
    let window = session.pictures.filter { $0.frame.windowMapping != nil }
    #expect(window.map { $0.isGrey(180, 40, 40) } == [true, false])
    #expect(window.last?.isGrey(60, 40, 40) == true)
}

/// Video copied from another surface leaves a surface's own video to go on from what its decoder has.
@Test func aSurfacesVideoGoesOnBesideACopyOfAnothers() throws {
    let units = try greys(150, 150, 180)
    let corner = RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            createSurface(9, width: 64, height: 64),
            video(1, units[0]),
        ],
        [video(9, try greys(60)[0]), copySurface(9, to: 1, corner, at: [(0, 0)]), video(1, units[1], region: RDPGFXRect16(left: 0, top: 32, right: 64, bottom: 64))],
        [video(1, units[2], region: RDPGFXRect16(left: 0, top: 32, right: 64, bottom: 64))],
    ])

    #expect(session.failures == [])
    let copied = try #require(session.pictures.last { $0.frame.frameID == 2 })
    #expect(copied.isGrey(60, 7, 7) && copied.isGrey(150, 8, 8) && copied.isGrey(150, 40, 40))
    let next = try #require(session.pictures.last)
    #expect(next.isGrey(60, 7, 7) && next.isGrey(150, 8, 8) && next.isGrey(180, 40, 40))
}

/// A progressive region draws where it has tiles. Beside them only the decoder has the video.
@Test func aProgressiveRegionLargerThanItsTilesLeavesTheVideo() throws {
    var progressive = Data()
    progressive.appendLittleEndianUInt16(1)
    progressive.appendLittleEndianUInt16(RDPGFXCodecID.caProgressive)
    progressive.appendLittleEndianUInt32(0)
    progressive.appendUInt8(0x20)
    let stream = caprogressiveRemoteFXRegionsStream(regions: [
        caprogressiveRemoteFXGrayRegionBlock(regionWidth: 128, tiles: [CAPROGRESSIVERemoteFXGrayTile(xIndex: 0, yIndex: 0)]),
    ])
    progressive.appendLittleEndianUInt32(UInt32(stream.count))
    progressive.append(stream)
    let session = try show([
        [
            resetGraphics(width: 128, height: 64),
            createSurface(1, width: 128, height: 64),
            mapToOutput(1),
            fill(1, red),
            video(1, try greys(200)[0], RDPGFXRect16(left: 64, top: 0, right: 128, bottom: 64)),
        ],
        [graphicsMessage(commandID: RDPGFXCommandID.wireToSurface2, payload: progressive)],
    ])

    let picture = try #require(session.pictures.last)
    #expect(picture.frame.frameID == 2)
    #expect(picture.pixel(10, 10) == [0x80, 0x80, 0x80, 0xFF])
    #expect(picture.isGrey(200, 100, 10))
}

/// A mapping scaled to no size shows nothing of its surface, its video neither.
@Test func videoOnAnOutputScaledToNothingDoesNotShow() throws {
    let units = try greys(200, 100)
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToScaledOutput(1, target: (0, 0)),
            video(1, units[0]),
        ],
        [video(1, units[1])],
        [mapToOutput(1)],
    ])

    #expect(session.pictures.map(\.frame.frameID) == [3])
    #expect(try #require(session.pictures.last).isGrey(100, 10, 10))
}

/// Each copy the decoder makes onto a scaled output composes the whole target, so a frame's
/// copies make one picture, which names all they changed.
@Test func aFramesCopiesOnAScaledOutputMakeOnePicture() throws {
    let cell = RDPGFXRect16(left: 0, top: 0, right: 2, bottom: 2)
    let session = try show([
        [
            resetGraphics(width: 128, height: 128),
            createSurface(1, width: 64, height: 64),
            mapToScaledOutput(1, target: (128, 128)),
            video(1, try greys(100)[0]),
            fill(1, red, cell),
        ],
        (0 ..< 8).map { copySurface(1, to: 1, RDPGFXRect16(left: 0, top: 0, right: 4, bottom: 4), at: [($0 * 8, 32)]) },
    ])

    let copies = session.pictures.filter { $0.frame.frameID == 2 }
    #expect(copies.count == 1)
    let picture = try #require(copies.last)
    for index in 0 ..< 8 {
        #expect(picture.pixel(index * 16, 64) == red)
        #expect(picture.isGrey(100, index * 16 + 4, 64))
    }
    let changed = try #require(picture.frame.regionRects.boundingRect)
    #expect(changed == RDPFrameRect(left: 0, top: 64, right: 120, bottom: 72))
}

/// A copy the decoder cannot make, as its source has alpha but its video did not decode, leaves the
/// frame's earlier ones to show.
@Test func aFramesCopiesShowThoughItsLastCannotBeMade() throws {
    let cell = RDPGFXRect16(left: 0, top: 0, right: 8, bottom: 8)
    let session = try show([
        [
            resetGraphics(width: 64, height: 64),
            createSurface(1, width: 64, height: 64),
            mapToOutput(1),
            video(1, try greys(100)[0]),
            fill(1, red, cell),
            createSurface(2, width: 64, height: 64),
            mapToWindow(surface: 2, window: 5, width: 64, height: 64),
            alpha(2, width: 1, height: 1, [0x80]),
            video(2, try greys(200, 220)[1]),
        ],
        [
            copySurface(1, to: 1, RDPGFXRect16(left: 0, top: 0, right: 16, bottom: 8), at: [(32, 32)]),
            copySurface(2, to: 1, cell, at: [(0, 32)]),
        ],
    ])

    #expect(session.failures.count == 1)
    let pictures = session.pictures.filter { $0.frame.frameID == 2 }
    #expect(pictures.count == 1)
    let desktop = try #require(pictures.last)
    #expect(desktop.pixel(32, 32) == red)
    #expect(desktop.isGrey(100, 40, 32) && desktop.isGrey(100, 0, 32))
    #expect(desktop.frame.regionRects == [RDPFrameRect(left: 32, top: 32, right: 48, bottom: 40)])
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
