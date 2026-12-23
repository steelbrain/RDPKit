import CoreGraphics
import CoreImage
import Foundation
import RDPCommandLineSupport
import RDPKit

/// A window's picture, and how the server sent it.
struct RemoteAppWindowCapture {
    enum Source: String {
        /// A picture of the window alone, as from a server in Enhanced RemoteApp mode.
        case ownPicture = "its own picture"
        /// Cut out of the desktop's picture.
        case desktopPicture = "cut out of the desktop's picture"
    }

    var window: RDPRemoteAppWindow
    var source: Source
    var image: CGImage
}

/// What the tool has the server do in a RemoteApp session; tests stand in for one.
protocol RemoteAppCommands: Sendable {
    var isEnhanced: Bool { get }
    func launch(_ app: RDPRemoteApp) throws -> Bool
    func perform(_ command: RDPRemoteAppSession.WindowCommand, onWindow id: UInt32) -> Bool
}

extension RDPRemoteAppSession: RemoteAppCommands {}

/// Keeps a RemoteApp session's windows and their latest pictures as the session's and the
/// decoder's threads report them, for the main thread to wait on and read. The windows that were
/// there before the tool launched its program are told apart from the ones that came after.
final class RemoteAppCapture: @unchecked Sendable {
    /// What became of a launch.
    enum LaunchOutcome: Equatable {
        case windowShown
        case refused(RDPRemoteAppLaunchResult)
        /// Neither came in time, or before the session ended.
        case nothing
    }

    private let condition = NSCondition()
    private var windowsByID: [UInt32: RDPRemoteAppWindow] = [:]
    private var listing: RemoteAppWindowListing
    /// The windows there before the launch, by ID: Windows lists them again with the same ones when
    /// it comes back to its desktop. Nil before the launch, when none is the program's.
    private var earlierWindowIDs: Set<UInt32>?
    private var refusal: RDPRemoteAppLaunchResult?
    private var windowPictures: [UInt64: RDPDecodedFramePresentation] = [:]
    private var desktopPicture: RDPDecodedFramePresentation?
    private var remoteAppSession: (any RemoteAppCommands)?
    /// Whether each window has pictures of its own, and the desktop's shows none of them.
    private var isEnhanced = false
    private var endReport: RDPConnectionReport?

    init(listing: RemoteAppWindowListing = RemoteAppWindowListing()) {
        self.listing = listing
    }

    /// The windows the server shows that came after the launch, in the order of their IDs.
    var shownWindows: [RDPRemoteAppWindow] {
        condition.withLock { shownNewWindows() }
    }

    /// ``shownWindows`` and the minimized ones, which are open too.
    var openWindows: [RDPRemoteAppWindow] {
        condition.withLock { openNewWindows() }
    }

    /// The windows there before the launch that are open, and those that belong to them, such as a
    /// dialog one has opened since.
    var earlierWindows: [RDPRemoteAppWindow] {
        condition.withLock {
            guard earlierWindowIDs != nil else {
                return []
            }
            return windowsByID.values
                .filter { !isNew($0) && $0.showState != .hidden && $0.size.width > 0 && $0.size.height > 0 }
                .sorted { $0.id < $1.id }
        }
    }

    var session: (any RemoteAppCommands)? {
        condition.withLock { remoteAppSession }
    }

    /// What `run` returned, once it has.
    var report: RDPConnectionReport? {
        condition.withLock { endReport }
    }

    func ready(_ session: any RemoteAppCommands, at date: Date = Date()) {
        record(isEnhanced: session.isEnhanced)
        update {
            remoteAppSession = session
            listing.noteReady(at: date)
        }
    }

    func record(isEnhanced: Bool) {
        update { self.isEnhanced = isEnhanced }
    }

    func ended(_ report: RDPConnectionReport) {
        update { endReport = report }
    }

    func record(_ event: RDPRemoteAppEvent, at date: Date = Date()) {
        update {
            listing.note(event, at: date)
            switch event {
            case let .windowCreated(window), let .windowUpdated(window):
                windowsByID[window.id] = window
            case let .windowDeleted(id):
                windowsByID[id] = nil
                windowPictures[UInt64(id)] = nil
            case let .launchCompleted(result) where !result.succeeded:
                refusal = result
            default:
                break
            }
        }
    }

    func record(_ presentation: RDPDecodedFramePresentation) {
        update {
            if let windowID = presentation.frame.windowMapping?.windowID {
                windowPictures[windowID] = presentation
            } else {
                desktopPicture = presentation
            }
        }
    }

    /// Waits until `isDone` says so of ``shownWindows``; false when `seconds` pass first or the
    /// session ends without it.
    func wait(seconds: TimeInterval, until isDone: ([RDPRemoteAppWindow]) -> Bool) -> Bool {
        condition.withLock {
            wait(until: Date(timeIntervalSinceNow: seconds)) { isDone(shownNewWindows()) }
        }
    }

