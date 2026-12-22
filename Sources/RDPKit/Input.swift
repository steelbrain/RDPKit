import Foundation
@preconcurrency import NIOCore

public enum RDPPointerButton: CaseIterable, Equatable, Hashable, Sendable {
    case left
    case right
    case middle
    case extended1
    case extended2

    var isExtended: Bool {
        self == .extended1 || self == .extended2
    }

    // PTRFLAGS_BUTTON1-3 (TS_POINTER_EVENT) or PTRXFLAGS_BUTTON1-2 (TS_POINTERX_EVENT).
    var pointerFlag: UInt16 {
        switch self {
        case .left:
            0x1000
        case .right:
            0x2000
        case .middle:
            0x4000
        case .extended1:
            0x0001
        case .extended2:
            0x0002
        }
    }
}

enum RDPPointerFlags {
    static let wheel: UInt16 = 0x0200
    static let horizontalWheel: UInt16 = 0x0400
    static let wheelNegative: UInt16 = 0x0100
    static let wheelRotationMask: UInt16 = 0x01FF
    static let move: UInt16 = 0x0800
    static let down: UInt16 = 0x8000
}

public struct RDPKeyboardScancode: Equatable, Hashable, Sendable {
    public var code: UInt16
    public var isExtended: Bool

    public init(code: UInt16, isExtended: Bool = false) {
        self.code = code
        self.isExtended = isExtended
    }
}

/// A Windows keyboard layout identifier (KLID), such as 0x00000407 for German. The server
/// turns scancodes into characters with this layout, so it should match the local keyboard
/// ([MS-RDPBCGR] 2.2.1.3.2, 2.2.7.1.6).
public struct RDPKeyboardLayout: RawRepresentable, Hashable, Sendable {
    public var rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let unitedStates = RDPKeyboardLayout(rawValue: 0x0000_0409)
}

/// The kind of keyboard the server assumes when it maps scancodes ([MS-RDPBCGR] 2.2.1.3.2).
public struct RDPKeyboardType: RawRepresentable, Hashable, Sendable {
    public var rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// An IBM enhanced (101- or 102-key) keyboard.
    public static let ibmEnhanced = RDPKeyboardType(rawValue: 4)
    /// A Japanese keyboard.
    public static let japanese = RDPKeyboardType(rawValue: 7)
}

/// The keyboard announced in the Client Core Data and again in the Input Capability
/// Set, which SHOULD match ([MS-RDPBCGR] 2.2.1.3.2, 2.2.7.1.6).
struct RDPClientKeyboard: Equatable, Sendable {
    var layout = RDPKeyboardLayout.unitedStates
    var type = RDPKeyboardType.ibmEnhanced
    var subType: UInt32 = 0
    var functionKeyCount: UInt32 = 12
}

public struct RDPToggleKeyFlags: OptionSet, Encodable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let scrollLock = RDPToggleKeyFlags(rawValue: 0x0000_0001)
    public static let numLock = RDPToggleKeyFlags(rawValue: 0x0000_0002)
    public static let capsLock = RDPToggleKeyFlags(rawValue: 0x0000_0004)
    public static let kanaLock = RDPToggleKeyFlags(rawValue: 0x0000_0008)

    private static let names: [(key: Self, name: String)] = [
        (.scrollLock, "scrollLock"),
        (.numLock, "numLock"),
        (.capsLock, "capsLock"),
        (.kanaLock, "kanaLock"),
    ]

    /// The keys' names, for reports.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Self.names.filter { contains($0.key) }.map(\.name))
    }
}

public struct RDPRemotePoint: Equatable, Sendable {
    public var x: UInt16
    public var y: UInt16

    public init(x: UInt16, y: UInt16) {
        self.x = x
        self.y = y
    }
}

public enum RDPSlowPathInputEvent: Equatable, Sendable {
    case synchronize(toggleFlags: RDPToggleKeyFlags)
    case pointerMove(x: UInt16, y: UInt16)
    case pointerButton(button: RDPPointerButton, isDown: Bool, x: UInt16, y: UInt16)
    case verticalWheel(rotation: Int, x: UInt16, y: UInt16)
    case horizontalWheel(rotation: Int, x: UInt16, y: UInt16)
    /// One UTF-16 code unit. Send text as it is typed: Windows 11 apps garble a long burst of
    /// non-ASCII Unicode events sent at once (later characters repeat the last one), even one per PDU.
    case unicode(codeUnit: UInt16, isReleased: Bool)
    case scancode(code: UInt16, flags: UInt16)

