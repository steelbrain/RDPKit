import AppKit
import RDPKit
import RDPKitAppKit

struct RDPSessionEndReason: Equatable {
    enum Kind: Equatable {
        case cancelled
        case failed
        case ended
    }

    var kind: Kind
    /// What happened, in words for the user.
    var message: String
    /// What RDPKit said, for diagnostics: its error, or the server's termination code.
    var detail: String?
    /// Whether entering the credentials again can help.
    var offersCredentials: Bool

    init(kind: Kind, message: String, detail: String? = nil, offersCredentials: Bool = false) {
        self.kind = kind
        self.message = message
        self.detail = detail
        self.offersCredentials = offersCredentials
    }

    static let cancelled = RDPSessionEndReason(
        kind: .cancelled,
        message: "Connection cancelled by user."
    )

    /// `showedDesktop` is whether RDPClient presented a frame: the report's first frame may be
    /// one the session delivered but RDPClient could not decode.
    init(report: RDPConnectionReport, showedDesktop: Bool) {
        let termination = report.remoteTermination
        if let failure = report.failure {
            self = Self.failure(failure, error: report.error, redirectedTo: report.redirectionDepth > 0 ? report.target : nil)
        } else if report.status == "failure" || report.error != nil {
            self = RDPSessionEndReason(kind: .failed, message: "The connection failed.", detail: report.error ?? "failed at \(report.stage)")
        } else if showedDesktop {
            // Checked first: a server without RDPGFX sends frames as bitmap updates.
            self = RDPSessionEndReason(
                kind: .ended,
                message: termination.map(Self.message(for:)) ?? "The server closed the connection.",
                detail: termination?.description
            )
        } else if report.rdpGraphicsFirstFrame != nil || report.nextStage == "rdp-session-ended" {
            let missingStep = if report.rdpGraphicsFirstFrame != nil {
                "showing a graphics frame"
            } else if report.rdpGraphicsChannelName == nil {
                "opening the RDPGFX dynamic channel"
            } else {
                "producing a graphics frame"
            }
            self = RDPSessionEndReason(
                kind: .ended,
                message: termination.map { "\(Self.message(for: $0)) This happened before the desktop appeared." }
                    ?? "The session ended before the desktop appeared.",
                detail: "\(termination?.description ?? "session ended") before \(missingStep)"
            )
        } else {
            self = RDPSessionEndReason(kind: .ended, message: "The remote session ended.", detail: termination?.description)
        }
    }