    /// Waits until none of ``openWindows`` is left.
    func waitForClosing(seconds: TimeInterval) -> Bool {
        condition.withLock {
            wait(until: Date(timeIntervalSinceNow: seconds)) { openNewWindows().isEmpty }
        }
    }

    /// Waits for the server to start its side of RemoteApp.
    func waitForSession(seconds: TimeInterval) -> Bool {
        condition.withLock {
            wait(until: Date(timeIntervalSinceNow: seconds)) { remoteAppSession != nil }
        }
    }

    /// Waits until the server has listed the windows of the session joined, and takes those for the
    /// ones there before: what comes from now on is the program's. False when `deadline` passes or
    /// the session ends first, and none is. `announcesCompletion` is asked again when the server has
    /// been silent, as a Windows server at its logon screen is until the user is logged on.
    func waitForEarlierWindows(until deadline: Date, announcesCompletion: () -> Bool = { true }) -> Bool {
        condition.withLock {
            while endReport == nil {
                let now = Date()
                let completionDate = listing.completionDate(announcesCompletion: announcesCompletion())
                if let completionDate, completionDate <= now {
                    earlierWindowIDs = (earlierWindowIDs ?? []).union(windowsByID.keys)
                    refusal = nil
                    return true
                }
                guard now < deadline else {
                    return false
                }
                condition.wait(until: min(deadline, completionDate ?? deadline))
            }
            return false
        }
    }

    /// Waits for the launched program's first window, or for the server to refuse the launch.
    func waitForLaunch(until deadline: Date) -> LaunchOutcome {
        condition.withLock {
            _ = wait(until: deadline) { refusal != nil || !shownNewWindows().isEmpty }
            return !shownNewWindows().isEmpty ? .windowShown : refusal.map(LaunchOutcome.refused) ?? .nothing
        }
    }

    /// Waits for `run` to return.
    func waitForReport() -> RDPConnectionReport {
        condition.withLock {
            while true {
                if let endReport {
                    return endReport
                }
                condition.wait()
            }
        }
    }

    /// The windows to close first: those that own no other one shown, such as a dialog.
    static func closableWindows(among windows: [RDPRemoteAppWindow]) -> [RDPRemoteAppWindow] {
        let owners = Set(windows.compactMap(\.ownerID))
        return windows.filter { owners.contains($0.id) == false }
    }

    /// The picture of each of ``shownWindows`` that has one, its own or its part of the desktop's, and
    /// the ones that have none.
    func captures(in context: CIContext) -> (pictures: [RemoteAppWindowCapture], windowsWithoutOne: [RDPRemoteAppWindow]) {
        let (windows, pictures, desktop) = condition.withLock {
            (shownNewWindows(), windowPictures, isEnhanced ? nil : desktopPicture)
        }
        let desktopImage = desktop.flatMap { RDPCommandLineImage.image(of: $0, in: context) }
        var captures: [RemoteAppWindowCapture] = []
        var windowsWithoutOne: [RDPRemoteAppWindow] = []
        for window in windows {
            if let picture = pictures[UInt64(window.id)], let image = RDPCommandLineImage.image(of: picture, in: context) {
                captures.append(RemoteAppWindowCapture(window: window, source: .ownPicture, image: image))
            } else if let desktop, let desktopImage,
                      let image = Self.image(of: window, cutFrom: desktopImage, monitors: desktop.frame.monitors)
            {
                captures.append(RemoteAppWindowCapture(window: window, source: .desktopPicture, image: image))
            } else {
                windowsWithoutOne.append(window)
            }
        }
        return (captures, windowsWithoutOne)
    }

    /// The desktop's picture, which shows what a server without windows waits for, such as a logon.
    func desktopImage(in context: CIContext) -> CGImage? {
        condition.withLock { desktopPicture }.flatMap { RDPCommandLineImage.image(of: $0, in: context) }
    }