    public static func keyboard(
        scancode: RDPKeyboardScancode,
        isReleased: Bool,
        wasDown: Bool = false
    ) -> RDPSlowPathInputEvent {
        var flags: UInt16 = isReleased ? 0x8000 : 0
        if wasDown {
            flags |= 0x4000
        }
        if scancode.isExtended {
            flags |= 0x0100
        }
        return .scancode(code: scancode.code, flags: flags)
    }

    // Slow-path TS_INPUT_EVENT (MS-RDPBCGR 2.2.8.1.1.3.1.1); eventTime is ignored by the server.
    func encoded() -> Data {
        var data = Data()
        data.appendLittleEndianUInt32(0)
        if let pointer = pointerEvent {
            data.appendLittleEndianUInt16(pointer.isExtended ? 0x8002 : 0x8001)
            data.appendLittleEndianUInt16(pointer.flags)
            data.appendLittleEndianUInt16(pointer.x)
            data.appendLittleEndianUInt16(pointer.y)
            return data
        }
        switch self {
        case let .synchronize(toggleFlags):
            data.appendLittleEndianUInt16(0x0000)
            data.appendLittleEndianUInt16(0)
            data.appendLittleEndianUInt32(toggleFlags.rawValue)
        case let .unicode(codeUnit, isReleased):
            data.appendLittleEndianUInt16(0x0005)
            data.appendLittleEndianUInt16(isReleased ? 0x8000 : 0)
            data.appendLittleEndianUInt16(codeUnit)
            data.appendLittleEndianUInt16(0)
        case let .scancode(code, flags):
            data.appendLittleEndianUInt16(0x0004)
            data.appendLittleEndianUInt16(flags)
            data.appendLittleEndianUInt16(code)
            data.appendLittleEndianUInt16(0)
        case .pointerMove, .pointerButton, .verticalWheel, .horizontalWheel:
            break
        }
        return data
    }

    // Fast-path input event (MS-RDPBCGR 2.2.8.1.2.2); nil when the event has no fast-path form.
    var encodedFastPath: Data? {
        var data = Data()
        if let pointer = pointerEvent {
            data.appendUInt8((pointer.isExtended ? 2 : 1) << 5)
            data.appendLittleEndianUInt16(pointer.flags)
            data.appendLittleEndianUInt16(pointer.x)
            data.appendLittleEndianUInt16(pointer.y)
            return data
        }
        switch self {
        case let .synchronize(toggleFlags):
            guard toggleFlags.rawValue <= 0x0F else {
                return nil
            }
            data.appendUInt8(0x60 | UInt8(toggleFlags.rawValue))
        case let .unicode(codeUnit, isReleased):
            data.appendUInt8(0x80 | (isReleased ? 0x01 : 0))
            data.appendLittleEndianUInt16(codeUnit)
        case let .scancode(code, flags):
            // KBDFLAGS_DOWN (0x4000) has no fast-path equivalent and is dropped.
            guard code <= UInt16(UInt8.max),
                  flags & ~UInt16(0xC300) == 0
            else {
                return nil
            }
            var fastPathFlags: UInt8 = 0
            if flags & 0x8000 != 0 {
                fastPathFlags |= 0x01
            }
            if flags & 0x0100 != 0 {
                fastPathFlags |= 0x02
            }
            if flags & 0x0200 != 0 {
                fastPathFlags |= 0x04
            }
            data.appendUInt8(fastPathFlags)
            data.appendUInt8(UInt8(code))
        case .pointerMove, .pointerButton, .verticalWheel, .horizontalWheel:
            break
        }
        return data
    }

    // TS_POINTER_EVENT / TS_POINTERX_EVENT fields shared by the slow- and fast-path encodings.
    private var pointerEvent: (isExtended: Bool, flags: UInt16, x: UInt16, y: UInt16)? {
        switch self {
        case let .pointerMove(x, y):
            (false, RDPPointerFlags.move, x, y)
        case let .pointerButton(button, isDown, x, y):
            (button.isExtended, button.pointerFlag | (isDown ? RDPPointerFlags.down : 0), x, y)
        case let .verticalWheel(rotation, x, y):
            (false, Self.wheelFlags(rotation: rotation, baseFlag: RDPPointerFlags.wheel), x, y)
        case let .horizontalWheel(rotation, x, y):
            (false, Self.wheelFlags(rotation: rotation, baseFlag: RDPPointerFlags.horizontalWheel), x, y)
        case .synchronize, .unicode, .scancode:
            nil
        }
    }

