import AppKit
import RDPKit
import SwiftUI

@main
struct RDPClientApp: App {
    @NSApplicationDelegateAdaptor(RDPClientAppDelegate.self) private var appDelegate
    @StateObject private var launchStore = RDPConnectionLaunchStore()

    var body: some Scene {
        WindowGroup("Connections") {
            ConnectionManagerView()
                .environmentObject(launchStore)
                .frame(minWidth: 760, minHeight: 560)
        }
        .windowStyle(.titleBar)
        .commands {
            RDPSessionCommands(center: launchStore.sessionCommands)
        }
    }
}

@MainActor
private final class RDPClientAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        activateViewerWindow()
        RDPRemoteSessionClipboard.removeStaleDownloadDirectories()
    }

    /// A click on the Dock icon. macOS brings all of the app's windows forward by itself, but it
    /// restores one from the Dock only when no other shows, and the Connections window may. So this
    /// restores the remote window used last when all of them are minimized.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        let remoteWindows = NSApp.windows.compactMap { $0 as? RemoteAppNSWindow }
        guard !remoteWindows.contains(where: \.isVisible),
              let lastUsed = remoteWindows.filter(\.isMiniaturized).max(by: { $0.lastUsed < $1.lastUsed })
        else {
            return true
        }
        lastUsed.deminiaturize(nil)
        return false
    }

    /// Ends each running session with its server before the process exits, waiting up to two
    /// seconds for them, so a server sees the session end rather than its connection drop.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let sessions = RDPRunningSessions.shared.sessions
        guard !sessions.isEmpty else {
            return .terminateNow
        }
        for session in sessions {
            session.cancel()
        }
        Task {
            await withTaskGroup(of: Void.self) { group in
                for session in sessions {
                    group.addTask {
                        _ = await session.waitUntilEnded(timeout: 2)
                    }
                }
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func activateViewerWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if makeVisibleWindowKey() {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            _ = self.makeVisibleWindowKey()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func makeVisibleWindowKey() -> Bool {
        guard let window = NSApp.windows.first(where: { $0.isVisible }) else {
            return false
        }
        window.makeKeyAndOrderFront(nil)
        return true
    }
}

/// The sessions whose thread may still be running, for quitting to end them. Held weakly: a
/// session's thread keeps it alive until it ends, and a window keeps the one it shows.
@MainActor
final class RDPRunningSessions {
    static let shared = RDPRunningSessions()
    private var tracked: [Tracked] = []

    var sessions: [RDPLiveSession] {
        tracked.compactMap(\.session)
    }

    func track(_ session: RDPLiveSession) {
        tracked.removeAll { $0.session == nil }
        tracked.append(Tracked(session: session))
    }

    private struct Tracked {
        weak var session: RDPLiveSession?
    }
}

struct RDPSessionCommandState: Equatable {
    var startTitle: String
    var canStart: Bool
    var canCancel: Bool
    var controlsVisible: Bool
    var canSyncClipboard: Bool
    var canStartTemporaryClipboardSharing: Bool
    var usesMacLayoutForText: Bool
}

/// Publishes the key session window's command state so the Session menu stays current.
@MainActor
final class RDPSessionCommandCenter: ObservableObject {
    @Published private(set) var state: RDPSessionCommandState?
    private(set) weak var controller: RDPRemoteSessionViewController?

    func publish(_ state: RDPSessionCommandState, from controller: RDPRemoteSessionViewController) {
        self.controller = controller
        if self.state != state {
            self.state = state
        }
    }

    func withdraw(_ controller: RDPRemoteSessionViewController) {
        guard self.controller === controller else {
            return
        }
        self.controller = nil
        state = nil
    }
}

private struct RDPSessionCommands: Commands {
    @ObservedObject var center: RDPSessionCommandCenter

    var body: some Commands {
        CommandMenu("Session") {
            Button(center.state?.startTitle ?? "Connect") {
                center.controller?.startSession()
            }
            .keyboardShortcut("r", modifiers: [.command])
            .disabled(center.state?.canStart != true)

            // No shortcut: Cmd-. would end a session at one keystroke and keep Win-. from the server.
            Button("Cancel") {
                center.controller?.cancelConnection()
            }
            .disabled(center.state?.canCancel != true)

            Divider()

            Button(center.state?.controlsVisible == true ? "Hide Controls" : "Show Controls") {
                center.controller?.toggleSessionControls()
            }
            .disabled(center.state == nil)

            Divider()

            Button("Sync Clipboard Now") {
                center.controller?.syncClipboardNow()
            }
            .disabled(center.state?.canSyncClipboard != true)

            Button("Share Clipboard for 30 Seconds") {
                center.controller?.startTemporaryClipboardSharing()
            }
            .disabled(center.state?.canStartTemporaryClipboardSharing != true)

            Divider()

            Toggle(MacLayoutTextOption.title, isOn: Binding(
                get: { center.state?.usesMacLayoutForText == true },
                set: { center.controller?.setUsesMacLayoutForText($0) }
            ))
            .disabled(center.state == nil)

            Divider()

            Button("Open Stats for Nerds") {
                center.controller?.openDiagnosticsWindow()
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(center.state == nil)
        }
    }
}
