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
    }

    private struct OwnMove {
        let move: RDPRemoteAppWindowMove
        /// Whether the client knew the window's resize margins, which the PDU is to include.
        let hadMargins: Bool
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
    /// The client's last move of each window, until the server has placed the window since.
    private var ownMoves: [UInt32: OwnMove] = [:]
    /// A move to send again after the last order: ``checkOwnMove(ofWindow:isPlaced:isBack:)``.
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
            let events = try updateWindow(id) {
                try $0.merge(fields, placement: &$1, primaryPlace: primaryPlace, from: &cursor)
            }
            checkOwnMove(
                ofWindow: id,
                isPlaced: fields.contains(.windowOffset) || fields.contains(.windowSize),
                isBack: false
            )
            return events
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
        var entry = Entry(window: window)
        try entry.window.merge(fields, placement: &entry.placement, primaryPlace: primaryPlace, from: &cursor)
        entries[id] = entry
        if known == nil, !isSynchronizing {
            // Another window with the ID of one that was closed.
            ownMoves[id] = nil
        }
        checkOwnMove(ofWindow: id, isPlaced: true, isBack: known == nil)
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
            ownMoves = ownMoves.filter { entries[$0.key] != nil }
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
        if let placement = entries[move.windowID]?.placement {
            ownMoves[move.windowID] = OwnMove(move: move, hadMargins: placement.hasResizeMargins)
        }
        let origin = move.serverOrigin - primaryPlace
        guard let window = window(move.windowID), window.origin != origin || window.size != move.size else {
            return []
        }
        return updateWindow(move.windowID) { window, placement in
            window.origin = origin
            if window.size != move.size {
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

    /// After an order for a window: whether the client's own move of it is done with, or
    /// ``moveToRepeat``.
    ///
    /// For up to 5 seconds after a client has joined a session, Windows Server 2025 can have the
    /// windows without their resize margins, by which a move then makes a window smaller. The
    /// margins come on their own, or the server leaves the desktop, is back a second or two later
    /// and lists the windows with them. A move from before can also have had no effect (all of it
    /// observed live).
    ///
    /// `isPlaced` says the order had the window's place or size, `isBack` that it lists the window
    /// anew after the server was away.
    private mutating func checkOwnMove(ofWindow id: UInt32, isPlaced: Bool, isBack: Bool) {
        guard let own = ownMoves[id], let entry = entries[id], entry.placement.hasResizeMargins else {
            return
        }
        if isBack || !own.hadMargins {
            ownMoves[id] = nil
            let isThere = entry.placement.origin == own.move.serverOrigin && entry.window.size == own.move.size
            // Otherwise the answer to the move, by which the window is smaller, may still come.
            moveToRepeat = isBack && isThere ? nil : own.move
        } else if isPlaced {
            ownMoves[id] = nil
        }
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

/// A Window Move or Window Snap PDU as the app asked for it, without the resize margins.
struct RDPRemoteAppWindowMove: Equatable, Sendable {
    var windowID: UInt32
    /// Counted as the server does, whose monitors can change before the window model has the move.
    var serverOrigin: RDPRemoteAppPoint
    var size: RDPRemoteAppSize
    var isSnapped = false
}

/// How many icons the client keeps for the server to name again ([MS-RDPERP] 2.2.1.1.2).
struct RDPRemoteAppIconCacheSize: Equatable, Sendable {
    var caches: UInt8
    var entries: UInt16

    /// What xrdp offers (libxrdp/xrdp_caps.c) and FreeRDP takes.
    static let maximum = RDPRemoteAppIconCacheSize(caches: 3, entries: 12)
}