    /// `redirectedTo` is the target a Server Redirection sent the connection to: the server
    /// typed in was reached and took the sign-in, so failing to reach the target is not its fault.
    private static func failure(_ failure: RDPConnectionFailure, error: String?, redirectedTo: String?) -> RDPSessionEndReason {
        let credentialsMessage = "The server requires Network Level Authentication: enter a user name and password."
        let (text, offersCredentials): (String, Bool) = switch failure {
        case .addressResolution where redirectedTo != nil:
            ("The server passed the session on to \(redirectedTo ?? ""), whose name this Mac could not find.", false)
        case .addressResolution:
            ("The server's name could not be found. Check the host name and your network connection.", false)
        case .connect where redirectedTo != nil:
            ("The server passed the session on to \(redirectedTo ?? ""), which this Mac could not reach.", false)
        case let .connect(socketError):
            (message(for: socketError), false)
        case .negotiation(code: .hybridRequiredByServer):
            (credentialsMessage, true)
        case .negotiation(code: .sslWithUserAuthRequiredByServer):
            ("The server requires a client certificate, which RDPClient does not support.", false)
        case .negotiation(code: .sslNotAllowedByServer):
            ("The server offers only Standard RDP Security, which RDPClient does not support.", false)
        case .unsupportedSecurityProtocol:
            ("The server chose a security protocol RDPClient does not support, such as Standard RDP Security.", false)
        case .negotiation(code: .sslCertificateNotOnServer):
            ("The server has no certificate to secure the connection with.", false)
        case .negotiation:
            ("The server refused the security RDPClient offered.", false)
        case .noConnectionConfirm(reason: .unexpectedReply):
            ("The server did not answer as a Remote Desktop server. Check the host name and port.", false)
        case .noConnectionConfirm:
            ("The server stopped answering before the connection was set up. It may be at its "
                + "connection limit, or a firewall may block Remote Desktop.", false)
        case .tls:
            ("A secure connection to the server could not be set up.", false)
        case .tlsKeyUsageIncorrect:
            ("The server's certificate does not allow the key exchange RDPClient offered.", false)
        case let .legacyCredSSPVersion(version):
            ("The server signs in with CredSSP \(version), an outdated version of Network Level "
                + "Authentication, which RDPClient refuses unless you allow it. No credential was sent.", false)
        case .credentialsRequired:
            (credentialsMessage, true)
        case let .credSSP(status):
            message(for: status)
        case .credSSPClosedAfterCredentials:
            ("The server closed the connection after the sign-in without saying why. "
                + "Check the user name and password.", true)
        case .earlyUserAuthorizationDenied:
            ("The server denied this account access.", false)
        case .rdSTLS:
            ("The server refused the sign-in it passed the session on with.", false)
        case .licensing:
            ("The server could not license this connection. Its administrator has to check its Remote Desktop licensing.", false)
        case let .serverTermination(termination):
            (message(for: termination), termination.category == .freshCredentialsRequired)
        case .connectionLost:
            ("The connection to the server was lost.", false)
        case .connectionClosed:
            ("The server closed the connection.", false)
        case .timedOut:
            ("The server did not respond in time.", false)
        case .cancelled:
            (Self.cancelled.message, false)
        case .protocolViolation:
            ("The server sent something RDPClient cannot handle.", false)
        case .invalidConfiguration:
            ("RDPClient cannot send these settings to the server. Check that the user name, domain, "
                + "password and RemoteApp are not too long.", true)
        case .clientFailure:
            ("RDPClient failed on this Mac; the server was not at fault.", false)
        case .graphicsFrameHandler:
            ("RDPClient could not show the remote desktop.", false)
        case .serverRedirectionHandler:
            ("RDPClient could not follow the server to the session it passed on.", false)
        case let .noFramePresented(framesReceived, _):
            framesReceived == 0
                ? ("The server sent no remote desktop in time.", false)
                : ("RDPClient could not show the remote desktop in time.", false)
        case .remoteAppNotSupported:
            ("The server does not run RemoteApps.", false)
        case let .remoteAppLaunch(result):
            (message(for: result.code), false)
        }
        return RDPSessionEndReason(
            kind: failure == .cancelled ? .cancelled : .failed,
            message: text,
            detail: error,
            offersCredentials: offersCredentials
        )
    }

    private static func message(for launchCode: RDPRemoteAppLaunchCode) -> String {
        switch launchCode {
        case .notInAllowlist:
            "The server does not allow this program as a RemoteApp. Its administrator has to publish it."
        case .fileNotFound:
            "The server has no such program. Check its path, or the alias it is published under."
        case .sessionLocked, .hookNotLoaded:
            "The server could not start the program, as its session was locked or still signing in."
        default:
            "The server could not start the program."
        }
    }

    private static func message(for error: RDPSocketError) -> String {
        switch error.category {
        case .refused:
            "The server refused the connection. Check that Remote Desktop is on and the port is right."
        case .hostUnreachable:
            "The server could not be reached. If it is on your local network, check that RDPClient may use "
                + "the local network in System Settings > Privacy & Security > Local Network."
        case .networkUnreachable:
            "This Mac has no route to the server's network. Check your network connection or VPN."
        case .timedOut:
            "The server did not answer. Check the host name and port, and that no firewall blocks the connection."
        case .notPermitted:
            "macOS did not allow the connection, for example because of a firewall or network filter."
        case .other:
            "The connection to the server could not be made."
        }
    }

