import RDPKit
import SwiftUI

struct ConnectionManagerView: View {
    private let profileStore = ConnectionProfileStore()
    private let credentialStore = KeychainCredentialStore()

    @EnvironmentObject private var launchStore: RDPConnectionLaunchStore

    @State private var profiles: [ConnectionProfile] = []
    @State private var selectedProfileID: UUID?
    /// The selection the form was last filled from.
    @State private var appliedProfileID: UUID?
    @State private var profileMessage: String?
    @State private var savedProfilesWarning: String?
    @State private var host = ""
    @State private var port = "3389"
    @State private var desktopWidth = "1920"
    @State private var desktopHeight = "1080"
    @State private var remoteAppProgram = ""
    @State private var remoteAppArguments = ""
    @State private var remoteAppWorkingDirectory = ""
    @State private var remoteAppUsesScreenScale = true
    @State private var username = ""
    @State private var domain = ""
    @State private var password = ""
    @State private var rememberPassword = false
    /// The form's account while it waits for Keychain's answer; nil once Keychain has answered.
    @State private var passwordRequest: RememberedPasswordRequest?
    /// Keychain's answer for the form's account, once its lookup has answered.
    @State private var passwordAnswer: RememberedPasswordAnswer?
    @State private var keychainMessage: String?
    @State private var passwordLookup = RememberedPasswordLookup()
    /// The account fields the form last asked Keychain about.
    @State private var lookedUpSignature: String?
    @State private var hideCertificateWarnings = false
    @State private var timeoutSeconds = 10.0
    @State private var graphicsCapabilityProfile: RDPGraphicsCapabilityProfile = .automatic
    @State private var clipboardSharingEnabled = true
    @State private var audioPlaybackEnabled = false
    @State private var usesMacLayoutForText = false
    @State private var formError: String?

