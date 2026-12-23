import Foundation

enum RDPRemoteAppWindowModelError: Error, CustomStringConvertible {
    case tooManyWindows
    case tooManyNotificationIcons
    case iconNotCached

    var description: String {
        switch self {
        case .tooManyWindows:
            "more than \(RDPRemoteAppWindowModel.maximumWindowCount) RemoteApp windows"
        case .tooManyNotificationIcons:
            "more than \(RDPRemoteAppWindowModel.maximumNotificationIconCount) RemoteApp notification icons"
        case .iconNotCached:
            "a RemoteApp window order names an icon that is not in the cache"
        }
    }
}

/// The windows and notification icons the server's windowing orders describe so far
/// ([MS-RDPERP] 3.2.5.1.6-3.2.5.1.8). An order that throws leaves them as they were.
struct RDPRemoteAppWindowModel {
    struct Entry {
        var window: RDPRemoteAppWindow
        var placement = RDPRemoteAppServerPlacement()

        /// Where the server last said the window is, whatever the client asked for since.
        var serverPlace: ServerPlace {
            ServerPlace(origin: placement.origin, size: placement.beforeMove?.size ?? window.size)
        }
    }

    struct ServerPlace: Equatable, Sendable {
        var origin: RDPRemoteAppPoint
        var size: RDPRemoteAppSize
    }

    /// Bounds what a server can make the client keep.
    static let maximumWindowCount = 1_024
    static let maximumNotificationIconCount = 1_024

    /// NumIconCaches and NumIconCacheEntries of the Confirm Active ([MS-RDPERP] 2.2.1.1.2).
    var iconCacheSize = RDPRemoteAppIconCacheSize(caches: 0, entries: 0)
    /// The marker window of Z-order sync ([MS-RDPERP] 3.3.1.3). It is no window to show, though
    /// Windows Server 2016 and later send it as one (note 35).
    private var markerWindowID: UInt32?
    private(set) var entries: [UInt32: Entry] = [:]
    /// Where the server's desktop has the primary monitor's top left, which the windows' places
    /// count from: 0,0 but on xrdp.
    private var primaryPlace = RDPRemoteAppPoint.zero
    private var notificationIcons: [RDPRemoteAppNotificationIcon.ID: RDPRemoteAppNotificationIcon] = [:]
    private var iconCache: [RDPRemoteAppIconCacheKey: RDPRemoteAppIcon] = [:]
    /// The server's windows from front to back, the marker window included.
    private var windowOrder: [UInt32] = []
    /// ActiveWindowId, which can name a window before its own order comes.
    private var activeWindowID: UInt32?
    /// Nil until the server says.
    private(set) var isDesktopMonitored: Bool?
    private(set) var isSynchronizing = false
    /// The server has sent all the windows of the desktop it is at.
    private(set) var hasSynchronized = false
    /// Why the last order's picture was left out, when the rest of the order counts.
    private(set) var pictureError: Error?
    /// The client's last move of each window, until the server has the window there, shows what the move
    /// lacked, or something else happens to the window.
    ///
    /// Windows takes a frame nobody sees off the place a move asks for, which is thus to include it.
    /// Windows Server 2025 tells that frame as the resize margins, but those of a session joined
    /// mostly only in its second list of the windows, and a fixed-size dialog's never: it said 0, and
    /// took off 2 pixels left, right and below (observed live). The answer to the move shows what was
    /// missing. Then the move goes out once more, with that.
    private(set) var unansweredMoves: [UInt32: RDPRemoteAppWindowMove] = [:]
    /// The one to send again after the last order.
    private(set) var moveToRepeat: RDPRemoteAppWindowMove?

    /// Whether there is nothing of the server's to see: no notification icon, and no window but
    /// hidden, cloaked and empty ones. Before any program runs, Windows Server 2025 sends two of its
    /// own as shown at a size of 0x0 (observed live).
    var showsNothing: Bool {
        notificationIcons.isEmpty && entries.values.allSatisfy { entry in
            let window = entry.window
            return window.showState == .hidden || window.isCloaked || window.size.width == 0 || window.size.height == 0
        }
    }

    func window(_ id: UInt32) -> RDPRemoteAppWindow? {
        entries[id]?.window
    }

    /// Forgets every window and icon, with an event for each.
    mutating func removeAll() -> [RDPRemoteAppEvent] {
        let events: [RDPRemoteAppEvent] = entries.keys.sorted().map { .windowDeleted(id: $0) }
            + notificationIcons.keys
            .sorted { ($0.windowID, $0.iconID) < ($1.windowID, $1.iconID) }
            .map { .notificationIconDeleted(id: $0) }
        entries = [:]
        notificationIcons = [:]
        windowOrder = []
        activeWindowID = nil
        return events
    }

