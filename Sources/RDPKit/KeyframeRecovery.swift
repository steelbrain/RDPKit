import Foundation
import NIOCore

/// Paces the keyframe requests sent after video fails to decode: one at most every
/// ``minimumInterval``, and at most ``maximumUnansweredRequests`` for each surface until its
/// video shows, so video that never decodes does not make the server lay out its graphics again
/// forever. A request asks for every surface at once, but each has a video stream of its own:
/// one that shows says nothing about the others, and one that waits, however long, does not
/// keep the others from asking.
struct RDPKeyframeRequests: Sendable {
    static let minimumInterval: TimeInterval = 3
    static let maximumUnansweredRequests = 3
    /// How long after a request a server that answers it by making its surfaces anew, as
    /// Windows 11 does, may take to delete the old ones.
    static let answerInterval: TimeInterval = 10

    private struct Surface {
        /// The requests sent since its video last showed, while it waited.
        var unansweredRequests: Int
        /// Whether it still misses what its video last drew.
        var waits = true
        /// Whether no request has gone out since its video last failed.
        var isUnasked = true
    }

    private var surfaces: [UInt16: Surface] = [:]
    private var lastRequestAt: Date?
    /// The most requests a surface deleted in answer to one had waited for. The surface made in
    /// its place, which nothing names, goes on from there.
    private var replacedSurfaceRequests = 0
    /// The surfaces whose video has shown since they were made. What fails there next is no
    /// request's answer, even right after one: Windows makes its surfaces anew for each, often
    /// with the same IDs.
    private var shownSurfaceIDs: Set<UInt16> = []

    /// Whether a surface waits for a keyframe.
    var isWaiting: Bool {
        surfaces.values.contains(where: \.waits)
    }

    /// Notes that video for a surface did not show at `date`, and returns whether a request is
    /// due now; counts one that is.
    mutating func videoFailed(surfaceID: UInt16, at date: Date) -> Bool {
        let isAnswer = !shownSurfaceIDs.contains(surfaceID)
            && lastRequestAt.map { date.timeIntervalSince($0) < Self.answerInterval } == true
        let firstCount = isAnswer ? replacedSurfaceRequests : 0
        surfaces[surfaceID] = Surface(unansweredRequests: surfaces[surfaceID]?.unansweredRequests ?? firstCount)
        return isRequestDue(at: date)
    }

    /// How long after `date` a request is due, zero for one due by then; nil when no surface
    /// waits for one. A server may draw nothing more on a surface whose video failed too soon
    /// after a request, so nothing else may bring it up again.
    func timeUntilRequest(at date: Date) -> TimeInterval? {
        guard surfaces.values.contains(where: { $0.waits && $0.isUnasked && $0.unansweredRequests < Self.maximumUnansweredRequests }) else {
            return nil
        }
        return lastRequestAt.map { max(0, Self.minimumInterval - date.timeIntervalSince($0)) } ?? 0
    }

    /// Whether a request is due at `date`; counts one that is.
    mutating func isRequestDue(at date: Date) -> Bool {
        guard timeUntilRequest(at: date) == 0 else {
            return false
        }
        lastRequestAt = date
        replacedSurfaceRequests = 0
        for index in surfaces.values.indices where surfaces.values[index].waits {
            surfaces.values[index].unansweredRequests += 1
            surfaces.values[index].isUnasked = false
        }
        return true
    }

    mutating func videoShown(surfaceID: UInt16) {
        surfaces[surfaceID] = nil
        shownSurfaceIDs.insert(surfaceID)
    }

    /// Notes that other codecs drew over the whole surface, which misses no video then. Its
    /// video has yet to show.
    mutating func surfaceRepainted(_ surfaceID: UInt16) {
        surfaces[surfaceID]?.waits = false
    }

    mutating func surfacesDeleted(_ surfaceIDs: [UInt16]) {
        shownSurfaceIDs.subtract(surfaceIDs)
        for surfaceID in surfaceIDs {
            guard let surface = surfaces.removeValue(forKey: surfaceID) else {
                continue
            }
            replacedSurfaceRequests = max(replacedSurfaceRequests, surface.unansweredRequests)
        }
    }
}

extension RDPClientConnection {
    /// Video the frame handler did not show waits for a keyframe, which Windows 11 and
    /// gnome-remote-desktop send only for a layout sent again: the session asks for one when
    /// it is due, or once Display Control is handed out.
    func videoFrameWasNotPresented(surfaceID: UInt16) {
        guard configuration.recoversVideoWithLayoutResend else {
            return
        }
        let now = Date()
        if keyframeRequests.videoFailed(surfaceID: surfaceID, at: now) {
            isKeyframeRequestHeld = true
            sendHeldKeyframeRequest()
        } else {
            wakeForKeyframeRequest(at: now)
        }
    }

    /// Sends the request that came too soon after another, when the session wakes for it.
    func sendDueKeyframeRequest() {
        guard let keyframeWakeAt, keyframeWakeAt <= .now() else {
            return
        }
        self.keyframeWakeAt = nil
        let now = Date()
        if keyframeRequests.isRequestDue(at: now) {
            isKeyframeRequestHeld = true
            sendHeldKeyframeRequest()
        } else {
            wakeForKeyframeRequest(at: now)
        }
    }

    /// Has the session, which else waits for the server, wake when a request is due.
    private func wakeForKeyframeRequest(at now: Date) {
        guard keyframeWakeAt == nil, let delay = keyframeRequests.timeUntilRequest(at: now) else {
            return
        }
        let deadline = NIODeadline.now() + .nanoseconds(Int64(delay * 1_000_000_000))
        keyframeWakeAt = deadline
        transport?.wake(at: deadline)
    }

    /// Notes a frame the handler showed. A request held for Display Control is for the surfaces
    /// that still wait, and goes with the last of them.
    func noteKeyframeRecovery(byPresenting frame: RDPGraphicsFrameSnapshot) {
        switch frame.contentKind {
        case .video:
            keyframeRequests.videoShown(surfaceID: frame.surfaceID)
        case .bitmap where frame.regionRects.contains(frame.destinationRect):
            keyframeRequests.surfaceRepainted(frame.surfaceID)
        case .bitmap, .surfaceCopy, .alpha:
            return
        }
        isKeyframeRequestHeld = isKeyframeRequestHeld && keyframeRequests.isWaiting
    }

    /// Sends a held request through the Display Control session handed out, if it still sends;
    /// a request no layout can make without changing the desktop is dropped.
    func sendHeldKeyframeRequest() {
        guard isKeyframeRequestHeld,
              let session = displayControlSession,
              !session.isEnded
        else {
            return
        }
        isKeyframeRequestHeld = false
        guard (try? session.requestKeyframe()) == true else {
            appendWarning(
                code: "keyframe-request-skipped",
                message: "video waits for a keyframe, but no layout keeps the server's desktop as it is"
            )
            return
        }
        report.rdpKeyframeRequestCount = (report.rdpKeyframeRequestCount ?? 0) + 1
    }
}
