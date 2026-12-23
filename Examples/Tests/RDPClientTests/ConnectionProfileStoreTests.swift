import Foundation
@testable import RDPClient
import RDPKit
import Testing

private let storageKey = "connection-profiles.v1"

private func writeElements(_ elements: [Any], to defaults: UserDefaults) throws {
    defaults.set(try JSONSerialization.data(withJSONObject: elements), forKey: storageKey)
}

private func appendElement(_ element: Any, to defaults: UserDefaults) throws {
    let data = try #require(defaults.data(forKey: storageKey))
    let elements = try #require(try JSONSerialization.jsonObject(with: data) as? [Any])
    try writeElements(elements + [element], to: defaults)
}

private func storedElements(in defaults: UserDefaults) throws -> [[String: Any]] {
    let data = try #require(defaults.data(forKey: storageKey))
    return try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
}

private func profile(host: String) -> ConnectionProfile {
    ConnectionProfile(
        id: UUID(),
        host: host,
        port: 3389,
        username: "anees",
        domain: "",
        desktopWidth: 1920,
        desktopHeight: 1080,
        hideCertificateWarnings: false,
        timeoutSeconds: 10,
        graphicsCapabilityProfile: .avc420,
        clipboardSharingEnabled: true,
        audioPlaybackEnabled: false,
        // Not the default, so that saving and loading show it kept.
        usesMacLayoutForText: true,
        rememberPassword: true,
        updatedAt: Date(timeIntervalSinceReferenceDate: 1000)
    )
}

@Test func aProfileWithMissingOrUnknownFieldsTakesTheDefaults() throws {
    let defaults = try TemporaryDefaults.make()
    let id = UUID()
    try writeElements([
        [
            "id": id.uuidString,
            "host": "desktop.example",
            "username": "anees",
            // A graphics profile from a newer build, and a field of a type this build does not read.
            "graphicsCapabilityProfile": "av1",
            "timeoutSeconds": "soon",
        ] as [String: Any],
    ], to: defaults)

    let list = try ConnectionProfileStore(defaults: defaults).profiles()

    #expect(list.unreadableCount == 0)
    let loaded = try #require(list.profiles.first)
    #expect(loaded.id == id)
    #expect(loaded.host == "desktop.example")
    #expect(loaded.username == "anees")
    #expect(loaded.port == 3389)
    #expect(loaded.domain.isEmpty)
    #expect(loaded.desktopWidth == 1920)
    #expect(loaded.desktopHeight == 1080)
    #expect(loaded.remoteApp.launch == nil)
    #expect(loaded.timeoutSeconds == 10)
    #expect(loaded.graphicsCapabilityProfile == .automatic)
    #expect(loaded.clipboardSharingEnabled)
    #expect(loaded.audioPlaybackEnabled == false)
    #expect(loaded.usesMacLayoutForText == false)
    #expect(loaded.rememberPassword == false)
    #expect(loaded.updatedAt == .distantPast)
}

@Test func anUnreadableProfileIsSkippedAndKeptWhenOthersAreSaved() throws {
    let defaults = try TemporaryDefaults.make()
    let store = ConnectionProfileStore(defaults: defaults)
    let kept = profile(host: "kept.example")
    _ = try store.save(kept)
    let unreadable: [String: Any] = ["host": "no-id.example", "fromNewerBuild": [1, 2, 3]]
    try appendElement(unreadable, to: defaults)

    let list = try store.profiles()
    #expect(list.profiles == [kept])
    #expect(list.unreadableCount == 1)

    let added = profile(host: "added.example")
    #expect(try store.save(added).profiles.count == 2)
    #expect(try store.delete(id: kept.id).profiles == [added])

    let elements = try storedElements(in: defaults)
    #expect(elements.count == 2)
    #expect(elements.contains { NSDictionary(dictionary: $0).isEqual(to: unreadable) })
}