    // MARK: Windowing orders

    /// Applies one order, header included ([MS-RDPERP] 2.2.1.3).
    mutating func apply(_ order: Data) throws -> [RDPRemoteAppEvent] {
        pictureError = nil
        moveToRepeat = nil
        var cursor = ByteCursor(order)
        _ = try cursor.readUInt8()
        _ = try cursor.readLittleEndianUInt16()
        let fields = try RDPWindowingOrderFields(rawValue: cursor.readLittleEndianUInt32())
        if fields.contains(.window) {
            return try applyWindowOrder(fields, from: &cursor)
        }
        if fields.contains(.notificationIcon) {
            return try applyNotificationIconOrder(fields, from: &cursor)
        }
        if fields.contains(.desktop) {
            return try applyDesktopOrder(fields, from: &cursor)
        }
        throw RDPDecodeError.invalidDrawingOrder
    }

    /// 2.2.1.3.1.2. Orders for windows the client does not know are ignored (3.2.5.1.6).
    private mutating func applyWindowOrder(
        _ fields: RDPWindowingOrderFields,
        from cursor: inout ByteCursor
    ) throws -> [RDPRemoteAppEvent] {
        let id = try cursor.readLittleEndianUInt32()
        let known = entries[id]
        if fields.contains(.deleted) {
            entries[id] = nil
            if activeWindowID == id {
                activeWindowID = nil
            }
            return known == nil ? [] : [.windowDeleted(id: id)]
        }
        if fields.contains(.icon) || fields.contains(.cachedIcon) {
            // Read for the marker and for unknown windows too, for the cache.
            let icon = try readIcon(fields, from: &cursor)
            return updateWindow(id) { window, _ in
                if fields.contains(.overlayIcon) {
                    window.overlayIcon = icon
                } else if fields.contains(.bigIcon) {
                    window.largeIcon = icon
                } else {
                    window.smallIcon = icon
                }
            }
        }
        let primaryPlace = primaryPlace
        guard fields.contains(.new) else {
            _ = try updateWindow(id) {
                try $0.merge(fields, placement: &$1, primaryPlace: primaryPlace, from: &cursor)
            }
            checkMove(ofWindow: id, before: known)
            return window(id).map { [.windowUpdated($0)] } ?? []
        }
        guard id != markerWindowID else {
            return []
        }
        guard known != nil || entries.count < Self.maximumWindowCount else {
            throw RDPRemoteAppWindowModelError.tooManyWindows
        }
        var window = RDPRemoteAppWindow(id: id)
        if let known = known?.window {
            // xrdp sends its windows as new again when the client sends its work area
            // (rail_restore_windows in chansrv/rail.c): the order starts the window over, but for
            // what comes in other orders and PDUs.
            window.smallIcon = known.smallIcon
            window.largeIcon = known.largeIcon
            window.overlayIcon = known.overlayIcon
            window.isCloaked = known.isCloaked
            window.sizeLimits = known.sizeLimits
            window.applicationID = known.applicationID
            window.processID = known.processID
            window.processImageName = known.processImageName
        }
        if !isSynchronizing {
            // The windows not there now were closed. As Windows leaves the desktop it deletes them
            // as well, but then it lists them first.
            forgetMovesOfClosedWindows()
        }
        var entry = Entry(window: window)
        try entry.window.merge(fields, placement: &entry.placement, primaryPlace: primaryPlace, from: &cursor)
        entries[id] = entry
        checkMove(ofWindow: id, before: known)
        entry = entries[id] ?? entry
        guard known == nil else {
            return [.windowUpdated(entry.window)]
        }
        return [.windowCreated(entry.window)]
            + (id == activeWindowID && isRemoteWindowInFront(id) ? [.activeWindowChanged(id: id)] : [])
    }

    private mutating func updateWindow(
        _ id: UInt32,
        _ change: (inout RDPRemoteAppWindow, inout RDPRemoteAppServerPlacement) throws -> Void
    ) rethrows -> [RDPRemoteAppEvent] {
        guard var entry = entries[id] else {
            return []
        }
        try change(&entry.window, &entry.placement)
        entries[id] = entry
        return [.windowUpdated(entry.window)]
    }

