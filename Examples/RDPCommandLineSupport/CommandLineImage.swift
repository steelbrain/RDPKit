import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import RDPKit
import UniformTypeIdentifiers

public enum RDPCommandLineImageError: Error, Equatable, CustomStringConvertible, Sendable {
    case outputDirectoryFailed(directory: String, reason: String)
    case destinationFailed(path: String)
    case writeFailed(path: String)

    public var description: String {
        switch self {
        case let .outputDirectoryFailed(directory, reason):
            "could not create output directory \(directory): \(reason)"
        case let .destinationFailed(path):
            "could not create PNG image destination at \(path)"
        case let .writeFailed(path):
            "could not write PNG image to \(path)"
        }
    }
}

/// The pictures the example command-line tools save.
public enum RDPCommandLineImage {
    /// The picture as shown: the top-left of the decoded one, which can be larger.
    public static func image(of presentation: RDPDecodedFramePresentation, in context: CIContext) -> CGImage? {
        let image = CIImage(cvImageBuffer: presentation.imageBuffer)
        // Core Image counts rows from the bottom.
        let height = CGFloat(presentation.frame.height)
        let shown = CGRect(
            x: image.extent.minX,
            y: image.extent.maxY - height,
            width: CGFloat(presentation.frame.width),
            height: height
        ).intersection(image.extent)
        return context.createCGImage(image, from: shown)
    }

    public static func writePNG(_ image: CGImage, to url: URL) throws {
        try createDirectory(for: url)
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw RDPCommandLineImageError.destinationFailed(path: url.path)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw RDPCommandLineImageError.writeFailed(path: url.path)
        }
    }

    /// Creates the directory a file is about to be written into.
    public static func createDirectory(for url: URL) throws {
        let directory = url.deletingLastPathComponent()
        guard directory.path != "." else {
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw RDPCommandLineImageError.outputDirectoryFailed(
                directory: directory.path,
                reason: String(describing: error)
            )
        }
    }
}
