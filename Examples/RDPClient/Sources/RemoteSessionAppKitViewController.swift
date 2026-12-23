import AppKit
import os
import QuartzCore
import RDPKit
import RDPKitAppKit
import SystemConfiguration

@MainActor
final class RDPRemoteSessionViewController: NSViewController, NSTextFieldDelegate {
    private let credentialStore = KeychainCredentialStore()
    private let passwordLookup = RememberedPasswordLookup()
    private let clientLicenseStore = ClientLicenseStore()
    private let trustedCertificateStore = TrustedCertificateStore()
    private let sessionID: UUID
    private let sessionDisplayName: String
    private weak var launchStore: RDPConnectionLaunchStore?

    private var host = ""
    private var port = "3389"
    private var desktopWidth = "1920"
    private var desktopHeight = "1080"
    private var username = ""
    private var domain = ""
    private var password = ""
    private var passwordFieldSync = RDPPasswordFieldSync()
    private var rememberPassword = false
    private var hasRememberedPassword = false
    /// The form's account while it waits for Keychain's answer; nil once Keychain has answered.
    private var passwordRequest: RememberedPasswordRequest?
    /// Whether a connection waits for that answer, to start once it comes.
    private var connectsOncePasswordAnswered = false
    private var keychainMessage: String?
    private var hideCertificateWarnings = false
    private var timeoutSeconds = 10.0
    private var isConnecting = false
    private var activeSession: RDPLiveSession?
    private var sessionEndReason: RDPSessionEndReason?
    private var inputSession: RDPInputSession?
    /// The keyboard the current session announced.
    private var keyboard = RDPKeyboard.unitedStates
    private var displayControlSession: RDPDisplayControlSession?
    private var displayControlMessage: String?
    private var autoApplyViewerSize = true
    /// The desktop the last connection asked for.
    private var requestedDesktop: RDPConnectDesktop?
    private var pendingDisplayResizeTask: Task<Void, Never>?
    private var displayResize = RDPDisplayResizeDebounce()
    private var viewerPointSize: CGSize = .zero
    private var viewerPixelSize: RDPViewerPixelSize?
    private let clipboard: RDPRemoteSessionClipboard
    private var graphicsCapabilityProfile: RDPGraphicsCapabilityProfile = .automatic
    private var audioPlaybackEnabled = false
    /// Whether the input view types text as the Mac's layout does; it can change at any time.
    private var usesMacLayoutForText = false {
        didSet {
            remoteAppWindows?.usesMacLayoutForText = usesMacLayoutForText
        }
    }
    private let remoteApp: ConnectionRemoteApp
    /// The program's windows, in a RemoteApp session; this window then has the desktop's picture
    /// and the connection's status while there are none.
    let remoteAppWindows: RDPRemoteAppWindowsController?
    private var audioMessage: String?
    private var remoteAudioPlayer = RDPAudioPlayer()
    private var report: RDPConnectionReport?
    /// The last connection's report while it runs, for Stats for Nerds and the graphics path
    /// until `report` arrives.
    private var liveReport: RDPLiveConnectionReport?
    /// The session window's graphics path, from `currentReport`.
    private var graphicsPathSummary: String?
    private var serverCertificateInfo: RDPServerCertificateInfo?
    private var previewFrame: RDPFrameMetadata?
    /// The newest presented frame, for the diagnostics timer to publish its codec.
    private var latestPresentedFrame: RDPGraphicsFrameSnapshot?
    private var previewFrameCount = 0
    private var presentedFrameCount = 0
    private var viewerMetricsSummary: String?
    private var previewDecodeError: String?
    /// The server's layout as of the last frame, for Stats for Nerds.
    private var serverLayout: RDPServerLayout?
    private var hasPresentedFrame = false
    private var framePacing = RDPFramePacingState()
    private var renderMetricsStore = RDPRenderMetricsStore()
    private let diagnosticsModel = RemoteSessionDiagnosticsModel()
    private var certificateTrustedByApp = false
    private var certificateRefusal: CertificateRefusal?
    private var certificateTrustMessage: String?
    private var legacyCredSSPConsent = RDPLegacyCredSSPConsent()
    /// Whether the connection shown allows CredSSP below version 5, as the user agreed to.
    private var usesLegacyCredSSP = false
    private var formError: String?
    private var controlsVisible = false
    private var shouldAutoConnect = true
    private var diagnosticsTask: Task<Void, Never>?
    private var clipboardPollingTask: Task<Void, Never>?
    private var didClose = false

    private let rootStack = NSStackView()
    private let sidebarScrollView = NSScrollView()
    private let sidebarContentView = NSView()
    private let sidebarStack = NSStackView()
    private let detailView = RDPRemoteSessionAppKitDetailView()
    private lazy var framePresenter = RDPFramePresenter(videoView: detailView.displayView)
    private var sidebarWidthConstraint: NSLayoutConstraint?
    private var detailMinimumWidthConstraint: NSLayoutConstraint?

