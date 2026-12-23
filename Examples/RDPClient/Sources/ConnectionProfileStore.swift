import Foundation
import RDPKit

/// The program a connection starts as a RemoteApp, whose windows show in place of a desktop. With
/// an empty `program`, the default, the connection shows the desktop.
struct ConnectionRemoteApp: Codable, Equatable, Sendable {
    /// The program's path on the server, or `||` and the alias it is published under.
    var program = ""
    var arguments = ""
    var workingDirectory = ""
    /// Whether the server is asked to draw at the Mac's scale, or at 100 %
    /// (`RDPRemoteAppWindowsController.show(on:isAtScreenScale:)`).
    var usesScreenScale = true

    /// What the session launches; nil for a connection to the desktop.
    var launch: RDPRemoteApp? {
        guard !program.isEmpty else {
            return nil
        }
        return RDPRemoteApp(program: program, arguments: arguments, workingDirectory: workingDirectory)
    }

    /// The program's name for the user: its alias, or its file's name without `.exe`.
    var name: String {
        if program.hasPrefix("||") {
            return String(program.dropFirst(2))
        }
        let file = program.split { $0 == "\\" || $0 == "/" }.last.map(String.init) ?? program
        return file.lowercased().hasSuffix(".exe") ? String(file.dropLast(4)) : file
    }

    /// What the form's fields say, without the spaces around the program and the directory. The
    /// other fields say nothing without a program.
    static func entered(
        program: String,
        arguments: String,
        workingDirectory: String,
        usesScreenScale: Bool = true
    ) -> ConnectionRemoteApp {
        let program = program.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !program.isEmpty else {
            return ConnectionRemoteApp()
        }
        return ConnectionRemoteApp(
            program: program,
            arguments: arguments,
            workingDirectory: workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines),
            usesScreenScale: usesScreenScale
        )
    }
}

extension ConnectionRemoteApp {
    /// Takes what is missing as a new connection has it, as `ConnectionProfile` does.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        program = try container.decode(String.self, forKey: .program)
        arguments = try container.decodeIfPresent(String.self, forKey: .arguments) ?? ""
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory) ?? ""
        usesScreenScale = try container.decodeIfPresent(Bool.self, forKey: .usesScreenScale) ?? true
    }
}

struct ConnectionProfile: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var host: String
    var port: UInt16
    var username: String
    var domain: String
    var desktopWidth: UInt16
    var desktopHeight: UInt16
    var remoteApp = ConnectionRemoteApp()
    var hideCertificateWarnings: Bool
    var timeoutSeconds: Int
    var graphicsCapabilityProfile: RDPGraphicsCapabilityProfile
    var clipboardSharingEnabled: Bool
    var audioPlaybackEnabled: Bool
    /// Whether the session types text as the Mac's layout does
    /// (`RDPRemoteInputView.usesMacLayoutForText`).
    var usesMacLayoutForText: Bool
    var rememberPassword: Bool
    var updatedAt: Date

    var identity: RDPConnectionIdentity {
        RDPConnectionIdentity(
            host: host,
            port: port,
            username: username,
            domain: domain
        )
    }

    var displayName: String {
        connectionDisplayName(identity: identity, remoteApp: remoteApp)
    }

    /// Whether both are the same connection, which is saved once: the same account on the same
    /// server, for its desktop or for the same RemoteApp.
    func hasSameIdentity(as other: ConnectionProfile) -> Bool {
        identity.hasSameConnectionIdentity(as: other.identity) && remoteApp.launch == other.remoteApp.launch
    }
}

/// The connection's name in the list of connections and its window's title.
func connectionDisplayName(identity: RDPConnectionIdentity, remoteApp: ConnectionRemoteApp) -> String {
    guard remoteApp.launch != nil else {
        return identity.displayName
    }
    return "\(remoteApp.name) on \(identity.displayName)"
}