@Test func savingAProfileKeepsFieldsANewerBuildAdded() throws {
    let defaults = try TemporaryDefaults.make()
    let id = UUID()
    try writeElements([
        [
            "id": id.uuidString,
            "host": "desktop.example",
            "username": "anees",
            "displayScale": 2,
        ] as [String: Any],
    ], to: defaults)
    let store = ConnectionProfileStore(defaults: defaults)

    var edited = try #require(try store.profiles().profiles.first)
    edited.desktopWidth = 2560
    _ = try store.save(edited)

    let element = try #require(try storedElements(in: defaults).first)
    #expect(element["displayScale"] as? Int == 2)
    #expect(element["desktopWidth"] as? Int == 2560)
    #expect(try store.profiles().profiles == [edited])
}

@Test func savingReplacesTheProfileWithTheSameIDOrIdentity() throws {
    let defaults = try TemporaryDefaults.make()
    let store = ConnectionProfileStore(defaults: defaults)
    let original = profile(host: "desktop.example")
    _ = try store.save(original)

    var renamed = original
    renamed.desktopWidth = 2560
    #expect(try store.save(renamed).profiles == [renamed])

    // A new profile for the same host and account replaces the saved one.
    let sameIdentity = profile(host: "DESKTOP.example")
    #expect(try store.save(sameIdentity).profiles == [sameIdentity])
}

/// Saving a profile under another account, as after editing its username, moves it off its
/// earlier account, whose saved password then goes as it would with a deleted profile. A profile
/// already saved for the new account is replaced, so a connection keeps one profile.
@Test func savingAProfileUnderAnotherAccountLeavesItsEarlierOne() throws {
    let store = try ConnectionProfileStore(defaults: TemporaryDefaults.make())
    let anees = profile(host: "desktop.example")
    var bob = profile(host: "desktop.example")
    bob.username = "bob"
    _ = try store.save(anees)
    let saved = try store.save(bob)

    var renamed = anees
    renamed.username = "bob"
    #expect(saved.profile(movedOffItsAccountBy: renamed) == anees)
    #expect(saved.profiles(sharingSavedPasswordWith: anees).isEmpty)
    #expect(saved.profiles(replacedBy: renamed) == [bob])
    #expect(try store.save(renamed).profiles == [renamed])

    // The same account spelled otherwise, with other settings, or a new profile moves nothing.
    var respelled = anees
    respelled.host = "Desktop.Example"
    respelled.desktopWidth = 2560
    #expect(saved.profile(movedOffItsAccountBy: respelled) == nil)
    #expect(saved.profile(movedOffItsAccountBy: profile(host: "other.example")) == nil)
}

/// Profiles earlier builds saved for one account stay when one of them is saved on it: only a
/// profile moved to an account replaces those saved for it.
@Test func savingAProfileOnItsAccountLeavesOthersSavedForIt() throws {
    let defaults = try TemporaryDefaults.make()
    let typed = profile(host: "Desktop.Example")
    let lowercase = profile(host: "desktop.example")
    let encoder = JSONEncoder()
    try writeElements(
        [typed, lowercase].map { try JSONSerialization.jsonObject(with: encoder.encode($0)) },
        to: defaults
    )
    let store = ConnectionProfileStore(defaults: defaults)

    var resized = typed
    resized.desktopWidth = 2560
    #expect(try store.profiles().profiles(replacedBy: resized).isEmpty)
    #expect(Set(try store.save(resized).profiles.map(\.id)) == [typed.id, lowercase.id])
}