    // The rotation is a 9-bit two's complement value (WheelRotationMask with PTRFLAGS_WHEEL_NEGATIVE).
    // `wheelEventsSplit` keeps sent rotations in range; the clamp only guards direct encoding.
    private static func wheelFlags(rotation: Int, baseFlag: UInt16) -> UInt16 {
        let clamped = min(255, max(-256, rotation))
        return baseFlag | (UInt16(bitPattern: Int16(clamped)) & RDPPointerFlags.wheelRotationMask)
    }

    private static let maximumWheelRotation = 255
    /// Bounds the events one absurd rotation can produce (about 68 notches).
    private static let maximumSplitWheelEventCount = 32

    /// A wheel rotation one event cannot hold, split into several events; other events unchanged.
    var wheelEventsSplit: [RDPSlowPathInputEvent] {
        switch self {
        case let .verticalWheel(rotation, x, y):
            Self.splitWheelRotation(rotation).map { .verticalWheel(rotation: $0, x: x, y: y) }
        case let .horizontalWheel(rotation, x, y):
            Self.splitWheelRotation(rotation).map { .horizontalWheel(rotation: $0, x: x, y: y) }
        default:
            [self]
        }
    }

    private static func splitWheelRotation(_ rotation: Int) -> [Int] {
        let limit = maximumWheelRotation * maximumSplitWheelEventCount
        var remaining = min(limit, max(-limit, rotation))
        var rotations: [Int] = []
        repeat {
            let next = min(maximumWheelRotation, max(-maximumWheelRotation, remaining))
            rotations.append(next)
            remaining -= next
        } while remaining != 0
        return rotations
    }
}

/// Turns scroll deltas into wheel events, carrying fractions of a rotation unit over to the next
/// call so small trackpad deltas add up. One wheel notch is `unitsPerNotch` rotation units.
public struct RDPScrollWheelAccumulator: Sendable {
    public static let unitsPerNotch = 120.0
    /// The rotation units for a point of a precise scroll, such as a trackpad's.
    public static let unitsPerPoint = 10.0

    private var verticalRemainder = 0.0
    private var horizontalRemainder = 0.0

    public init() {}

    /// Wheel events for a scroll as AppKit reports it (`scrollingDeltaX`, `scrollingDeltaY` and
    /// `hasPreciseScrollingDeltas`): how far the content moves, positive down and right, in
    /// points when `isPrecise` and in lines, each a notch, otherwise. The horizontal axis is
    /// negated, since RDP's horizontal rotation is positive to the right.
    public mutating func events(deltaX: Double, deltaY: Double, isPrecise: Bool, at point: RDPRemotePoint) -> [RDPSlowPathInputEvent] {
        let scale = isPrecise ? Self.unitsPerPoint : Self.unitsPerNotch
        return events(vertical: deltaY * scale, horizontal: -deltaX * scale, at: point)
    }

    /// `vertical` is positive for scrolling up and `horizontal` positive for scrolling right, both
    /// in rotation units. `RDPInputSession` splits rotations larger than one event can hold.
    public mutating func events(vertical: Double, horizontal: Double, at point: RDPRemotePoint) -> [RDPSlowPathInputEvent] {
        var events: [RDPSlowPathInputEvent] = []
        if let rotation = Self.wholeRotation(vertical, remainder: &verticalRemainder) {
            events.append(.verticalWheel(rotation: rotation, x: point.x, y: point.y))
        }
        if let rotation = Self.wholeRotation(horizontal, remainder: &horizontalRemainder) {
            events.append(.horizontalWheel(rotation: rotation, x: point.x, y: point.y))
        }
        return events
    }

    private static func wholeRotation(_ units: Double, remainder: inout Double) -> Int? {
        let total = remainder + units
        guard let whole = Int(exactly: total.rounded(.towardZero)) else {
            return nil
        }
        remainder = total - Double(whole)
        return whole == 0 ? nil : whole
    }
}

public struct RDPInputStateTracker: Sendable {
    private var pressedScancodes = Set<RDPKeyboardScancode>()
    private var pressedPointerButtons = Set<RDPPointerButton>()

    public private(set) var lastPointerPoint: RDPRemotePoint?

    public init() {}

    public func isScancodePressed(_ scancode: RDPKeyboardScancode) -> Bool {
        pressedScancodes.contains(scancode)
    }

    public func isPointerButtonPressed(_ button: RDPPointerButton) -> Bool {
        pressedPointerButtons.contains(button)
    }

    public mutating func updatePointerLocation(_ point: RDPRemotePoint) {
        lastPointerPoint = point
    }

    public mutating func pointerMove(to point: RDPRemotePoint) -> RDPSlowPathInputEvent {
        lastPointerPoint = point
        return .pointerMove(x: point.x, y: point.y)
    }