    /// The message, and whether entering the credentials again can help.
    private static func message(for status: RDPLogonStatus) -> (String, Bool) {
        switch status {
        case .logonFailure, .wrongPassword, .noSuchUser:
            ("The user name or password is incorrect.", true)
        case .accountLockedOut:
            ("The account is locked out. Try again later, or ask an administrator to unlock it.", false)
        case .accountDisabled:
            ("The account is disabled.", false)
        case .accountExpired:
            ("The account has expired.", false)
        case .passwordExpired:
            ("The password has expired. Change it, then connect again.", false)
        case .passwordMustChange:
            ("The password must be changed before the first sign-in. Change it, then connect again.", false)
        case .logonTypeNotGranted:
            ("The account may not sign in remotely. An administrator can add it to the Remote Desktop Users group.", false)
        case .accountRestriction:
            ("The account's restrictions do not allow this sign-in; an account without a password cannot sign in remotely.", false)
        case .invalidLogonHours:
            ("The account may not sign in at this time.", false)
        case .invalidWorkstation:
            ("The account may not sign in from this computer.", false)
        default:
            ("The server refused the sign-in.", false)
        }
    }

    private static func message(for termination: RDPRemoteTermination) -> String {
        switch termination.category {
        case .user:
            "The remote session was signed out or disconnected from within."
        case .admin:
            "An administrator ended the session, or the server is shutting down or restarting."
        case .timeLimit:
            "The session reached the server's idle or session time limit."
        case .replaced:
            "Another connection took over the session."
        case .accessDenied:
            "The server denied the connection, or the account may not connect."
        case .freshCredentialsRequired:
            "The server requires the credentials to be entered again."
        case .licensing:
            "The server could not license this connection."
        case .serverError:
            "The session ended because of an error on the server."
        case .protocolError:
            "The server rejected something RDPClient sent."
        case .unspecified, .unknown:
            "The server ended the session."
        }
    }

    var title: String {
        switch kind {
        case .cancelled:
            return "Disconnected"
        case .failed:
            return "Connection Failed"
        case .ended:
            return "Disconnected"
        }
    }

    var statusText: String {
        switch kind {
        case .cancelled:
            return "Cancelled"
        case .failed:
            return "Failed"
        case .ended:
            return "Disconnected"
        }
    }

    var systemImage: String {
        switch kind {
        case .cancelled:
            return "xmark.circle"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .ended:
            return "power"
        }
    }

    var diagnosticValue: String {
        ["\(statusText): \(message)", detail].compactMap { $0 }.joined(separator: "\n")
    }
}

/// The Keychain change to make once the session is ready. A server that selected neither Network
/// Level Authentication (CredSSP) nor RDSTLS activates the session whatever the password, and asks
/// for one on its own logon screen when it is wrong, so `request` saves no password it did not
/// check; removing a saved one, as the user asked, still happens. Its logon notification
/// (`rdpLogonNotification`) would not do instead: the user may have logged on at that screen with
/// another password. `credentialsVerified` is the ready session's
/// `connectionContext.credentialsVerifiedBeforeActivation`. Returns whether a save was dropped.
func rdpCredentialPersistenceOnceReady(
    _ request: CredentialPersistenceRequest?,
    credentialsVerified: Bool
) -> (request: CredentialPersistenceRequest?, droppedUncheckedSave: Bool) {
    guard case .save = request, !credentialsVerified else {
        return (request, false)
    }
    return (nil, true)
}

/// Paces the sizes Follow View Size sends over Display Control: a size goes out once the view
/// has kept it for a moment, and never when the server was last sent it.
struct RDPDisplayResizeDebounce {
    static let delayNanoseconds: UInt64 = 350_000_000

    /// The request last sent, by following the view or from the size fields.
    private(set) var lastSent: RDPDisplayRequest?
    /// The view's size while it waits out the delay.
    private(set) var pending: RDPDisplayRequest?