    var body: some View {
        NavigationSplitView {
            List(selection: $selectedProfileID) {
                Button(action: newConnection) {
                    Label("New Connection", systemImage: "plus")
                }
                .buttonStyle(.plain)

                Section("Saved") {
                    ForEach(profiles) { profile in
                        Label(
                            profile.displayName,
                            systemImage: profile.remoteApp.launch == nil ? "display" : "macwindow"
                        )
                            .tag(Optional(profile.id))
                            .contextMenu {
                                Button(action: { connect(profile) }) {
                                    Label("Connect", systemImage: "play.fill")
                                }

                                Button(role: .destructive, action: { deleteProfile(profile) }) {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .onTapGesture(count: 2) {
                                connect(profile)
                            }
                    }
                }
            }
            .navigationTitle("Connections")
            .frame(minWidth: 240)
        } detail: {
            Form {
                Section("Connection") {
                    TextField("Host", text: $host)
                        .textContentType(.URL)

                    TextField("Port", text: $port)
                        .frame(maxWidth: 120)
                }

                Section("Display") {
                    HStack {
                        TextField("Width", text: $desktopWidth)
                            .frame(maxWidth: 90)
                        Text("x")
                            .foregroundStyle(.secondary)
                        TextField("Height", text: $desktopHeight)
                            .frame(maxWidth: 90)
                    }
                    .disabled(enteredRemoteApp.launch != nil)
                }

                Section {
                    TextField("Program", text: $remoteAppProgram, prompt: Text(verbatim: "||WordPad"))
                    TextField("Arguments", text: $remoteAppArguments)
                        .disabled(enteredRemoteApp.launch == nil)
                    TextField("Working Directory", text: $remoteAppWorkingDirectory)
                        .disabled(enteredRemoteApp.launch == nil)
                    Toggle(RemoteAppScaleOption.title, isOn: $remoteAppUsesScreenScale)
                        .help(RemoteAppScaleOption.help)
                        .disabled(enteredRemoteApp.launch == nil)
                } header: {
                    Text("RemoteApp")
                } footer: {
                    Text(
                        "Shows a program's windows in place of the desktop. Enter its path on the server, or || "
                            + "and the alias it is published under. If the windows come out half their size, as "
                            + "from xrdp, turn off the Mac's scale."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Section("Credentials") {
                    TextField("Username", text: $username)
                    TextField("Domain", text: $domain)
                    SecureField("Password", text: $password)
                    Toggle("Remember password in Keychain", isOn: $rememberPassword)
                        .disabled(username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let keychainMessage {
                        Text(verbatim: keychainMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Options") {
                    Picker("Graphics Profile", selection: $graphicsCapabilityProfile) {
                        ForEach(RDPGraphicsCapabilityProfile.allCases, id: \.self) { profile in
                            Text(profile.displayName).tag(profile)
                        }
                    }
                    .pickerStyle(.menu)
                    Toggle("Share Clipboard", isOn: $clipboardSharingEnabled)
                    Toggle("Request Remote Audio", isOn: $audioPlaybackEnabled)
                    Toggle(MacLayoutTextOption.title, isOn: $usesMacLayoutForText)
                        .help(MacLayoutTextOption.help)
                    Toggle(UntrustedCertificatesOption.title, isOn: $hideCertificateWarnings)
                        .help(UntrustedCertificatesOption.help)
                    Stepper(
                        "Timeout: \(Int(timeoutSeconds))s",
                        value: $timeoutSeconds,
                        in: 3 ... 60,
                        step: 1
                    )
                }

                if let formError {
                    InlineNotice(
                        title: "Input",
                        message: formError,
                        systemImage: "exclamationmark.triangle.fill"
                    )
                }

                if let profileMessage {
                    InlineNotice(
                        title: "Profile",
                        message: profileMessage,
                        systemImage: "checkmark.circle.fill"
                    )
                }

                if let savedProfilesWarning {
                    InlineNotice(
                        title: "Saved Connections",
                        message: savedProfilesWarning,
                        systemImage: "exclamationmark.triangle.fill"
                    )
                }

                HStack {
                    Button(action: connect) {
                        Label("Connect", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button(action: saveCurrentProfile) {
                        Label("Save", systemImage: "tray.and.arrow.down")
                    }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button(role: .destructive, action: deleteSelectedProfile) {
                        Label("Delete", systemImage: "trash")
                            .labelStyle(.iconOnly)
                    }
                    .help("Delete selected connection")
                    .disabled(selectedProfileID == nil)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(detailTitle)
            .frame(maxWidth: 620)
        }
        .onAppear {
            loadProfiles()
            loadRememberedPasswordIfAvailable(after: .zero)
        }
        .onChange(of: selectedProfileID) { _, newValue in
            // Connect and Save leave the form showing the profile they select.
            if newValue != appliedProfileID {
                applySelectedProfile(id: newValue)
            }
        }
        .onChange(of: credentialLookupSignature) { _, newValue in
            // Filling the form from a profile already asked about its account.
            if newValue != lookedUpSignature {
                loadRememberedPasswordIfAvailable()
            }
        }
    }

    private var detailTitle: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "New Connection" : host
    }

    private func newConnection() {
        selectedProfileID = nil
        profileMessage = nil
        formError = nil
        host = ""
        port = "3389"
        desktopWidth = "1920"
        desktopHeight = "1080"
        remoteAppProgram = ""
        remoteAppArguments = ""
        remoteAppWorkingDirectory = ""
        remoteAppUsesScreenScale = true
        username = ""
        domain = ""
        password = ""
        rememberPassword = false
        passwordRequest = nil
        passwordAnswer = nil
        passwordLookup.cancel()
        keychainMessage = nil
        hideCertificateWarnings = false
        timeoutSeconds = 10
        graphicsCapabilityProfile = .automatic
        clipboardSharingEnabled = true
        audioPlaybackEnabled = false
        usesMacLayoutForText = false
    }

    /// Connects with the form. A connection reads Keychain once: it waits for the form's lookup
    /// on its way, and the session window takes the form's answer rather than asking again.
    private func connect() {
        if let credentialKey, passwordLookup.join(credentialKey, answered: { _ in connect() }) {
            return
        }
        do {
            let profile = try makeConnectionProfile()
            let draft = try RDPConnectionDraft(profile: profile, choice: passwordChoice, answer: answer(for: profile))
            openSession(draft)
        } catch {
            formError = String(describing: error)
        }
    }

    /// Connects with a saved profile, shown in the form, as `connect()` does: with the form's
    /// password and Remember choice, which Keychain's answer may have filled in. While the form
    /// shows another account, its password is not the profile's, and the session window looks
    /// the profile's up itself.
    private func connect(_ profile: ConnectionProfile) {
        if selectedProfileID != profile.id {
            selectedProfileID = profile.id
            applySelectedProfile(id: profile.id)
        }
        let key = KeychainCredentialKey(identity: profile.identity)
        if key == credentialKey, let key, passwordLookup.join(key, answered: { _ in connect(profile) }) {
            return
        }
        do {
            let draft = try RDPConnectionDraft(
                profile: profile,
                choice: passwordChoice.connecting(profile, fromFormShowing: credentialKey),
                answer: answer(for: profile)
            )
            openSession(draft)
        } catch {
            formError = String(describing: error)
        }
    }

    /// The form's Keychain answer, when it is for `profile`'s account.
    private func answer(for profile: ConnectionProfile) -> RememberedPasswordAnswer? {
        guard let passwordAnswer, passwordAnswer.key == KeychainCredentialKey(identity: profile.identity) else {
            return nil
        }
        return passwordAnswer
    }

    private func openSession(_ draft: RDPConnectionDraft) {
        launchStore.openRemoteSession(draft)
        profileMessage = "Opening \(draft.displayName)."
        formError = nil
    }

    private func saveCurrentProfile() {
        do {
            let profile = try makeConnectionProfile()
            let savedProfiles = try profileStore.profiles()
            let persistenceRequest = try credentialPersistenceRequest(for: profile, over: savedProfiles)
            try credentialStore.movePasswordsOfProfilesReplaced(by: profile, in: savedProfiles)
            let persistenceResult = try persistCredentialChangeIfNeeded(persistenceRequest)
            applyProfileList(try profileStore.save(profile))
            let release = try credentialStore.releaseSavedPasswords(saved: profile, over: savedProfiles)
            // The form already shows what was saved, password included: selecting the profile
            // does not fill it again or look its password up.
            appliedProfileID = profile.id
            selectedProfileID = profile.id
            applyCredentialPersistenceResult(persistenceResult)
            profileMessage = release.profileSavedMessage
            formError = nil
        } catch {
            formError = String(describing: error)
        }
    }

    private func deleteSelectedProfile() {
        guard let selectedProfileID,
              let selectedProfile = profiles.first(where: { $0.id == selectedProfileID })
        else {
            return
        }
        deleteProfile(selectedProfile)
    }

    private func deleteProfile(_ profile: ConnectionProfile) {
        do {
            let wasSelected = selectedProfileID == profile.id
            let sharingProfiles = try profileStore.profiles().profiles(rememberingPasswordBeside: profile)
            let deletedPassword = try credentialStore.releaseSavedPassword(of: profile, sharingProfiles: sharingProfiles)
            applyProfileList(try profileStore.delete(id: profile.id))
            if wasSelected {
                newConnection()
            }
            profileMessage = if let sharingProfile = sharingProfiles.first {
                "Profile deleted. Keychain keeps any password saved for its account, which "
                    + "\(sharingProfile.displayName) also remembers."
            } else if deletedPassword {
                "Profile and saved password deleted."
            } else {
                "Profile deleted."
            }
        } catch {
            formError = String(describing: error)
        }
    }

    private func applySelectedProfile(id: UUID?) {
        appliedProfileID = id
        guard let id,
              let profile = profiles.first(where: { $0.id == id })
        else {
            return
        }

        host = profile.host
        port = String(profile.port)
        desktopWidth = String(profile.desktopWidth)
        desktopHeight = String(profile.desktopHeight)
        remoteAppProgram = profile.remoteApp.program
        remoteAppArguments = profile.remoteApp.arguments
        remoteAppWorkingDirectory = profile.remoteApp.workingDirectory
        remoteAppUsesScreenScale = profile.remoteApp.usesScreenScale
        username = profile.username
        domain = profile.domain
        password = ""
        rememberPassword = profile.rememberPassword
        hideCertificateWarnings = profile.hideCertificateWarnings
        timeoutSeconds = Double(profile.timeoutSeconds)
        graphicsCapabilityProfile = profile.graphicsCapabilityProfile
        clipboardSharingEnabled = profile.clipboardSharingEnabled
        audioPlaybackEnabled = profile.audioPlaybackEnabled
        usesMacLayoutForText = profile.usesMacLayoutForText
        profileMessage = nil
        formError = nil
        loadRememberedPasswordIfAvailable(after: .zero)
    }

    private func loadProfiles() {
        do {
            applyProfileList(try profileStore.profiles())
        } catch {
            savedProfilesWarning = String(describing: error)
        }
    }

    private func applyProfileList(_ list: ConnectionProfileList) {
        profiles = list.profiles
        switch list.unreadableCount {
        case 0:
            savedProfilesWarning = nil
        case 1:
            savedProfilesWarning = "1 saved connection could not be read. It stays saved as it is."
        default:
            savedProfilesWarning = "\(list.unreadableCount) saved connections could not be read. They stay saved as they are."
        }
    }

    private func makeConnectionProfile() throws -> ConnectionProfile {
        let target = try RDPConnectionTarget(host: host, portText: port)
        let desktopSize: RDPDesktopSize
        do {
            desktopSize = try RDPDesktopSize(widthText: desktopWidth, heightText: desktopHeight)
        } catch where enteredRemoteApp.launch != nil {
            // The screen says how large a program's desktop is, and the fields are disabled.
            desktopSize = try RDPDesktopSize(width: 1920, height: 1080)
        }

        var profile = ConnectionProfile(
            id: selectedProfileID ?? UUID(),
            host: target.host,
            port: target.port,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: domain.trimmingCharacters(in: .whitespacesAndNewlines),
            desktopWidth: desktopSize.width,
            desktopHeight: desktopSize.height,
            remoteApp: enteredRemoteApp,
            hideCertificateWarnings: hideCertificateWarnings,
            timeoutSeconds: Int(timeoutSeconds),
            graphicsCapabilityProfile: graphicsCapabilityProfile,
            clipboardSharingEnabled: clipboardSharingEnabled,
            audioPlaybackEnabled: audioPlaybackEnabled,
            usesMacLayoutForText: usesMacLayoutForText,
            rememberPassword: rememberPassword,
            updatedAt: Date()
        )
        if selectedProfileID == nil, let saved = profiles.first(where: { $0.hasSameIdentity(as: profile) }) {
            profile.id = saved.id
        }
        return profile
    }

    private var enteredRemoteApp: ConnectionRemoteApp {
        .entered(
            program: remoteAppProgram,
            arguments: remoteAppArguments,
            workingDirectory: remoteAppWorkingDirectory,
            usesScreenScale: remoteAppUsesScreenScale
        )
    }

    private var credentialLookupSignature: String {
        [
            host.trimmingCharacters(in: .whitespacesAndNewlines),
            port.trimmingCharacters(in: .whitespacesAndNewlines),
            username.trimmingCharacters(in: .whitespacesAndNewlines),
            domain.trimmingCharacters(in: .whitespacesAndNewlines),
        ].joined(separator: "\u{1f}")
    }

    private var credentialKey: KeychainCredentialKey? {
        KeychainCredentialKey(host: host, portText: port, username: username, domain: domain)
    }

    /// Looks up the password saved for the form's account, `after` a pause in typing.
    private func loadRememberedPasswordIfAvailable(after delay: Duration = RememberedPasswordLookup.typingDelay) {
        lookedUpSignature = credentialLookupSignature
        keychainMessage = nil
        passwordAnswer = nil
        passwordRequest = credentialKey.map {
            RememberedPasswordRequest(
                key: $0,
                asked: passwordChoice,
                keepsEnteredPassword: false,
                isPasswordOnlyForOthers: ConnectionProfileList(profiles: profiles)
                    .isPasswordOnlyForOthers(than: selectedProfileID, account: $0)
            )
        }
        guard let key = passwordRequest?.key else {
            passwordLookup.cancel()
            return
        }
        passwordLookup.lookUp(key, after: delay) { result in
            applyRememberedPassword(result, for: key)
        }
    }

    /// Applies Keychain's answer for `key`, as the session window does: a password typed, or a
    /// Remember choice made, while the answer was on its way stands.
    private func applyRememberedPassword(_ result: Result<String?, Error>, for key: KeychainCredentialKey) {
        // Dropped when the fields changed since the lookup began, as a newer lookup follows.
        guard let request = passwordRequest, request.key == key, key == credentialKey else {
            return
        }
        passwordRequest = nil
        passwordAnswer = RememberedPasswordAnswer(key: key, result: result)
        switch result {
        case let .success(savedPassword):
            var choice = passwordChoice
            if request.fill(&choice, with: savedPassword) {
                keychainMessage = "Password loaded from Keychain."
            }
            password = choice.password
            rememberPassword = choice.rememberPassword
        case let .failure(error):
            keychainMessage = String(describing: error)
        }
    }

    private var passwordChoice: RememberedPasswordChoice {
        RememberedPasswordChoice(password: password, rememberPassword: rememberPassword)
    }

    private var hasRememberedPassword: Bool {
        passwordAnswer?.savedPassword != nil
    }

    private func credentialPersistenceRequest(
        for profile: ConnectionProfile,
        over savedProfiles: ConnectionProfileList
    ) throws -> CredentialPersistenceRequest? {
        guard let key = KeychainCredentialKey(identity: profile.identity) else {
            return nil
        }

        if profile.rememberPassword {
            guard password.isEmpty == false else {
                throw ConnectionLaunchValidationError.missingRememberedPassword
            }
            return .save(key: key, password: password)
        }

        if hasRememberedPassword, savedProfiles.profiles(rememberingPasswordBeside: profile).isEmpty {
            return .delete(key: key)
        }
        return nil
    }

    private func persistCredentialChangeIfNeeded(
        _ request: CredentialPersistenceRequest?
    ) throws -> Result<CredentialPersistenceResult, Error>? {
        let result = persistCredentialsIfNeeded(request, store: credentialStore)
        if case let .failure(error) = result {
            throw error
        }
        return result
    }

    private func applyCredentialPersistenceResult(
        _ result: Result<CredentialPersistenceResult, Error>?
    ) {
        switch result {
        case .success(.saved):
            passwordAnswer = credentialKey.map { RememberedPasswordAnswer(key: $0, result: .success(password)) }
            rememberPassword = true
            keychainMessage = "Password saved to Keychain."
        case .success(.deleted):
            passwordAnswer = credentialKey.map { RememberedPasswordAnswer(key: $0, result: .success(nil)) }
            keychainMessage = "Saved password removed from Keychain."
        case let .failure(error):
            keychainMessage = String(describing: error)
        case nil:
            break
        }
    }
}

private enum ConnectionLaunchValidationError: Error, CustomStringConvertible {
    case missingRememberedPassword

    var description: String {
        switch self {
        case .missingRememberedPassword:
            "Password is required when remembering credentials."
        }
    }
}