    /// A release without a position (for example outside the viewport) is sent at the last pointer location.
    public mutating func pointerButton(
        _ button: RDPPointerButton,
        isDown: Bool,
        at point: RDPRemotePoint?
    ) -> RDPSlowPathInputEvent? {
        let releasePoint = isDown || !pressedPointerButtons.contains(button) ? nil : lastPointerPoint
        guard let point = point ?? releasePoint else {
            return nil
        }

        lastPointerPoint = point
        if isDown {
            pressedPointerButtons.insert(button)
        } else {
            pressedPointerButtons.remove(button)
        }
        return .pointerButton(button: button, isDown: isDown, x: point.x, y: point.y)
    }

    /// A press of a key already down is a repeat, flagged KBDFLAGS_DOWN (MS-RDPBCGR 2.2.8.1.1.3.1.1.1).
    /// Every press marks the key down, so its release is sent even when the first press the server
    /// sees is an auto-repeat, for example one that arrives after focus returned mid-hold.
    public mutating func keyboard(scancode: RDPKeyboardScancode, isReleased: Bool) -> RDPSlowPathInputEvent {
        if isReleased {
            pressedScancodes.remove(scancode)
            return .keyboard(scancode: scancode, isReleased: true)
        }
        let wasDown = pressedScancodes.insert(scancode).inserted == false
        return .keyboard(scancode: scancode, isReleased: false, wasDown: wasDown)
    }

    /// Releases every tracked key and button, for example when the viewer loses focus.
    public mutating func releasePressedInputs() -> [RDPSlowPathInputEvent] {
        let events = pressedInputEvents(isDown: false)
        pressedPointerButtons.removeAll()
        pressedScancodes.removeAll()
        return events
    }

    /// MS-RDPBCGR 2.2.8.1.1.3.1.1.5: a Synchronize event resets the server key state to all keys up
    /// and SHOULD be followed by key-down events for the keyboard keys and mouse buttons still down.
    public func synchronizationEvents(toggleFlags: RDPToggleKeyFlags = []) -> [RDPSlowPathInputEvent] {
        [.synchronize(toggleFlags: toggleFlags)] + pressedInputEvents(isDown: true)
    }

    private func pressedInputEvents(isDown: Bool) -> [RDPSlowPathInputEvent] {
        var events: [RDPSlowPathInputEvent] = []
        if let lastPointerPoint {
            events += RDPPointerButton.allCases
                .filter(pressedPointerButtons.contains)
                .map { .pointerButton(button: $0, isDown: isDown, x: lastPointerPoint.x, y: lastPointerPoint.y) }
        }
        events += pressedScancodes
            .sorted { ($0.code, $0.isExtended ? 1 : 0) < ($1.code, $1.isExtended ? 1 : 0) }
            .map { .keyboard(scancode: $0, isReleased: !isDown) }
        return events
    }
}

/// TS_INPUT_CAPABILITYSET inputFlags ([MS-RDPBCGR] 2.2.7.1.6).
enum RDPInputCapabilityFlags {
    static let scancodes: UInt16 = 0x0001
    static let mouseExtended: UInt16 = 0x0004
    static let fastPathInput: UInt16 = 0x0008
    static let unicode: UInt16 = 0x0010
    static let fastPathInput2: UInt16 = 0x0020
    static let mouseHorizontalWheel: UInt16 = 0x0100
}

struct RDPClientInputPDU: Equatable, Sendable {
    static let encodedEventByteCount = 12
    static let shareDataHeaderByteCount = 18
    static let inputPayloadHeaderByteCount = 4
    static let maximumEventsPerPDU = max(
        1,
        (
            MCSSendDataRequestPDU.maximumUserDataByteCount
                - shareDataHeaderByteCount
                - inputPayloadHeaderByteCount
        ) / encodedEventByteCount
    )

    var shareID: UInt32
    var events: [RDPSlowPathInputEvent]

    func encodedPDUData(userChannelID: UInt16) -> Data {
        precondition(events.isEmpty == false)
        precondition(events.count <= Self.maximumEventsPerPDU)

        var payload = Data()
        payload.appendLittleEndianUInt16(UInt16(events.count))
        payload.appendLittleEndianUInt16(0)
        for event in events {
            payload.append(event.encoded())
        }

        return rdpShareDataPDUData(
            shareID: shareID,
            pduSource: userChannelID,
            pduType2: 0x1C,
            payload: payload
        )
    }

    func encodedTPKT(userChannelID: UInt16, ioChannelID: UInt16) -> Data {
        MCSSendDataRequestPDU(
            initiator: userChannelID,
            channelID: ioChannelID,
            userData: encodedPDUData(userChannelID: userChannelID)
        ).encodedTPKT()
    }
}