extension ConnectionProfile {
    /// A connection to a RemoteApp is stored with its host under another name, so that a build from
    /// before RemoteApp cannot read it. It keeps such a connection as it is, where one that it took
    /// for another to the desktop would go once a connection is saved under that account.
    private enum RemoteAppKeys: String, CodingKey {
        case host = "remoteAppHost"
    }

    /// `element`, what is stored of this profile, with the host under the one name it has there.
    fileprivate func namingHost(in element: [String: Any]) -> [String: Any] {
        var element = element
        let isRemoteApp = remoteApp.launch != nil
        element[CodingKeys.host.stringValue] = isRemoteApp ? nil : host
        element[RemoteAppKeys.host.stringValue] = isRemoteApp ? host : nil
        return element
    }

    /// Decodes profiles other RDPClient builds wrote, older or newer: a field that is missing,
    /// or that this build cannot read, such as a graphics profile it does not know, takes the
    /// value a new connection starts with. Only the ID and host are required.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, default defaultValue: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? defaultValue
        }
        id = try container.decode(UUID.self, forKey: .id)
        host = try container.decodeIfPresent(String.self, forKey: .host)
            ?? decoder.container(keyedBy: RemoteAppKeys.self).decode(String.self, forKey: .host)
        port = value(.port, default: 3389)
        username = value(.username, default: "")
        domain = value(.domain, default: "")
        desktopWidth = value(.desktopWidth, default: 1920)
        desktopHeight = value(.desktopHeight, default: 1080)
        remoteApp = value(.remoteApp, default: ConnectionRemoteApp())
        hideCertificateWarnings = value(.hideCertificateWarnings, default: false)
        timeoutSeconds = value(.timeoutSeconds, default: 10)
        graphicsCapabilityProfile = value(.graphicsCapabilityProfile, default: .automatic)
        clipboardSharingEnabled = value(.clipboardSharingEnabled, default: true)
        audioPlaybackEnabled = value(.audioPlaybackEnabled, default: false)
        usesMacLayoutForText = value(.usesMacLayoutForText, default: false)
        rememberPassword = value(.rememberPassword, default: false)
        updatedAt = value(.updatedAt, default: .distantPast)
    }
}

struct ConnectionProfileList: Equatable {
    /// The profiles this build can read, most recently updated first.
    var profiles: [ConnectionProfile] = []
    /// Stored profiles it cannot read, such as ones a newer build wrote. They stay stored as
    /// they are.
    var unreadableCount = 0

    /// Whether the password saved for `account` is there for other connections than the one saved with
    /// `id`, which does not remember it: that there is one then says nothing of that one's choice.
    func isPasswordOnlyForOthers(than id: UUID?, account: KeychainCredentialKey) -> Bool {
        guard let profile = profiles.first(where: { $0.id == id }), !profile.rememberPassword,
              KeychainCredentialKey(identity: profile.identity) == account
        else {
            return false
        }
        return !profiles(rememberingPasswordBeside: profile).isEmpty
    }

    /// The other profiles for `profile`'s account on the same server, which share its saved
    /// password: those with the same `credentialAccountName`, such as one for the desktop and one
    /// for each RemoteApp.
    func profiles(sharingSavedPasswordWith profile: ConnectionProfile) -> [ConnectionProfile] {
        guard let account = profile.identity.credentialAccountName else {
            return []
        }
        return profiles.filter { $0.id != profile.id && $0.identity.credentialAccountName == account }
    }

    /// The profiles that need the password saved for `profile`'s account even once `profile` is
    /// saved, without one, or deleted: the others for that account with Remember on, but for those
    /// that saving `profile` replaces.
    func profiles(rememberingPasswordBeside profile: ConnectionProfile) -> [ConnectionProfile] {
        let replacedIDs = Set(profiles(replacedBy: profile).map(\.id))
        return profiles(sharingSavedPasswordWith: profile).filter {
            $0.rememberPassword && !replacedIDs.contains($0.id)
        }
    }

