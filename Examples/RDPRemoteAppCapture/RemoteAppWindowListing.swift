import Foundation
import RDPKit

/// Tells when a server has listed the windows of the session the tool joined, which are the ones
/// that were there before. No sign of that holds for every server (all live, 2026-12-22):
/// - Windows Server 2025 says when the list is complete, up to 12 seconds after its handshake. It can
///   then leave its desktop within about a second, which deletes every window, and list them again,
///   with the same IDs, once it is back.
/// - Weston lists them at once, but in a session without windows it says nothing: its word that the
///   list is complete stays in its buffer until a window opens (rdp_rail_sync_window_status in
///   libweston/backend-rdp/rdprail.c).
/// - xrdp 0.10.1 lists them when it gets the work area, after its handshake, and never says that the
///   list is complete (rail_process_system_param in sesman/chansrv/rail.c).
///
/// So the list counts as complete once it has not changed for a while.
struct RemoteAppWindowListing {
    /// How long the list must stay as it is once the server has said it is complete.
    var secondsAfterCompletion = 2.0
    /// How long when the server is one that does not say so.
    var secondsWithoutCompletion = 5.0

    private var isMonitored = true
    private var isCompleted = false
    private var lastChange: Date?

    init() {}

    mutating func noteReady(at date: Date) {
        lastChange = date
    }

    mutating func note(_ event: RDPRemoteAppEvent, at date: Date) {
        switch event {
        case let .desktopMonitoringChanged(isMonitored):
            self.isMonitored = isMonitored
            // It lists its windows again when it is back.
            isCompleted = false
        case .synchronizationBegan:
            isCompleted = false
        case .synchronizationCompleted:
            isCompleted = true
        case .windowCreated, .windowDeleted:
            break
        case let .launchCompleted(result) where !result.succeeded:
            // A server that was not ready to launch may not be done listing either.
            break
        default:
            return
        }
        lastChange = date
    }

    /// When the list is complete if it does not change until then; nil while the server is at its
    /// logon or secure desktop, where it has no windows, or has yet to say so when it is one that
    /// does, by `announcesCompletion`.
    func completionDate(announcesCompletion: Bool) -> Date? {
        guard isMonitored, isCompleted || !announcesCompletion else {
            return nil
        }
        return lastChange?.addingTimeInterval(isCompleted ? secondsAfterCompletion : secondsWithoutCompletion)
    }
}