struct RDPFastPathInputPDU: Equatable, Sendable {
    static let maximumEventsPerPDU = 255

    var events: [RDPSlowPathInputEvent]

    func encoded() -> Data? {
        guard !events.isEmpty, events.count <= Self.maximumEventsPerPDU else {
            return nil
        }
        var encodedEvents = Data()
        for event in events {
            guard let encoded = event.encodedFastPath else {
                return nil
            }
            encodedEvents.append(encoded)
        }

        // fpInputHeader carries numEvents only up to 15; otherwise the optional numEvents byte follows the length.
        let usesExplicitEventCount = events.count > 15
        let payloadByteCount = encodedEvents.count + (usesExplicitEventCount ? 1 : 0)
        let usesTwoByteLength = payloadByteCount + 2 >= 128
        let totalByteCount = payloadByteCount + (usesTwoByteLength ? 3 : 2)

        var data = Data()
        let headerEventCount = usesExplicitEventCount ? 0 : UInt8(events.count)
        data.appendUInt8(headerEventCount << 2)
        if usesTwoByteLength {
            data.appendUInt8(0x80 | UInt8((totalByteCount >> 8) & 0x7F))
            data.appendUInt8(UInt8(totalByteCount & 0xFF))
        } else {
            data.appendUInt8(UInt8(totalByteCount))
        }
        if usesExplicitEventCount {
            data.appendUInt8(UInt8(events.count))
        }
        data.append(encodedEvents)
        return data
    }
}

/// The toggle keys a connection's server last said are on, which its input sessions read.
final class RDPKeyboardIndicatorRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: RDPToggleKeyFlags?

    var flags: RDPToggleKeyFlags? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

/// A key, character or button that an input event presses or releases.
enum RDPPressedInput: Hashable {
    /// `prefix` holds KBDFLAGS_EXTENDED and KBDFLAGS_EXTENDED1, which tell keys of one code apart.
    case key(code: UInt16, prefix: UInt16)
    case character(UInt16)
    case button(RDPPointerButton)

    var isAlt: Bool {
        if case .key(code: 0x38, prefix: _) = self {
            return true
        }
        return false
    }

    var isButton: Bool {
        if case .button = self {
            return true
        }
        return false
    }

    /// Orders keys as `RDPInputStateTracker` sends them, by code, ahead of characters and buttons.
    var order: (UInt8, UInt16, UInt16) {
        switch self {
        case let .key(code, prefix): (0, code, prefix)
        case let .character(codeUnit): (1, codeUnit, 0)
        case .button: (2, 0, 0)
        }
    }

    /// The event that releases a key or character; nil for a button, whose release has a position.
    var keyRelease: RDPSlowPathInputEvent? {
        switch self {
        case let .key(code, prefix):
            .scancode(code: code, flags: prefix | 0x8000)
        case let .character(codeUnit):
            .unicode(codeUnit: codeUnit, isReleased: true)
        case .button:
            nil
        }
    }
}

extension RDPSlowPathInputEvent {
    /// What the event presses or releases; nil for one that does neither.
    var press: (input: RDPPressedInput, isDown: Bool)? {
        switch self {
        case let .scancode(code, flags):
            (.key(code: code, prefix: flags & 0x0300), flags & 0x8000 == 0)
        case let .unicode(codeUnit, isReleased):
            (.character(codeUnit), !isReleased)
        case let .pointerButton(button, isDown, _, _):
            (.button(button), isDown)
        case .synchronize, .pointerMove, .verticalWheel, .horizontalWheel:
            nil
        }
    }

    /// A press flagged KBDFLAGS_DOWN: the key was down before it.
    var isRepeatedKey: Bool {
        if case let .scancode(_, flags) = self {
            return flags & 0x4000 != 0
        }
        return false
    }
}

/// What an input session has to send and holds down on the server; used on the event loop.
struct RDPInputQueue {
    /// How long whatever follows a newly pressed Alt key stays behind it.
    ///
    /// Microsoft's `mstsc`, full screen inside the session, sends its server an Alt up of its own when
    /// the next key reaches it before it is done with the Alt: AltGr-Q typed "q" in the session it
    /// showed (issue #21), while the outer session, a windowed `mstsc` and one with `keyboardhook:i:0`
    /// got both. On Windows Server 2025 (26100.1) 7 of 60 such chords kept their Alt without a pause,
    /// and 97 of 100 with this one. The other 3 were chords the network delivered in one piece, and no
    /// longer pause rules that out: RDP does not tell a client when input was taken. Pressing Alt
    /// twice, a pointer move or another key in between, and holding Alt longer did not do instead of a
    /// pause. The Windows key, Ctrl, Shift and Unicode input came through without one, 20 of 20 each.
    static let pauseAfterAlt = TimeAmount.milliseconds(50)