/// One account can have a connection to the desktop and one to each RemoteApp, and they share its
/// saved password. Entering one of them again replaces it alone.
@Test func aConnectionToARemoteAppIsSavedBesideTheDesktops() throws {
    let store = try ConnectionProfileStore(defaults: TemporaryDefaults.make())
    let desktop = profile(host: "desktop.example")
    var notepad = profile(host: "desktop.example")
    notepad.remoteApp = ConnectionRemoteApp(program: "||notepad", arguments: "a.txt", workingDirectory: #"C:\Notes"#)
    var otherFile = profile(host: "desktop.example")
    otherFile.remoteApp = ConnectionRemoteApp(program: "||notepad", arguments: "b.txt", workingDirectory: #"C:\Notes"#)
    for saved in [desktop, notepad, otherFile] {
        _ = try store.save(saved)
    }
    let list = try store.profiles()
    #expect(Set(list.profiles.map(\.id)) == [desktop.id, notepad.id, otherFile.id])
    #expect(list.profiles.first { $0.id == notepad.id } == notepad)
    #expect(Set(list.profiles(sharingSavedPasswordWith: notepad).map(\.id)) == [desktop.id, otherFile.id])

    var enteredAgain = profile(host: "Desktop.Example")
    enteredAgain.remoteApp = notepad.remoteApp
    #expect(Set(try store.save(enteredAgain).profiles.map(\.id)) == [desktop.id, enteredAgain.id, otherFile.id])

    // The scale is a setting of the connection, and not what tells it from others.
    enteredAgain.remoteApp.usesScreenScale = false
    #expect(try store.save(enteredAgain).profiles.first { $0.id == enteredAgain.id } == enteredAgain)
    #expect(enteredAgain.hasSameIdentity(as: notepad))

    // Changed to what another connection is, on the same account, it replaces that one.
    var changed = otherFile
    changed.remoteApp = notepad.remoteApp
    #expect(try store.profiles().profiles(replacedBy: changed) == [enteredAgain])
    #expect(Set(try store.save(changed).profiles.map(\.id)) == [desktop.id, otherFile.id])

    // Without its program it is the desktop's again, also in what is stored.
    changed.remoteApp = ConnectionRemoteApp()
    #expect(try store.save(changed).profiles == [changed])
}

/// A build from before RemoteApp needs a host to read a connection. One to a RemoteApp it would take
/// for another to the desktop, and delete with it.
@Test func buildsWithoutRemoteAppCannotReadAConnectionToOne() throws {
    let defaults = try TemporaryDefaults.make()
    let store = ConnectionProfileStore(defaults: defaults)
    func storedHosts() throws -> [String?] {
        let element = try #require(try storedElements(in: defaults).first)
        return [element["host"] as? String, element["remoteAppHost"] as? String]
    }
    var connection = profile(host: "desktop.example")
    _ = try store.save(connection)
    #expect(try storedHosts() == ["desktop.example", nil])

    connection.remoteApp = ConnectionRemoteApp(program: "||notepad")
    connection.host = "program.example"
    #expect(try store.save(connection).profiles == [connection])
    #expect(try storedHosts() == [nil, "program.example"])
    #expect(try store.profiles().profiles == [connection])

    connection.remoteApp = ConnectionRemoteApp()
    connection.host = "desktop.example"
    #expect(try store.save(connection).profiles == [connection])
    #expect(try storedHosts() == ["desktop.example", nil])
}

/// The password saved for an account ticks Remember for a connection, unless that is saved with it
/// off beside one that does remember it.
@Test func aSavedPasswordCanBeThereForOtherConnectionsOnly() throws {
    var desktop = profile(host: "desktop.example")
    var notepad = profile(host: "desktop.example")
    notepad.remoteApp = ConnectionRemoteApp(program: "||notepad")
    notepad.rememberPassword = false
    let account = try #require(KeychainCredentialKey(identity: desktop.identity))
    let other = try #require(KeychainCredentialKey(identity: profile(host: "other.example").identity))
    func isOnlyForOthers(than id: UUID?, account: KeychainCredentialKey) -> Bool {
        ConnectionProfileList(profiles: [desktop, notepad]).isPasswordOnlyForOthers(than: id, account: account)
    }

    desktop.rememberPassword = true
    #expect(isOnlyForOthers(than: notepad.id, account: account))
    #expect(!isOnlyForOthers(than: desktop.id, account: account))
    #expect(!isOnlyForOthers(than: nil, account: account))
    // The form's account was changed since.
    #expect(!isOnlyForOthers(than: notepad.id, account: other))
    // No connection remembers it: it was saved as this one, or the other, connected.
    desktop.rememberPassword = false
    #expect(!isOnlyForOthers(than: notepad.id, account: account))
}

@Test func aStoredRemoteAppWithoutAScaleUsesTheMacs() throws {
    let stored = Data(#"{"program":"||notepad","arguments":"a.txt","workingDirectory":""}"#.utf8)
    #expect(try JSONDecoder().decode(ConnectionRemoteApp.self, from: stored)
        == ConnectionRemoteApp(program: "||notepad", arguments: "a.txt", usesScreenScale: true))
}

@Test func aRemoteAppIsNamedAfterItsProgram() throws {
    func name(_ program: String) -> String {
        ConnectionRemoteApp(program: program).name
    }
    #expect(name("||WordPad") == "WordPad")
    #expect(name(#"C:\Program Files\Paint\Paint.EXE"#) == "Paint")
    #expect(name("/usr/bin/gedit") == "gedit")
    #expect(name("notepad.exe") == "notepad")
    #expect(name(#"C:\"#) == "C:")

    var notepad = profile(host: "desktop.example")
    #expect(notepad.displayName == "anees@desktop.example")
    notepad.remoteApp = .entered(program: " ||notepad ", arguments: " a.txt", workingDirectory: #" C:\Notes "#)
    #expect(notepad.displayName == "notepad on anees@desktop.example")
    let launch = try #require(notepad.remoteApp.launch)
    #expect(launch == RDPRemoteApp(program: "||notepad", arguments: " a.txt", workingDirectory: #"C:\Notes"#))

    // Arguments alone start nothing.
    #expect(ConnectionRemoteApp.entered(program: " ", arguments: "a.txt", workingDirectory: "") == ConnectionRemoteApp())
}

/// "LAB\anees" with no domain signs in as "anees" in LAB, under the same saved password.
@Test func savingTheDomainInTheUsernameReplacesTheProfileWithThatDomain() throws {
    let store = try ConnectionProfileStore(defaults: TemporaryDefaults.make())
    var domainApart = profile(host: "desktop.example")
    domainApart.domain = "LAB"
    _ = try store.save(domainApart)

    var domainInUsername = profile(host: "desktop.example")
    domainInUsername.username = "LAB\\anees"
    #expect(try store.save(domainInUsername).profiles == [domainInUsername])
}

/// Profiles saved before identities matched by account name can be two for one account, under
/// one saved password: Delete Profile leaves it to the last of them.
@Test func aSavedPasswordIsSharedByEveryProfileForItsAccount() throws {
    let defaults = try TemporaryDefaults.make()
    var domainApart = profile(host: "desktop.example")
    domainApart.domain = "LAB"
    var domainInUsername = profile(host: "Desktop.Example")
    domainInUsername.username = "LAB\\anees"
    let otherAccount = profile(host: "desktop.example")
    var noUsername = profile(host: "desktop.example")
    noUsername.username = ""
    var alsoNoUsername = noUsername
    alsoNoUsername.id = UUID()
    let encoder = JSONEncoder()
    try writeElements(
        [domainApart, domainInUsername, otherAccount, noUsername, alsoNoUsername].map {
            try JSONSerialization.jsonObject(with: encoder.encode($0))
        },
        to: defaults
    )
    let store = ConnectionProfileStore(defaults: defaults)

    let list = try store.profiles()
    #expect(list.profiles(sharingSavedPasswordWith: domainApart) == [domainInUsername])
    #expect(list.profiles(sharingSavedPasswordWith: domainInUsername) == [domainApart])
    #expect(list.profiles(sharingSavedPasswordWith: otherAccount).isEmpty)
    // Without a username there is no saved password to share.
    #expect(list.profiles(sharingSavedPasswordWith: noUsername).isEmpty)

    #expect(try store.delete(id: domainInUsername.id).profiles(sharingSavedPasswordWith: domainApart).isEmpty)
}

@Test func storedDataThatIsNotAProfileListIsReportedAndNeverOverwritten() throws {
    let defaults = try TemporaryDefaults.make()
    let corrupt = Data("{\"connections\": 3}".utf8)
    defaults.set(corrupt, forKey: storageKey)
    let store = ConnectionProfileStore(defaults: defaults)

    #expect(throws: ConnectionProfileStoreError.self) { try store.profiles() }
    #expect(throws: ConnectionProfileStoreError.self) { try store.save(profile(host: "desktop.example")) }
    #expect(throws: ConnectionProfileStoreError.self) { try store.delete(id: UUID()) }
    #expect(defaults.data(forKey: storageKey) == corrupt)
}

@Test func noStoredProfilesIsAnEmptyList() throws {
    let list = try ConnectionProfileStore(defaults: TemporaryDefaults.make()).profiles()

    #expect(list == ConnectionProfileList())
}