    /// The same for a session that connects without remembering its password: the profiles with
    /// Remember on for its account, but for its own.
    func profiles(
        rememberingPasswordOf identity: RDPConnectionIdentity,
        besidesOneFor remoteApp: ConnectionRemoteApp
    ) -> [ConnectionProfile] {
        guard let account = identity.credentialAccountName else {
            return []
        }
        return profiles.filter {
            $0.rememberPassword && $0.identity.credentialAccountName == account
                && $0.remoteApp.launch != remoteApp.launch
        }
    }

    /// The saved profile with `profile`'s ID, when it is for another account: saving `profile`
    /// takes that profile off its account, as deleting it would.
    func profile(movedOffItsAccountBy profile: ConnectionProfile) -> ConnectionProfile? {
        guard let saved = profiles.first(where: { $0.id == profile.id }),
              saved.identity.credentialAccountName != profile.identity.credentialAccountName
        else {
            return nil
        }
        return saved
    }

    /// The profiles saving `profile` replaces: when it makes `profile` another connection, the
    /// others saved for that one, so a connection keeps one profile.
    func profiles(replacedBy profile: ConnectionProfile) -> [ConnectionProfile] {
        guard let saved = profiles.first(where: { $0.id == profile.id }), !saved.hasSameIdentity(as: profile) else {
            return []
        }
        return profiles.filter { $0.id != profile.id && $0.hasSameIdentity(as: profile) }
    }
}

/// What saving a profile did to saved passwords besides saving its own.
struct SavedPasswordRelease: Equatable {
    /// The profile as it was saved before, whose earlier account's password was deleted.
    var deletedFor: ConnectionProfile?
    /// A profile that still remembers a password the saved one does not any more, so it was kept.
    var keptFor: ConnectionProfile?

    var profileSavedMessage: String {
        var message = "Profile saved."
        if let deletedFor {
            message = "Profile saved, and the password saved for \(deletedFor.displayName) deleted."
        }
        if let keptFor {
            message += " Keychain keeps any password saved for \(keptFor.displayName), which remembers it."
        }
        return message
    }
}

extension KeychainCredentialStore {
    /// Takes `profile` off its account, as it is deleted or saved under another one. The saved
    /// password goes with the last profile that remembers it, so it stays while there are
    /// `sharingProfiles`. Returns whether a password was deleted.
    func releaseSavedPassword(of profile: ConnectionProfile, sharingProfiles: [ConnectionProfile]) throws -> Bool {
        guard let key = KeychainCredentialKey(identity: profile.identity) else {
            return false
        }
        guard sharingProfiles.isEmpty else {
            // One saved under this profile's earlier name, which the others may spell
            // otherwise and never find, moves to the account's name.
            try moveLegacyPasswords(for: key, keptBy: sharingProfiles.map(\.identity))
            return false
        }
        // Deleting tells whether there was one, so Keychain is not read first.
        return try deletePassword(for: key)
    }

    /// Before `profile` is saved over `savedProfiles` with Remember on: a password the profiles
    /// it replaces saved under a legacy name, which `profile` never tries, moves to the
    /// account's name, where saving `profile`'s password replaces it. Their lookups read that
    /// name first, so should the save fail, they keep their password.
    func movePasswordsOfProfilesReplaced(
        by profile: ConnectionProfile,
        in savedProfiles: ConnectionProfileList
    ) throws {
        guard profile.rememberPassword else {
            return
        }
        for replaced in savedProfiles.profiles(replacedBy: profile) {
            _ = try releaseSavedPassword(of: replaced, sharingProfiles: [profile])
        }
    }

    /// Once `profile` is saved over `savedProfiles`, takes saved passwords off the accounts the
    /// save took profiles off, as Delete Profile does: the one `profile` moved off, and, with
    /// Remember off, the profiles' it replaced, whose account `profile` keeps without one. Those
    /// another profile remembers stay. Only after the save, so that a save that fails leaves every
    /// password.
    func releaseSavedPasswords(
        saved profile: ConnectionProfile,
        over savedProfiles: ConnectionProfileList
    ) throws -> SavedPasswordRelease {
        var release = SavedPasswordRelease()
        if !profile.rememberPassword {
            let keepers = savedProfiles.profiles(rememberingPasswordBeside: profile)
            release.keptFor = keepers.first
            for replaced in savedProfiles.profiles(replacedBy: profile) {
                _ = try releaseSavedPassword(of: replaced, sharingProfiles: keepers)
            }
        }
        if let previous = savedProfiles.profile(movedOffItsAccountBy: profile) {
            let keepers = savedProfiles.profiles(rememberingPasswordBeside: previous)
            if try releaseSavedPassword(of: previous, sharingProfiles: keepers) {
                release.deletedFor = previous
            }
            if previous.rememberPassword {
                release.keptFor = release.keptFor ?? keepers.first
            }
        }
        return release
    }
}