    /// What was sent and has not gone out, one element per `send`, except that a `send` with a
    /// newly pressed Alt is split after it.
    private var waiting = CircularBuffer<[RDPSlowPathInputEvent]>()
    /// Whether an Alt went out less than `pauseAfterAlt` ago.
    private(set) var isPausing = false
    /// What this session's events pressed on the server and have not released.
    private var held: Set<RDPPressedInput> = []
    /// What earlier sessions of the connection left down there, and this one's events have not
    /// pressed or released since.
    private var inherited: Set<RDPPressedInput> = []
    /// The releases of what is down there that came once the server had deactivated the session,
    /// for the next one to send.
    private var droppedReleases: [RDPSlowPathInputEvent] = []
    /// The session that replaced this one.
    private(set) var successor: RDPInputSession?

    mutating func append(_ events: [RDPSlowPathInputEvent]) {
        waiting.append(events)
    }

    /// The next events to go out, nil during a pause or when none wait. Events that end in a
    /// newly pressed Alt start a pause, which `endPause` ends.
    mutating func next() -> [RDPSlowPathInputEvent]? {
        guard !isPausing, let events = waiting.popFirst() else {
            return nil
        }
        for (index, event) in events.enumerated() where noteSending(event) {
            isPausing = true
            if index + 1 < events.count {
                waiting.prepend(Array(events[(index + 1)...]))
            }
            return Array(events[...index])
        }
        return events
    }

    mutating func endPause() {
        isPausing = false
    }

    /// Notes what `event` does to the keys and buttons down on the server, and returns whether it
    /// presses an Alt that was up.
    private mutating func noteSending(_ event: RDPSlowPathInputEvent) -> Bool {
        if case .synchronize = event {
            // It sets every key up ([MS-RDPBCGR] 2.2.8.1.1.3.1.1.5).
            held = held.filter(\.isButton)
            inherited = inherited.filter(\.isButton)
            return false
        }
        guard let (input, isDown) = event.press else {
            return false
        }
        inherited.remove(input)
        guard isDown else {
            held.remove(input)
            return false
        }
        let isNew = held.insert(input).inserted
        return isNew && input.isAlt && !event.isRepeatedKey
    }

    /// Takes everything waiting, which will not go out.
    mutating func takeWaiting() -> [RDPSlowPathInputEvent] {
        defer {
            waiting.removeAll()
        }
        return waiting.flatMap { $0 }
    }

    /// Keeps the releases among `events`, which the deactivated session cannot send.
    mutating func noteDropped(_ events: [RDPSlowPathInputEvent]) {
        droppedReleases = Self.releases(in: droppedReleases + events, of: held.union(inherited))
        noteLostPresses(in: events)
    }

    /// What `events`, which the deactivated session cannot send, press again is this session's from
    /// then on, not for a late release through an earlier one.
    mutating func noteLostPresses(in events: [RDPSlowPathInputEvent]) {
        for case let (input, true)? in events.map(\.press) where inherited.contains(input) {
            inherited.remove(input)
            held.insert(input)
        }
    }

    /// Ends this queue in favour of `successor`'s: what it leaves down on the server, and the
    /// releases of that it could not send.
    mutating func handOver(to successor: RDPInputSession) -> (inputs: Set<RDPPressedInput>, releases: [RDPSlowPathInputEvent]) {
        self.successor = successor
        defer {
            droppedReleases = []
        }
        return (held.union(inherited), droppedReleases)
    }

    mutating func inherit(_ inputs: Set<RDPPressedInput>) {
        inherited = inputs
    }

    /// The releases among `events`, which an earlier session could not send, of what it left down
    /// and this one has not been given a press, release or Synchronize for since, sent or waiting.
    func releases(droppedIn events: [RDPSlowPathInputEvent]) -> [RDPSlowPathInputEvent] {
        var inputs = inherited
        for event in waiting.joined() {
            if case .synchronize = event {
                inputs = inputs.filter(\.isButton)
            } else if let (input, _) = event.press {
                inputs.remove(input)
            }
        }
        return Self.releases(in: events, of: inputs)
    }