    /// 2.2.1.3.2.2. The capture of a deleted icon in 4.1.1.4 has other fields' flags set too, with
    /// no such fields, so the deletion comes first.
    private mutating func applyNotificationIconOrder(
        _ fields: RDPWindowingOrderFields,
        from cursor: inout ByteCursor
    ) throws -> [RDPRemoteAppEvent] {
        let id = try RDPRemoteAppNotificationIcon.ID(
            windowID: cursor.readLittleEndianUInt32(),
            iconID: cursor.readLittleEndianUInt32()
        )
        let known = notificationIcons[id]
        if fields.contains(.deleted) {
            notificationIcons[id] = nil
            return known == nil ? [] : [.notificationIconDeleted(id: id)]
        }
        guard known != nil || !fields.contains(.new) || notificationIcons.count < Self.maximumNotificationIconCount else {
            throw RDPRemoteAppWindowModelError.tooManyNotificationIcons
        }
        var icon = (fields.contains(.new) ? nil : known) ?? RDPRemoteAppNotificationIcon(id: id)
        var notification: RDPRemoteAppNotification?
        if fields.contains(.notifyVersion) {
            icon.version = try cursor.readLittleEndianUInt32()
        }
        if fields.contains(.notifyTip) {
            icon.toolTip = try cursor.readRemoteAppString()
        }
        if fields.contains(.notifyInfoTip) {
            notification = try Self.readNotification(id, from: &cursor)
        }
        if fields.contains(.notifyState) {
            // NIS_HIDDEN; NIS_SHAREDICON (2) can be set beside it.
            icon.isHidden = try cursor.readLittleEndianUInt32() & 1 != 0
        }
        if fields.contains(.icon) || fields.contains(.cachedIcon) {
            // The order's last field. An icon without a picture still tells what it is for.
            do {
                icon.icon = try readIcon(fields, from: &cursor)
            } catch {
                pictureError = error
            }
        }
        guard known != nil || fields.contains(.new) else {
            return []
        }
        notificationIcons[id] = icon
        var events: [RDPRemoteAppEvent] = [known == nil ? .notificationIconCreated(icon) : .notificationIconUpdated(icon)]
        if let notification {
            events.append(.notificationShown(notification))
        }
        return events
    }

    /// TS_NOTIFY_ICON_INFOTIP (2.2.1.3.2.2.3).
    private static func readNotification(
        _ id: RDPRemoteAppNotificationIcon.ID,
        from cursor: inout ByteCursor
    ) throws -> RDPRemoteAppNotification {
        let timeout = try cursor.readLittleEndianUInt32()
        let infoFlags = try cursor.readLittleEndianUInt32()
        let text = try cursor.readRemoteAppString()
        let symbol: RDPRemoteAppNotification.Symbol = switch infoFlags & 0x0F {
        case 1: .information
        case 2: .warning
        case 3: .error
        default: .none
        }
        return try RDPRemoteAppNotification(
            iconID: id,
            title: cursor.readRemoteAppString(),
            text: text,
            symbol: symbol,
            playsSound: infoFlags & 0x10 == 0,
            timeoutMilliseconds: timeout
        )
    }

    /// TS_ICON_INFO, kept in the cache where it says so, or TS_CACHED_ICON_INFO.
    private mutating func readIcon(
        _ fields: RDPWindowingOrderFields,
        from cursor: inout ByteCursor
    ) throws -> RDPRemoteAppIcon {
        let key = try RDPRemoteAppIconCacheKey(from: &cursor)
        guard fields.contains(.icon) else {
            guard let icon = iconCache[key] else {
                throw RDPRemoteAppWindowModelError.iconNotCached
            }
            return icon
        }
        let icon = try RDPRemoteAppIcon(from: &cursor)
        // A CacheId of 0xFF says not to keep it, as does any past the sizes agreed on.
        if key.cache < iconCacheSize.caches, key.entry < iconCacheSize.entries {
            iconCache[key] = icon
        }
        return icon
    }

