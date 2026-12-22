import Foundation
import NIOCore
import NIOEmbedded
@testable import RDPKit
import Testing

@Test func pointerMoveInputPDUEncodesSlowPathMouseEvent() {
    let packet = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [.pointerMove(x: 0x1234, y: 0x0056)]
    ).encodedTPKT(userChannelID: 1006, ioChannelID: 1003)

    #expect(packet == hexData("""
    03 00 00 30 02 f0 80 64 00 05 03 eb 70 22
    22 00 17 00 ee 03 ee 03 01 00 00 01 14 00 1c 00 00 00
    01 00 00 00 00 00 00 00 01 80 00 08 34 12 56 00
    """))
}

@Test func fastPathInputPDUEncodesAllSupportedEventFamilies() throws {
    let packet = try #require(RDPFastPathInputPDU(events: [
        .synchronize(toggleFlags: [.capsLock]),
        .pointerMove(x: 0x1234, y: 0x0056),
        .pointerButton(button: .extended1, isDown: true, x: 20, y: 30),
        .unicode(codeUnit: 0x0041, isReleased: true),
        .keyboard(
            scancode: RDPKeyboardScancode(code: 0x004B, isExtended: true),
            isReleased: true
        ),
    ]).encoded())

    #expect(packet == hexData("""
    14 16
    64
    20 00 08 34 12 56 00
    40 01 80 14 00 1e 00
    81 41 00
    03 4b
    """))
}

@Test func fastPathInputPDUUsesExplicitEventCountAboveFifteen() throws {
    let events = Array(
        repeating: RDPSlowPathInputEvent.keyboard(
            scancode: RDPKeyboardScancode(code: 0x001E),
            isReleased: false
        ),
        count: 16
    )
    let packet = try #require(RDPFastPathInputPDU(events: events).encoded())

    #expect(packet.prefix(3) == Data([0x00, 0x23, 0x10]))
    #expect(packet.count == 35)
}

@Test func fastPathInputPDUUsesTwoBytePacketLength() throws {
    let events = Array(
        repeating: RDPSlowPathInputEvent.pointerMove(x: 1, y: 2),
        count: 100
    )
    let packet = try #require(RDPFastPathInputPDU(events: events).encoded())

    #expect(packet.prefix(4) == Data([0x00, 0x82, 0xC0, 0x64]))
    #expect(packet.count == 704)
}

@Test func fastPathInputPDURejectsUnrepresentableScancode() {
    let packet = RDPFastPathInputPDU(events: [
        .scancode(code: 0x0100, flags: 0),
    ]).encoded()

    #expect(packet == nil)
}

@Test func inputSessionUsesFastPathOnlyWhenServerAdvertisesIt() throws {
    let fastChannel = EmbeddedChannel()
    try fastChannel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
    let fastSession = RDPInputSession(
        shareID: 1,
        userChannelID: 1001,
        ioChannelID: 1003,
        channel: fastChannel,
        serverInputFlags: 0x0020
    )
    fastSession.send(.pointerMove(x: 3, y: 4))
    fastChannel.embeddedEventLoop.run()
    var fastBuffer = try #require(try fastChannel.readOutbound(as: ByteBuffer.self))
    let fastBytes = fastBuffer.readBytes(length: fastBuffer.readableBytes)
    let fastPacket = Data(try #require(fastBytes))

    let slowChannel = EmbeddedChannel()
    try slowChannel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
    let slowSession = RDPInputSession(
        shareID: 1,
        userChannelID: 1001,
        ioChannelID: 1003,
        channel: slowChannel,
        serverInputFlags: 0x0001
    )
    slowSession.send(.pointerMove(x: 3, y: 4))
    slowChannel.embeddedEventLoop.run()
    var slowBuffer = try #require(try slowChannel.readOutbound(as: ByteBuffer.self))
    let slowBytes = slowBuffer.readBytes(length: slowBuffer.readableBytes)
    let slowPacket = Data(try #require(slowBytes))

    #expect(fastPacket == Data([0x04, 0x09, 0x20, 0x00, 0x08, 0x03, 0x00, 0x04, 0x00]))
    #expect(slowPacket.first == 0x03)
}

/// After Deactivate All the client MUST stop sending input ([MS-RDPBCGR] 3.2.5.5.1): input
/// that passed the cutoff before it but had not gone out yet is dropped, not written after
/// the reactivation's Confirm Active.
@Test func inputSessionDropsInputQueuedBeforeDeactivation() throws {
    let channel = EmbeddedChannel()
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
    for serverInputFlags: UInt16 in [0x0020, 0x0001] {
        let session = RDPInputSession(
            shareID: 1,
            userChannelID: 1001,
            ioChannelID: 1003,
            channel: channel,
            serverInputFlags: serverInputFlags
        )

        session.send(.pointerMove(x: 3, y: 4))
        session.deactivate()
        channel.embeddedEventLoop.run()

        #expect(try channel.readOutbound(as: ByteBuffer.self) == nil)
    }
    _ = try channel.finish()
}

// MARK: - The pause after Alt

private let leftAlt = RDPKeyboardScancode(code: 0x38)
private let rightAlt = RDPKeyboardScancode(code: 0x38, isExtended: true)
private let f4 = RDPKeyboardScancode(code: 0x3E)

private func down(_ scancode: RDPKeyboardScancode) -> RDPSlowPathInputEvent {
    .keyboard(scancode: scancode, isReleased: false)
}

private func up(_ scancode: RDPKeyboardScancode) -> RDPSlowPathInputEvent {
    .keyboard(scancode: scancode, isReleased: true)
}

/// An input session on an embedded channel, and what it and those that replace it wrote as the
/// events of each PDU.
private struct SentInput {
    let channel = EmbeddedChannel()
    let session: RDPInputSession
    let serverInputFlags: UInt16

    /// `serverInputFlags` takes fast-path input with 0x0020 and only slow-path without it.
    init(serverInputFlags: UInt16) throws {
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
        self.serverInputFlags = serverInputFlags
        session = Self.makeSession(channel: channel, serverInputFlags: serverInputFlags)
    }

    private static func makeSession(channel: EmbeddedChannel, serverInputFlags: UInt16) -> RDPInputSession {
        RDPInputSession(shareID: 1, userChannelID: 1001, ioChannelID: 1003, channel: channel, serverInputFlags: serverInputFlags)
    }

    /// The session a reactivation hands out in place of `earlier`, which it has deactivated, to a
    /// server that then takes `flags`.
    func session(replacing earlier: RDPInputSession, serverInputFlags flags: UInt16? = nil) -> RDPInputSession {
        earlier.deactivate()
        let session = Self.makeSession(channel: channel, serverInputFlags: flags ?? serverInputFlags)
        session.replace(earlier)
        return session
    }

    /// Whether exactly these PDUs, one for each element, were written since the last call, once
    /// `milliseconds` more have passed.
    func wrote(_ pdus: [[RDPSlowPathInputEvent]], after milliseconds: Int64 = 0) throws -> Bool {
        channel.embeddedEventLoop.advanceTime(by: .milliseconds(milliseconds))
        var written: [Data] = []
        while let buffer = try channel.readOutbound(as: ByteBuffer.self) {
            written.append(Data(buffer.readableBytesView))
        }
        return try written == pdus.map { events in
            serverInputFlags & 0x0020 != 0
                ? try #require(RDPFastPathInputPDU(events: events).encoded())
                : RDPClientInputPDU(shareID: 1, events: events).encodedTPKT(userChannelID: 1001, ioChannelID: 1003)
        }
    }
}

private let fastAndSlowPath: [UInt16] = [0x0031, 0x0011]

/// An `mstsc` full screen in the session loses an Alt that comes together with the next key, so
/// whatever follows a newly pressed Alt in the same call goes 50 ms later, in its own PDU.
@Test(arguments: fastAndSlowPath, [leftAlt, rightAlt])
func inputSessionPausesAfterANewlyPressedAlt(serverInputFlags: UInt16, alt: RDPKeyboardScancode) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)

    input.session.send([.pointerMove(x: 3, y: 4), down(alt), down(f4), up(f4), up(alt)])

    #expect(try input.wrote([[.pointerMove(x: 3, y: 4), down(alt)]]))
    #expect(try input.wrote([], after: 49))
    #expect(try input.wrote([[down(f4), up(f4), up(alt)]], after: 1))
    // The pause is over, and Alt is up again: nothing waits.
    input.session.send(down(f4))
    #expect(try input.wrote([[down(f4)]]))
}

/// The pause runs from when Alt went out: keys sent meanwhile wait for what is left of it, in the
/// order and PDUs they were sent in, and one sent later does not wait.
@Test(arguments: fastAndSlowPath)
func inputSessionQueuesLaterSendsBehindThePauseAfterAlt(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)

    input.session.send(down(leftAlt))
    #expect(try input.wrote([[down(leftAlt)]]))
    #expect(try input.wrote([], after: 30))
    input.session.send(down(f4))
    input.session.send([up(f4), .pointerMove(x: 3, y: 4)])
    #expect(try input.wrote([], after: 19))
    #expect(try input.wrote([[down(f4)], [up(f4), .pointerMove(x: 3, y: 4)]], after: 1))

    // Alt let go and pressed again is a new press.
    input.session.send(up(leftAlt))
    input.session.send([down(leftAlt), down(f4)])
    #expect(try input.wrote([[up(leftAlt)], [down(leftAlt)]]))
    #expect(try input.wrote([], after: 49))
    #expect(try input.wrote([[down(f4)]], after: 1))
    input.session.send(up(f4))
    #expect(try input.wrote([[up(f4)]]))
}

/// Only an Alt that was up pauses: not one held, repeated or released, and no other modifier. A
/// repeat, which KBDFLAGS_DOWN flags, says the key was down even if this session never pressed it.
@Test(arguments: fastAndSlowPath)
func inputSessionSendsAtOnceWithoutANewlyPressedAlt(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    let otherModifiers = [
        RDPKeyboardScancode(code: 0x1D), RDPKeyboardScancode(code: 0x2A), RDPKeyboardScancode(code: 0x5B, isExtended: true),
    ]
    let chord = otherModifiers.map(down) + [down(f4), up(f4)] + otherModifiers.map(up) + [
        .unicode(codeUnit: 0x40, isReleased: false), .unicode(codeUnit: 0x40, isReleased: true),
    ]
    input.session.send(chord)
    #expect(try input.wrote([chord]))

    input.session.send(down(leftAlt))
    #expect(try input.wrote([[down(leftAlt)]], after: 50))
    let withAltHeld = [
        down(leftAlt), .keyboard(scancode: leftAlt, isReleased: false, wasDown: true), down(f4), up(f4), up(leftAlt), down(f4),
    ]
    input.session.send(withAltHeld)
    #expect(try input.wrote([withAltHeld]))

    let repeated: [RDPSlowPathInputEvent] = [.keyboard(scancode: rightAlt, isReleased: false, wasDown: true), down(f4)]
    input.session.send(repeated)
    #expect(try input.wrote([repeated]))
}

/// A Synchronize sets the server's keys up ([MS-RDPBCGR] 2.2.8.1.1.3.1.1.5), so an Alt pressed
/// again after it is a new press; each of two Alts pressed together gets its own pause.
@Test(arguments: fastAndSlowPath)
func inputSessionPausesAfterAnAltPressedAgainOrWithAnother(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    input.session.send(down(leftAlt))
    #expect(try input.wrote([[down(leftAlt)]], after: 50))

    input.session.send([.synchronize(toggleFlags: .numLock), down(leftAlt), down(rightAlt), down(f4)])
    input.session.send(up(f4))

    #expect(try input.wrote([[.synchronize(toggleFlags: .numLock), down(leftAlt)]]))
    #expect(try input.wrote([[down(rightAlt)]], after: 50))
    #expect(try input.wrote([], after: 49))
    // The rest of the call the second Alt split still goes ahead of the call after it.
    #expect(try input.wrote([[down(f4)], [up(f4)]], after: 1))
}

/// Input still waiting behind an Alt when the server deactivates the session is dropped
/// ([MS-RDPBCGR] 3.2.5.5.1), as is input waiting when the connection closes.
@Test(arguments: fastAndSlowPath)
func inputSessionDropsInputWaitingBehindAltOnceDeactivatedOrClosed(serverInputFlags: UInt16) throws {
    let deactivated = try SentInput(serverInputFlags: serverInputFlags)
    deactivated.session.send([down(leftAlt), down(f4)])
    #expect(try deactivated.wrote([[down(leftAlt)]]))
    deactivated.session.deactivate()
    #expect(try deactivated.wrote([], after: 100))

    let closed = try SentInput(serverInputFlags: serverInputFlags)
    closed.session.send([down(leftAlt), down(f4)])
    #expect(try closed.wrote([[down(leftAlt)]]))
    closed.channel.close(promise: nil)
    #expect(try closed.wrote([], after: 100))
}

private let leftControl = RDPKeyboardScancode(code: 0x1D)
private let leftShift = RDPKeyboardScancode(code: 0x2A)

/// A chord cut off by a Deactivate All in its pause leaves Ctrl and Alt down on the server, and an
/// application that sends whole chords holds nothing it could release. The next session releases
/// them before anything else, but not the F4 the server never saw go down.
@Test(arguments: fastAndSlowPath)
func inputSessionReleasesWhatAnEarlierOneCouldNot(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    input.session.send([down(leftControl), down(leftAlt), down(f4), up(f4), up(leftAlt), up(leftControl)])
    #expect(try input.wrote([[down(leftControl), down(leftAlt)]]))

    let next = input.session(replacing: input.session)
    next.send(down(f4))

    #expect(try input.wrote([[up(leftAlt), up(leftControl)], [down(f4)]]))
    #expect(try input.wrote([], after: 100))
}

/// A key still held through a reactivation is not released, nor anything else sent for it: not
/// when only presses were lost, nor when it was let go and pressed again meanwhile.
@Test(arguments: fastAndSlowPath)
func inputSessionSendsNothingNewWhenNoReleaseWasLost(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    input.session.send([down(leftControl), .pointerButton(button: .left, isDown: true, x: 3, y: 4), down(leftAlt), down(f4)])
    #expect(try input.wrote([[down(leftControl), .pointerButton(button: .left, isDown: true, x: 3, y: 4), down(leftAlt)]]))
    input.session.deactivate()
    input.session.send([up(leftControl), down(leftControl), .pointerMove(x: 5, y: 6)])

    let next = input.session(replacing: input.session)
    #expect(try input.wrote([], after: 100))

    // They are let go through the next session then, as they would be anyway.
    next.send([up(leftAlt), up(leftControl)])
    #expect(try input.wrote([[up(leftAlt), up(leftControl)]]))
}

/// A release that comes through the earlier session once it is deactivated goes through the next
/// one, also after that one exists: a view lets go of everything through the session it had before
/// it switches, and never sends the release again. It goes once, and not for what the next session
/// has itself pressed or a Synchronize has set up since.
@Test(arguments: fastAndSlowPath)
func inputSessionPassesOnReleasesThatComeThroughAnEarlierOne(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    let release = RDPSlowPathInputEvent.pointerButton(button: .left, isDown: false, x: 5, y: 6)
    let pressed: [RDPSlowPathInputEvent] = [
        .pointerButton(button: .left, isDown: true, x: 3, y: 4), .unicode(codeUnit: 0x40, isReleased: false),
        down(leftControl), down(leftShift), down(f4),
    ]
    input.session.send(pressed)
    #expect(try input.wrote([pressed]))
    input.session.deactivate()
    input.session.send(.unicode(codeUnit: 0x40, isReleased: true))

    // Through two reactivations, the second as the first session still holds the button.
    let second = input.session(replacing: input.session)
    #expect(try input.wrote([[.unicode(codeUnit: 0x40, isReleased: true)]]))
    let third = input.session(replacing: second)
    third.send(down(f4))
    #expect(try input.wrote([[down(f4)]]))

    third.send(down(leftAlt))
    #expect(try input.wrote([[down(leftAlt)]]))
    input.session.send([release, up(f4), .pointerMove(x: 5, y: 6)])
    input.session.send(release)
    #expect(try input.wrote([[release]], after: 50))

    // One that waits behind an Alt as the server deactivates that session too goes on again.
    third.send([up(leftAlt), down(leftAlt)])
    input.session.send(up(leftControl))
    #expect(try input.wrote([[up(leftAlt), down(leftAlt)]]))
    let fourth = input.session(replacing: third)
    #expect(try input.wrote([[up(leftControl)]]))

    fourth.send(.synchronize(toggleFlags: .numLock))
    input.session.send(up(leftShift))
    #expect(try input.wrote([[.synchronize(toggleFlags: .numLock)]], after: 100))
}

/// What waits behind an Alt in the next session counts as sent there: a release through the earlier
/// one of a key that the next is about to press, release or synchronize is not passed on.
@Test(arguments: fastAndSlowPath, [
    [down(leftControl)],
    [up(leftControl)],
    [.synchronize(toggleFlags: .numLock), down(leftControl)],
    [.synchronize(toggleFlags: .numLock)],
])
func inputSessionPassesOnNoReleaseOfWhatWaitsInTheNextOne(
    serverInputFlags: UInt16,
    waiting: [RDPSlowPathInputEvent]
) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    input.session.send(down(leftControl))
    #expect(try input.wrote([[down(leftControl)]]))
    let next = input.session(replacing: input.session)
    next.send([down(leftAlt)] + waiting)
    #expect(try input.wrote([[down(leftAlt)]]))

    input.session.send(up(leftControl))

    #expect(try input.wrote([waiting], after: 50))
}

/// A key pressed again in the next session stays down also when that press is lost, as the server
/// deactivated that session too: a release through the first one is of the earlier press. Whether
/// a third session has replaced the second by then makes no difference.
@Test(arguments: fastAndSlowPath, [true, false])
func inputSessionPassesOnNoReleaseOfWhatTheNextOnePressedInVain(serverInputFlags: UInt16, isReplacedFirst: Bool) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    input.session.send(down(leftControl))
    #expect(try input.wrote([[down(leftControl)]]))
    let second = input.session(replacing: input.session)
    second.deactivate()
    let early = isReplacedFirst ? input.session(replacing: second) : nil
    second.send(down(leftControl))
    input.session.send(up(leftControl))

    let third = early ?? input.session(replacing: second)
    #expect(try input.wrote([]))
    third.send(up(leftControl))
    #expect(try input.wrote([[up(leftControl)]]))
}

/// A Synchronize sets every key up, so one that a deactivated session cannot send releases what it
/// left down but for the keys pressed again after it, and not the mouse button, which keeps its own
/// release. An application may let go of its keys with nothing else.
@Test(arguments: fastAndSlowPath)
func inputSessionReleasesTheKeysALostSynchronizeSetsUp(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    let pressed: [RDPSlowPathInputEvent] = [
        .pointerButton(button: .left, isDown: true, x: 3, y: 4), .unicode(codeUnit: 0x40, isReleased: false),
        down(leftControl), down(leftShift), down(f4), down(rightAlt),
    ]
    input.session.send(pressed)
    #expect(try input.wrote([pressed]))
    input.session.deactivate()
    input.session.send([up(leftShift), .synchronize(toggleFlags: .numLock), down(leftControl), down(f4)])

    let next = input.session(replacing: input.session)
    #expect(try input.wrote([[up(leftShift), up(rightAlt), .unicode(codeUnit: 0x40, isReleased: true)]]))

    // One that comes once the next session exists does the same, and releases no key twice.
    input.session.send([up(f4), .synchronize(toggleFlags: .numLock)])
    #expect(try input.wrote([[up(f4), up(leftControl)]]))
    next.send(.pointerButton(button: .left, isDown: false, x: 5, y: 6))
    #expect(try input.wrote([[.pointerButton(button: .left, isDown: false, x: 5, y: 6)]]))
}

/// A Synchronize sets keys up, not mouse buttons, so a button held through one, sent by the session
/// that pressed it or by the next, is still released when its release is lost.
@Test(arguments: fastAndSlowPath)
func inputSessionReleasesAButtonHeldThroughASynchronize(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    let press = RDPSlowPathInputEvent.pointerButton(button: .left, isDown: true, x: 3, y: 4)
    let release = RDPSlowPathInputEvent.pointerButton(button: .left, isDown: false, x: 5, y: 6)
    let synchronize = RDPSlowPathInputEvent.synchronize(toggleFlags: .numLock)
    input.session.send([press, synchronize])
    #expect(try input.wrote([[press, synchronize]]))
    let second = input.session(replacing: input.session)
    second.send(synchronize)
    #expect(try input.wrote([[synchronize]]))

    // One waiting behind an Alt changes that no more than one that went out.
    second.send([down(leftAlt), synchronize])
    #expect(try input.wrote([[down(leftAlt)]]))
    input.session.send(release)

    #expect(try input.wrote([[synchronize], [release]], after: 50))
}

/// A release goes through the next session only if the server still takes such events: one that no
/// longer takes Unicode gets the key's release but not the character's.
@Test(arguments: fastAndSlowPath)
func inputSessionPassesOnOnlyReleasesTheServerStillTakes(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    let pressed: [RDPSlowPathInputEvent] = [
        .unicode(codeUnit: 0x40, isReleased: false), .unicode(codeUnit: 0x41, isReleased: false), down(leftControl), down(f4),
    ]
    input.session.send(pressed)
    #expect(try input.wrote([pressed]))
    input.session.deactivate()
    input.session.send([.unicode(codeUnit: 0x40, isReleased: true), up(f4)])

    _ = input.session(replacing: input.session, serverInputFlags: serverInputFlags & ~RDPInputCapabilityFlags.unicode)
    #expect(try input.wrote([[up(f4)]]))
    // Also those a lost Synchronize stands for.
    input.session.send(.synchronize(toggleFlags: .numLock))
    #expect(try input.wrote([[up(leftControl)]]))
}

/// A client that disconnects during the pause still sends what it had sent before, without it.
@Test(arguments: fastAndSlowPath)
func inputSessionSendsInputWaitingBehindAltBeforeDisconnecting(serverInputFlags: UInt16) throws {
    let input = try SentInput(serverInputFlags: serverInputFlags)
    input.session.send([down(leftAlt), down(f4), up(f4), up(leftAlt)])
    input.session.send([down(rightAlt), up(rightAlt)])
    #expect(try input.wrote([[down(leftAlt)]]))

    input.session.sendWaitingEventsBeforeDisconnect()

    #expect(try input.wrote([[down(f4), up(f4), up(leftAlt)], [down(rightAlt)], [up(rightAlt)]]))
    #expect(try input.wrote([], after: 100))
}

@Test func inputPDUChunksOversizedEventBatches() {
    let maximumEventsPerPDU = RDPClientInputPDU.maximumEventsPerPDU
    let events = Array(
        repeating: RDPSlowPathInputEvent.pointerMove(x: 0, y: 0),
        count: maximumEventsPerPDU + 1
    )

    let chunks = events.chunked(maximumCount: maximumEventsPerPDU)

    #expect(chunks.map(\.count) == [maximumEventsPerPDU, 1])
    for chunk in chunks {
        let userData = RDPClientInputPDU(shareID: 0x0001_03EE, events: chunk)
            .encodedPDUData(userChannelID: 1006)
        #expect(userData.count <= MCSSendDataRequestPDU.maximumUserDataByteCount)
    }
}

@Test func inputPDUChunksEmptyEventBatchesToNoPDUs() {
    #expect([RDPSlowPathInputEvent]().chunked(maximumCount: RDPClientInputPDU.maximumEventsPerPDU).isEmpty)
}

@Test func pointerButtonInputPDUEncodesDownAndReleaseEvents() {
    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [
            .pointerButton(button: .left, isDown: true, x: 20, y: 30),
            .pointerButton(button: .left, isDown: false, x: 20, y: 30),
        ]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(24) == hexData("""
    00 00 00 00 01 80 00 90 14 00 1e 00
    00 00 00 00 01 80 00 10 14 00 1e 00
    """))
}

@Test func extendedPointerButtonInputPDUEncodesMouseXEvents() {
    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [
            .pointerButton(button: .extended1, isDown: true, x: 20, y: 30),
            .pointerButton(button: .extended2, isDown: false, x: 21, y: 31),
        ]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(24) == hexData("""
    00 00 00 00 02 80 01 80 14 00 1e 00
    00 00 00 00 02 80 02 00 15 00 1f 00
    """))
}

@Test func wheelInputPDUEncodesVerticalAndHorizontalEvents() {
    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [
            .verticalWheel(rotation: 120, x: 20, y: 30),
            .horizontalWheel(rotation: -120, x: 20, y: 30),
        ]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(24) == hexData("""
    00 00 00 00 01 80 78 02 14 00 1e 00
    00 00 00 00 01 80 88 05 14 00 1e 00
    """))
}

@Test func wheelInputPDUClampsToSignedNineBitRotationMask() {
    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [
            .verticalWheel(rotation: 600, x: 20, y: 30),
            .verticalWheel(rotation: -600, x: 20, y: 30),
            .horizontalWheel(rotation: -1, x: 20, y: 30),
        ]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(36) == hexData("""
    00 00 00 00 01 80 ff 02 14 00 1e 00
    00 00 00 00 01 80 00 03 14 00 1e 00
    00 00 00 00 01 80 ff 05 14 00 1e 00
    """))
}

@Test func wheelRotationsBeyondOneEventSplitIntoSeveralEvents() {
    #expect(RDPSlowPathInputEvent.verticalWheel(rotation: -600, x: 1, y: 2).wheelEventsSplit == [
        .verticalWheel(rotation: -255, x: 1, y: 2),
        .verticalWheel(rotation: -255, x: 1, y: 2),
        .verticalWheel(rotation: -90, x: 1, y: 2),
    ])
    #expect(RDPSlowPathInputEvent.horizontalWheel(rotation: 255, x: 1, y: 2).wheelEventsSplit == [
        .horizontalWheel(rotation: 255, x: 1, y: 2),
    ])
    #expect(RDPSlowPathInputEvent.verticalWheel(rotation: .max, x: 1, y: 2).wheelEventsSplit.count == 32)
    #expect(RDPSlowPathInputEvent.pointerMove(x: 1, y: 2).wheelEventsSplit == [.pointerMove(x: 1, y: 2)])
}

@Test func scrollWheelAccumulatorCarriesFractionalRotations() {
    var accumulator = RDPScrollWheelAccumulator()
    let point = RDPRemotePoint(x: 10, y: 20)

    #expect(accumulator.events(vertical: 0.6, horizontal: 0, at: point).isEmpty)
    #expect(accumulator.events(vertical: 0.6, horizontal: -600, at: point) == [
        .verticalWheel(rotation: 1, x: 10, y: 20),
        .horizontalWheel(rotation: -600, x: 10, y: 20),
    ])
    #expect(accumulator.events(vertical: .nan, horizontal: .infinity, at: point).isEmpty)
    #expect(accumulator.events(vertical: 0.8, horizontal: 0, at: point) == [.verticalWheel(rotation: 1, x: 10, y: 20)])
}

/// A line is a notch and a point of a precise scroll a twelfth of one; content moving right is
/// a scroll to the left, so the horizontal axis is negated.
@Test func scrollWheelAccumulatorScalesAppKitScrollDeltas() {
    var accumulator = RDPScrollWheelAccumulator()
    let point = RDPRemotePoint(x: 10, y: 20)

    #expect(accumulator.events(deltaX: 1, deltaY: 1, isPrecise: false, at: point) == [
        .verticalWheel(rotation: 120, x: 10, y: 20),
        .horizontalWheel(rotation: -120, x: 10, y: 20),
    ])
    #expect(accumulator.events(deltaX: -0.5, deltaY: 2, isPrecise: true, at: point) == [
        .verticalWheel(rotation: 20, x: 10, y: 20),
        .horizontalWheel(rotation: 5, x: 10, y: 20),
    ])
    // Fractions of a unit still carry over.
    #expect(accumulator.events(deltaX: 0, deltaY: -0.05, isPrecise: true, at: point).isEmpty)
    #expect(accumulator.events(deltaX: 0, deltaY: -0.05, isPrecise: true, at: point) == [.verticalWheel(rotation: -1, x: 10, y: 20)])
}

@Test func inputSessionDropsHorizontalWheelWithoutServerCapability() {
    let events: [RDPSlowPathInputEvent] = [
        .verticalWheel(rotation: 120, x: 20, y: 30),
        .horizontalWheel(rotation: 120, x: 20, y: 30),
        .pointerMove(x: 21, y: 31),
    ]

    #expect(RDPInputSession.supportedEvents(events, serverInputFlags: 0) == [
        .verticalWheel(rotation: 120, x: 20, y: 30),
        .pointerMove(x: 21, y: 31),
    ])
    #expect(RDPInputSession.supportedEvents(events, serverInputFlags: 0x0001) == [
        .verticalWheel(rotation: 120, x: 20, y: 30),
        .pointerMove(x: 21, y: 31),
    ])
    #expect(RDPInputSession.supportedEvents(events, serverInputFlags: 0x0100) == events)
}

@Test func inputSessionDropsUnicodeAndExtendedMouseWithoutServerCapabilities() {
    let events: [RDPSlowPathInputEvent] = [
        .keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: false),
        .unicode(codeUnit: 0x0041, isReleased: false),
        .pointerButton(button: .left, isDown: true, x: 20, y: 30),
        .pointerButton(button: .extended1, isDown: true, x: 20, y: 30),
    ]

    #expect(RDPInputSession.supportedEvents(events, serverInputFlags: 0) == [
        .keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: false),
        .pointerButton(button: .left, isDown: true, x: 20, y: 30),
    ])
    #expect(RDPInputSession.supportedEvents(events, serverInputFlags: 0x0001) == [
        .keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: false),
        .pointerButton(button: .left, isDown: true, x: 20, y: 30),
    ])
    #expect(RDPInputSession.supportedEvents(events, serverInputFlags: 0x0015) == events)
}

/// INPUT_FLAG_UNICODE (0x0010) tells an app whether `.unicode` events reach the server.
@Test func inputSessionReportsWhetherTheServerTakesUnicode() throws {
    func session(serverInputFlags: UInt16?) throws -> RDPInputSession {
        let channel = EmbeddedChannel()
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
        return RDPInputSession(
            shareID: 1,
            userChannelID: 1001,
            ioChannelID: 1003,
            channel: channel,
            serverInputFlags: serverInputFlags
        )
    }

    #expect(try session(serverInputFlags: 0x0035).supportsUnicodeInput)
    #expect(try session(serverInputFlags: 0x0010).supportsUnicodeInput)
    #expect(try session(serverInputFlags: 0x0025).supportsUnicodeInput == false)
    #expect(try session(serverInputFlags: nil).supportsUnicodeInput == false)
}

@Test func synchronizeInputPDUEncodesToggleFlags() {
    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [
            .synchronize(toggleFlags: [.numLock, .capsLock]),
        ]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(12) == hexData("""
    00 00 00 00 00 00 00 00 06 00 00 00
    """))
}

@Test func unicodeInputPDUEncodesDownAndReleaseCodeUnits() {
    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [
            .unicode(codeUnit: 0x0041, isReleased: false),
            .unicode(codeUnit: 0x0041, isReleased: true),
        ]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(24) == hexData("""
    00 00 00 00 05 00 00 00 41 00 00 00
    00 00 00 00 05 00 00 80 41 00 00 00
    """))
}

@Test func keyboardScancodeInputPDUEncodesPressAndReleaseFlags() {
    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [
            .keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: false),
            .keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: true),
        ]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(24) == hexData("""
    00 00 00 00 04 00 00 00 1c 00 00 00
    00 00 00 00 04 00 00 80 1c 00 00 00
    """))
}

@Test func keyboardScancodeInputPDUEncodesExtendedFlag() {
    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [
            .keyboard(scancode: RDPKeyboardScancode(code: 0x004B, isExtended: true), isReleased: false),
            .keyboard(scancode: RDPKeyboardScancode(code: 0x004B, isExtended: true), isReleased: true),
        ]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(24) == hexData("""
    00 00 00 00 04 00 00 01 4b 00 00 00
    00 00 00 00 04 00 00 81 4b 00 00 00
    """))
}

@Test func keyboardRepeatInputPDUEncodesWasDownFlag() {
    var tracker = RDPInputStateTracker()
    let scancode = RDPKeyboardScancode(code: 0x001E)
    _ = tracker.keyboard(scancode: scancode, isReleased: false)
    let repeatEvent = tracker.keyboard(scancode: scancode, isReleased: false)

    let data = RDPClientInputPDU(
        shareID: 0x0001_03EE,
        events: [repeatEvent]
    ).encodedPDUData(userChannelID: 1006)

    #expect(data.suffix(12) == hexData("""
    00 00 00 00 04 00 00 40 1e 00 00 00
    """))
    #expect(tracker.releasePressedInputs() == [
        .keyboard(scancode: scancode, isReleased: true),
    ])
}

@Test func inputStateTrackerUsesLastPointerPointForButtonRelease() {
    var tracker = RDPInputStateTracker()

    let downEvent = tracker.pointerButton(.left, isDown: true, at: RDPRemotePoint(x: 20, y: 30))
    let upEvent = tracker.pointerButton(.left, isDown: false, at: nil)

    #expect(downEvent == .pointerButton(button: .left, isDown: true, x: 20, y: 30))
    #expect(upEvent == .pointerButton(button: .left, isDown: false, x: 20, y: 30))
    #expect(tracker.isPointerButtonPressed(.left) == false)
}

@Test func inputStateTrackerIgnoresUnpositionedPointerPress() {
    var tracker = RDPInputStateTracker()

    let event = tracker.pointerButton(.left, isDown: true, at: nil)

    #expect(event == nil)
    #expect(tracker.isPointerButtonPressed(.left) == false)
}

@Test func inputStateTrackerReleasesPressedInputsInStableOrder() {
    var tracker = RDPInputStateTracker()
    let point = RDPRemotePoint(x: 40, y: 50)

    _ = tracker.pointerButton(.right, isDown: true, at: point)
    _ = tracker.pointerButton(.left, isDown: true, at: point)
    _ = tracker.pointerButton(.middle, isDown: true, at: point)
    _ = tracker.keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: false)
    _ = tracker.keyboard(scancode: RDPKeyboardScancode(code: 0x004B, isExtended: true), isReleased: false)

    #expect(tracker.releasePressedInputs() == [
        .pointerButton(button: .left, isDown: false, x: 40, y: 50),
        .pointerButton(button: .right, isDown: false, x: 40, y: 50),
        .pointerButton(button: .middle, isDown: false, x: 40, y: 50),
        .keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: true),
        .keyboard(scancode: RDPKeyboardScancode(code: 0x004B, isExtended: true), isReleased: true),
    ])
    #expect(tracker.releasePressedInputs().isEmpty)
}

@Test func inputStateTrackerFlagsRepeatsAndReleasesTheKeyOnce() {
    var tracker = RDPInputStateTracker()
    let scancode = RDPKeyboardScancode(code: 0x001E)

    // The first press the server sees may be an auto-repeat, for example after focus returned
    // mid-hold; it is a plain press, and the key is tracked so its release is sent.
    #expect(tracker.keyboard(scancode: scancode, isReleased: false) == .keyboard(scancode: scancode, isReleased: false))
    #expect(
        tracker.keyboard(scancode: scancode, isReleased: false)
            == .keyboard(scancode: scancode, isReleased: false, wasDown: true)
    )
    #expect(tracker.isScancodePressed(scancode))
    #expect(tracker.keyboard(scancode: scancode, isReleased: true) == .keyboard(scancode: scancode, isReleased: true))
    #expect(tracker.isScancodePressed(scancode) == false)
    #expect(tracker.releasePressedInputs().isEmpty)
}

@Test func inputStateTrackerBuildsSynchronizationSequenceForPressedInputs() {
    var tracker = RDPInputStateTracker()
    let point = RDPRemotePoint(x: 40, y: 50)

    _ = tracker.pointerButton(.right, isDown: true, at: point)
    _ = tracker.pointerButton(.left, isDown: true, at: point)
    _ = tracker.keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: false)
    _ = tracker.keyboard(scancode: RDPKeyboardScancode(code: 0x004B, isExtended: true), isReleased: false)

    #expect(tracker.synchronizationEvents(toggleFlags: [.capsLock]) == [
        .synchronize(toggleFlags: [.capsLock]),
        .pointerButton(button: .left, isDown: true, x: 40, y: 50),
        .pointerButton(button: .right, isDown: true, x: 40, y: 50),
        .keyboard(scancode: RDPKeyboardScancode(code: 0x001C), isReleased: false),
        .keyboard(scancode: RDPKeyboardScancode(code: 0x004B, isExtended: true), isReleased: false),
    ])
}

@Test func fastPathInputPDUEncodesSignedWheelRotation() throws {
    let packet = try #require(RDPFastPathInputPDU(events: [
        .verticalWheel(rotation: 120, x: 20, y: 30),
        .horizontalWheel(rotation: -120, x: 20, y: 30),
    ]).encoded())

    #expect(packet == hexData("""
    08 10
    20 78 02 14 00 1e 00
    20 88 05 14 00 1e 00
    """))
}

@Test func inputSessionFallsBackToSlowPathForEventsWithoutFastPathForm() throws {
    let channel = EmbeddedChannel()
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 3389)).wait()
    let session = RDPInputSession(
        shareID: 1,
        userChannelID: 1001,
        ioChannelID: 1003,
        channel: channel,
        serverInputFlags: 0x0008
    )

    session.send(.scancode(code: 0x0100, flags: 0))
    channel.embeddedEventLoop.run()
    var buffer = try #require(try channel.readOutbound(as: ByteBuffer.self))

    #expect(buffer.readInteger(as: UInt8.self) == 0x03)
}

/// The report keeps the toggle keys of the server's latest Set Keyboard Indicators PDU
/// ([MS-RDPBCGR] 2.2.8.2.1.1), so a client can set them again when they drift.
@Test func reportKeepsTheServersLatestKeyboardIndicators() throws {
    func setKeyboardIndicators(_ flags: UInt16) -> Data {
        var payload = Data()
        payload.appendLittleEndianUInt16(0) // UnitId
        payload.appendLittleEndianUInt16(flags) // LedFlags
        return KRdpCapture.ioPacket(KRdpCapture.shareData(pduType2: 0x29, payload: payload))
    }
    let liveReport = RDPLiveConnectionReport()
    let inputSession = Locked<RDPInputSession?>(nil)
    let atInputReady = Locked<RDPToggleKeyFlags??>(nil)

    let run = try KRdpCapture.run(
        appending: [
            setKeyboardIndicators(0x0004),
            setKeyboardIndicators(0x0006),
            KRdpCapture.emptyGraphicsFrame(id: 1),
        ],
        frameCaptureLimit: 2,
        onInputReady: { session in
            inputSession.withLock { $0 = session }
            atInputReady.withLock { $0 = .some(session.serverToggleKeys) }
        },
        liveReport: liveReport
    )

    #expect(run.report.error == nil)
    #expect(run.report.rdpKeyboardIndicators == [.numLock, .capsLock])
    // The input session has them as they come, nil before the first.
    #expect(atInputReady.value == .some(nil))
    #expect(inputSession.value?.serverToggleKeys == [.numLock, .capsLock])
    #expect(liveReport.snapshot?.rdpKeyboardIndicators == [.numLock, .capsLock])
    let json = try String(decoding: JSONEncoder().encode(run.report), as: UTF8.self)
    #expect(json.contains(#""rdpKeyboardIndicators":["numLock","capsLock"]"#))
}