    /// A release of each of `inputs` that `events` leave up. A Synchronize sets every key up, and
    /// only the presses after it say which are down ([MS-RDPBCGR] 2.2.8.1.1.3.1.1.5).
    private static func releases(
        in events: [RDPSlowPathInputEvent],
        of inputs: Set<RDPPressedInput>
    ) -> [RDPSlowPathInputEvent] {
        var releases: [(input: RDPPressedInput, event: RDPSlowPathInputEvent)] = []
        for event in events {
            if case .synchronize = event {
                let stillDown = inputs.subtracting(releases.map(\.input)).sorted { $0.order < $1.order }
                releases += stillDown.compactMap { input in input.keyRelease.map { (input, $0) } }
            } else if let (input, isDown) = event.press, inputs.contains(input) {
                releases.removeAll { $0.input == input }
                if !isDown {
                    releases.append((input, event))
                }
            }
        }
        return releases.map(\.event)
    }
}

public final class RDPInputSession: Sendable {
    public let shareID: UInt32
    /// The connection this session belongs to.
    public let connectionContext: RDPConnectionContext
    private let userChannelID: UInt16
    private let ioChannelID: UInt16
    private let channel: Channel
    private let serverInputFlags: UInt16
    private let deactivation = RDPSendCutoff()
    private let queue: NIOLoopBoundBox<RDPInputQueue>
    private let keyboardIndicators: RDPKeyboardIndicatorRecord

    init(
        shareID: UInt32,
        userChannelID: UInt16,
        ioChannelID: UInt16,
        channel: Channel,
        serverInputFlags: UInt16? = nil,
        connectionContext: RDPConnectionContext = RDPConnectionContext(),
        keyboardIndicators: RDPKeyboardIndicatorRecord = RDPKeyboardIndicatorRecord()
    ) {
        self.shareID = shareID
        self.connectionContext = connectionContext
        self.userChannelID = userChannelID
        self.ioChannelID = ioChannelID
        self.channel = channel
        self.serverInputFlags = serverInputFlags ?? 0
        queue = NIOLoopBoundBox.makeBoxSendingValue(RDPInputQueue(), eventLoop: channel.eventLoop)
        self.keyboardIndicators = keyboardIndicators
    }

    /// The toggle keys the server last said are on, in a Set Keyboard Indicators PDU
    /// ([MS-RDPBCGR] 2.2.8.2.1.1), on this connection; nil before one. They can drift from the
    /// client's keyboard, such as when another client of the session or a server setting
    /// changes them, and Caps Lock then types the other case;
    /// ``RDPInputStateTracker/synchronizationEvents(toggleFlags:)`` sets them again. Read from
    /// any thread.
    public var serverToggleKeys: RDPToggleKeyFlags? {
        keyboardIndicators.flags
    }

    /// Whether the server takes Unicode keyboard events (INPUT_FLAG_UNICODE, [MS-RDPBCGR]
    /// 2.2.7.1.6). When it does not, `send` drops `.unicode` events, so text has to go as
    /// scancodes the server's keyboard layout types. Fixed for the session; read from any thread.
    public var supportsUnicodeInput: Bool {
        serverInputFlags & RDPInputCapabilityFlags.unicode != 0
    }

    public func send(_ event: RDPSlowPathInputEvent) {
        send([event])
    }

    /// Drops events the server's Input Capability Set does not allow and uses fast-path input when advertised
    /// (MS-RDPBCGR 2.2.7.1.6, INPUT_FLAG_FASTPATH_INPUT/INPUT_FLAG_FASTPATH_INPUT2). Sends nothing once the
    /// server has deactivated the session; the releases among it of keys and buttons this session left down on
    /// the server go through the connection's next one, and a Synchronize there releases every such key.
    ///
    /// Events go out in the order they were sent, at once but for those behind a newly pressed left or
    /// right Alt: whatever follows it, in the same call or a later one, goes at least 50 ms after it,
    /// since an `mstsc` running full screen in the session loses an Alt that comes together with the
    /// next key. The network can still deliver both together. Each new Alt press so costs up to 50 ms, and Alt chords sent faster than that queue up
    /// and delay everything sent after them, pointer moves too: with one every 30 ms, input falls 20 ms
    /// further behind with each.
    public func send(_ events: [RDPSlowPathInputEvent]) {
        let supportedEvents = Self.supportedEvents(events.flatMap(\.wheelEventsSplit), serverInputFlags: serverInputFlags)
        guard !supportedEvents.isEmpty else {
            return
        }
        channel.eventLoop.execute {
            self.queue.value.append(supportedEvents)
            self.sendWaitingEvents()
        }
    }

    /// After Deactivate All the client MUST stop sending input ([MS-RDPBCGR] 3.2.5.5.1); the
    /// reactivation hands out a new session, which `replace` connects to this one.
    func deactivate() {
        deactivation.cut()
    }