    /// 2.2.1.3.3.2.
    private mutating func applyDesktopOrder(
        _ fields: RDPWindowingOrderFields,
        from cursor: inout ByteCursor
    ) throws -> [RDPRemoteAppEvent] {
        if fields.contains(.desktopNone) {
            isSynchronizing = false
            hasSynchronized = false
            return removeAll() + monitoringChanged(to: false)
        }
        let newActiveWindowID = fields.contains(.desktopActiveWindow) ? try cursor.readLittleEndianUInt32() : nil
        var newOrder: [UInt32]?
        if fields.contains(.desktopZOrder) {
            let count = try cursor.readUInt8()
            newOrder = try (0 ..< count).map { _ in try cursor.readLittleEndianUInt32() }
        }

        var events: [RDPRemoteAppEvent] = []
        if fields.contains(.desktopSyncBegan) {
            isSynchronizing = true
            hasSynchronized = false
            events += removeAll()
        }
        if fields.contains(.desktopHooked) || fields.contains(.desktopSyncBegan) {
            events += monitoringChanged(to: true)
        }
        if fields.contains(.desktopSyncBegan) {
            events.append(.synchronizationBegan)
        }
        if fields.contains(.desktopSyncCompleted) {
            isSynchronizing = false
            hasSynchronized = true
            forgetMovesOfClosedWindows()
            events.append(.synchronizationCompleted)
        }
        if let newOrder {
            windowOrder = newOrder
            events.append(.windowOrderChanged(newOrder.filter { $0 != markerWindowID }))
        }
        if let newActiveWindowID {
            activeWindowID = newActiveWindowID
            let isRemote = entries[newActiveWindowID] != nil && isRemoteWindowInFront(newActiveWindowID)
            events.append(.activeWindowChanged(id: isRemote ? newActiveWindowID : nil))
        }
        return events
    }

    private mutating func monitoringChanged(to isMonitored: Bool) -> [RDPRemoteAppEvent] {
        guard isDesktopMonitored != isMonitored else {
            return []
        }
        isDesktopMonitored = isMonitored
        return [.desktopMonitoringChanged(isMonitored: isMonitored)]
    }

    /// The marker window stands for this device's own windows in the server's order, so only a
    /// window in front of it is to be activated ([MS-RDPERP] 3.2.5.2.9.2).
    private func isRemoteWindowInFront(_ id: UInt32) -> Bool {
        guard id != 0, id != markerWindowID, id != RDPRemoteAppWindow.westonDesktopID else {
            return false
        }
        guard let markerWindowID,
              let marker = windowOrder.firstIndex(of: markerWindowID),
              let window = windowOrder.firstIndex(of: id)
        else {
            return true
        }
        return window < marker
    }

    /// Counts the windows' places from another one of the server's.
    mutating func setPrimaryPlace(_ place: RDPRemoteAppPoint) -> [RDPRemoteAppEvent] {
        let place = place.bounded
        guard place != primaryPlace else {
            return []
        }
        let change = primaryPlace - place
        primaryPlace = place
        return entries.keys.sorted().flatMap { id in
            updateWindow(id) { window, _ in window.origin = window.origin + change }
        }
    }

    // MARK: Moves of the client's own

    /// Takes over where the client told the server to put a window. xrdp moves the window but
    /// never says so (rail_process_window_move in chansrv/rail.c), and until another server does,
    /// an order about something else would put the window back.
    mutating func moveWindow(_ move: RDPRemoteAppWindowMove) -> [RDPRemoteAppEvent] {
        let origin = move.serverOrigin - primaryPlace
        // Kept for a window that is gone too: the server can have left its desktop only for a while.
        unansweredMoves[move.windowID] = move.isRepeated ? nil : move
        guard let entry = entries[move.windowID] else {
            return []
        }
        unansweredMoves[move.windowID]?.previousPlace = entry.serverPlace
        guard entry.window.origin != origin || entry.window.size != move.size else {
            return []
        }
        return updateWindow(move.windowID) { window, placement in
            window.origin = origin
            if window.size != move.size {
                placement.beforeMove = placement.beforeMove ?? .init(
                    size: window.size,
                    visibleRegion: window.visibleRegion,
                    regionShift: placement.regionShift
                )
                window.size = move.size
                window.visibleRegion = [RDPRemoteAppRect(
                    left: 0,
                    top: 0,
                    right: Int32(clamping: move.size.width),
                    bottom: Int32(clamping: move.size.height)
                )]
                placement.regionShift = placement.visibleShift
            }
        }
    }

    /// Takes an order for a window, which was as `known` before, for the answer to the last move of it
    /// when the server has the window elsewhere now.
    private mutating func checkMove(ofWindow id: UInt32, before known: Entry?) {
        guard let entry = entries[id] else {
            return
        }
        if let known {
            let hasOtherFrame = entry.window.style != known.window.style
                || entry.window.showState != known.window.showState
            if hasOtherFrame {
                unansweredMoves[id] = nil
            }
            if hasOtherFrame || entry.window.resizeMargins != known.window.resizeMargins {
                entries[id]?.window.moveMargins = nil
            }
        }
        // Anywhere else, the answer is still to come: Windows Server 2025 listed a window where it had
        // been and moved it 2 seconds later, and after many moves in a row it told one place after the
        // other, with wrong margins in between (observed live).
        let place = entry.serverPlace, told = entry.window.resizeMargins
        guard var move = unansweredMoves[id], entry.window.showState == .normal, place != move.previousPlace else {
            return
        }
        if place == ServerPlace(origin: move.serverOrigin, size: move.size) {
            unansweredMoves[id] = nil
        } else if let margins = move.margins(thatLeadTo: place), told == margins || told == .zero && margins.left <= 32 {
            // The answer to an earlier move can look as if the last lacked a frame, too. When the server
            // tells the frame, it can only lack that.
            entries[id]?.window.moveMargins = margins
            move.margins = margins
            move.isRepeated = true
            moveToRepeat = move
        }
    }