    /// Returns whether `request` has to wait out the delay. It replaces the waiting request even
    /// when the server already has it, so a size the view only passed through is never sent.
    mutating func viewChanged(to request: RDPDisplayRequest) -> Bool {
        pending = request == lastSent ? nil : request
        return pending != nil
    }

    /// Whether `request`, having waited out the delay, is to be sent: false when the view has
    /// changed since, or the server was sent it meanwhile.
    mutating func settle(_ request: RDPDisplayRequest) -> Bool {
        guard pending == request else {
            return false
        }
        pending = nil
        return request != lastSent
    }

    mutating func recordSent(_ request: RDPDisplayRequest) {
        lastSent = request
    }

    /// Drops the waiting request; `forgettingLastSent` also forgets what the server was sent.
    mutating func cancel(forgettingLastSent: Bool) {
        pending = nil
        if forgettingLastSent {
            lastSent = nil
        }
    }
}

/// The desktop a connection asks for: a RemoteApp's screen at its scale, and otherwise one at 100%
/// scale. While Follow View Size keeps the view's pixel size in the size fields, it is the view's
/// size in points: a server without Display Control then draws no pixel-sized desktop for a Retina
/// Mac to show at half size, and Display Control raises a capable server to the pixel size, at the
/// view's scale, once connected. Any other size in the fields, such as one typed in, is asked for
/// as it is.
struct RDPConnectDesktop: Equatable {
    var size: RDPDesktopSize
    var scaleFactors = RDPDisplayScaleFactors(backingScaleFactor: 1)

    /// A RemoteApp's: as large as `screen`, at its scale, for the program's windows to have their
    /// normal size there.
    init(screen: RDPRemoteAppScreen) {
        let request = screen.displayRequest
        size = RDPDesktopSize(request)
        scaleFactors = request.scaleFactors
    }

    init(
        fieldSize: RDPDesktopSize,
        followsViewSize: Bool,
        viewerPointSize: CGSize,
        viewerPixelSize: RDPViewerPixelSize?
    ) {
        guard followsViewSize,
              let viewerPixelSize,
              UInt32(fieldSize.width) == viewerPixelSize.width,
              UInt32(fieldSize.height) == viewerPixelSize.height
        else {
            size = fieldSize
            return
        }
        size = RDPDesktopSize(RDPDisplayRequest(pointSize: viewerPointSize, backingScaleFactor: 1))
    }

    /// The monitor layout the session starts with, to send again through Display Control.
    var displayRequest: RDPDisplayRequest {
        RDPDisplayRequest(
            width: UInt32(size.width),
            height: UInt32(size.height),
            scaleFactors: scaleFactors
        )
    }

    var label: String {
        "\(size.width)x\(size.height)"
    }
}

/// Shows `value` in `field`, unless the user is editing it: AppKit leaves a field being edited as
/// it is. Returns whether the field shows `value`.
@MainActor
@discardableResult
func syncTextField(_ field: NSTextField, value: String) -> Bool {
    guard field.stringValue != value else {
        return true
    }
    if let editor = field.currentEditor(), field.window?.firstResponder === editor {
        return false
    }
    field.stringValue = value
    return true
}

/// Keeps a session window's Password field and the password it stands for in step. A password
/// that Keychain's answer fills in while the user edits the field shows only once editing ends;
/// until then the field's text is not the password, but anything the user types into it is.
@MainActor
struct RDPPasswordFieldSync {
    /// False while the field shows text from before the password changed.
    private var fieldShowsPassword = true

    /// Shows `password` in `field`, unless the user is editing it.
    mutating func show(_ password: String, in field: NSTextField) {
        fieldShowsPassword = syncTextField(field, value: password)
    }

    /// The user changed the field's text, which is the password from now on.
    mutating func userEdited() {
        fieldShowsPassword = true
    }

    /// Reads `field`'s text into `password`, unless the field still shows older text.
    func read(_ field: NSTextField, into password: inout String) {
        if fieldShowsPassword {
            password = field.stringValue
        }
    }
}
