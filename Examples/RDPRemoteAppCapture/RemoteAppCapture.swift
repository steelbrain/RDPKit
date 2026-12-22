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

/// Keeps a RemoteApp session's windows and their latest pictures as the session's and the
/// decoder's threads report them, for the main thread to wait on and read.
final class RemoteAppCapture: @unchecked Sendable {
    private let condition = NSCondition()
    private var windowsByID: [UInt32: RDPRemoteAppWindow] = [:]
    private var windowPictures: [UInt64: RDPDecodedFramePresentation] = [:]
    private var desktopPicture: RDPDecodedFramePresentation?
    private var remoteAppSession: RDPRemoteAppSession?
    private var endReport: RDPConnectionReport?

    /// The windows the server shows, in the order of their IDs.
    var shownWindows: [RDPRemoteAppWindow] {
        condition.withLock { Self.shownWindows(in: windowsByID) }
    }

    var session: RDPRemoteAppSession? {
        condition.withLock { remoteAppSession }
    }

    /// What `run` returned, once it has.
    var report: RDPConnectionReport? {
        condition.withLock { endReport }
    }

    func ready(_ session: RDPRemoteAppSession) {
        update { remoteAppSession = session }
    }

    func ended(_ report: RDPConnectionReport) {
        update { endReport = report }
    }

    func record(_ event: RDPRemoteAppEvent) {
        update {
            switch event {
            case let .windowCreated(window), let .windowUpdated(window):
                windowsByID[window.id] = window
            case let .windowDeleted(id):
                windowsByID[id] = nil
                windowPictures[UInt64(id)] = nil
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

    /// Waits until `isDone` says so of the windows shown; false when `seconds` pass first or the
    /// session ends without it.
    func wait(seconds: TimeInterval, until isDone: ([RDPRemoteAppWindow]) -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        return condition.withLock {
            while true {
                if isDone(Self.shownWindows(in: windowsByID)) {
                    return true
                }
                guard endReport == nil, condition.wait(until: deadline) else {
                    return false
                }
            }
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

    /// The picture of each window shown that has one: its own, or its part of the desktop's.
    func captures(in context: CIContext) -> [RemoteAppWindowCapture] {
        // The desktop's picture holds no windows when each has its own.
        let (windows, pictures, desktop) = condition.withLock {
            (
                Self.shownWindows(in: windowsByID),
                windowPictures,
                remoteAppSession?.isEnhanced == true ? nil : desktopPicture
            )
        }
        let desktopImage = desktop.flatMap { RDPCommandLineImage.image(of: $0, in: context) }
        return windows.compactMap { window in
            if let picture = pictures[UInt64(window.id)] {
                return RDPCommandLineImage.image(of: picture, in: context).map {
                    RemoteAppWindowCapture(window: window, source: .ownPicture, image: $0)
                }
            }
            guard let desktop, let desktopImage else {
                return nil
            }
            return Self.image(of: window, cutFrom: desktopImage, monitors: desktop.frame.monitors).map {
                RemoteAppWindowCapture(window: window, source: .desktopPicture, image: $0)
            }
        }
    }

    /// The desktop's picture, which shows what a server without windows waits for, such as a logon.
    func desktopImage(in context: CIContext) -> CGImage? {
        condition.withLock { desktopPicture }.flatMap { RDPCommandLineImage.image(of: $0, in: context) }
    }

    /// `window`'s part of the desktop's picture at the window's size, transparent where it does not
    /// show; nil when none of it does.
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
        guard let sourceRect = viewport.sourceRect,
              viewport.visibleContentRects.isEmpty == false,
              let part = desktop.cropping(to: CGRect(
                  x: Int(sourceRect.left),
                  y: Int(sourceRect.top),
                  width: Int(sourceRect.width),
                  height: Int(sourceRect.height)
              )),
              let context = CGContext(
                  data: nil,
                  width: Int(window.size.width),
                  height: Int(window.size.height),
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: desktop.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return nil
        }
        context.clip(to: viewport.visibleContentRects)
        context.draw(part, in: viewport.sourceContentRect)
        return context.makeImage()
    }

    private static func shownWindows(in windows: [UInt32: RDPRemoteAppWindow]) -> [RDPRemoteAppWindow] {
        windows.values
            .filter { window in
                window.showState != .hidden && window.showState != .minimized && !window.isCloaked
                    && window.size.width > 0 && window.size.height > 0
            }
            .sorted { $0.id < $1.id }
    }

    private func update(_ change: () -> Void) {
        condition.withLock {
            change()
            condition.broadcast()
        }
    }
}

extension RDPRemoteAppWindow {
    /// One line for the tool's output. The server's text is quoted, with its control characters
    /// escaped.
    var summary: String {
        let owner = ownerID.map { " owner \(hexID($0))" } ?? ""
        return "\(hexID(id)) \(String(reflecting: title)) \(showState) at \(origin.x),\(origin.y) "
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
            "launch of \(String(reflecting: result.program)): \(result.code), system error \(result.systemError)"
        case let .windowCreated(window):
            "window created: \(window.summary)"
        case let .windowUpdated(window):
            "window updated: \(window.summary)"
        case let .windowDeleted(id):
            "window deleted: \(hexID(id))"
        case let .notificationIconCreated(icon):
            "notification icon created: \(hexID(icon.id.windowID))/\(icon.id.iconID) \(String(reflecting: icon.toolTip))"
        case let .notificationIconUpdated(icon):
            "notification icon updated: \(hexID(icon.id.windowID))/\(icon.id.iconID) \(String(reflecting: icon.toolTip))"
        case let .notificationIconDeleted(id):
            "notification icon deleted: \(hexID(id.windowID))/\(id.iconID)"
        case let .notificationShown(notification):
            "notification: \(String(reflecting: notification.title)) \(String(reflecting: notification.text))"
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

private func hexID(_ value: UInt32) -> String {
    "0x" + String(value, radix: 16)
}
