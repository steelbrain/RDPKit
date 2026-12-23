import Foundation
import Testing

/// Defaults of a test's own, in a temporary folder that goes with them. A suite with a name leaves a
/// file in ~/Library/Preferences for good, even an empty one with its domain removed.
final class TemporaryDefaults: UserDefaults {
    private let folder: URL

    static func make() throws -> TemporaryDefaults {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RDPClientTests.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return try #require(TemporaryDefaults(folder: folder))
    }

    private init?(folder: URL) {
        self.folder = folder
        super.init(suiteName: folder.appending(path: "defaults").path(percentEncoded: false))
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }
}