enum ConnectionProfileStoreError: Error, CustomStringConvertible {
    case unreadableProfiles

    var description: String {
        switch self {
        case .unreadableProfiles:
            "Saved connections could not be read. RDPClient leaves them unchanged, so it cannot save or delete one."
        }
    }
}

/// Keeps profiles in UserDefaults as a JSON array. Each element is read on its own, and written
/// back as it was stored unless that profile is saved or deleted, so one this build cannot read,
/// and fields it does not know, survive.
struct ConnectionProfileStore {
    private let defaults: UserDefaults
    private let storageKey = "connection-profiles.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Throws when the stored data is not a JSON array; nothing is written over it then.
    func profiles() throws -> ConnectionProfileList {
        list(try storedProfiles())
    }

    func save(_ profile: ConnectionProfile) throws -> ConnectionProfileList {
        var stored = try storedProfiles()
        // A connection keeps one profile: one changed into another connection replaces those
        // saved for it.
        let replacedIDs = Set(list(stored).profiles(replacedBy: profile).map(\.id))
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile))
        guard var element = encoded as? [String: Any] else {
            preconditionFailure("A ConnectionProfile encodes as a JSON object.")
        }
        let index = stored.firstIndex { $0.profile?.id == profile.id }
            ?? stored.firstIndex { $0.profile?.hasSameIdentity(as: profile) == true }
        if let index {
            // Fields a newer build added to this profile stay.
            if let previous = stored[index].json as? [String: Any] {
                element = previous.merging(element) { _, new in new }
            }
            stored[index] = StoredProfile(json: profile.namingHost(in: element), profile: profile)
        } else {
            stored.append(StoredProfile(json: profile.namingHost(in: element), profile: profile))
        }
        stored.removeAll { $0.profile.map { replacedIDs.contains($0.id) } == true }
        try write(stored)
        return list(stored)
    }

    func delete(id: UUID) throws -> ConnectionProfileList {
        let stored = try storedProfiles().filter { $0.profile?.id != id }
        try write(stored)
        return list(stored)
    }

    /// One element of the stored array, and its profile when this build can decode it.
    private struct StoredProfile {
        var json: Any
        var profile: ConnectionProfile?
    }

    private func storedProfiles() throws -> [StoredProfile] {
        guard let data = defaults.data(forKey: storageKey) else {
            return []
        }
        guard let elements = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw ConnectionProfileStoreError.unreadableProfiles
        }
        let decoder = JSONDecoder()
        return elements.map { json in
            let profile = (try? JSONSerialization.data(withJSONObject: json, options: .fragmentsAllowed))
                .flatMap { try? decoder.decode(ConnectionProfile.self, from: $0) }
            return StoredProfile(json: json, profile: profile)
        }
    }

    private func write(_ stored: [StoredProfile]) throws {
        let data = try JSONSerialization.data(withJSONObject: stored.map(\.json))
        defaults.set(data, forKey: storageKey)
    }

    private func list(_ stored: [StoredProfile]) -> ConnectionProfileList {
        let profiles = stored.compactMap(\.profile)
        return ConnectionProfileList(
            profiles: sorted(profiles),
            unreadableCount: stored.count - profiles.count
        )
    }

    private func sorted(_ profiles: [ConnectionProfile]) -> [ConnectionProfile] {
        profiles.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt {
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
            return lhs.updatedAt > rhs.updatedAt
        }
    }
}