    private mutating func forgetMovesOfClosedWindows() {
        unansweredMoves = unansweredMoves.filter { entries[$0.key] != nil }
    }

    /// The app has told the window to do something else than its last move.
    mutating func forgetMove(ofWindow id: UInt32) {
        unansweredMoves[id] = nil
    }

    // MARK: Channel PDUs

    mutating func setMarkerWindow(_ id: UInt32) -> [RDPRemoteAppEvent] {
        markerWindowID = id
        return entries.removeValue(forKey: id) == nil ? [] : [.windowDeleted(id: id)]
    }

    mutating func setSizeLimits(_ limits: RDPRemoteAppWindow.SizeLimits, ofWindow id: UInt32) -> [RDPRemoteAppEvent] {
        updateWindow(id) { window, _ in window.sizeLimits = limits }
    }

    mutating func setCloaked(_ isCloaked: Bool, window id: UInt32) -> [RDPRemoteAppEvent] {
        updateWindow(id) { window, _ in window.isCloaked = isCloaked }
    }

    mutating func setApplication(
        _ applicationID: String,
        processID: UInt32?,
        processImageName: String?,
        ofWindow id: UInt32
    ) -> [RDPRemoteAppEvent] {
        updateWindow(id) { window, _ in
            window.applicationID = applicationID
            window.processID = processID ?? window.processID
            window.processImageName = processImageName ?? window.processImageName
        }
    }
}

/// A Window Move or Window Snap PDU as the app asked for it.
struct RDPRemoteAppWindowMove: Equatable, Sendable {
    var windowID: UInt32
    /// Counted as the server does, whose monitors can change before the window model has the move.
    var serverOrigin: RDPRemoteAppPoint
    var size: RDPRemoteAppSize
    /// Those the PDU adds to the window's place and size.
    var margins = RDPRemoteAppWindow.ResizeMargins.zero
    var isSnapped = false
    /// Whether it went out before, with other margins.
    var isRepeated = false
    /// Where the server had the window before.
    var previousPlace: RDPRemoteAppWindowModel.ServerPlace?

    /// The margins the move should have had when the server put the window at `place`, or nil when
    /// something else decided on that.
    ///
    /// Windows' unseen frame is as wide on the left and right as below, and has nothing above
    /// (observed live: 7 and 2 pixels). A maximized window's is on all four sides. A program that
    /// keeps to a size of its own, such as a terminal to whole characters, leaves other gaps.
    fileprivate func margins(thatLeadTo place: RDPRemoteAppWindowModel.ServerPlace) -> RDPRemoteAppWindow.ResizeMargins? {
        let left = Int64(place.origin.x) - Int64(serverOrigin.x)
        let top = Int64(place.origin.y) - Int64(serverOrigin.y)
        let right = Int64(size.width) - Int64(place.size.width) - left
        let bottom = Int64(size.height) - Int64(place.size.height) - top
        let width = Int64(margins.left) + left
        guard width == Int64(margins.right) + right, width == Int64(margins.bottom) + bottom,
              Int64(margins.top) + top == 0, let width = UInt32(exactly: width)
        else {
            return nil
        }
        return RDPRemoteAppWindow.ResizeMargins(left: width, right: width, bottom: width)
    }
}

/// What the app did to a window, for the window model to know.
enum RDPRemoteAppWindowAction: Equatable, Sendable {
    case move(RDPRemoteAppWindowMove)
    case command(windowID: UInt32)

    var windowID: UInt32 {
        switch self {
        case let .move(move): move.windowID
        case let .command(windowID): windowID
        }
    }
}

/// How many icons the client keeps for the server to name again ([MS-RDPERP] 2.2.1.1.2).
struct RDPRemoteAppIconCacheSize: Equatable, Sendable {
    var caches: UInt8
    var entries: UInt16

    /// What xrdp offers (libxrdp/xrdp_caps.c) and FreeRDP takes.
    static let maximum = RDPRemoteAppIconCacheSize(caches: 3, entries: 12)
}