    /// The part of the desktop's picture `window` covers, transparent where the window does not show;
    /// nil when none of it does. It is no larger than the desktop, whatever size the server names.
    static func image(
        of window: RDPRemoteAppWindow,
        cutFrom desktop: CGImage,
        monitors: [RDPRemoteMonitor]
    ) -> CGImage? {
        let size = CGSize(width: Int(window.size.width), height: Int(window.size.height))
        let viewport = RDPRemoteAppWindowViewport(
            window: window,
            desktopSize: CGSize(width: desktop.width, height: desktop.height),
            monitors: monitors,
            bounds: CGRect(origin: .zero, size: size),
            coordinateOrigin: .bottomLeft
        )
        let place = CGRect(
            origin: CGPoint(x: Int(viewport.windowOrigin.x), y: Int(viewport.windowOrigin.y)),
            size: size
        )
        let part = place.intersection(CGRect(x: 0, y: 0, width: desktop.width, height: desktop.height))
        guard part.width > 0, part.height > 0,
              viewport.visibleContentRects.isEmpty == false,
              let context = CGContext(
                  data: nil,
                  width: Int(part.width),
                  height: Int(part.height),
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: desktop.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return nil
        }
        // The viewport counts from the window's bottom-left corner, the bitmap from the part's.
        context.translateBy(x: place.minX - part.minX, y: part.maxY - place.maxY)
        context.clip(to: viewport.visibleContentRects)
        context.draw(desktop, in: viewport.desktopContentRect)
        return context.makeImage()
    }

    // The rest is called with the lock held.

    private func shownNewWindows() -> [RDPRemoteAppWindow] {
        openNewWindows().filter { $0.showState != .minimized }
    }

    private func openNewWindows() -> [RDPRemoteAppWindow] {
        windowsByID.values
            .filter { window in
                isNew(window) && window.showState != .hidden && !window.isCloaked
                    && window.size.width > 0 && window.size.height > 0
            }
            .sorted { $0.id < $1.id }
    }

    /// Whether neither `window` nor one it belongs to was there before the launch.
    private func isNew(_ window: RDPRemoteAppWindow) -> Bool {
        guard let earlierWindowIDs else {
            return false
        }
        var id: UInt32? = window.id
        var seenIDs: Set<UInt32> = []
        // The server could name owners in a circle.
        while let current = id, seenIDs.insert(current).inserted {
            guard !earlierWindowIDs.contains(current) else {
                return false
            }
            id = windowsByID[current]?.ownerID
        }
        return true
    }

    private func wait(until deadline: Date, for isDone: () -> Bool) -> Bool {
        while true {
            if isDone() {
                return true
            }
            guard endReport == nil, condition.wait(until: deadline) else {
                return false
            }
        }
    }

    private func update(_ change: () -> Void) {
        condition.withLock {
            change()
            condition.broadcast()
        }
    }
}

extension RDPRemoteAppWindow {
    /// One line for the tool's output, with the server's text in ``quoted(_:)``.
    var summary: String {
        let owner = ownerID.map { " owner \(hexID($0))" } ?? ""
        return "\(hexID(id)) \(quoted(title)) \(showState) at \(origin.x),\(origin.y) "
            + "size \(size.width)x\(size.height) style \(hexID(style))/\(hexID(extendedStyle))\(owner)"
    }

    /// The name of the file its picture goes in; a title could name any path.
    var pictureFileName: String {
        "window-\(hexID(id).dropFirst(2)).png"
    }
}

extension RDPRemoteAppEvent {
    /// One line for the tool's output.
    var summary: String {
        switch self {
        case let .launchCompleted(result):
            "launch of \(quoted(result.program)): \(result.code), system error \(result.systemError)"
        case let .windowCreated(window):
            "window created: \(window.summary)"
        case let .windowUpdated(window):
            "window updated: \(window.summary)"
        case let .windowDeleted(id):
            "window deleted: \(hexID(id))"
        case let .notificationIconCreated(icon):
            "notification icon created: \(hexID(icon.id.windowID))/\(icon.id.iconID) \(quoted(icon.toolTip))"
        case let .notificationIconUpdated(icon):
            "notification icon updated: \(hexID(icon.id.windowID))/\(icon.id.iconID) \(quoted(icon.toolTip))"
        case let .notificationIconDeleted(id):
            "notification icon deleted: \(hexID(id.windowID))/\(id.iconID)"
        case let .notificationShown(notification):
            "notification: \(quoted(notification.title)) \(quoted(notification.text))"
        case let .windowOrderChanged(ids):
            "windows from front to back: \(ids.map(hexID).joined(separator: " "))"
        case let .activeWindowChanged(id):
            "active window: \(id.map(hexID) ?? "none of the session's")"
        default:
            // The rest carries no text of the server's.
            String(describing: self)
        }
    }
}

/// The server's `text` in quotes, with whatever could change how a terminal shows the line escaped:
/// control characters, among them the one-character CSI and OSC, and invisible ones, such as
/// those that reverse the direction of text.
func quoted(_ text: String) -> String {
    let escaped = text.unicodeScalars.map { scalar in
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator:
            "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
        default:
            scalar == "\"" || scalar == "\\" ? "\\" + String(scalar) : String(scalar)
        }
    }
    return "\"" + escaped.joined() + "\""
}

private func hexID(_ value: UInt32) -> String {
    "0x" + String(value, radix: 16)
}