    private let hostField = NSTextField()
    let portField = NSTextField()
    private let desktopWidthField = NSTextField()
    private let desktopHeightField = NSTextField()
    private let usernameField = NSTextField()
    private let domainField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let rememberPasswordButton = NSButton(checkboxWithTitle: "Remember password in Keychain", target: nil, action: nil)
    private let autoApplyViewerSizeButton = NSButton(checkboxWithTitle: "Follow View Size", target: nil, action: nil)
    private let graphicsProfilePopup = NSPopUpButton()
    private let clipboardSharingButton = NSButton(checkboxWithTitle: "Share Clipboard", target: nil, action: nil)
    private let audioPlaybackButton = NSButton(checkboxWithTitle: "Request Remote Audio", target: nil, action: nil)
    private let macLayoutTextButton = NSButton(checkboxWithTitle: MacLayoutTextOption.title, target: nil, action: nil)
    private let hideCertificateWarningsButton = NSButton(checkboxWithTitle: UntrustedCertificatesOption.title, target: nil, action: nil)
    private let timeoutStepper = NSStepper()
    private let timeoutLabel = NSTextField(labelWithString: "")
    private let keychainLabel = NSTextField(labelWithString: "")
    private let viewerSizeLabel = NSTextField(labelWithString: "")
    private let displayControlLabel = NSTextField(labelWithString: "")
    private let clipboardLabel = NSTextField(labelWithString: "")
    private let audioLabel = NSTextField(labelWithString: "")
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)
    private let applyDisplayButton = NSButton(title: "Apply", target: nil, action: nil)
    private let useViewerSizeButton = NSButton(title: "Use View", target: nil, action: nil)
    private let applyViewerSizeButton = NSButton(title: "Apply View", target: nil, action: nil)
    private let temporaryClipboardButton = NSButton(title: "Share for 30s", target: nil, action: nil)
    private let syncClipboardButton = NSButton(title: "Sync Now", target: nil, action: nil)

    init(
        sessionID: UUID,
        draft: RDPConnectionDraft,
        launchStore: RDPConnectionLaunchStore
    ) {
        self.sessionID = sessionID
        sessionDisplayName = draft.displayName
        self.launchStore = launchStore
        host = draft.host
        port = String(draft.port)
        desktopWidth = String(draft.desktopWidth)
        desktopHeight = String(draft.desktopHeight)
        username = draft.username
        domain = draft.domain
        password = draft.password
        rememberPassword = draft.rememberPassword
        hideCertificateWarnings = draft.hideCertificateWarnings
        timeoutSeconds = Double(draft.timeoutSeconds)
        graphicsCapabilityProfile = draft.graphicsCapabilityProfile
        clipboard = RDPRemoteSessionClipboard(isSharingEnabled: draft.clipboardSharingEnabled)
        audioPlaybackEnabled = draft.audioPlaybackEnabled
        usesMacLayoutForText = draft.usesMacLayoutForText
        remoteApp = draft.remoteApp
        remoteAppWindows = draft.remoteApp.launch.map { _ in
            RDPRemoteAppWindowsController(untitledWindowTitle: draft.remoteApp.name)
        }
        remoteAppWindows?.usesMacLayoutForText = draft.usesMacLayoutForText
        super.init(nibName: nil, bundle: nil)
        if let passwordAnswer = draft.passwordAnswer {
            passwordLookup.take(passwordAnswer)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func loadView() {
        view = NSView()
        configureLayout()
        configureControls()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if remoteAppWindows != nil {
            configureRemoteAppWindows()
        }
        launchStore?.registerDiagnostics(diagnosticsModel, for: sessionID)
        startDiagnosticsLoop()
        startClipboardPollingLoop()
        render()
        loadRememberedPasswordIfAvailable(keepingEnteredPassword: true, after: .zero)
        connectAutomaticallyIfNeeded()
    }

    func closeSession() {
        guard didClose == false else {
            return
        }
        didClose = true
        // This window stays closed as the program's windows go.
        remoteAppWindows?.sessionWindow = nil
        diagnosticsTask?.cancel()
        clipboardPollingTask?.cancel()
        passwordLookup.cancel()
        launchStore?.unregisterDiagnostics(for: sessionID)
        cancelConnection(shouldRecordCancellation: false)
        withdrawSessionCommands()
    }

    func startSession() {
        shouldAutoConnect = false
        syncStateFromFields()
        beginConnection()
    }

    /// Publishes the Session menu state while this session's window is key, or one of its program's.
    func publishSessionCommands() {
        guard didClose == false, view.window?.isKeyWindow == true || remoteAppWindows?.hasKeyWindow == true else {
            return
        }
        launchStore?.sessionCommands.publish(
            RDPSessionCommandState(
                startTitle: connectButtonTitle,
                canStart: canStartConnection,
                canCancel: isConnecting,
                controlsVisible: areControlsShown,
                canSyncClipboard: clipboard.canSync,
                canStartTemporaryClipboardSharing: clipboard.canStartTemporarySharing,
                usesMacLayoutForText: usesMacLayoutForText
            ),
            from: self
        )
    }

    func withdrawSessionCommands() {
        launchStore?.sessionCommands.withdraw(self)
    }

    deinit {
        MainActor.assumeIsolated {
            closeSession()
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === passwordField {
            passwordFieldSync.userEdited()
        }
        // The window connects by itself only with the fields it opened with, and a connection
        // waiting for Keychain only with the fields it was started with.
        shouldAutoConnect = false
        connectsOncePasswordAnswered = false
        let previousCredentialLookupSignature = credentialLookupSignature
        syncStateFromFields()
        if previousCredentialLookupSignature != credentialLookupSignature {
            loadRememberedPasswordIfAvailable()
        }
        render()
    }

    private func configureLayout() {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        rootStack.orientation = .horizontal
        rootStack.alignment = .top
        rootStack.distribution = .fill
        rootStack.spacing = 0
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rootStack)

        sidebarScrollView.setContentHuggingPriority(.required, for: .horizontal)
        sidebarScrollView.setContentCompressionResistancePriority(.required, for: .horizontal)
        sidebarScrollView.hasVerticalScroller = true
        sidebarScrollView.drawsBackground = true
        sidebarScrollView.backgroundColor = .controlBackgroundColor
        sidebarScrollView.borderType = .noBorder
        sidebarScrollView.translatesAutoresizingMaskIntoConstraints = false
        sidebarScrollView.documentView = sidebarContentView

        sidebarContentView.translatesAutoresizingMaskIntoConstraints = false
        sidebarContentView.addSubview(sidebarStack)
        sidebarStack.orientation = .vertical
        sidebarStack.alignment = .leading
        sidebarStack.spacing = 14
        sidebarStack.edgeInsets = NSEdgeInsets(top: 16, left: 14, bottom: 16, right: 14)
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false

        detailView.translatesAutoresizingMaskIntoConstraints = false
        detailView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detailView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailView.onToggleControls = { [weak self] in self?.toggleSessionControls() }
        detailView.onConnect = { [weak self] in self?.startSession() }
        detailView.onCancel = { [weak self] in self?.cancelConnection() }
        detailView.onOpenDiagnostics = { [weak self] in self?.openDiagnosticsWindow() }
        detailView.onTrustCertificate = { [weak self] in self?.trustCurrentCertificate() }
        detailView.onForgetCertificate = { [weak self] in self?.forgetCurrentCertificate() }
        detailView.onAllowLegacyCredSSP = { [weak self] in self?.allowLegacyCredSSP() }
        detailView.onSurfaceSizeChange = { [weak self] size in self?.updateViewerSurfaceSize(size) }
        let frameClockView = framePresenter.clockView
        frameClockView.translatesAutoresizingMaskIntoConstraints = false
        framePresenter.onShow = { [weak self] presentation in
            if self?.noteShownFrame(presentation) == true {
                self?.render()
            }
        }
        framePresenter.onTimingChange = { [weak self] nextState in
            self?.updateFramePacing(nextState)
        }

        rootStack.addArrangedSubview(sidebarScrollView)
        rootStack.addArrangedSubview(detailView)
        view.addSubview(frameClockView)

        let sidebarWidthConstraint = sidebarScrollView.widthAnchor.constraint(equalToConstant: 312)
        self.sidebarWidthConstraint = sidebarWidthConstraint
        let detailMinimumWidthConstraint = detailView.widthAnchor.constraint(greaterThanOrEqualTo: rootStack.widthAnchor)
        self.detailMinimumWidthConstraint = detailMinimumWidthConstraint

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: view.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            sidebarWidthConstraint,
            detailMinimumWidthConstraint,
            sidebarScrollView.heightAnchor.constraint(equalTo: rootStack.heightAnchor),
            detailView.heightAnchor.constraint(equalTo: rootStack.heightAnchor),
            sidebarContentView.widthAnchor.constraint(equalTo: sidebarScrollView.contentView.widthAnchor),
            sidebarStack.leadingAnchor.constraint(equalTo: sidebarContentView.leadingAnchor),
            sidebarStack.trailingAnchor.constraint(equalTo: sidebarContentView.trailingAnchor),
            sidebarStack.topAnchor.constraint(equalTo: sidebarContentView.topAnchor),
            sidebarStack.bottomAnchor.constraint(equalTo: sidebarContentView.bottomAnchor),

            frameClockView.widthAnchor.constraint(equalToConstant: 1),
            frameClockView.heightAnchor.constraint(equalToConstant: 1),
            frameClockView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            frameClockView.topAnchor.constraint(equalTo: view.topAnchor),
        ])
    }

    private func configureControls() {
        for field in [hostField, portField, desktopWidthField, desktopHeightField, usernameField, domainField, passwordField] {
            field.delegate = self
            field.target = self
            field.action = #selector(textFieldAction(_:))
            field.lineBreakMode = .byTruncatingTail
        }
        portField.formatter = Self.portFormatter()
        desktopWidthField.formatter = Self.integerFormatter(in: 0 ... 8192)
        desktopHeightField.formatter = Self.integerFormatter(in: 0 ... 8192)

        configureCheckbox(autoApplyViewerSizeButton, action: #selector(toggleAutoApplyViewerSize(_:)))
        configureCheckbox(rememberPasswordButton, action: #selector(toggleRememberPassword(_:)))
        configureCheckbox(clipboardSharingButton, action: #selector(toggleClipboardSharing(_:)))
        configureCheckbox(audioPlaybackButton, action: #selector(toggleAudioPlayback(_:)))
        configureCheckbox(macLayoutTextButton, action: #selector(toggleMacLayoutText(_:)))
        macLayoutTextButton.toolTip = MacLayoutTextOption.help
        configureCheckbox(hideCertificateWarningsButton, action: #selector(toggleHideCertificateWarnings(_:)))
        hideCertificateWarningsButton.toolTip = UntrustedCertificatesOption.help

        graphicsProfilePopup.removeAllItems()
        for profile in RDPGraphicsCapabilityProfile.allCases {
            graphicsProfilePopup.addItem(withTitle: profile.displayName)
            graphicsProfilePopup.lastItem?.representedObject = profile.rawValue
        }
        graphicsProfilePopup.target = self
        graphicsProfilePopup.action = #selector(graphicsProfileChanged(_:))

        timeoutStepper.minValue = 3
        timeoutStepper.maxValue = 60
        timeoutStepper.increment = 1
        timeoutStepper.target = self
        timeoutStepper.action = #selector(timeoutChanged(_:))

        connectButton.target = self
        connectButton.action = #selector(connectPressed(_:))
        connectButton.bezelStyle = .rounded
        connectButton.keyEquivalent = "\r"

        cancelButton.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Cancel")
        cancelButton.imagePosition = .imageOnly
        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancelPressed(_:))

        applyDisplayButton.target = self
        applyDisplayButton.action = #selector(applyDisplayPressed(_:))
        useViewerSizeButton.target = self
        useViewerSizeButton.action = #selector(useViewerSizePressed(_:))
        applyViewerSizeButton.target = self
        applyViewerSizeButton.action = #selector(applyViewerSizePressed(_:))
        temporaryClipboardButton.target = self
        temporaryClipboardButton.action = #selector(temporaryClipboardPressed(_:))
        syncClipboardButton.target = self
        syncClipboardButton.action = #selector(syncClipboardPressed(_:))

        for label in [keychainLabel, viewerSizeLabel, displayControlLabel, clipboardLabel, audioLabel] {
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
        }

        sidebarStack.addArrangedSubview(section("Connection", [
            labeledField("Host", hostField),
            labeledField("Port", portField, fieldWidth: 96),
        ]))
        let graphicsProfileControl = labeledControl("Graphics Profile", graphicsProfilePopup)
        // A RemoteApp's desktop has the screen's size, whatever this window's.
        sidebarStack.addArrangedSubview(section("Display", remoteAppWindows == nil ? [
            autoApplyViewerSizeButton,
            sizeRow(),
            viewerSizeActionsRow(),
            viewerSizeLabel,
            graphicsProfileControl,
            displayControlLabel,
        ] : [graphicsProfileControl]))
        sidebarStack.addArrangedSubview(section("Credentials", [
            labeledField("Username", usernameField),
            labeledField("Domain", domainField),
            labeledField("Password", passwordField),
            rememberPasswordButton,
            keychainLabel,
        ]))
        sidebarStack.addArrangedSubview(section("Clipboard", [
            clipboardSharingButton,
            temporaryClipboardButton,
            syncClipboardButton,
            clipboardLabel,
        ]))
        sidebarStack.addArrangedSubview(section("Audio", [
            audioPlaybackButton,
            audioLabel,
        ]))
        sidebarStack.addArrangedSubview(section("Keyboard", [
            macLayoutTextButton,
        ]))
        sidebarStack.addArrangedSubview(section("Security", [
            hideCertificateWarningsButton,
            timeoutRow(),
        ]))
        sidebarStack.addArrangedSubview(actionRow())
    }

    private func render() {
        syncFieldsFromState()
        renderSidebar()
        renderDetail()
        updateFrameClock()
        syncDiagnosticsSnapshot()
        publishSessionCommands()
    }

    private func renderSidebar() {
        sidebarScrollView.isHidden = !controlsVisible
        sidebarWidthConstraint?.constant = controlsVisible ? 312 : 0
        detailMinimumWidthConstraint?.constant = controlsVisible ? -312 : 0
        autoApplyViewerSizeButton.state = autoApplyViewerSize ? .on : .off
        rememberPasswordButton.state = rememberPassword ? .on : .off
        rememberPasswordButton.isEnabled = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        clipboardSharingButton.state = clipboard.isSharingEnabled ? .on : .off
        audioPlaybackButton.state = audioPlaybackEnabled ? .on : .off
        macLayoutTextButton.state = usesMacLayoutForText ? .on : .off
        hideCertificateWarningsButton.state = hideCertificateWarnings ? .on : .off
        graphicsProfilePopup.selectItem(withTitle: graphicsCapabilityProfile.displayName)
        graphicsProfilePopup.isEnabled = !isConnecting

        timeoutStepper.doubleValue = timeoutSeconds
        timeoutLabel.stringValue = "Timeout: \(Int(timeoutSeconds))s"
        keychainLabel.stringValue = keychainMessage ?? ""
        keychainLabel.isHidden = keychainMessage == nil
        viewerSizeLabel.stringValue = viewerPixelSize?.label ?? ""
        viewerSizeLabel.isHidden = viewerPixelSize == nil
        displayControlLabel.stringValue = displayControlMessage ?? displayControlStatusText
        clipboardLabel.stringValue = clipboard.statusMessage
        audioLabel.stringValue = audioStatusMessage

        applyDisplayButton.isEnabled = isConnecting && displayControlSession != nil
        useViewerSizeButton.isEnabled = viewerPixelSize != nil
        applyViewerSizeButton.isEnabled = isConnecting && displayControlSession != nil && viewerPixelSize != nil
        temporaryClipboardButton.title = clipboard.temporarySharingButtonTitle
        temporaryClipboardButton.isEnabled = clipboard.canStartTemporarySharing
        syncClipboardButton.isEnabled = clipboard.canSync
        connectButton.title = connectButtonTitle
        connectButton.isEnabled = canStartConnection
        cancelButton.isHidden = !isConnecting
        cancelButton.isEnabled = isConnecting
    }

    /// Whether windows of the session's program have shown: a server need not send its desktop's
    /// picture too.
    private var hasShownProgram: Bool {
        remoteAppWindows.map { [.windows, .noWindow].contains($0.phase) } == true
    }

    private func renderDetail() {
        let frame = previewFrame ?? report?.firstDesktopFrame.map(RDPFrameMetadata.init)
        let status = RDPRemoteSessionAppKitStatus(
            reportStatus: report?.status,
            sessionEndReason: sessionEndReason,
            hasPresentedFrame: hasPresentedFrame || hasShownProgram,
            isConnecting: isConnecting,
            startingProgram: remoteAppWindows?.phase == .starting ? remoteApp.name : nil
        )
        let certificateNotice = certificateNoticeState()
        detailView.render(
            frame: frame,
            frameCount: previewFrameCount,
            hasPresentedFrame: hasPresentedFrame,
            status: status,
            decodeError: previewDecodeError,
            metricsSummary: viewerMetricsSummary,
            graphicsPathSummary: graphicsPathSummary,
            inputSession: inputSession,
            keyboard: keyboard,
            usesMacLayoutForText: usesMacLayoutForText,
            isConnecting: isConnecting,
            formError: formError,
            sessionEndReason: sessionEndReason,
            certificateNotice: certificateNotice,
            usesLegacyRSAKeyExchange: usesLegacyRSAKeyExchange,
            legacyCredSSPNotice: legacyCredSSPNoticeState(),
            controlsVisible: controlsVisible,
            connectTitle: connectButtonTitle,
            canConnect: canStartConnection,
            canCancel: isConnecting
        )
    }

    private func legacyCredSSPNoticeState() -> RDPAppKitNoticeState? {
        if let offer = legacyCredSSPConsent.offer {
            return RDPAppKitNoticeState(
                title: "Outdated Network Level Authentication",
                message: "\(offer.target.host) signs in with CredSSP \(offer.version), from before the 2018 "
                    + "security update (CVE-2018-0886). Anyone able to intercept the connection could use your "
                    + "sign-in on other servers. Connect anyway only if you trust this network.",
                systemImage: "lock.trianglebadge.exclamationmark.fill",
                actionTitle: "Connect Anyway",
                action: .allowLegacyCredSSP
            )
        }
        // Agreed to, while the connection it is for starts, or once it has.
        guard usesLegacyCredSSP || legacyCredSSPConsent.allowedTarget != nil else {
            return nil
        }
        return RDPAppKitNoticeState(
            title: "Outdated Network Level Authentication",
            message: "You allowed this connection an outdated CredSSP version, from before the 2018 security "
                + "update (CVE-2018-0886). The next connection asks again.",
            systemImage: "lock.trianglebadge.exclamationmark",
            actionTitle: nil,
            action: nil
        )
    }

    /// The user agreed to connect again with the CredSSP version the server was refused for.
    private func allowLegacyCredSSP() {
        guard !isConnecting, legacyCredSSPConsent.allow() else {
            return
        }
        beginConnection()
    }

    private func certificateNoticeState() -> RDPAppKitNoticeState? {
        if certificateTrustedByApp {
            return RDPAppKitNoticeState(
                title: "Certificate",
                message: certificateTrustMessage ?? "Certificate trusted for this host.",
                systemImage: "checkmark.shield.fill",
                actionTitle: "Forget Certificate",
                action: .forgetCertificate
            )
        }
        switch certificateRefusal {
        case .changed:
            return RDPAppKitNoticeState(
                title: "Certificate Changed",
                message: "Trust the new certificate only if you know why the server's certificate changed.",
                systemImage: "lock.trianglebadge.exclamationmark.fill",
                actionTitle: "Trust and Connect",
                action: .trustCertificate
            )
        case .untrusted:
            let fingerprint = serverCertificateInfo?.sha256.map { " SHA-256: \($0)" } ?? ""
            return RDPAppKitNoticeState(
                title: "Untrusted Certificate",
                message: "This Mac does not trust the server's certificate. Trust it only if you expect it, "
                    + "such as a server's self-signed certificate.\(fingerprint)",
                systemImage: "lock.trianglebadge.exclamationmark.fill",
                actionTitle: "Trust and Connect",
                action: .trustCertificate
            )
        case nil:
            break
        }
        // Only a refused certificate is offered for trust. The session's other warnings are not
        // about the certificate; Stats for Nerds lists them.
        if let certificateTrustMessage {
            return RDPAppKitNoticeState(
                title: "Certificate",
                message: certificateTrustMessage,
                systemImage: "lock.fill",
                actionTitle: nil,
                action: nil
            )
        }
        return nil
    }

    private func updateFrameClock() {
        framePresenter.isPacing = isConnecting
    }

    private func startDiagnosticsLoop() {
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { @MainActor [weak self] in
            while Task.isCancelled == false {
                self?.publishLatestFrameMetadata()
                // The overlay's rolling rates fall when traffic stops, which records nothing,
                // and the live report's graphics path changes without a callback.
                let metricsChanged = self?.publishRenderMetricsSnapshotIfNeeded() == true
                let graphicsPathChanged = self?.updateGraphicsPathSummary() == true
                if metricsChanged || graphicsPathChanged {
                    self?.render()
                }
                self?.syncDiagnosticsSnapshot()
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func startClipboardPollingLoop() {
        clipboardPollingTask?.cancel()
        clipboardPollingTask = Task { @MainActor [weak self] in
            while Task.isCancelled == false {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard Task.isCancelled == false, let self else {
                    return
                }
                clipboard.poll()
                render()
            }
        }
    }

    func openDiagnosticsWindow() {
        syncDiagnosticsSnapshot()
        launchStore?.openDiagnostics(for: sessionID)
    }

    private func syncDiagnosticsSnapshot() {
        let renderMetrics = renderMetricsStore.metrics
        let now = Date()
        let nextSnapshot = RemoteSessionDiagnosticsSnapshot(
            title: sessionDisplayName,
            report: currentReport,
            previewFrame: previewFrame,
            previewFrameCount: previewFrameCount,
            presentedFrameCount: presentedFrameCount,
            previewDecodeError: previewDecodeError,
            serverLayout: serverLayout,
            renderMetrics: renderMetrics,
            rollingFramesPerSecond: renderMetrics.rollingFramesPerSecond(at: now),
            rollingWireMegabitsPerSecond: renderMetrics.rollingWireMegabitsPerSecond(at: now),
            averageWireMegabitsPerSecond: renderMetrics.averageWireMegabitsPerSecond(at: now),
            framePacing: framePacing,
            sessionEndReason: sessionEndReason,
            serverCertificateInfo: serverCertificateInfo,
            viewerPixelSize: viewerPixelSize,
            requestedDesktopSize: requestedDesktopSizeLabel,
            inputReady: inputSession != nil,
            displayControlReady: displayControlSession != nil,
            clipboardReady: clipboard.session != nil,
            clipboardSharingEnabled: clipboard.isSharingEnabled,
            audioPlaybackEnabled: audioPlaybackEnabled,
            certificateTrustedByApp: certificateTrustedByApp,
            certificateTrustMessage: certificateTrustMessage,
            legacyRSAKeyExchange: usesLegacyRSAKeyExchange,
            legacyCredSSP: usesLegacyCredSSP,
            formError: formError,
            isConnecting: isConnecting
        )
        diagnosticsModel.updateSnapshot(nextSnapshot)
    }

    private func beginConnection() {
        activeSession?.cancel()
        detachSessionChannels()
        activeSession = nil
        sessionEndReason = nil
        isConnecting = false

        formError = nil
        report = nil
        liveReport = nil
        graphicsPathSummary = nil
        serverCertificateInfo = nil
        previewFrame = nil
        latestPresentedFrame = nil
        previewFrameCount = 0
        presentedFrameCount = 0
        viewerMetricsSummary = nil
        previewDecodeError = nil
        serverLayout = nil
        resetFramePresentationState()
        renderMetricsStore.reset()
        certificateTrustedByApp = false
        certificateRefusal = nil
        certificateTrustMessage = nil
        usesLegacyCredSSP = false
        // Connecting saves, keeps or removes a saved password, so it waits for Keychain's answer
        // about the form's account: the lookup's, never a read of its own, as a read under way
        // cannot be stopped and a second one could ask the user to allow access again.
        connectsOncePasswordAnswered = passwordRequest != nil
        guard passwordRequest == nil else {
            lookUpRequestedPassword(after: .zero)
            render()
            return
        }

        let target: RDPConnectionTarget
        let requestedDesktopSize: RDPDesktopSize
        do {
            target = try RDPConnectionTarget(host: host, portText: port)
            requestedDesktopSize = try RDPDesktopSize(widthText: desktopWidth, heightText: desktopHeight)
        } catch {
            formError = String(describing: error)
            render()
            return
        }
        usesLegacyCredSSP = legacyCredSSPConsent.connect(to: target)

        let trimmedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = RDPConnectionIdentity(
            host: target.host,
            port: target.port,
            username: trimmedUsername,
            domain: trimmedDomain
        )
        let credentialKey = KeychainCredentialKey(identity: identity)
        let clientLicenseKey = ClientLicenseStoreKey(identity: identity)
        let credentials: RDPCredentials?
        do {
            credentials = try RDPCredentials.validated(
                username: trimmedUsername,
                domain: trimmedDomain,
                password: password
            )
        } catch {
            formError = String(describing: error)
            render()
            return
        }
        let credentialPersistenceRequest = credentialPersistenceRequest(
            identity: identity,
            key: credentialKey,
            password: password,
            hasCredentials: credentials != nil
        )

        keyboard = RDPMacKeyboardLayout.current()
        let connectDesktop: RDPConnectDesktop
        if let remoteAppWindows, let screen = view.window?.screen ?? NSScreen.main {
            connectDesktop = RDPConnectDesktop(
                remoteAppWindows.show(on: screen, isAtScreenScale: remoteApp.usesScreenScale)
            )
        } else {
            connectDesktop = RDPConnectDesktop(
                fieldSize: requestedDesktopSize,
                followsViewSize: autoApplyViewerSize,
                viewerPointSize: viewerPointSize,
                viewerPixelSize: viewerPixelSize
            )
        }
        requestedDesktop = connectDesktop
        var configuration = RDPConnectionConfiguration(
            target: target,
            credentials: credentials,
            timeoutSeconds: Int(timeoutSeconds),
            hideCertificateWarnings: hideCertificateWarnings,
            graphicsFrameCaptureLimit: nil,
            desktopSize: connectDesktop.size,
            // Joined even when sharing is off, so sharing can start mid-session; the
            // clipboard bridge decides what crosses.
            clipboardEnabled: true,
            // The server's first copy can arrive before the bridge attaches on the main thread,
            // so nothing is fetched until the bridge applies the sharing choice; turning
            // fetching on then fetches a copy that came in between.
            clipboardFetchesRemoteCopies: false,
            audioPlaybackEnabled: audioPlaybackEnabled,
            graphicsCapabilityProfile: graphicsCapabilityProfile,
            // A certificate that refuses ECDHE gets a second connection with RSA key exchange,
            // before any credential is sent.
            legacyRSAKeyExchange: .fallback,
            legacyCredSSP: usesLegacyCredSSP,
            // The Mac's name, as servers list clients; RDPKit cuts it to 15 characters.
            clientName: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "RDPKIT"
        )
        configuration.keyboard = keyboard
        configuration.scaleFactors = connectDesktop.scaleFactors
        configuration.remoteApp = remoteApp.launch
        remoteAppWindows?.keyboard = keyboard
        // The first connection into the local network can fail as unreachable while macOS asks
        // whether RDPClient may reach it; a try a second later gets past that.
        configuration.connectAttempts = 3
        configuration.connectRetryDelay = 1
        let sessionConfiguration = configuration

        let session = RDPLiveSession(threadName: "RDPClient session")
        let cancellation = session.cancellation
        let connectionStartedAt = Date()
        activeSession = session
        RDPRunningSessions.shared.track(session)
        liveReport = session.liveReport
        renderMetricsStore.reset(connectionStartedAt: connectionStartedAt)
        updateViewerMetricsSummary(renderMetricsStore.metrics)
        isConnecting = true
        render()

        // The handlers hold the controller weakly, so a closed one is not kept alive.
        let recipient = session.recipient(self)
        let credentialStore = credentialStore
        let clientLicenseStore = clientLicenseStore
        let trustedCertificateStore = trustedCertificateStore
        let remoteAudioPlayer = remoteAudioPlayer
        let acceptsUntrustedCertificates = hideCertificateWarnings
        // RDPLiveSession runs RDPSessionClient.run on a thread of its own, as it blocks for the
        // whole session, decodes frames off it, and drops what is still to come once cancelled.
        session.start(
            events: RDPLiveSession.Events(
                onFrameDecoded: { [weak self] presentation, receivedAt, decodedAt, timing in
                    guard let controller = self else {
                        return
                    }
                    let decodeErrorCleared = controller.previewDecodeError != nil
                    controller.previewDecodeError = nil
                    let shouldForceMetricsSnapshot = !controller.hasPresentedFrame
                    controller.renderMetricsStore.recordDecodedFrame(
                        presentation.frame,
                        receivedAt: receivedAt,
                        decodedAt: decodedAt,
                        timing: timing
                    )
                    let metricsChanged = controller.publishRenderMetricsSnapshotIfNeeded(
                        force: shouldForceMetricsSnapshot,
                        at: decodedAt
                    )
                    controller.remoteAppWindows?.present(presentation)
                    let presentationChanged = controller.presentDecodedFrame(presentation)
                    if decodeErrorCleared || metricsChanged || presentationChanged {
                        controller.render()
                    }
                },
                onFrameDecodeFailed: { [weak self] receivedAt, errorDescription in
                    guard let controller = self else {
                        return
                    }
                    // Video waiting for a keyframe fails every frame with the same error.
                    let decodeErrorChanged = controller.previewDecodeError != errorDescription
                    controller.previewDecodeError = errorDescription
                    controller.renderMetricsStore.recordDecodeFailure(
                        receivedAt: receivedAt,
                        errorDescription: errorDescription
                    )
                    let metricsChanged = controller.publishRenderMetricsSnapshotIfNeeded(at: receivedAt)
                    if decodeErrorChanged || metricsChanged {
                        controller.render()
                    }
                },
                onWireReceive: { [weak self] sample in
                    guard let controller = self else {
                        return
                    }
                    controller.renderMetricsStore.recordWireReceive(sample)
                    if controller.publishRenderMetricsSnapshotIfNeeded(at: sample.receivedAt) {
                        controller.render()
                    }
                },
                onServerLayout: { [weak self] layout in
                    self?.serverLayout = layout
                    self?.remoteAppWindows?.updateLayout(layout)
                },
                onEnd: { nextReport in
                    // The report's first frame is shown only when the session presented none.
                    let firstFrameDecodeResult = (nextReport.presentedFrameCount ?? 0) > 0
                        ? nil
                        : nextReport.firstDesktopFrame.map(decodeReportFirstFrame)
                    recipient.deliver { controller in
                        controller.framePresenter.flush()
                        controller.publishRenderMetricsSnapshotIfNeeded(force: true)
                        controller.report = nextReport
                        controller.updateGraphicsPathSummary()
                        let certificateHost = controller.serverCertificateInfo?.host ?? target.host
                        if let certificateTrusted = nextReport.certificateTrusted {
                            controller.serverCertificateInfo = RDPServerCertificateInfo(
                                trusted: certificateTrusted,
                                sha256: nextReport.certificateSHA256,
                                warnings: nextReport.warnings,
                                host: certificateHost
                            )
                        }
                        controller.certificateTrustedByApp = controller.trustedCertificateStore.isTrusted(
                            host: certificateHost,
                            port: target.port,
                            sha256: nextReport.certificateSHA256
                        )
                        if controller.previewFrame == nil {
                            controller.previewFrame = nextReport.firstDesktopFrame.map(RDPFrameMetadata.init)
                        }
                        if controller.hasPresentedFrame == false,
                           let firstFrameDecodeResult
                        {
                            switch firstFrameDecodeResult {
                            case let .decoded(presentation, receivedAt, decodedAt, timing):
                                controller.renderMetricsStore.recordDecodedFrame(
                                    presentation.frame,
                                    receivedAt: receivedAt,
                                    decodedAt: decodedAt,
                                    timing: timing
                                )
                                controller.publishRenderMetricsSnapshotIfNeeded(force: true, at: decodedAt)
                                controller.framePresenter.present(presentation)
                            case let .failed(receivedAt, errorDescription):
                                controller.previewDecodeError = errorDescription
                                controller.renderMetricsStore.recordDecodeFailure(
                                    receivedAt: receivedAt,
                                    errorDescription: errorDescription
                                )
                                controller.publishRenderMetricsSnapshotIfNeeded(force: true, at: receivedAt)
                            }
                        }
                        // After the report's first frame had its chance to be shown.
                        controller.sessionEndReason = RDPSessionEndReason(
                            report: nextReport,
                            showedDesktop: controller.hasPresentedFrame || controller.hasShownProgram
                        )
                        controller.legacyCredSSPConsent.connectionEnded(report: nextReport)
                        if controller.remoteAppWindows?.phase == .noWindow, nextReport.failure == nil {
                            // The program's last window had closed: there is nothing left to say.
                            controller.view.window?.close()
                            return
                        }
                        controller.detachSessionChannels()
                        controller.isConnecting = false
                        controller.activeSession = nil
                        controller.lookUpRequestedPassword()
                        controller.render()
                        if controller.sessionEndReason?.offersCredentials == true {
                            controller.offerCredentials()
                        }
                    }
                }
            )
        ) { run in
            RDPSessionClient().run(
                configuration: sessionConfiguration,
                // A frame that fails to decode leaves stale pixels, not a broken session, so the
                // session goes on, acknowledges it, and asks the server for a keyframe for video.
                onGraphicsFrame: run.onGraphicsFrame,
                onInputReady: { session in
                    let persistence = rdpCredentialPersistenceOnceReady(
                        credentialPersistenceRequest,
                        credentialsVerified: session.connectionContext.credentialsVerifiedBeforeActivation
                    )
                    let persistenceResult = persistCredentialsIfNeeded(persistence.request, store: credentialStore)
                    if let persistenceResult {
                        recipient.deliver { controller in
                            controller.applyCredentialPersistenceResult(persistenceResult)
                            controller.render()
                        }
                    } else if persistence.droppedUncheckedSave {
                        recipient.deliver { controller in
                            controller.keychainMessage = "Password not saved: the server did not check it before "
                                + "the session, as it does not use Network Level Authentication."
                            controller.render()
                        }
                    }
                    recipient.deliver { controller in
                        controller.inputSession = session
                        controller.remoteAppWindows?.inputSession = session
                        controller.render()
                    }
                },
                onDisplayControlReady: { session in
                    recipient.deliver { controller in
                        controller.displayControlBecameReady(session)
                    }
                },
                onRemoteAppReady: { session in
                    recipient.deliver { controller in
                        controller.remoteAppWindows?.attach(session)
                    }
                },
                onRemoteAppEvent: { event in
                    recipient.deliver { controller in
                        controller.remoteAppWindows?.handle(event)
                    }
                },
                onClipboardReady: { session in
                    recipient.deliver { controller in
                        controller.clipboard.attach(session)
                        controller.render()
                    }
                },
                // Each remote copy comes with its number, so the bridge can drop one that a
                // publish on the main thread replaced before the copy got there.
                onClipboardText: { text, copyNumber in
                    recipient.deliver { controller in
                        controller.clipboard.receiveText(text, copyNumber: copyNumber)
                        controller.render()
                    }
                },
                onClipboardFileGroupDescriptor: { descriptorList, copyNumber in
                    recipient.deliver { controller in
                        controller.clipboard.receiveFileList(descriptorList, copyNumber: copyNumber)
                        controller.render()
                    }
                },
                onClipboardRemoteCopyUnavailable: { isEmpty, copyNumber in
                    recipient.deliver { controller in
                        controller.clipboard.receiveRemoteCopyUnavailable(isEmpty: isEmpty, copyNumber: copyNumber)
                        controller.render()
                    }
                },
                onClipboardLocalFilePasteProgress: { progress in
                    recipient.deliver { controller in
                        controller.clipboard.receiveLocalFilePasteProgress(progress)
                        controller.render()
                    }
                },
                onAudioSample: { sample in
                    recipient.deliver { controller in
                        guard controller.audioPlaybackEnabled else {
                            return
                        }
                        let nextMessage: String
                        do {
                            nextMessage = try controller.remoteAudioPlayer.enqueue(sample)
                                ? controller.remoteAudioPlayer.statusMessage
                                : "Dropping delayed audio."
                        } catch {
                            nextMessage = String(describing: error)
                        }
                        if controller.audioMessage != nextMessage {
                            controller.audioMessage = nextMessage
                            controller.render()
                        }
                    }
                },
                // Read before each onAudioSample: the queue ahead of that sample is the one the
                // player holds, once the samples before it have reached the main actor.
                audioPlaybackDelay: {
                    remoteAudioPlayer.playbackDelay
                },
                onCertificate: { certificateInfo in
                    // Cancelling here closes the connection before any credential is sent.
                    let refusal = trustedCertificateStore.refusal(
                        of: certificateInfo,
                        port: target.port,
                        acceptsUntrusted: acceptsUntrustedCertificates
                    )
                    if refusal != nil {
                        cancellation.cancel()
                    }
                    recipient.deliver { controller in
                        controller.serverCertificateInfo = certificateInfo
                        // After a server redirection, the certificate belongs to the redirection target.
                        controller.certificateTrustedByApp = controller.trustedCertificateStore.isTrusted(
                            host: certificateInfo.host,
                            port: target.port,
                            sha256: certificateInfo.sha256
                        )
                        if let refusal {
                            controller.refuseCertificate(refusal)
                        }
                        controller.render()
                    }
                },
                // A license the server issued earlier is read only once a server asks for one. The
                // Keychain read blocks, and can wait for the user to allow access; RDPKit starts
                // the next deadline once it returns.
                storedClientLicenseProvider: {
                    do {
                        return try clientLicenseStore.license(for: clientLicenseKey)
                    } catch {
                        recipient.deliver { controller in
                            controller.keychainMessage = String(describing: error)
                            controller.render()
                        }
                        return nil
                    }
                },
                // Saved as it arrives, so it stays valid even when the user ends the session.
                onClientLicenseIssued: { license in
                    guard let result = persistClientLicenseIfNeeded(license, key: clientLicenseKey, store: clientLicenseStore) else {
                        return
                    }
                    recipient.deliver { controller in
                        controller.applyClientLicensePersistenceResult(result)
                        controller.render()
                    }
                },
                onWireReceive: run.onWireReceive,
                liveReport: run.liveReport,
                cancellation: run.cancellation
            )
        }
    }

    /// Shows the frame now or at the display's next refresh, the first at once; returns whether
    /// a frame it replaced changed the metrics shown.
    @discardableResult
    private func presentDecodedFrame(_ presentation: RDPDecodedFramePresentation) -> Bool {
        guard framePresenter.present(presentation) == .replaced else {
            return false
        }
        let skippedAt = Date()
        renderMetricsStore.recordSkippedPresentationFrame(at: skippedAt)
        return publishRenderMetricsSnapshotIfNeeded(at: skippedAt)
    }

    private func updateFramePacing(_ nextState: RDPFramePacingState) {
        let currentBackingScaleFactor = framePacing.backingScaleFactor
        guard framePacing != nextState else {
            return
        }

        framePacing = nextState
        updateViewerMetricsSummary(renderMetricsStore.metrics)
        if currentBackingScaleFactor != nextState.backingScaleFactor {
            refreshViewerPixelSize()
        }
        render()
    }

    /// Notes a frame the presenter showed; returns whether the view needs a render: for the
    /// first frame, or a new desktop size that the canvas and input mapping follow.
    private func noteShownFrame(_ presentation: RDPDecodedFramePresentation) -> Bool {
        let wasFirstPresentedFrame = hasPresentedFrame == false
        let sizeChanged = previewFrame.map {
            $0.width != presentation.frame.width || $0.height != presentation.frame.height
        } ?? true
        presentedFrameCount += 1
        if sizeChanged {
            previewFrame = RDPFrameMetadata(presentation.frame)
            latestPresentedFrame = nil
        } else {
            latestPresentedFrame = presentation.frame
        }
        if wasFirstPresentedFrame {
            hasPresentedFrame = true
        }
        return wasFirstPresentedFrame || sizeChanged
    }

    /// AVC444 and mixed content switch codec names from frame to frame, as direct and composed
    /// presentations alternate, so the codec is published at the diagnostics rate.
    private func publishLatestFrameMetadata() {
        guard let latestPresentedFrame else {
            return
        }
        self.latestPresentedFrame = nil
        guard let previewFrame,
              previewFrame.codecName != latestPresentedFrame.codecName
              || previewFrame.videoCodec != latestPresentedFrame.videoCodec
        else {
            return
        }
        self.previewFrame = RDPFrameMetadata(latestPresentedFrame)
        render()
    }

    @discardableResult
    private func publishRenderMetricsSnapshotIfNeeded(
        force: Bool = false,
        at timestamp: Date = Date()
    ) -> Bool {
        guard let snapshot = renderMetricsStore.snapshotIfNeeded(force: force, at: timestamp) else {
            return false
        }
        var didChange = false
        if previewFrameCount != snapshot.decodedFrameCount {
            previewFrameCount = snapshot.decodedFrameCount
            didChange = true
        }
        didChange = updateViewerMetricsSummary(snapshot) || didChange
        return didChange
    }

    @discardableResult
    private func updateViewerMetricsSummary(_ metrics: RDPRenderMetrics) -> Bool {
        let nextSummary = compactViewerMetricsSummary(metrics: metrics, framePacing: framePacing, at: Date())
        if viewerMetricsSummary != nextSummary {
            viewerMetricsSummary = nextSummary
            return true
        }
        return false
    }

    /// The session's report: the one `run` returned, or the live one while it runs.
    private var currentReport: RDPConnectionReport? {
        report ?? liveReport?.snapshot
    }

    /// Whether the connection shown uses RSA key exchange, as its server's certificate refused ECDHE.
    private var usesLegacyRSAKeyExchange: Bool {
        currentReport?.usedLegacyRSAKeyExchange == true
    }

    @discardableResult
    private func updateGraphicsPathSummary() -> Bool {
        let nextSummary = currentReport.map { RDPGraphicsPathDescription.describe(report: $0) }
        if graphicsPathSummary != nextSummary {
            graphicsPathSummary = nextSummary
            return true
        }
        return false
    }

    private func resetFramePresentationState() {
        framePresenter.clear()
        hasPresentedFrame = false
    }

    private func refuseCertificate(_ refusal: CertificateRefusal) {
        certificateRefusal = refusal
        let reason = switch refusal {
        case .changed: "The server's certificate is not the one trusted for this host."
        case .untrusted: "Neither this Mac nor RDPClient trusts the server's certificate."
        }
        sessionEndReason = RDPSessionEndReason(
            kind: .failed,
            message: reason + " The connection was closed before any credential was sent."
        )
        cancelConnection(shouldRecordCancellation: false)
    }

    func cancelConnection(shouldRecordCancellation: Bool = true) {
        let shouldRecordCancellation = shouldRecordCancellation && (isConnecting || activeSession != nil)
        activeSession?.cancel()
        detachSessionChannels()
        resetFramePresentationState()
        activeSession = nil
        if shouldRecordCancellation {
            sessionEndReason = .cancelled
        }
        isConnecting = false
        connectsOncePasswordAnswered = false
        lookUpRequestedPassword()
        render()
    }

    /// Drops what a session handed out, so nothing more is sent to it once it has ended.
    private func detachSessionChannels() {
        cancelPendingDisplayResize(resetLastRequestedSize: true)
        inputSession = nil
        remoteAppWindows?.reset()
        displayControlSession = nil
        displayControlMessage = nil
        clipboard.detach()
        remoteAudioPlayer.reset()
        audioMessage = nil
    }

    private func applyDisplaySizeToActiveSession() {
        syncStateFromFields()
        let requestedDesktopSize: RDPDesktopSize
        do {
            requestedDesktopSize = try RDPDesktopSize(widthText: desktopWidth, heightText: desktopHeight)
        } catch {
            formError = String(describing: error)
            render()
            return
        }
        applyDisplaySizeToActiveSession(
            width: UInt32(requestedDesktopSize.width),
            height: UInt32(requestedDesktopSize.height)
        )
    }

    private func useViewerSizeForDisplayFields() {
        guard let viewerPixelSize else {
            displayControlMessage = "Viewer size is not available yet."
            render()
            return
        }
        syncDisplayFieldsWithViewerSize(viewerPixelSize)
        displayControlMessage = "View size selected: \(viewerPixelSize.displayRequest.label)."
        render()
    }

    private func applyViewerSizeToActiveSession() {
        guard let viewerPixelSize else {
            displayControlMessage = "Viewer size is not available yet."
            render()
            return
        }
        syncDisplayFieldsWithViewerSize(viewerPixelSize)
        applyDisplayRequestToActiveSession(viewerPixelSize.displayRequest)
    }

    private func applyDisplaySizeToActiveSession(width: UInt32, height: UInt32) {
        let request = makeDisplayRequest(width: width, height: height)
        applyDisplayRequestToActiveSession(request)
    }

    private func applyDisplayRequestToActiveSession(_ request: RDPDisplayRequest) {
        guard let displayControlSession else {
            displayControlMessage = "Display Control is not available for this session."
            render()
            return
        }

        displayControlSession.send(request)
        displayResize.recordSent(request)
        displayControlMessage = "Resize requested: \(request.label)."
        formError = nil
        render()
    }

    private func updateViewerSurfaceSize(_ pointSize: CGSize) {
        guard pointSize.width > 0, pointSize.height > 0 else {
            return
        }
        viewerPointSize = pointSize
        refreshViewerPixelSize()
        render()
    }

    private func refreshViewerPixelSize() {
        guard viewerPointSize.width > 0, viewerPointSize.height > 0 else {
            return
        }
        let scale = framePacing.backingScaleFactor ?? view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let nextSize = RDPViewerPixelSize(pointSize: viewerPointSize, backingScaleFactor: scale)
        if viewerPixelSize != nextSize {
            viewerPixelSize = nextSize
            if autoApplyViewerSize {
                syncDisplayFieldsWithViewerSize(nextSize)
            }
            scheduleAutoDisplaySizeUpdate()
        }
    }

    func displayControlBecameReady(_ session: RDPDisplayControlSession) {
        displayControlSession = session
        displayControlMessage = "Display Control ready."
        // A server redirection's target has not been sent the layout the first server got.
        cancelPendingDisplayResize(resetLastRequestedSize: true)
        scheduleAutoDisplaySizeUpdate()
        updateRemoteAppDesktop()
        render()
    }

    private func scheduleAutoDisplaySizeUpdate() {
        guard autoApplyViewerSize,
              remoteAppWindows == nil,
              isConnecting,
              displayControlSession != nil,
              let viewerPixelSize
        else {
            return
        }

        let displayRequest = viewerPixelSize.displayRequest
        pendingDisplayResizeTask?.cancel()
        pendingDisplayResizeTask = nil
        guard displayResize.viewChanged(to: displayRequest) else {
            return
        }

        pendingDisplayResizeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: RDPDisplayResizeDebounce.delayNanoseconds)
            guard Task.isCancelled == false else {
                return
            }
            self?.applyAutoDisplayRequest(displayRequest)
        }
    }

    private func applyAutoDisplayRequest(_ displayRequest: RDPDisplayRequest) {
        pendingDisplayResizeTask = nil
        let isSettled = displayResize.settle(displayRequest)
        guard isSettled,
              autoApplyViewerSize,
              isConnecting,
              displayControlSession != nil
        else {
            return
        }

        desktopWidth = String(displayRequest.width)
        desktopHeight = String(displayRequest.height)
        applyDisplayRequestToActiveSession(displayRequest)
    }

    private func cancelPendingDisplayResize(resetLastRequestedSize: Bool = false) {
        pendingDisplayResizeTask?.cancel()
        pendingDisplayResizeTask = nil
        displayResize.cancel(forgettingLastSent: resetLastRequestedSize)
    }

    private func syncDisplayFieldsWithViewerSize(_ viewerPixelSize: RDPViewerPixelSize) {
        desktopWidth = viewerPixelSize.desktopWidthText
        desktopHeight = viewerPixelSize.desktopHeightText
    }

    private func makeDisplayRequest(width: UInt32, height: UInt32) -> RDPDisplayRequest {
        if let viewerPixelSize {
            return RDPDisplayRequest(
                width: width,
                height: height,
                scaleFactors: RDPDisplayScaleFactors(
                    backingScaleFactor: viewerPixelSize.backingScaleFactor
                )
            )
        }
        let backingScaleFactor = framePacing.backingScaleFactor ?? view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        return RDPDisplayRequest(
            width: width,
            height: height,
            scaleFactors: RDPDisplayScaleFactors(backingScaleFactor: backingScaleFactor)
        )
    }

    func syncClipboardNow() {
        clipboard.syncNow()
        render()
    }

    func startTemporaryClipboardSharing() {
        clipboard.startTemporarySharing()
        render()
    }

    private func trustCurrentCertificate() {
        guard let key = currentCertificateTrustKey() else {
            certificateTrustMessage = "No server certificate fingerprint is available."
            render()
            return
        }
        trustedCertificateStore.trust(key)
        // A connection refused for this certificate connects again now that it is trusted.
        guard certificateRefusal == nil else {
            beginConnection()
            return
        }
        certificateTrustedByApp = true
        certificateTrustMessage = "Certificate trusted for this host."
        render()
    }

    private func forgetCurrentCertificate() {
        guard let key = currentCertificateTrustKey() else {
            certificateTrustMessage = "No server certificate fingerprint is available."
            render()
            return
        }
        trustedCertificateStore.removeTrust(key)
        certificateTrustedByApp = false
        certificateTrustMessage = "Certificate trust removed for this host."
        render()
    }

    private func currentCertificateTrustKey() -> RDPServerCertificateTrustKey? {
        guard let certificateSHA256 = report?.certificateSHA256 ?? serverCertificateInfo?.sha256,
              let target = try? RDPConnectionTarget(host: host, portText: port)
        else {
            return nil
        }
        return RDPServerCertificateTrustKey(
            host: serverCertificateInfo?.host ?? target.host,
            port: target.port,
            sha256: certificateSHA256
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

    /// The size the last connection asked for; the fields' size until one has.
    private var requestedDesktopSizeLabel: String {
        if let requestedDesktop {
            return requestedDesktop.label
        }
        return [
            desktopWidth.trimmingCharacters(in: .whitespacesAndNewlines),
            desktopHeight.trimmingCharacters(in: .whitespacesAndNewlines),
        ].joined(separator: "x")
    }

    private var credentialKey: KeychainCredentialKey? {
        KeychainCredentialKey(host: host, portText: port, username: username, domain: domain)
    }

    /// Looks up the password saved for the form's account, `after` a pause in typing.
    /// `keepingEnteredPassword` keeps a password the user already entered for this account, and
    /// its Remember choice, over the saved one: the draft's password may be newer than Keychain's.
    private func loadRememberedPasswordIfAvailable(
        keepingEnteredPassword: Bool = false,
        after delay: Duration = RememberedPasswordLookup.typingDelay
    ) {
        keychainMessage = nil
        hasRememberedPassword = false
        passwordRequest = credentialKey.map {
            RememberedPasswordRequest(key: $0, asked: passwordChoice, keepsEnteredPassword: keepingEnteredPassword)
        }
        lookUpRequestedPassword(after: delay)
    }

    /// Looks up the password for the account the form waits on. While connected, the lookup
    /// waits for the connection to end.
    private func lookUpRequestedPassword(after delay: Duration = RememberedPasswordLookup.typingDelay) {
        guard !didClose, !isConnecting, let key = passwordRequest?.key else {
            passwordLookup.cancel()
            return
        }
        passwordLookup.lookUp(key, after: delay) { [weak self] result in
            self?.rememberedPasswordLookedUp(result, for: key)
        }
    }

    private func rememberedPasswordLookedUp(_ result: Result<String?, Error>, for key: KeychainCredentialKey) {
        // While connected, the request stays for the lookup that follows the connection.
        guard !isConnecting, applyRememberedPassword(result, for: key) else {
            return
        }
        render()
        if connectsOncePasswordAnswered {
            beginConnection()
        }
    }

    /// Applies Keychain's answer for `key`, unless the form has moved on to another account.
    private func applyRememberedPassword(_ result: Result<String?, Error>, for key: KeychainCredentialKey) -> Bool {
        guard let request = passwordRequest, request.key == key else {
            return false
        }
        passwordRequest = nil
        switch result {
        case let .success(savedPassword):
            hasRememberedPassword = savedPassword != nil
            var choice = passwordChoice
            if request.fill(&choice, with: savedPassword) {
                keychainMessage = "Password loaded from Keychain."
            }
            password = choice.password
            rememberPassword = choice.rememberPassword
        case let .failure(error):
            keychainMessage = String(describing: error)
        }
        return true
    }

    private var passwordChoice: RememberedPasswordChoice {
        RememberedPasswordChoice(password: password, rememberPassword: rememberPassword)
    }

    /// Starts the connection the window opened for, once.
    private func connectAutomaticallyIfNeeded() {
        guard shouldAutoConnect else {
            return
        }
        shouldAutoConnect = false
        beginConnection()
    }

    private func credentialPersistenceRequest(
        identity: RDPConnectionIdentity,
        key: KeychainCredentialKey?,
        password: String,
        hasCredentials: Bool
    ) -> CredentialPersistenceRequest? {
        guard hasCredentials,
              let key
        else {
            return nil
        }

        if rememberPassword {
            return .save(key: key, password: password)
        }
        guard hasRememberedPassword else {
            return nil
        }
        do {
            // Saved for others too, such as the desktop of the same account.
            let keepers = try ConnectionProfileStore().profiles()
                .profiles(rememberingPasswordOf: identity, besidesOneFor: remoteApp)
            if let keeper = keepers.first {
                keychainMessage = "Saved password kept: \(keeper.displayName) remembers it."
                return nil
            }
        } catch {
            keychainMessage = "Saved password kept: \(error)"
            return nil
        }
        return .delete(key: key)
    }

    private func applyCredentialPersistenceResult(_ result: Result<CredentialPersistenceResult, Error>) {
        switch result {
        case .success(.saved):
            hasRememberedPassword = true
            rememberPassword = true
            keychainMessage = "Password saved to Keychain."
        case .success(.deleted):
            hasRememberedPassword = false
            keychainMessage = "Saved password removed from Keychain."
        case let .failure(error):
            keychainMessage = String(describing: error)
        }
    }

    private func applyClientLicensePersistenceResult(_ result: Result<ClientLicensePersistenceResult, Error>) {
        switch result {
        case .success(.saved):
            keychainMessage = "Client license saved to Keychain."
        case let .failure(error):
            keychainMessage = String(describing: error)
        }
    }

    private func syncStateFromFields() {
        host = hostField.stringValue
        port = portField.stringValue
        desktopWidth = desktopWidthField.stringValue
        desktopHeight = desktopHeightField.stringValue
        username = usernameField.stringValue
        domain = domainField.stringValue
        passwordFieldSync.read(passwordField, into: &password)
        graphicsCapabilityProfile = selectedGraphicsProfile()
    }

    private func syncFieldsFromState() {
        syncTextField(hostField, value: host)
        syncTextField(portField, value: port)
        syncTextField(desktopWidthField, value: desktopWidth)
        syncTextField(desktopHeightField, value: desktopHeight)
        syncTextField(usernameField, value: username)
        syncTextField(domainField, value: domain)
        passwordFieldSync.show(password, in: passwordField)
    }

    private var connectButtonTitle: String {
        if isConnecting {
            return previewFrame == nil ? "Connecting" : "Connected"
        }
        return report == nil ? "Connect" : "Reconnect"
    }

    private var canStartConnection: Bool {
        !isConnecting && host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private var displayControlStatusText: String {
        guard displayControlSession != nil else {
            return "Size applies on next connection."
        }
        return autoApplyViewerSize ? "Following view size." : "Display Control ready."
    }

    private var audioStatusMessage: String {
        guard audioPlaybackEnabled else {
            return "Off."
        }
        return audioMessage ?? "Requested on connect."
    }

    func toggleSessionControls() {
        controlsVisible = !areControlsShown
        // While the program's windows show, this window comes and goes with its controls.
        remoteAppWindows?.isSessionWindowRequested = controlsVisible && remoteAppWindows?.phase == .windows
        render()
    }

    /// Whether the controls are on the screen: not while the program's windows show in place of
    /// this one.
    private var areControlsShown: Bool {
        controlsVisible && view.window?.isVisible != false
    }

    // MARK: - RemoteApp

    private func configureRemoteAppWindows() {
        remoteAppWindows?.missingPictureText =
            "The server has sent no picture of this window. Minimize it and bring it back to get one."
        remoteAppWindows?.onKeyWindowChange = { [weak self] in
            guard let self else {
                return
            }
            if remoteAppWindows?.hasKeyWindow == true {
                publishSessionCommands()
            } else if view.window?.isKeyWindow != true {
                withdrawSessionCommands()
            }
        }
        remoteAppWindows?.onPhaseChange = { [weak self] in
            self?.render()
        }
        remoteAppWindows?.onFinish = { [weak self] in
            self?.view.window?.close()
        }
        remoteAppWindows?.onDisplayChange = { [weak self] request in
            guard let self, isConnecting else {
                return
            }
            remoteAppDesktopChanged(to: request)
        }
    }

    func remoteAppDesktopChanged(to request: RDPDisplayRequest) {
        requestedDesktop = RDPConnectDesktop(request)
        updateRemoteAppDesktop()
    }

    /// Asks the server for the desktop the program's windows are laid out for, unless that is the one
    /// it has been asked for. The screen can change before Display Control is ready, and a server
    /// redirection's target was asked for the desktop the connection started with.
    private func updateRemoteAppDesktop() {
        guard remoteAppWindows != nil, let displayControlSession, let request = requestedDesktop?.displayRequest,
              request.monitorLayout != displayControlSession.lastSentLayout ?? displayControlSession.connectLayout
        else {
            return
        }
        applyDisplayRequestToActiveSession(request)
    }

    /// The close button of this window, while the user has it beside the program's windows, closes
    /// it alone. Returns whether it did.
    func closesOnlyDesktop() -> Bool {
        guard let remoteAppWindows, remoteAppWindows.isSessionWindowRequested, remoteAppWindows.phase == .windows else {
            return false
        }
        toggleSessionControls()
        return true
    }

    /// After a refused sign-in: shows the credential fields, with the one to fix selected.
    private func offerCredentials() {
        controlsVisible = true
        render()
        let field = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? usernameField : passwordField
        field.selectText(nil)
    }

    @objc private func textFieldAction(_: NSTextField) {
        syncStateFromFields()
        render()
    }

    @objc private func toggleAutoApplyViewerSize(_ sender: NSButton) {
        autoApplyViewerSize = sender.state == .on
        if autoApplyViewerSize {
            if let viewerPixelSize {
                syncDisplayFieldsWithViewerSize(viewerPixelSize)
            }
            scheduleAutoDisplaySizeUpdate()
        } else {
            cancelPendingDisplayResize()
        }
        render()
    }

    @objc private func toggleRememberPassword(_ sender: NSButton) {
        rememberPassword = sender.state == .on
        render()
    }

    @objc private func toggleClipboardSharing(_ sender: NSButton) {
        clipboard.setSharingEnabled(sender.state == .on)
        render()
    }

    @objc private func toggleAudioPlayback(_ sender: NSButton) {
        audioPlaybackEnabled = sender.state == .on
        if !audioPlaybackEnabled {
            remoteAudioPlayer.reset()
            audioMessage = "Off."
        } else {
            audioMessage = nil
        }
        render()
    }

    @objc private func toggleMacLayoutText(_ sender: NSButton) {
        setUsesMacLayoutForText(sender.state == .on)
    }

    /// From the sidebar or the Session menu; the input view applies it from the next key pressed.
    func setUsesMacLayoutForText(_ isOn: Bool) {
        usesMacLayoutForText = isOn
        render()
    }

    @objc private func toggleHideCertificateWarnings(_ sender: NSButton) {
        hideCertificateWarnings = sender.state == .on
        render()
    }

    @objc private func graphicsProfileChanged(_: NSPopUpButton) {
        graphicsCapabilityProfile = selectedGraphicsProfile()
        render()
    }

    @objc private func timeoutChanged(_ sender: NSStepper) {
        timeoutSeconds = sender.doubleValue
        render()
    }

    @objc private func connectPressed(_: NSButton) {
        startSession()
    }

    @objc private func cancelPressed(_: NSButton) {
        cancelConnection()
    }

    @objc private func applyDisplayPressed(_: NSButton) {
        applyDisplaySizeToActiveSession()
    }

    @objc private func useViewerSizePressed(_: NSButton) {
        useViewerSizeForDisplayFields()
    }

    @objc private func applyViewerSizePressed(_: NSButton) {
        applyViewerSizeToActiveSession()
    }

    @objc private func temporaryClipboardPressed(_: NSButton) {
        startTemporaryClipboardSharing()
    }

    @objc private func syncClipboardPressed(_: NSButton) {
        syncClipboardNow()
    }

    private func configureCheckbox(_ button: NSButton, action: Selector) {
        button.target = self
        button.action = action
        button.setButtonType(.switch)
    }

    /// The Port field's formatter: every TCP port. A field drops a number its formatter
    /// refuses, so the desktop size's limit of 8192 would drop every port above it.
    private static func portFormatter() -> NumberFormatter {
        integerFormatter(in: 1 ... Int(UInt16.max))
    }

    private static func integerFormatter(in range: ClosedRange<Int>) -> NumberFormatter {
        let formatter = NumberFormatter()
        formatter.allowsFloats = false
        formatter.minimum = NSNumber(value: range.lowerBound)
        formatter.maximum = NSNumber(value: range.upperBound)
        formatter.usesGroupingSeparator = false
        return formatter
    }

    private func section(_ title: String, _ views: [NSView]) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.textColor = .labelColor
        stack.addArrangedSubview(label)
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(lessThanOrEqualToConstant: 270).isActive = true
        }
        return stack
    }

    private func labeledField(_ title: String, _ field: NSTextField, fieldWidth: CGFloat? = nil) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        stack.addArrangedSubview(label)
        stack.addArrangedSubview(field)
        field.widthAnchor.constraint(equalToConstant: fieldWidth ?? 260).isActive = true
        return stack
    }

    private func labeledControl(_ title: String, _ control: NSControl, width: CGFloat = 260) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        stack.addArrangedSubview(label)
        stack.addArrangedSubview(control)
        control.widthAnchor.constraint(equalToConstant: width).isActive = true
        return stack
    }

    private func selectedGraphicsProfile() -> RDPGraphicsCapabilityProfile {
        guard let rawValue = graphicsProfilePopup.selectedItem?.representedObject as? String,
              let profile = RDPGraphicsCapabilityProfile(rawValue: rawValue)
        else {
            return .automatic
        }
        return profile
    }

    private func sizeRow() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        desktopWidthField.widthAnchor.constraint(equalToConstant: 82).isActive = true
        desktopHeightField.widthAnchor.constraint(equalToConstant: 82).isActive = true
        stack.addArrangedSubview(desktopWidthField)
        stack.addArrangedSubview(NSTextField(labelWithString: "x"))
        stack.addArrangedSubview(desktopHeightField)
        stack.addArrangedSubview(applyDisplayButton)
        return stack
    }

    private func viewerSizeActionsRow() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.addArrangedSubview(useViewerSizeButton)
        stack.addArrangedSubview(applyViewerSizeButton)
        return stack
    }

    private func timeoutRow() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.addArrangedSubview(timeoutLabel)
        stack.addArrangedSubview(timeoutStepper)
        return stack
    }

    private func actionRow() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        connectButton.widthAnchor.constraint(equalToConstant: 210).isActive = true
        cancelButton.widthAnchor.constraint(equalToConstant: 36).isActive = true
        stack.addArrangedSubview(connectButton)
        stack.addArrangedSubview(cancelButton)
        return stack
    }
}