    /// Takes over from the connection's `earlier` session, which is deactivated: releases what that
    /// one left down on the server and could not release, now and whenever a release still comes
    /// through it, as when an application lets go of everything before it switches to this one.
    /// Without that, a key or button would stay down there. Sends nothing when no release was lost.
    func replace(_ earlier: RDPInputSession) {
        channel.eventLoop.execute {
            earlier.sendWaitingEvents()
            let (inputs, releases) = earlier.queue.value.handOver(to: self)
            self.queue.value.inherit(inputs)
            self.sendReleases(droppedIn: releases)
        }
    }

    private func sendReleases(droppedIn events: [RDPSlowPathInputEvent]) {
        let releases = Self.supportedEvents(
            queue.value.releases(droppedIn: events),
            serverInputFlags: serverInputFlags
        )
        guard !releases.isEmpty else {
            return
        }
        queue.value.append(releases)
        sendWaitingEvents()
    }

    /// Sends the events still waiting behind an Alt without their pause, on the event loop: the
    /// client is disconnecting, and what it sent before that still reaches the server.
    func sendWaitingEventsBeforeDisconnect() {
        queue.value.endPause()
        sendWaitingEvents(pausing: false)
    }

    /// Checks the cutoff on the event loop: events sent as Deactivate All arrived, or waiting
    /// behind an Alt, would otherwise go out after the reactivation's Confirm Active, which the
    /// session's thread queues on the same loop once the cutoff is set.
    private func sendWaitingEvents(pausing: Bool = true) {
        guard channel.isActive, !deactivation.isCutOff else {
            let dropped = queue.value.takeWaiting()
            if let successor = queue.value.successor {
                queue.value.noteLostPresses(in: dropped)
                successor.sendReleases(droppedIn: dropped)
            } else {
                queue.value.noteDropped(dropped)
            }
            return
        }
        while let events = queue.value.next() {
            sendNow(events)
            guard queue.value.isPausing else {
                continue
            }
            if pausing {
                channel.eventLoop.scheduleTask(in: RDPInputQueue.pauseAfterAlt) {
                    self.queue.value.endPause()
                    self.sendWaitingEvents()
                }
            } else {
                queue.value.endPause()
            }
        }
    }

    private func sendNow(_ events: [RDPSlowPathInputEvent]) {
        let fastPathFlags = RDPInputCapabilityFlags.fastPathInput | RDPInputCapabilityFlags.fastPathInput2
        guard serverInputFlags & fastPathFlags != 0 else {
            sendSlowPath(events)
            return
        }
        for eventChunk in events.chunked(maximumCount: RDPFastPathInputPDU.maximumEventsPerPDU) {
            if let packet = RDPFastPathInputPDU(events: eventChunk).encoded() {
                sendPacket(packet)
            } else {
                sendSlowPath(eventChunk)
            }
        }
    }

    private func sendSlowPath(_ events: [RDPSlowPathInputEvent]) {
        for eventChunk in events.chunked(maximumCount: RDPClientInputPDU.maximumEventsPerPDU) {
            let packet = RDPClientInputPDU(shareID: shareID, events: eventChunk)
                .encodedTPKT(userChannelID: userChannelID, ioChannelID: ioChannelID)
            sendPacket(packet)
        }
    }

    private func sendPacket(_ packet: Data) {
        var buffer = channel.allocator.buffer(capacity: packet.count)
        buffer.writeBytes(packet)
        channel.writeAndFlush(buffer, promise: nil)
    }

    static func supportedEvents(
        _ events: [RDPSlowPathInputEvent],
        serverInputFlags: UInt16
    ) -> [RDPSlowPathInputEvent] {
        events.filter { event in
            switch event {
            case .unicode:
                serverInputFlags & RDPInputCapabilityFlags.unicode != 0
            case let .pointerButton(button, _, _, _) where button.isExtended:
                serverInputFlags & RDPInputCapabilityFlags.mouseExtended != 0
            case .horizontalWheel:
                serverInputFlags & RDPInputCapabilityFlags.mouseHorizontalWheel != 0
            default:
                true
            }
        }
    }
}

/// Stops a session handed to the app from sending once the server has ended what it sends
/// on; checked from any thread.
final class RDPSendCutoff: @unchecked Sendable {
    private let lock = NSLock()
    private var cutOff = false

    var isCutOff: Bool {
        lock.withLock { cutOff }
    }

    func cut() {
        lock.withLock { cutOff = true }
    }
}

extension Array {
    func chunked(maximumCount: Int) -> [[Element]] {
        stride(from: 0, to: count, by: maximumCount).map {
            Array(self[$0 ..< Swift.min($0 + maximumCount, count)])
        }
    }
}
