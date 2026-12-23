import Foundation
@testable import RDPKit
import Testing

// Each test runs the client against a local mock server. The suite stays
// serialized: running these blocking, timeout-bound sessions in parallel broke
// CI (7ff8283).
@Suite(.serialized)
struct MockKRDPServerTests {
    // MARK: Security negotiation

    @Test func clientReportsNegotiationFailureAsFailure() throws {
        let report = try runMock(.init(securityProtocol: .failure(code: 0x0000_0002))).report

        #expect(report.status == "failure")
        #expect(report.stage == "x224-rdp-negotiation")
        #expect(report.failureCode == 0x0000_0002)
        #expect(report.selectedProtocols == nil)
        #expect(report.error == "RDP negotiation failed with SSL_NOT_ALLOWED_BY_SERVER (0x00000002)")
        #expect(report.failure == .negotiation(code: .sslNotAllowedByServer))
        #expect(report.connectionStage == .negotiation)
    }

    @Test func clientReportsStandardSecurityAsUnsupported() throws {
        let report = try runMock(.init(securityProtocol: .standard)).report

        #expect(report.status == "failure")
        #expect(report.stage == "x224-rdp-negotiation")
        #expect(report.selectedProtocols == ["standard-rdp-security"])
        #expect(report.nextStage == nil)
        #expect(report.error == "standard RDP security is not supported")
        #expect(report.failure == .unsupportedSecurityProtocol)
    }

    @Test func clientRejectsUnrequestedSecurityProtocolSelection() throws {
        let report = try runMock(.init(securityProtocol: .rdSTLS)).report

        #expect(report.status == "failure")
        #expect(report.stage == "x224-rdp-negotiation")
        #expect(report.requestedProtocols == ["tls", "credssp"])
        #expect(report.selectedProtocols == ["rdstls"])
        #expect(report.nextStage == nil)
        #expect(report.error == "server selected an unrequested security protocol")
    }

    @Test func clientCallsCertificateHandlerAfterTLSHandshake() throws {
        let certificate = Locked<RDPServerCertificateInfo?>(nil)
        let report = try runMock(.init(), { $0.hideCertificateWarnings = false }, client: {
            RDPSessionClient().run(configuration: $0, onCertificate: { info in
                certificate.withLock { $0 = info }
            })
        }).report

        let info = try #require(certificate.value)
        #expect(report.status == "success")
        #expect(info.trusted == report.certificateTrusted)
        #expect(info.sha256 == report.certificateSHA256)
        #expect(info.warnings == report.warnings)
        #expect(info.trusted == false)
        #expect(info.sha256?.isEmpty == false)
        #expect(info.warnings.first?.code == "unrecognized-certificate")
    }

    /// BoringSSL refuses ECDHE with a certificate that does not allow digitalSignature.
    @Test func clientExplainsKeyUsageHandshakeFailure() throws {
        let run = try runMock(.init(keyEnciphermentOnlyCertificate: true))
        let report = run.report

        #expect(report.status == "failure")
        #expect(report.stage == "tls-handshake")
        #expect(report.error?.contains("KEY_USAGE_BIT_INCORRECT") == true)
        #expect(report.error?.contains("legacyRSAKeyExchange") == true)
        #expect(report.failure == .tlsKeyUsageIncorrect)
        #expect(report.usedLegacyRSAKeyExchange == nil)
        #expect(run.connectionCount == 1)
    }

    @Test func clientConnectsWithLegacyRSAKeyExchangeToKeyEnciphermentOnlyCertificate() throws {
        let run = try runMock(.init(keyEnciphermentOnlyCertificate: true), { $0.legacyRSAKeyExchange = .always })

        #expect(run.report.status == "success")
        #expect(run.report.tlsProtocol == "tls1.2")
        #expect(run.report.rdpGraphicsFirstFrame != nil)
        #expect(run.report.usedLegacyRSAKeyExchange == true)
        #expect(run.connectionCount == 1)
    }

    /// With the fallback allowed, a certificate that refuses ECDHE gets a second connection
    /// offering only RSA key exchange, and so does the redirection that follows; a certificate
    /// that allows ECDHE gets it.
    @Test func clientFallsBackToRSAKeyExchangeOnceACertificateRefusesECDHE() throws {
        let liveReport = RDPLiveConnectionReport()
        let fallback = try runMock(
            .init(redirectionBehavior: .redirectFirstConnection, redirectedConnection: 2, keyEnciphermentOnlyCertificate: true),
            { $0.legacyRSAKeyExchange = .fallback },
            client: { RDPSessionClient().run(configuration: $0, liveReport: liveReport) }
        )
        #expect(fallback.report.status == "success", "\(fallback.report.error ?? "")")
        #expect(fallback.connectionCount == 3)
        #expect(fallback.report.redirectionDepth == 1)
        #expect(fallback.report.usedLegacyRSAKeyExchange == true)
        #expect(liveReport.snapshot == fallback.report)

        let ecdhe = try runMock(.init(), { $0.legacyRSAKeyExchange = .fallback })
        #expect(ecdhe.report.status == "success")
        #expect(ecdhe.connectionCount == 1)
        #expect(ecdhe.report.usedLegacyRSAKeyExchange == false)
    }

    /// A run that starts over without a rejected stored license keeps the RSA key exchange it fell
    /// back to.
    @Test func clientKeepsRSAKeyExchangeWhenItStartsOverWithoutALicense() throws {
        let run = try runMock(
            .init(licensingBehavior: .serverLicenseRequestRejectingStoredClientLicense, keyEnciphermentOnlyCertificate: true),
            {
                $0.legacyRSAKeyExchange = .fallback
                $0.storedClientLicense = mockStoredClientLicense
            }
        )

        #expect(run.report.status == "success", "\(run.report.error ?? "")")
        #expect(run.connectionCount == 3)
        #expect(run.report.usedLegacyRSAKeyExchange == true)
        #expect(run.report.rdpStoredClientLicenseRejected == true)
    }

    /// A Server Redirection's target that refuses ECDHE ends the run: the application did not
    /// choose that server.
    @Test func clientKeepsECDHEForARedirectionTarget() throws {
        let run = try runMock(
            .init(
                redirectionBehavior: .redirectFirstConnection,
                keyEnciphermentOnlyCertificate: true,
                firstKeyEnciphermentOnlyConnection: 2
            ),
            { $0.legacyRSAKeyExchange = .fallback }
        )

        #expect(run.report.failure == .tlsKeyUsageIncorrect)
        #expect(run.report.redirectionDepth == 1)
        #expect(run.connectionCount == 2)
        // The redirection named only a routing token: the same host and port again.
        #expect(!run.report.redirectionNamedHost)
        #expect("\(run.report.targetHost):\(run.report.targetPort)" == run.report.target)
    }

    /// Cancelling from onCertificate rejects the server before any credential is
    /// sent (decision: the security gate runs right after the certificate callback).
    @Test func clientCancelledFromCertificateCallbackSendsNoCredentials() throws {
        let cancellation = RDPConnectionCancellation()
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials)), client: {
            RDPSessionClient().run(
                configuration: $0,
                onCertificate: { _ in cancellation.cancel() },
                cancellation: cancellation
            )
        })

        #expect(run.report.status == "failure")
        #expect(run.report.stage == "tls-handshake")
        #expect(run.report.error == "cancelled")
        #expect(run.report.failure == .cancelled)
        #expect(run.report.rdpClientInfoSent != true)
        #expect(run.transcript.credSSPMessages.isEmpty)
        #expect(run.transcript.disconnectUltimatumReasons.isEmpty)
    }

    @Test func clientVerifiesCredSSPAuthenticationWithMockServer() throws {
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials)))

        #expect(run.report.status == "success")
        #expect(run.report.selectedProtocols == ["credssp"])
        #expect(run.report.credentialsVerifiedBeforeActivation == true)
        #expect(run.transcript.credSSPMessages == ["ntlm-negotiate", "ntlm-authenticate", "credentials"])
        #expect(run.transcript.credSSPClientVersions == [6, 6, 6])
        #expect(run.report.credSSPVersion == 6)
        #expect(run.transcript.credSSPGates == [
            "raw-ntlm-negotiate-token",
            "initial-client-nonce",
            "authenticate-client-nonce",
            "raw-ntlm-authenticate-token",
            "ntlm-channel-bindings",
            "ntlm-mic",
            "nonce-bound-pubkeyauth",
            "credentials-client-nonce",
        ])
        #expect(run.transcript.ntlmWorkstation == utf16LittleEndian("RDPKIT"))
        #expect(run.report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(run.report.error == nil)
        #expect(run.report.failure == nil)
    }

    /// NTLM names the client as Client Core Data does: the configured client name, made valid
    /// even when set after the initializer, is the AUTHENTICATE_MESSAGE Workstation, and the
    /// MIC covers it ([MS-NLMP] 2.2.1.3, 3.1.5.1.2).
    @Test func clientSendsItsNameAsTheNTLMWorkstation() throws {
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials))) {
            $0.clientName = "Conference-Room-Mac"
        }
        let core = try clientCoreData(fromMCSConnectInitialHex: run.report.mcsConnectInitialHex)

        #expect(run.report.status == "success")
        #expect(run.transcript.ntlmWorkstation == utf16LittleEndian("Conference-Room"))
        #expect(run.transcript.credSSPGates.contains("ntlm-mic"))
        #expect(core[24 ..< 56] == utf16LENullTerminated("Conference-Room"))
    }

    /// A wrong password gets the NTSTATUS the server answers it with, as Windows does.
    @Test func clientReportsTheStatusOfRejectedCredentials() throws {
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials))) {
            $0.credentials = RDPCredentials(username: mockCredentials.username, password: "wrong")
        }

        #expect(run.report.status == "failure")
        #expect(run.report.connectionStage == .credSSP)
        #expect(run.report.failure == .credSSP(status: .logonFailure))
        #expect(run.report.error == "CredSSP server returned STATUS_LOGON_FAILURE (0xc000006d)")
        #expect(run.transcript.credSSPMessages == ["ntlm-negotiate", "ntlm-authenticate"])
    }

    /// A server answering version 2 or 5 has no errorCode ([MS-CSSP] 2.2.1), so it closes on a
    /// wrong password, which leaves the credentials in doubt.
    @Test(arguments: [2, 5])
    func aServerWithoutErrorCodeClosesOnAWrongPassword(version: Int) throws {
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials), credSSPVersion: version)) {
            $0.credentials = RDPCredentials(username: mockCredentials.username, password: "wrong")
            $0.legacyCredSSP = true
        }

        #expect(run.report.failure == .credSSPClosedAfterCredentials)
        #expect(run.report.credSSPVersion == version)
        #expect(run.transcript.credSSPMessages == ["ntlm-negotiate", "ntlm-authenticate"])
    }

    /// A server answering version 5, as a Windows Server 2008 with the 2018 update does, gets
    /// the nonce-bound binding in TSRequests that keep the client's version, 6: FreeRDP's
    /// drops a client whose version changes, and so does the mock.
    @Test func clientKeepsItsCredSSPVersionWithAVersion5Server() throws {
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials), credSSPVersion: 5))

        #expect(run.report.status == "success")
        #expect(run.report.credSSPVersion == 5)
        #expect(run.transcript.credSSPClientVersions == [6, 6, 6])
        #expect(run.transcript.credSSPGates.contains("nonce-bound-pubkeyauth"))
    }

    /// Below version 5 the client would send the certificate's raw public key sealed with the
    /// session key (CVE-2018-0886), so it stops before its AUTHENTICATE, as Windows clients do.
    @Test(arguments: [2, 3, 4])
    func clientRefusesCredSSPBelowVersion5(version: Int) throws {
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials), credSSPVersion: version))

        #expect(run.report.status == "failure")
        #expect(run.report.connectionStage == .credSSP)
        #expect(run.report.failure == .legacyCredSSPVersion(version: version))
        #expect(run.report.error?.contains("legacyCredSSP") == true)
        #expect(run.report.credSSPVersion == nil)
        #expect(run.transcript.credSSPMessages == ["ntlm-negotiate"])
        #expect(run.transcript.credSSPClientVersions == [6])
    }

    /// A server that drops below version 5 only in its pubKeyAuth answer is refused too.
    @Test func clientRefusesACredSSPBindingBelowVersion5() throws {
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials), credSSPBindingVersion: 2))

        #expect(run.report.failure == .legacyCredSSPVersion(version: 2))
        #expect(run.report.credSSPVersion == 6)
        #expect(run.transcript.credSSPMessages == ["ntlm-negotiate", "ntlm-authenticate"])
    }

    /// With `legacyCredSSP` set, a server without the 2018 update gets the raw public key and
    /// answers with it, its first byte plus one ([MS-CSSP] 3.1.5), and one with it still gets
    /// the nonce-bound binding. The client's TSRequests keep its version, 6, and nonce.
    @Test(arguments: [2, 3, 4, 5, 6])
    func clientAuthenticatesWithLegacyCredSSPWhenAllowed(version: Int) throws {
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials), credSSPVersion: version)) {
            $0.legacyCredSSP = true
        }
        let (used, unused) = version < 5
            ? ("legacy-pubkeyauth", "nonce-bound-pubkeyauth")
            : ("nonce-bound-pubkeyauth", "legacy-pubkeyauth")

        #expect(run.report.status == "success")
        #expect(run.report.credSSPVersion == version)
        #expect(run.transcript.credSSPMessages == ["ntlm-negotiate", "ntlm-authenticate", "credentials"])
        #expect(run.transcript.credSSPClientVersions == [6, 6, 6])
        #expect(run.transcript.credSSPGates.contains(used))
        #expect(!run.transcript.credSSPGates.contains(unused))
    }

    /// Agreeing to CredSSP below version 5 covers the server connected to, not a Server
    /// Redirection's target, which is refused before any credential goes to it, also when an
    /// `onServerRedirection` handler hands back the configuration it got.
    @Test(arguments: [false, true])
    func clientRefusesLegacyCredSSPFromARedirectionTarget(throughHandler: Bool) throws {
        let handler: RDPServerRedirectionHandler? = throughHandler ? { @Sendable current, _ in current } : nil
        let run = try runMock(.init(
            securityProtocol: .credSSP(credentials: mockCredentials),
            redirectionBehavior: .redirectFirstConnection,
            credSSPVersion: 3
        ), {
            $0.legacyCredSSP = true
        }, client: {
            RDPSessionClient().run(configuration: $0, onServerRedirection: handler)
        })

        #expect(run.connectionCount == 2)
        #expect(run.report.redirectionDepth == 1)
        #expect(run.report.failure == .legacyCredSSPVersion(version: 3))
        // The configured server's three messages, and the target's NEGOTIATE alone.
        #expect(run.transcript.credSSPMessages == ["ntlm-negotiate", "ntlm-authenticate", "credentials", "ntlm-negotiate"])
    }

    /// A server that closes or resets during Network Level Authentication once the client
    /// proved its credentials, with no status, leaves them in doubt, also while the Early User
    /// Authorization Result is awaited; one that does so before the AUTHENTICATE does not.
    @Test(arguments: [
        (1, false, false, RDPConnectionFailure.connectionClosed),
        // A reset under TLS reads as a close.
        (1, true, false, .connectionClosed),
        (2, false, false, .credSSPClosedAfterCredentials),
        (2, true, false, .credSSPClosedAfterCredentials),
        (3, false, false, .credSSPClosedAfterCredentials),
        (3, false, true, .credSSPClosedAfterCredentials),
    ])
    func clientTellsACloseAfterItsCredentialsApart(message: Int, resets: Bool, earlyUserAuth: Bool, failure: RDPConnectionFailure) throws {
        let run = try runMock(.init(
            securityProtocol: earlyUserAuth
                ? .credSSPWithEarlyUserAuth(credentials: mockCredentials, authorizationResult: .success)
                : .credSSP(credentials: mockCredentials),
            credSSPClosesOnMessage: message,
            credSSPCloseResets: resets
        )) {
            $0.earlyUserAuthorizationEnabled = earlyUserAuth
        }

        #expect(run.report.failure == failure)
        #expect(run.transcript.credSSPMessages.count == message - 1)
    }

    /// A connection lost rather than closed once the client proved its credentials, here to
    /// bytes that are no TLS record, leaves them in doubt as a close does; one lost before the
    /// AUTHENTICATE is just lost.
    @Test(arguments: [
        (1, RDPConnectionFailure.connectionLost),
        (2, .credSSPClosedAfterCredentials),
        (3, .credSSPClosedAfterCredentials),
    ])
    func aConnectionLostAfterTheCredentialsLeavesThemInDoubt(message: Int, failure: RDPConnectionFailure) throws {
        let run = try runMock(.init(
            securityProtocol: .credSSP(credentials: mockCredentials),
            credSSPClosesOnMessage: message,
            credSSPCloseSendsNonTLSBytes: true
        ))

        #expect(run.report.failure == failure)
        #expect(run.transcript.credSSPMessages.count == message - 1)
    }

    /// A server that answered the credentials and closes later, before licensing, just closed.
    @Test func aCloseAfterTheCredentialsWereAnsweredIsJustAClose() throws {
        let run = try runMock(.init(
            securityProtocol: .credSSP(credentials: mockCredentials),
            licensingBehavior: .closeInsteadOfLicensing
        ))

        #expect(run.report.rdpClientInfoSent == true)
        #expect(run.report.failure == .connectionClosed)
    }

    /// A server that does not answer the connection request with an X.224 Connection Confirm
    /// says what it did instead: closed, reset, sent another protocol's greeting or another
    /// X.224 PDU, whose first bytes come with it, or said nothing.
    @Test(arguments: [
        (MockKRDPForeignAnswer.close, RDPNoConnectionConfirmReason.closed),
        (.reset, .reset),
        (.bytes(Data("SSH-2.0-OpenSSH_9.8\r\n".utf8)), .unexpectedReply(firstBytes: Data("SSH-2.0-OpenSSH_".utf8))),
        (
            .bytes(Data([0x03, 0x00, 0x00, 0x0B, 0x06, 0xE0, 0x00, 0x00, 0x00, 0x00, 0x00])),
            .unexpectedReply(firstBytes: Data([0x03, 0x00, 0x00, 0x0B, 0x06, 0xE0, 0x00, 0x00, 0x00, 0x00, 0x00]))
        ),
        (.silence, .timedOut),
    ])
    func aServerWithNoConnectionConfirmSaysWhatCameInstead(answer: MockKRDPForeignAnswer, reason: RDPNoConnectionConfirmReason) throws {
        let run = try runMock(.init(connectionRequestAnswer: answer)) {
            $0.timeoutSeconds = 1
        }

        #expect(run.report.failure == .noConnectionConfirm(reason: reason))
        #expect(run.report.connectionStage == .negotiation)
        #expect(run.report.error?.hasPrefix("server did not answer with an X.224 Connection Confirm: ") == true)
    }

    @Test func clientReportsMissingCredentialsForCredSSP() throws {
        let report = try runMock(.init(securityProtocol: .credSSP(credentials: mockCredentials))) {
            $0.credentials = nil
        }.report

        #expect(report.status == "failure")
        #expect(report.connectionStage == .credSSP)
        #expect(report.failure == .credentialsRequired)
    }

    /// A server checks NTLM against the user and domain apart, so "DOMAIN\user" typed as the
    /// user name must reach it split.
    @Test func clientSplitsDomainQualifiedUsernameForCredSSP() throws {
        let serverCredentials = RDPCredentials(username: "rdp-user", domain: "LAB", password: "secret")
        let run = try runMock(.init(securityProtocol: .credSSP(credentials: serverCredentials))) {
            $0.credentials = RDPCredentials(username: "LAB\\rdp-user", password: "secret")
        }

        #expect(run.report.status == "success")
        #expect(run.report.username == "rdp-user")
        #expect(run.report.domain == "LAB")
        #expect(run.transcript.credSSPMessages == ["ntlm-negotiate", "ntlm-authenticate", "credentials"])
    }

    /// The configured client name and scale reach the server where it reads them: Client Core
    /// Data and the licensing request.
    @Test func clientSendsItsNameAndScale() throws {
        let run = try runMock(.init(licensingBehavior: .serverLicenseRequest)) {
            $0.clientName = "Conference-Room-Mac"
            $0.scaleFactors = RDPDisplayScaleFactors(desktopScaleFactor: 200, deviceScaleFactor: 180)
            $0.physicalSize = RDPDisplayPhysicalSize(widthMillimeters: 600, heightMillimeters: 340)
        }
        let connectInitial = try #require(run.report.mcsConnectInitialHex.flatMap { Data(rdpHexString: $0) })
        let coreStart = try #require(connectInitial.range(of: Data([0x01, 0xC0, 0xEA, 0x00]))?.lowerBound)
        let core = Data(connectInitial[coreStart ..< coreStart + 234])

        #expect(run.report.status == "success")
        #expect(core[24 ..< 56] == utf16LENullTerminated("Conference-Room"))
        #expect(core[216...] == hexData("58 02 00 00 54 01 00 00 00 00 c8 00 00 00 b4 00 00 00"))
        #expect(run.transcript.licenseMachineName == "Conference-Room")
    }

    /// A scale and physical size set after the configuration's initializer are checked as it
    /// checks them: a server ignores both fields when either is out of range ([MS-RDPBCGR] 2.2.1.3.2).
    @Test func clientClampsTheScaleAndDropsAnIgnoredPhysicalSizeSetAfterInit() throws {
        let report = try runMock {
            $0.scaleFactors = RDPDisplayScaleFactors(desktopScaleFactor: 900, deviceScaleFactor: 200)
            $0.physicalSize = RDPDisplayPhysicalSize(widthMillimeters: 600, heightMillimeters: 9)
        }.report
        let core = try clientCoreData(fromMCSConnectInitialHex: report.mcsConnectInitialHex)

        #expect(report.status == "success")
        #expect(core[216...] == hexData("00 00 00 00 00 00 00 00 00 00 f4 01 00 00 b4 00 00 00"))
    }

    /// A desktop size set after the configuration's initializer is clamped as it clamps it.
    @Test func clientClampsADesktopSizeSetAfterInit() throws {
        let report = try runMock {
            $0.desktopWidth = 9000
            $0.desktopHeight = 300
        }.report
        let core = try clientCoreData(fromMCSConnectInitialHex: report.mcsConnectInitialHex)

        #expect(report.status == "success")
        #expect(core[8 ..< 12] == hexData("00 20 e0 01"))
    }

    /// A monitor layout goes out as Client Monitor Data and Client Monitor Extended Data, the
    /// desktop its bounding box ([MS-RDPBCGR] 2.2.1.3.6, 2.2.1.3.10), and the Monitor Layout PDU
    /// the server answers with reaches the report (2.2.12.1).
    @Test func clientSendsItsMonitorLayoutAndRecordsTheServers() throws {
        let layout = try RDPMonitorLayout(monitors: [
            .singlePrimary(width: 1920, height: 1080),
            RDPDisplayControlMonitorLayout(
                left: -1280,
                top: 120,
                width: 1280,
                height: 1024,
                physicalWidth: 380,
                physicalHeight: 300,
                desktopScaleFactor: 150,
                deviceScaleFactor: 140
            ),
        ])
        let run = try runMock(.init(licensingBehavior: .validClientThenMonitorLayoutThenDemandActive)) {
            $0.monitorLayout = layout
        }
        let blocks = run.transcript.clientDataBlocks
        try #require(blocks.count == 7)

        #expect(run.report.status == "success")
        #expect(blocks.map { $0.littleEndianUInt16(at: 0) } == [0xC001, 0xC004, 0xC002, 0xC003, 0xC005, 0xC008, 0xC006])
        #expect(blocks[0][8 ..< 12] == hexData("80 0c 78 04"))
        #expect(blocks[0].littleEndianUInt16(at: 144) == 0x01EF)
        #expect(blocks[4] == hexData("""
        05 c0 34 00
        00 00 00 00 02 00 00 00
        00 00 00 00 00 00 00 00 7f 07 00 00 37 04 00 00 01 00 00 00
        00 fb ff ff 78 00 00 00 ff ff ff ff 77 04 00 00 00 00 00 00
        """))
        #expect(blocks[5] == hexData("""
        08 c0 38 00
        00 00 00 00 14 00 00 00 02 00 00 00
        00 00 00 00 00 00 00 00 00 00 00 00 64 00 00 00 64 00 00 00
        7c 01 00 00 2c 01 00 00 00 00 00 00 96 00 00 00 8c 00 00 00
        """))
        #expect(run.report.rdpMonitorLayout == [
            RDPRemoteMonitor(rect: RDPFrameRect(left: 1280, top: 0, right: 3200, bottom: 1080), isPrimary: true),
            RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 120, right: 1280, bottom: 1144), isPrimary: false, index: 1),
        ])
        #expect(run.report.rdpMonitorLayoutIssues == .uncoveredOutput)
    }

    /// A layout of separate groups of monitors set after the initializer goes out as no layout:
    /// the desktop is the configuration's, and the client asks for no Monitor Layout PDU.
    @Test func clientSendsNoMonitorDataForSeparateGroups() throws {
        let separateGroups = try RDPMonitorLayout(monitors: [
            .singlePrimary(width: 1280, height: 720),
            RDPDisplayControlMonitorLayout(left: 1280, width: 1280, height: 720),
            RDPDisplayControlMonitorLayout(left: 3000, width: 1280, height: 720),
            RDPDisplayControlMonitorLayout(left: 4280, width: 1280, height: 720),
        ])
        let run = try runMock {
            $0.desktopWidth = 1440
            $0.desktopHeight = 900
            $0.monitorLayout = separateGroups
        }
        let blocks = run.transcript.clientDataBlocks

        #expect(run.report.status == "success")
        #expect(blocks.map { $0.littleEndianUInt16(at: 0) } == [0xC001, 0xC004, 0xC002, 0xC003, 0xC006])
        #expect(blocks.first?[8 ..< 12] == hexData("a0 05 84 03"))
        #expect(blocks.first?.littleEndianUInt16(at: 144) == 0x01AF)
    }

    /// The live report holds the server's Monitor Layout PDU by the time `onInputReady` hands
    /// out the session's input: Windows 11 and gnome-remote-desktop 51 send it right after the
    /// Demand Active (observed live), as this server does.
    @Test func liveReportHoldsTheServersMonitorLayoutWhenInputIsReady() throws {
        let liveReport = RDPLiveConnectionReport()
        let layoutAtInputReady = Locked<[RDPRemoteMonitor]?>(nil)
        let run = try runMock(
            .init(licensingBehavior: .validClientThenDemandActiveWithMonitorLayout),
            { $0.monitorLayout = .singlePrimary(width: 1280, height: 720) },
            client: {
                RDPSessionClient().run(
                    configuration: $0,
                    onInputReady: { _ in layoutAtInputReady.withLock { $0 = liveReport.snapshot?.rdpMonitorLayout } },
                    liveReport: liveReport
                )
            }
        )
        let layout = [RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 1280, bottom: 720), isPrimary: true)]

        #expect(run.report.status == "success")
        #expect(layoutAtInputReady.value == layout)
        #expect(run.report.rdpMonitorLayout == layout)
    }

    /// Without a monitor layout the client sends the blocks it always sent.
    @Test func clientSendsNoMonitorDataWithoutALayout() throws {
        let run = try runMock()

        #expect(run.report.status == "success")
        #expect(run.transcript.clientDataBlocks.map { $0.littleEndianUInt16(at: 0) } == [0xC001, 0xC004, 0xC002, 0xC003, 0xC006])
        #expect(run.report.rdpMonitorLayout == nil)
    }

    /// receivesServerMonitorLayout asks for the Monitor Layout PDU and sends no monitor data.
    @Test func clientAsksForTheServersMonitorLayoutWithoutALayout() throws {
        let run = try runMock(
            .init(licensingBehavior: .validClientThenDemandActiveWithMonitorLayout),
            { $0.receivesServerMonitorLayout = true }
        )
        let blocks = run.transcript.clientDataBlocks

        #expect(run.report.status == "success")
        #expect(blocks.map { $0.littleEndianUInt16(at: 0) } == [0xC001, 0xC004, 0xC002, 0xC003, 0xC006])
        // RNS_UD_CS_SUPPORT_MONITOR_LAYOUT_PDU (0x0040) beside the flags sent without it.
        #expect(blocks.first?.littleEndianUInt16(at: 144) == 0x01EF)
        #expect(run.report.rdpMonitorLayout == [
            RDPRemoteMonitor(rect: RDPFrameRect(left: 0, top: 0, right: 1280, bottom: 720), isPrimary: true),
        ])
        #expect(run.report.rdpMonitorLayoutIssues == [])
    }

    /// Its windows' places count from the primary monitor, which the server then says the place of.
    @Test func remoteAppAsksForTheServersMonitorLayout() throws {
        let run = try runMock(.init(), { $0.remoteApp = RDPRemoteApp(program: "||App") })
        #expect(run.transcript.clientDataBlocks.first?.littleEndianUInt16(at: 144) == 0x01EF)
        #expect(try runMock(.init(), { _ in }).transcript.clientDataBlocks.first?.littleEndianUInt16(at: 144) == 0x01AF)
    }

    /// The auto-reconnect cookie ends the Client Info PDU ([MS-RDPBCGR] 2.2.1.11.1.1.1). A wire
    /// transcript records the client's PDUs, and so its cookie, by length only.
    @Test func clientSendsItsAutoReconnectCookie() throws {
        let cookie = try #require(RDPAutoReconnectCookie(
            logonID: 0x1234_5678,
            arcRandomBits: Data((1 ... 16).map { UInt8($0 * 11) })
        ))
        let wireTranscript = RDPWireTranscript()
        let run = try runMock(.init(), { $0.autoReconnectCookie = cookie }, client: {
            RDPSessionClient().run(configuration: $0, wireTranscript: wireTranscript)
        })
        let clientEvents = wireTranscript.events.filter { $0.direction == .clientToServer && $0.layer == .application }

        #expect(run.report.status == "success")
        #expect(run.transcript.clientInfo?.suffix(30) == hexData("1c 00") + cookie.clientPacket)
        #expect(!clientEvents.isEmpty)
        #expect(clientEvents.allSatisfy { $0.hex == nil })
        #expect(!wireTranscript.events.contains { $0.bytes?.range(of: cookie.securityVerifier) != nil })
    }

    @Test func clientConsumesSuccessfulEarlyUserAuthorizationResult() throws {
        let report = try runMock(.init(securityProtocol: .credSSPWithEarlyUserAuth(
            credentials: mockCredentials,
            authorizationResult: .success
        ))) { $0.earlyUserAuthorizationEnabled = true }.report

        #expect(report.status == "success")
        #expect(report.selectedProtocols == ["credssp-early-user-auth"])
        #expect(report.earlyUserAuthorizationResult == 0x0000_0000)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientFailsWhenEarlyUserAuthorizationDeniesAccess() throws {
        let report = try runMock(.init(securityProtocol: .credSSPWithEarlyUserAuth(
            credentials: mockCredentials,
            authorizationResult: .accessDenied
        ))) { $0.earlyUserAuthorizationEnabled = true }.report

        #expect(report.status == "failure")
        #expect(report.stage == "early-user-authorization")
        #expect(report.selectedProtocols == ["credssp-early-user-auth"])
        #expect(report.earlyUserAuthorizationResult == RDPEarlyUserAuthorizationResult.accessDenied.rawValue)
        #expect(report.error == "early user authorization denied access")
        #expect(report.failure == .earlyUserAuthorizationDenied)
    }

    // MARK: Connection sequence

    /// The plain KRdp-style flow, from MCS to the first AVC420 frame. The mock
    /// insists on a bitmap-codecs capability set in the Confirm Active.
    @Test func clientCapturesGraphicsFrameFromMockKRDPServer() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(requireBitmapCodecsCapability: true), client: {
            RDPSessionClient().run(
                configuration: $0,
                onGraphicsFrame: { frame in observed.withLock { $0.frames.append(frame) } },
                onWireReceive: { sample in observed.withLock { $0.wireBytes += sample.byteCount } }
            )
        }).report

        #expect(report.status == "success")
        #expect(report.selectedProtocols == ["tls"])
        #expect(report.mcsIOChannelID == 1003)
        #expect(report.mcsMessageChannelID == 1005)
        #expect(report.mcsStaticChannels == [
            RDPStaticVirtualChannelAssignment(name: "drdynvc", channelID: 1004),
        ])
        #expect(report.rdpLicensingResponseType == "license-error-valid-client")
        #expect(report.rdpPostConfirmActiveResponseType == "server-synchronize")
        #expect(report.rdpConfirmActiveRequestHex.flatMap { Data(rdpHexString: $0)?.count } == 580)
        #expect(report.rdpConfirmActiveCapabilitySets?.map(\.name).contains("surface-commands") == true)
        #expect(report.rdpConfirmActiveCapabilitySets?.map(\.name).contains("bitmap-codecs") == true)
        #expect(report.rdpConfirmActiveCapabilitySets?.map(\.name).contains("frame-acknowledge") == true)
        #expect(report.rdpFinalizationResponseTypes == [
            "server-synchronize",
            "control-cooperate",
            "control-granted-control",
            "font-map",
        ])
        #expect(report.rdpGraphicsChannelName == RDPGFXChannel.name)
        #expect(report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(report.rdpGraphicsCapsAdvertiseHex?.contains(RDPGFXCapsAdvertisePDU().encoded().rdpHexString) == true)
        #expect(report.rdpGraphicsSelectedCapabilityVersion == RDPGFXCapabilityVersion.version81)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.rdpGraphicsFirstFrame?.videoCodec == .h264)
        #expect(report.rdpGraphicsFirstFrame?.width == 64)
        #expect(report.rdpGraphicsFirstFrame?.height == 32)
        #expect(report.rdpGraphicsFirstFrame?.videoNalUnitTypes == [7, 8, 5])
        #expect(observed.value.frames == report.rdpGraphicsFrames)
        #expect(observed.value.wireBytes > 0)
        #expect(report.error == nil)
    }

    /// The report a frame handler reads is the session's so far; another thread
    /// reads it throughout, and once the run returns it is the run's report.
    @Test func liveReportShowsTheSessionWhileItRuns() throws {
        let liveReport = RDPLiveConnectionReport()
        let duringFrame = Locked<RDPConnectionReport?>(nil)
        let reader = Locked((isDone: false, snapshotCount: 0))
        #expect(liveReport.snapshot == nil)

        let readerThread = Thread {
            while !reader.value.isDone {
                if liveReport.snapshot != nil {
                    reader.withLock { $0.snapshotCount += 1 }
                }
            }
        }
        readerThread.start()
        let report = try runMock(client: {
            RDPSessionClient().run(
                configuration: $0,
                onGraphicsFrame: { _ in duringFrame.withLock { $0 = $0 ?? liveReport.snapshot } },
                liveReport: liveReport
            )
        }).report
        reader.withLock { $0.isDone = true }

        let snapshot = try #require(duringFrame.value)
        #expect(snapshot.status == "running")
        #expect(snapshot.connectionStage == .graphics)
        #expect(snapshot.selectedProtocols == ["tls"])
        #expect(snapshot.tlsProtocol == "tls1.2")
        #expect(snapshot.mcsIOChannelID == 1003)
        #expect(snapshot.rdpGraphicsChannelName == RDPGFXChannel.name)
        #expect(snapshot.rdpGraphicsFirstFrame?.codecName == "avc420")
        // The frame is acknowledged once the handler returns.
        #expect(snapshot.rdpGraphicsFrameAcknowledgeCount == 0)
        #expect(snapshot.nextStage == nil)
        #expect(snapshot.error == nil)
        #expect(report.status == "success")
        #expect(report.rdpGraphicsFrameAcknowledgeCount == 1)
        #expect(liveReport.snapshot == report)
        #expect(reader.value.snapshotCount > 0)
    }

    @Test func clientExplicitlyJoinsEveryMCSChannel() throws {
        let report = try runMock().report

        let joinedChannels = try #require(report.mcsJoinedChannels)
        #expect(report.status == "success")
        #expect(joinedChannels.map(\.name) == ["user", "io", "drdynvc", "message"])
        #expect(joinedChannels.allSatisfy { $0.result == "rt-successful" })
        #expect(joinedChannels.allSatisfy { $0.requestHex.isEmpty == false })
        #expect(joinedChannels.allSatisfy { $0.confirmHex.isEmpty == false })
    }

    @Test func clientConnectInitialCarriesKRDPCompatibleClientCoreData() throws {
        let report = try runMock().report

        #expect(report.status == "success")
        let core = try clientCoreData(fromMCSConnectInitialHex: report.mcsConnectInitialHex)
        let earlyCapabilityFlags = core.littleEndianUInt16(at: 144)

        #expect(core.count == 234)
        #expect(core.prefix(4) == Data([0x01, 0xC0, 0xEA, 0x00]))
        #expect(earlyCapabilityFlags == 0x01AF)
        #expect(earlyCapabilityFlags & 0x0040 == 0)
        #expect(earlyCapabilityFlags & 0x0800 == 0)
        #expect(core[210] == 0x07)
        #expect(core.littleEndianUInt32(at: 212) == RDPSecurityProtocols.tls.rawValue)
        #expect(core.littleEndianUInt32(at: 216) == 0)
        #expect(core.littleEndianUInt32(at: 220) == 0)
        #expect(core.littleEndianUInt16(at: 224) == 0)
        #expect(core.littleEndianUInt32(at: 226) == 100)
        #expect(core.littleEndianUInt32(at: 230) == 100)
    }

    /// The configured keyboard reaches the Client Core Data and the Input Capability Set.
    @Test func clientAnnouncesTheConfiguredKeyboard() throws {
        let report = try runMock(.init()) {
            $0.keyboard = .japanese106
            $0.keyboardFunctionKeyCount = 12
        }.report

        #expect(report.status == "success")
        let core = try clientCoreData(fromMCSConnectInitialHex: report.mcsConnectInitialHex)
        #expect(core.littleEndianUInt32(at: 16) == 0x0000_0411)
        #expect(core[56 ..< 68] == hexData("07 00 00 00 02 00 00 00 0c 00 00 00"))
        let confirmActive = try #require(report.rdpConfirmActiveRequestHex.flatMap(Data.init(rdpHexString:)))
        // TS_INPUT_CAPABILITYSET: type 0x000D, length 88.
        #expect(confirmActive.range(of: hexData("0d 00 58 00 35 01 00 00 11 04 00 00 07 00 00 00 02 00 00 00 0c 00 00 00")) != nil)
    }

    /// Recording a wire transcript keeps every server PDU for replay but only
    /// the length of the client's, which carry credentials.
    @Test func wireTranscriptRedactsClientApplicationPayloadsButKeepsByteCounts() throws {
        let transcript = RDPWireTranscript()
        let report = try runMock(client: { RDPSessionClient().run(configuration: $0, wireTranscript: transcript) }).report
        let application = transcript.events.filter { $0.layer == .application }
        let client = application.filter { $0.direction == .clientToServer }
        let server = application.filter { $0.direction == .serverToClient }

        #expect(report.status == "success")
        #expect(!client.isEmpty)
        #expect(client.allSatisfy { $0.hex == nil && $0.byteCount > 0 })
        #expect(!server.isEmpty)
        #expect(server.allSatisfy { $0.bytes?.count == $0.byteCount })
    }

    /// The sessions handlers get carry the context of the connection they belong to: a TLS
    /// connection's, whose server checks no credential, and after a Gnome handover the
    /// redirected connection's, whose RDSTLS does. These mocks open no Display Control; a KRdp
    /// replay checks its session.
    @Test func sessionsCarryTheContextOfTheirConnection() throws {
        let contexts = Locked<[String: [RDPConnectionContext]]>([:])
        let record: @Sendable (String, RDPConnectionContext) -> Void = { name, context in
            contexts.withLock { $0[name, default: []].append(context) }
        }
        let tls = try runMock(.init(remoteClipboardText: "remote"), { $0.clipboardEnabled = true }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onInputReady: { record("tls-input", $0.connectionContext) },
                onClipboardReady: { record("tls-clipboard", $0.connectionContext) }
            )
        })
        let handover = try runMock(
            .init(redirectionBehavior: .redirectLikeGnomeHandover, remoteClipboardText: "remote"),
            { $0.clipboardEnabled = true },
            client: {
            RDPSessionClient().run(
                configuration: $0,
                onInputReady: { record("handover-input", $0.connectionContext) },
                onClipboardReady: { record("handover-clipboard", $0.connectionContext) }
            )
            }
        )

        #expect(tls.report.status == "success", "\(tls.report.error ?? "")")
        #expect(handover.report.status == "success", "\(handover.report.error ?? "") \(handover.report.selectedProtocols ?? [])")
        #expect(tls.report.credentialsVerifiedBeforeActivation == false)
        #expect(handover.report.credentialsVerifiedBeforeActivation == true)
        let unchecked = RDPConnectionContext(redirectionDepth: 0, credentialsVerifiedBeforeActivation: false)
        let checkedAfterRedirect = RDPConnectionContext(redirectionDepth: 1, credentialsVerifiedBeforeActivation: true)
        #expect(contexts.value.mapValues { $0.last } == [
            "tls-input": unchecked,
            "tls-clipboard": unchecked,
            "handover-input": checkedAfterRedirect,
            "handover-clipboard": checkedAfterRedirect,
        ])
    }

    @Test func clientFollowsServerRedirectionAndReconnects() throws {
        let liveReport = RDPLiveConnectionReport()
        let run = try runMock(.init(redirectionBehavior: .redirectFirstConnection), client: {
            RDPSessionClient().run(configuration: $0, liveReport: liveReport)
        })

        // The first connection is redirected mid graphics handshake; the client must
        // reconnect (carrying the routing token) and complete on the second attempt.
        #expect(run.connectionCount == 2)
        #expect(run.report.status == "success")
        #expect(run.report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(run.report.error == nil)
        #expect(run.report.redirectionDepth == 1)
        // The live report followed the redirection.
        #expect(liveReport.snapshot == run.report)
    }

    /// gnome-remote-desktop hands a Remote Login over with one-time credentials whose password
    /// is flagged PK-encrypted: the reconnect offers RDSTLS beside TLS and CredSSP and, given
    /// it, sends them as the redirection gave them; the Client Info PDU carries the one-time
    /// user name and password. A wire transcript keeps the password nowhere.
    @Test func clientAuthenticatesAGnomeHandoverRedirectionByRDSTLS() throws {
        let transcript = RDPWireTranscript()
        let run = try runMock(.init(redirectionBehavior: .redirectLikeGnomeHandover), client: {
            RDPSessionClient().run(configuration: $0, wireTranscript: transcript)
        })
        let password = utf16LENullTerminated(MockGnomeHandover.password(1))
        let username = utf16LENullTerminated(MockGnomeHandover.username(1))

        #expect(run.connectionCount == 2)
        #expect(run.report.status == "success")
        #expect(run.report.error == nil)
        #expect(run.report.redirectionDepth == 1)
        #expect(run.transcript.requestedProtocols == [0x0000_0003, 0x0000_0007])
        #expect(run.report.requestedProtocols == ["tls", "credssp", "rdstls"])
        #expect(run.report.selectedProtocols == ["rdstls"])
        #expect(run.transcript.rdSTLSAuthenticationRequests == [gnomeHandoverAuthenticationRequest(1)])
        #expect(run.transcript.clientInfo?.range(of: username + password + hexData("00 00")) != nil)
        #expect(!transcript.events.isEmpty)
        #expect(!transcript.events.contains { $0.bytes?.range(of: password) != nil })
    }

    /// gnome hands a Remote Login over twice, system daemon to greeter and greeter to user
    /// session, each time with new credentials, which each reconnect sends.
    @Test func clientFollowsTwoGnomeHandoversWithTheirOwnCredentials() throws {
        let run = try runMock(.init(redirectionBehavior: .redirectLikeGnomeHandover, gnomeHandoverCount: 2))

        #expect(run.connectionCount == 3)
        #expect(run.report.status == "success")
        #expect(run.report.redirectionDepth == 2)
        #expect(run.transcript.requestedProtocols == [0x0000_0003, 0x0000_0007, 0x0000_0007])
        #expect(run.transcript.rdSTLSAuthenticationRequests
            == [gnomeHandoverAuthenticationRequest(1), gnomeHandoverAuthenticationRequest(2)])
        #expect(run.transcript.clientInfo?.range(of: utf16LENullTerminated(MockGnomeHandover.username(2))) != nil)
    }

    /// A target that does not take RDSTLS selects another protocol it was offered; the
    /// Client Info PDU still carries the redirection's password.
    @Test func gnomeHandoverToATargetWithoutRDSTLSConnectsWithTLS() throws {
        let run = try runMock(.init(redirectionBehavior: .redirectLikeGnomeHandover, rdSTLSSupported: false))
        let password = utf16LENullTerminated(MockGnomeHandover.password(1))

        #expect(run.connectionCount == 2)
        #expect(run.report.status == "success")
        #expect(run.report.selectedProtocols == ["tls"])
        #expect(run.transcript.rdSTLSAuthenticationRequests.isEmpty)
        #expect(run.transcript.clientInfo?.range(of: password + hexData("00 00")) != nil)
    }

    /// A target that selects CredSSP, with or without Early User Authorization, after a
    /// flagged redirection gets what 0.5.0 sent: the redirection's user name with the
    /// configured password.
    @Test func gnomeHandoverToACredSSPTargetSignsInWithTheConfiguredPassword() throws {
        let targets: [(MockKRDPSecurityProtocol, earlyUserAuthorization: Bool, requested: UInt32, selected: [String])] = [
            (.credSSP(credentials: mockCredentials), false, 0x0000_0007, ["credssp"]),
            (
                .credSSPWithEarlyUserAuth(credentials: mockCredentials, authorizationResult: .success),
                true,
                0x0000_000F,
                ["credssp-early-user-auth"]
            ),
        ]
        for target in targets {
            let run = try runMock(
                .init(securityProtocol: target.0, redirectionBehavior: .redirectLikeGnomeHandover, rdSTLSSupported: false),
                { $0.earlyUserAuthorizationEnabled = target.earlyUserAuthorization }
            )

            #expect(run.connectionCount == 2)
            #expect(run.report.status == "success")
            #expect(run.report.redirectionDepth == 1)
            #expect(run.report.selectedProtocols == target.selected)
            #expect(run.transcript.requestedProtocols.last == target.requested)
            #expect(run.transcript.rdSTLSAuthenticationRequests.isEmpty)
        }
    }

    /// Cancelling from onCertificate on the reconnect sends no RDSTLS credentials.
    @Test func cancellingFromTheReconnectCertificateCallbackSendsNoRDSTLSCredentials() throws {
        let cancellation = RDPConnectionCancellation()
        let certificates = Locked(0)
        let run = try runMock(.init(redirectionBehavior: .redirectLikeGnomeHandover), client: {
            RDPSessionClient().run(
                configuration: $0,
                onCertificate: { _ in
                    let count = certificates.withLock { count in
                        count += 1
                        return count
                    }
                    if count == 2 {
                        cancellation.cancel()
                    }
                },
                cancellation: cancellation
            )
        })

        #expect(run.connectionCount == 2)
        #expect(run.report.redirectionDepth == 1)
        #expect(run.report.stage == "tls-handshake")
        #expect(run.report.failure == .cancelled)
        #expect(run.transcript.rdSTLSAuthenticationRequests.isEmpty)
    }

    /// The redirection's credentials are rejected with their own failure, not as the user's.
    @Test func rejectedRDSTLSCredentialsFailWithTheResultCode() throws {
        let run = try runMock(.init(redirectionBehavior: .redirectLikeGnomeHandover, rdSTLSResultCode: 0x52E))

        #expect(run.connectionCount == 2)
        #expect(run.report.redirectionDepth == 1)
        #expect(run.report.connectionStage == .rdSTLS)
        #expect(run.report.failure == .rdSTLS(resultCode: .logonFailure))
        #expect(run.report.error
            == "RDSTLS server rejected the redirection's credentials with ERROR_LOGON_FAILURE (0x0000052e)")
    }

    /// Credentials the Client Info PDU cannot hold are the configuration's fault, not the server's.
    @Test func credentialsTooLongForClientInfoAreAnInvalidConfiguration() throws {
        let report = try runMock {
            $0.credentials = RDPCredentials(username: mockCredentials.username, password: String(repeating: "p", count: 256))
        }.report

        #expect(report.status == "failure")
        #expect(report.connectionStage == .clientInfo)
        #expect(report.failure == .invalidConfiguration)
        #expect(report.error
            == "credentials do not fit the Client Info PDU: password is 514 bytes including terminator; maximum is 512")
        #expect(report.rdpClientInfoSent == false)
    }

    /// A redirection's user name and domain go with its password cookie in the reconnect's
    /// Client Info PDU with no credentials configured too, as after a user signed in at the
    /// logon screen of a server without Network Level Authentication. The report names them.
    @Test func redirectionWithoutConfiguredCredentialsSendsItsUserWithTheCookie() throws {
        let cookie = utf16LENullTerminated("one-time-cookie")
        let run = try runMock(.init(
            redirectionBehavior: .redirectFirstConnection,
            redirectionUsername: "alice",
            redirectionDomain: "CORP",
            redirectionPasswordCookie: cookie
        ), { $0.credentials = nil })
        let clientInfo = try #require(run.transcript.clientInfo)

        #expect(run.connectionCount == 2)
        #expect(run.report.status == "success")
        #expect(run.report.rdpClientInfoCredentialsIncluded == true)
        #expect([run.report.username, run.report.domain] == ["alice", "CORP"])
        #expect(!run.report.passwordConfigured)
        // TS_INFO_PACKET after the security header: CodePage, Flags with INFO_AUTOLOGON, the
        // lengths of Domain, UserName and Password, then the three ([MS-RDPBCGR] 2.2.1.11.1.1).
        #expect(clientInfo.littleEndianUInt32(at: 8) & 0x0000_0008 != 0)
        #expect([12, 14, 16].map { clientInfo.littleEndianUInt16(at: $0) } == [8, 10, UInt16(cookie.count)])
        #expect(clientInfo.range(of: utf16LENullTerminated("CORP") + utf16LENullTerminated("alice") + cookie) != nil)
    }

    /// A redirection's user name is the server's, so one the Client Info PDU cannot hold
    /// stays a protocol violation.
    @Test func redirectedUsernameTooLongForClientInfoIsAProtocolViolation() throws {
        let run = try runMock(.init(
            redirectionBehavior: .redirectFirstConnection,
            redirectionUsername: String(repeating: "u", count: 300)
        ))

        #expect(run.connectionCount == 2)
        #expect(run.report.redirectionDepth == 1)
        #expect(run.report.connectionStage == .clientInfo)
        #expect(run.report.failure == .protocolViolation)
        #expect(run.report.error == "username is 602 bytes including terminator; maximum is 512")
    }

    /// A redirection target that refuses the connection fails like an unreachable server,
    /// but `connect`'s error says the failure came after the redirect, where it went, and
    /// carries the report `run` returns for it.
    @Test func unreachableRedirectionTargetIsMarkedAsAfterTheRedirect() throws {
        var thrown: RDPConnectionError?
        var port: UInt16 = 0
        let liveReport = RDPLiveConnectionReport()
        let connected = try runMock(.init(redirectionBehavior: .redirectToClosedPort), { $0.host = "localhost" }, client: {
            configuration in
            port = configuration.port
            thrown = #expect(throws: RDPConnectionError.self) {
                try RDPSessionClient().connect(configuration: configuration, liveReport: liveReport)
            }
            return thrown?.report ?? RDPSessionClient().dryRun(configuration: configuration)
        })
        let error = try #require(thrown)
        let ran = try runMock(.init(redirectionBehavior: .redirectToClosedPort), { $0.host = "localhost" })

        #expect(connected.connectionCount == 1)
        #expect(liveReport.snapshot == error.report)
        #expect(error.failure == .connect(error: RDPSocketError(errno: ECONNREFUSED)))
        #expect(error.redirectionDepth == 1)
        #expect(error.target == "127.0.0.1:\(port)")
        for report in [connected.report, ran.report] {
            #expect(report.status == "failure")
            #expect(report.connectionStage == .negotiation)
            #expect(report.redirectionDepth == 1)
            #expect(report.target.hasPrefix("127.0.0.1:"))
            // The redirection named the address, the host typed in "localhost".
            #expect(report.targetHost == "127.0.0.1")
            #expect(report.redirectionNamedHost)
            #expect(report.failure == error.failure)
            #expect(report.error == error.description)
        }
    }

    /// A run cancelled once a redirect arrives returns the redirected session's report
    /// instead of opening the connection the redirect points to. The redirect answers the
    /// client's caps advertise, so the client is waiting for it and reads it.
    @Test func cancellingDuringARedirectReturnsTheSessionThatRan() throws {
        let transcript = RDPWireTranscript()
        let sawRedirect: @Sendable () -> Bool = {
            transcript.events.contains { event in
                guard event.direction == .serverToClient,
                      let bytes = event.bytes,
                      let indication = try? MCSSendDataIndicationPDU.parse(fromTPKT: bytes)
                else {
                    return false
                }
                return (try? RDPServerRedirectionPDU.parseIfPresent(from: indication)) != nil
            }
        }
        let run = try runMock(.init(redirectionBehavior: .redirectFirstConnection), client: {
            RDPSessionClient().run(configuration: $0, wireTranscript: transcript, shouldCancel: sawRedirect)
        })

        #expect(run.report.stage == "rdp-graphics-dynamic-channel")
        #expect(run.report.rdpClientInfoSent == true)
        #expect(run.report.error == "cancelled")
        #expect(run.report.redirectionDepth == 0)
    }

    @Test func clientFollowsRedirectionSentInsteadOfDemandActive() throws {
        let run = try runMock(.init(redirectionBehavior: .redirectInsteadOfDemandActive))

        #expect(run.connectionCount == 2)
        #expect(run.report.status == "success")
        #expect(run.report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(run.report.error == nil)
    }

    /// A connect-time auto-detect run made only of requests without a response
    /// must not fail the connection (C R0).
    @Test func clientContinuesAfterAutoDetectRequestsWithoutResponses() throws {
        let report = try runMock(.init(autoDetectBehavior: .noReplyRequestOnly)).report

        #expect(report.status == "success")
        #expect(report.rdpAutoDetectRequestType == "connect-time-bandwidth-measure-start")
        #expect(report.rdpAutoDetectResponseHex == nil)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
    }

    @Test func clientHandlesMultiStepBandwidthAutoDetectBeforeActivation() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(autoDetectBehavior: .bandwidthMeasure), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpAutoDetectRequestType == "connect-time-rtt-measure-request")
        #expect(report.rdpLicensingResponseType == "license-error-valid-client")
        #expect(report.rdpPostLicensingResponseType == "server-demand-active")
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(observed.value.frames == report.rdpGraphicsFrames)
        #expect(report.error == nil)
    }

    // MARK: Licensing

    @Test func clientActivatesWhenDemandActiveArrivesWithoutLicensingPDU() throws {
        let report = try runMock(.init(licensingBehavior: .demandActiveOnly)).report

        #expect(report.status == "success")
        #expect(report.rdpLicensingResponseType == nil)
        #expect(report.rdpPostAutoDetectResponseType == "server-demand-active")
        #expect(report.rdpPostLicensingResponseType == nil)
        #expect(report.rdpConfirmActiveRequestHex != nil)
        #expect(report.rdpPostConfirmActiveResponseType == "server-synchronize")
        #expect(report.rdpFinalizationResponseTypes?.contains("control-granted-control") == true)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientRespondsToServerLicenseRequest() throws {
        let report = try runMock(.init(licensingBehavior: .serverLicenseRequest)).report

        #expect(report.status == "success")
        #expect(report.rdpLicensingResponseType == "license-request")
        #expect(report.rdpPostLicensingResponseType == "server-demand-active")
        #expect(report.rdpConfirmActiveRequestHex != nil)
        #expect(report.error == nil)
    }

    @Test func clientRespondsToX509ServerLicenseRequest() throws {
        let report = try runMock(.init(licensingBehavior: .serverLicenseRequestX509)).report

        #expect(report.status == "success")
        #expect(report.rdpLicensingResponseType == "license-request")
        #expect(report.rdpPostLicensingResponseType == "server-demand-active")
        #expect(report.rdpConfirmActiveRequestHex != nil)
        #expect(report.error == nil)
    }

    /// A license the server issues reaches its handler as it arrives, and the deadline for the
    /// next step starts once the handler returns: one that saves it behind a Keychain prompt
    /// longer than the timeout does not end the session.
    @Test func clientHandsAnIssuedLicenseToItsHandlerBeforeTheNextDeadlineStarts() throws {
        let issued = Locked<[RDPStoredClientLicense]>([])
        let run = try runMock(.init(licensingBehavior: .serverLicenseRequestThenNewLicense), { $0.timeoutSeconds = 1 }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onClientLicenseIssued: { license in
                    Thread.sleep(forTimeInterval: 1.5)
                    issued.withLock { $0.append(license) }
                }
            )
        })

        #expect(run.report.status == "success", "\(run.report.error ?? "")")
        #expect(run.report.rdpLicensingResponseType == "license-request")
        #expect(issued.value == [mockIssuedClientLicense])
        #expect(run.report.rdpIssuedClientLicense == mockIssuedClientLicense)
    }

    /// The license provider is asked only once a server starts licensing, in place of the
    /// configuration's license, and the deadline for the next step starts once it returns.
    @Test func clientAsksTheLicenseProviderOnlyOnceTheServerStartsLicensing() throws {
        let stored = RDPStoredClientLicense(
            version: 0x0006_0001,
            scope: "localhost",
            companyName: "Microsoft Corporation",
            productID: "A02",
            licenseInfo: Data([0x30, 0x82, 0x01, 0x02])
        )
        let calls = Locked(0)
        let provider: RDPStoredClientLicenseProvider = {
            Thread.sleep(forTimeInterval: 1.5)
            calls.withLock { $0 += 1 }
            return stored
        }
        let unlicensed = try runMock(.init(), client: {
            RDPSessionClient().run(configuration: $0, storedClientLicenseProvider: provider)
        })
        #expect(unlicensed.report.status == "success")
        #expect(calls.value == 0)

        let licensed = try runMock(.init(licensingBehavior: .serverLicenseRequestWithStoredClientLicense), { $0.timeoutSeconds = 1 }, client: {
            RDPSessionClient().run(configuration: $0, storedClientLicenseProvider: provider)
        })
        #expect(licensed.report.status == "success", "\(licensed.report.error ?? "")")
        #expect(calls.value == 1)
        // The provided license went out, not a request for a new one.
        #expect(licensed.transcript.licenseMachineName == nil)
    }

    /// A stored license the server's licensing fails with, by a Licensing Error Message or by
    /// ending the connection for a licensing reason, is presented once: the run connects again
    /// from the start without it, asks for a new license, and says so in its report. The
    /// provider is not asked again.
    @Test(arguments: [
        MockKRDPLicensingBehavior.serverLicenseRequestRejectingStoredClientLicense,
        .serverLicenseRequestEndingOnStoredClientLicense,
    ])
    func clientConnectsAgainWithoutAStoredLicenseTheServerRejects(_ behavior: MockKRDPLicensingBehavior) throws {
        let calls = Locked(0)
        let liveReport = RDPLiveConnectionReport()
        let run = try runMock(.init(licensingBehavior: behavior), client: {
            RDPSessionClient().run(
                configuration: $0,
                storedClientLicenseProvider: {
                    calls.withLock { $0 += 1 }
                    return mockStoredClientLicense
                },
                liveReport: liveReport
            )
        })

        #expect(run.report.status == "success", "\(run.report.error ?? "")")
        #expect(run.connectionCount == 2)
        #expect(calls.value == 1)
        #expect(run.transcript.presentedClientLicenseCount == 1)
        #expect(run.transcript.licenseMachineName != nil)
        #expect(run.report.rdpStoredClientLicenseRejected == true)
        #expect(run.report.redirectionDepth == 0)
        #expect(liveReport.snapshot == run.report)
    }

    /// A rejection on a redirection's target starts the run over as the application connected,
    /// not at the target with the redirection's credentials.
    @Test func clientStartsOverWithoutAStoredLicenseARedirectionTargetRejects() throws {
        let run = try runMock(
            .init(
                licensingBehavior: .serverLicenseRequestRejectingStoredClientLicense,
                redirectionBehavior: .redirectFirstConnection,
                firstConnectionRejectingStoredClientLicense: 2
            ),
            { $0.storedClientLicense = mockStoredClientLicense }
        )

        #expect(run.report.status == "success", "\(run.report.error ?? "")")
        #expect(run.connectionCount == 3)
        #expect(run.transcript.presentedClientLicenseCount == 2)
        #expect(run.report.redirectionDepth == 0)
        #expect(run.report.rdpStoredClientLicenseRejected == true)
    }

    /// A connection that presented a stored license and ended before activation for another
    /// reason than licensing ends the run.
    @Test func clientKeepsAnEndForAnotherReasonAfterPresentingAStoredLicense() throws {
        var options = MockKRDPServer.Options(licensingBehavior: .serverLicenseRequestEndingOnStoredClientLicense)
        // ERRINFO_SERVER_DENIED_CONNECTION
        options.storedClientLicenseEndingErrorInfo = 0x0000_0007
        let run = try runMock(options) { $0.storedClientLicense = mockStoredClientLicense }

        #expect(run.connectionCount == 1)
        #expect(run.report.failure == .serverTermination(termination: RDPRemoteTermination(errorInfo: 0x0000_0007)))
        #expect(run.report.rdpStoredClientLicenseRejected == nil)
    }

    /// Only a rejection before the session activates connects again: a session that ran and
    /// then ended for a licensing reason ends there.
    @Test func clientKeepsTheEndOfASessionThatRanAfterPresentingAStoredLicense() throws {
        let run = try runMock(
            .init(
                graphicsBehavior: .setLicensingErrorInfoThenCloseAfterFirstFrame,
                licensingBehavior: .serverLicenseRequestWithStoredClientLicense
            ),
            {
                $0.storedClientLicense = mockStoredClientLicense
                $0.graphicsFrameCaptureLimit = nil
            }
        )

        #expect(run.connectionCount == 1)
        #expect(run.transcript.presentedClientLicenseCount == 1)
        #expect(run.report.rdpGraphicsFirstFrame != nil)
        #expect(run.report.failure == .serverTermination(termination: RDPRemoteTermination(errorInfo: 0x0000_0105)))
        #expect(run.report.rdpStoredClientLicenseRejected == nil)
    }

    /// A licensing failure without a stored license presented is the run's failure.
    @Test func clientWithoutAStoredLicenseKeepsALicensingFailure() throws {
        let run = try runMock(.init(licensingBehavior: .noLicenseServerError)) {
            $0.storedClientLicense = mockStoredClientLicense
        }

        #expect(run.connectionCount == 1)
        #expect(run.report.failure == .licensing(errorCode: 0x0000_0006))
        #expect(run.report.rdpStoredClientLicenseRejected == nil)
    }

    @Test func clientSendsClientLicenseInformationForMatchingStoredLicense() throws {
        let run = try runMock(.init(licensingBehavior: .serverLicenseRequestWithStoredClientLicense)) {
            $0.storedClientLicense = RDPStoredClientLicense(
                version: 0x0006_0001,
                scope: "localhost",
                companyName: "Microsoft Corporation",
                productID: "A02",
                licenseInfo: Data([0x30, 0x82, 0x01, 0x02])
            )
        }
        let report = run.report

        #expect(report.status == "success")
        #expect(report.rdpLicensingResponseType == "license-request")
        #expect(report.rdpPostLicensingResponseType == "server-demand-active")
        #expect(report.rdpConfirmActiveRequestHex != nil)
        #expect(report.error == nil)
        #expect(run.transcript.licenseMachineName == nil)
        #expect(report.warnings.contains { $0.code == "stored-license-too-large" } == false)
    }

    /// A stored license too large for one Client License Information PDU must not fail every
    /// connect: the client asks for a new license, as for one that does not match.
    @Test func storedLicenseTooLargeToPresentFallsBackToNewLicenseRequest() throws {
        let run = try runMock(.init(licensingBehavior: .serverLicenseRequestWithStoredClientLicense)) {
            $0.storedClientLicense = RDPStoredClientLicense(
                version: 0x0006_0001,
                scope: "localhost",
                companyName: "Microsoft Corporation",
                productID: "A02",
                licenseInfo: Data(repeating: 0x30, count: 16340)
            )
        }
        let report = run.report

        #expect(report.status == "success")
        #expect(report.failure == nil)
        #expect(report.error == nil)
        #expect(report.rdpPostLicensingResponseType == "server-demand-active")
        #expect(run.transcript.licenseMachineName == "RDPKIT")
        let warning = report.warnings.first { $0.code == "stored-license-too-large" }
        #expect(warning?.message.hasPrefix("storedClientLicense (16340 bytes) is too large to present") == true)
    }

    @Test func clientReportsLicensingFailureWithTheServerErrorCode() throws {
        let report = try runMock(.init(licensingBehavior: .noLicenseServerError)).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-licensing")
        #expect(report.rdpLicensingResponseType == "license-error-0x00000006")
        #expect(report.rdpLicensingErrorCode == 0x0000_0006)
        #expect(report.error == "server licensing failed: ERR_NO_LICENSE_SERVER (0x00000006), ST_TOTAL_ABORT")
        #expect(report.failure == .licensing(errorCode: 0x0000_0006))
    }

    @Test func clientReportsDisconnectAfterClientInfo() throws {
        let report = try runMock(.init(licensingBehavior: .disconnectInsteadOfLicensing)).report

        #expect(report.status == "failure")
        #expect(report.rdpClientInfoSent == true)
        #expect(report.rdpRemoteTerminationDisconnectReasonName == "rn-user-requested")
        #expect(report.error == "server ended the session with rn-user-requested")
        // Before the session runs, even an end with no reason is a failure.
        #expect(report.failure == .serverTermination(termination: RDPRemoteTermination(disconnectReason: 3)))
        #expect(report.remoteTermination?.category == .unspecified)
    }

    // MARK: Connection finalization

    @Test func clientSendsFontListBeforeWaitingForControlGranted() throws {
        let report = try runMock(.init(finalizationBehavior: .waitForFontListBeforeGrant)).report

        #expect(report.status == "success")
        #expect(report.rdpFinalizationResponseTypes?.contains("control-granted-control") == true)
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientContinuesWhenShareDataArrivesBeforeServerSynchronize() throws {
        let report = try runMock(.init(finalizationBehavior: .saveSessionInfoBeforeSynchronize)).report

        #expect(report.status == "success")
        #expect(report.rdpPostConfirmActiveResponseType == "save-session-info")
        #expect(report.rdpFinalizationResponseTypes?.contains("control-granted-control") == true)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientCompletesWhenServerWaitsForClientSynchronizeBeforeServerSynchronize() throws {
        let report = try runMock(.init(finalizationBehavior: .waitForClientSynchronizeBeforeServerSynchronize)).report

        #expect(report.status == "success")
        #expect(report.rdpFinalizationResponseTypes?.contains("server-synchronize") == true)
        #expect(report.rdpFinalizationResponseTypes?.contains("control-cooperate") == true)
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientCompletesWhenServerControlCooperateArrivesBeforeSynchronize() throws {
        let report = try runMock(.init(finalizationBehavior: .controlCooperateBeforeSynchronize)).report

        #expect(report.status == "success")
        #expect(report.rdpFinalizationResponseTypes?.prefix(2) == ["control-cooperate", "server-synchronize"])
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientContinuesWhenMonitorLayoutArrivesBeforeServerSynchronize() throws {
        let report = try runMock(.init(licensingBehavior: .validClientThenDemandActiveWithMonitorLayout)).report

        #expect(report.status == "success")
        #expect(report.rdpPostConfirmActiveResponseType == "monitor-layout")
        #expect(report.rdpFinalizationResponseTypes?.contains("control-granted-control") == true)
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    /// The mock never sends Font Map; the client gives up at its receive timeout.
    @Test func clientRequiresFontMapBeforeGraphicsHandshake() throws {
        let report = try runMock(.init(finalizationBehavior: .grantControlWithoutFontMap)) {
            $0.timeoutSeconds = 1
        }.report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-connection-finalization")
        #expect(report.rdpFinalizationResponseTypes?.contains("control-granted-control") == true)
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == false)
        #expect(report.rdpGraphicsChannelName == nil)
        #expect(report.error == "server did not send Font Map during connection finalization")
    }

    @Test func clientReactivatesAfterDeactivateAllAndDemandActive() throws {
        let inputSessions = Locked(0)
        let report = try runMock(.init(finalizationBehavior: .deactivateThenReactivateAfterFontMap), client: {
            RDPSessionClient().run(configuration: $0, onInputReady: { _ in inputSessions.withLock { $0 += 1 } })
        }).report

        #expect(report.status == "success")
        #expect(report.rdpFinalizationResponseTypes?.filter { $0 == "font-map" }.count == 2)
        #expect(inputSessions.value == 2)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    /// MS-RDPBCGR 3.2.5.5.1: input sent through a session the server deactivated is dropped.
    @Test func deactivateAllStopsTheEarlierInputSession() throws {
        let sessions = Locked([RDPInputSession]())
        let run = try runMock(.init(finalizationBehavior: .deactivateThenReactivateAfterFontMap), client: {
            RDPSessionClient().run(configuration: $0, onInputReady: { session in
                let earlier = sessions.withLock { $0.last }
                sessions.withLock { $0.append(session) }
                earlier?.send(.pointerMove(x: 1, y: 1))
                session.send(.pointerMove(x: 2, y: 2))
            })
        })

        #expect(run.report.status == "success")
        #expect(sessions.value.count == 2)
        #expect(run.transcript.inputEvents == [.pointerMove(x: 2, y: 2), .pointerMove(x: 2, y: 2)])
    }

    /// Input sent before the client ends its session reaches the server before the Disconnect
    /// Provider Ultimatum, also what waits in the 50 ms pause after Alt, so no key stays down.
    @Test func cancellingSendsInputStillWaitingBehindAlt() throws {
        let alt = RDPKeyboardScancode(code: 0x38)
        let f4 = RDPKeyboardScancode(code: 0x3E)
        let chord: [RDPSlowPathInputEvent] = [
            .keyboard(scancode: alt, isReleased: false),
            .keyboard(scancode: f4, isReleased: false),
            .keyboard(scancode: f4, isReleased: true),
            .keyboard(scancode: alt, isReleased: true),
        ]
        let cancellation = RDPConnectionCancellation()
        let run = try runMock(client: {
            RDPSessionClient().run(
                configuration: $0,
                onInputReady: { session in
                    session.send(chord)
                    cancellation.cancel()
                },
                cancellation: cancellation
            )
        })

        #expect(run.report.failure == .cancelled)
        #expect(run.transcript.inputEvents == chord)
        #expect(run.transcript.disconnectUltimatumReasons == [3])
    }

    /// How a run ends from the client's side, other than by `RDPConnectionCancellation`.
    enum ClientEnding: CaseIterable {
        case polledCancellation
        case throwingFrameHandler
        case timeout
        case protocolError

        var graphicsBehavior: MockKRDPGraphicsBehavior {
            switch self {
            case .polledCancellation, .throwingFrameHandler: .sendFirstFrame
            case .timeout: .stallAfterFragmentedCapsConfirm
            case .protocolError: .sendInvalidGraphicsPDU
            }
        }

        var failure: RDPConnectionFailure {
            switch self {
            case .polledCancellation: .cancelled
            case .throwingFrameHandler: .graphicsFrameHandler
            case .timeout: .timedOut
            case .protocolError: .protocolViolation
            }
        }
    }

    /// Every ending from the client's side sends the input still waiting behind an Alt. Only one
    /// the application asked for sends the Disconnect Provider Ultimatum, whose one reason a
    /// client may give is rn-user-requested ([MS-RDPBCGR] 3.1.5.1.1).
    @Test(arguments: ClientEnding.allCases)
    func everyEndingFromTheClientSendsWaitingInput(ending: ClientEnding) throws {
        let hasSentInput = Locked(false)
        let run = try runMock(
            // The stall is after a compressed Data First, which a version 3 channel takes.
            .init(graphicsBehavior: ending.graphicsBehavior, dynamicChannelVersion: 3),
            { $0.timeoutSeconds = ending == .timeout ? 1 : 5 },
            client: {
                RDPSessionClient().run(
                    configuration: $0,
                    onGraphicsFrame: { _ in
                        if ending == .throwingFrameHandler {
                            throw CocoaError(.featureUnsupported)
                        }
                    },
                    onInputReady: { session in
                        session.send(waitingAltChords)
                        hasSentInput.withLock { $0 = true }
                    },
                    shouldCancel: { ending == .polledCancellation && hasSentInput.value }
                )
            }
        )

        let isApplicationEnding = ending == .polledCancellation || ending == .throwingFrameHandler
        #expect(run.report.failure == ending.failure)
        #expect(run.transcript.inputEvents == waitingAltChords)
        #expect(run.transcript.disconnectUltimatumReasons == (isApplicationEnding ? [3] : []))
    }

    /// `cancel()` marks the connection cancelled before it runs the handlers that disconnect it, so
    /// the session's thread can end the run in between; it still sends the waiting input and the
    /// ultimatum. The handlers run in no fixed order: with 32 that wait for the run to end, the
    /// connection's own is all but never first.
    @Test func aRunThatNoticesItsCancellationFirstEndsLikeACancelledOne() throws {
        let cancellation = RDPConnectionCancellation()
        let hasRunEnded = DispatchSemaphore(value: 0)
        let blockers = (0 ..< 32).map { _ in
            cancellation.register {
                _ = hasRunEnded.wait(timeout: .now() + 10)
                hasRunEnded.signal()
            }
        }
        let run = try runMock(client: {
            let report = RDPSessionClient().run(
                configuration: $0,
                onInputReady: { session in
                    session.send(waitingAltChords)
                    Thread.detachNewThread { cancellation.cancel() }
                    while !cancellation.isCancelled {
                        usleep(100)
                    }
                },
                cancellation: cancellation
            )
            hasRunEnded.signal()
            return report
        })
        blockers.forEach { $0.cancel() }

        #expect(run.report.failure == .cancelled)
        #expect(run.transcript.inputEvents == waitingAltChords)
        #expect(run.transcript.disconnectUltimatumReasons == [3])
    }

    /// A Deactivate All while a chord waits behind its Alt drops the Alt's release, which the
    /// reactivated session sends before the app gets it.
    @Test func reactivationReleasesTheAltAChordLeftDown() throws {
        let hasSentChords = Locked(false)
        let marker = RDPSlowPathInputEvent.pointerMove(x: 2, y: 2)
        let run = try runMock(.init(finalizationBehavior: .deactivateThenReactivateAfterFontMap), client: {
            RDPSessionClient().run(configuration: $0, onInputReady: { session in
                let isFirst = hasSentChords.withLock { hasSent in
                    defer { hasSent = true }
                    return !hasSent
                }
                session.send(isFirst ? waitingAltChords : [marker])
            })
        })

        #expect(run.report.status == "success")
        // How far the chords got depends on when the Deactivate All came; Alt is down after each PDU.
        let chordEvents = run.transcript.inputEvents.dropLast(2)
        #expect(chordEvents.count < waitingAltChords.count)
        #expect(Array(chordEvents) == Array(waitingAltChords.prefix(chordEvents.count)))
        #expect(chordEvents.last == waitingAltChords.first)
        #expect(run.transcript.inputEvents.suffix(2) == [waitingAltChords[3], marker])
    }

    /// The session a reactivation handed out is the one whose waiting input goes out when the
    /// client disconnects.
    @Test func cancellingAfterAReactivationSendsTheNewSessionsWaitingInput() throws {
        let sessionCount = Locked(0)
        let cancellation = RDPConnectionCancellation()
        let run = try runMock(.init(finalizationBehavior: .deactivateThenReactivateAfterFontMap), client: {
            RDPSessionClient().run(
                configuration: $0,
                onInputReady: { session in
                    guard sessionCount.withLock({ $0 += 1; return $0 }) == 2 else {
                        return
                    }
                    session.send(waitingAltChords)
                    cancellation.cancel()
                },
                cancellation: cancellation
            )
        })

        #expect(run.report.failure == .cancelled)
        #expect(run.transcript.inputEvents == waitingAltChords)
        #expect(run.transcript.disconnectUltimatumReasons == [3])
    }

    // MARK: Session end before graphics

    /// A Deactivate All that no Demand Active follows; the client gives up at
    /// its receive timeout.
    @Test func clientReportsServerDeactivateBeforeGraphicsAsDisconnect() throws {
        let report = try runMock(.init(finalizationBehavior: .deactivateAfterFontMap)) {
            $0.timeoutSeconds = 1
        }.report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpDynamicChannelRequestTypes == [])
        #expect(report.error == "server deactivated the session before opening RDPGFX dynamic channel")
        #expect(report.failure == .timedOut)
    }

    @Test func clientRejectsSetErrorInfoLogoffBeforeGraphics() throws {
        let report = try runMock(.init(finalizationBehavior: .setErrorInfoLogoffThenDeactivateAfterFontMap)).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.nextStage == nil)
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpDynamicChannelRequestTypes == [])
        #expect(report.rdpRemoteTerminationErrorInfo == 0x0000_000C)
        #expect(report.rdpRemoteTerminationErrorInfoName == "ERRINFO_LOGOFF_BY_USER")
        #expect(report.rdpRemoteTerminationDisconnectReason == 3)
        #expect(report.rdpRemoteTerminationDisconnectReasonName == "rn-user-requested")
        #expect(report.error == "server ended the session with ERRINFO_LOGOFF_BY_USER before opening RDPGFX dynamic channel")
        #expect(report.failure == .serverTermination(termination: RDPRemoteTermination(errorInfo: 0xC, disconnectReason: 3)))
    }

    /// Set Error Info and Deactivate All, then silence: the client waits its
    /// one-second termination grace period for the disconnect.
    @Test func clientRejectsNonCleanSetErrorInfoBeforeGraphics() throws {
        let report = try runMock(.init(finalizationBehavior: .setErrorInfoDeniedThenDeactivateAfterFontMap)).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpDynamicChannelRequestTypes == [])
        #expect(report.error
            == "server ended the session with ERRINFO_SERVER_DENIED_CONNECTION before opening RDPGFX dynamic channel")
        #expect(report.failure == .serverTermination(termination: RDPRemoteTermination(errorInfo: 7)))
        #expect(report.remoteTermination?.category == .accessDenied)
    }

    @Test func clientRejectsDeactivateThenUserRequestedDisconnectBeforeGraphics() throws {
        let report = try runMock(.init(finalizationBehavior: .deactivateThenUserRequestedDisconnectAfterFontMap)).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.nextStage == nil)
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpDynamicChannelRequestTypes == [])
        #expect(report.rdpRemoteTerminationErrorInfo == nil)
        #expect(report.rdpRemoteTerminationErrorInfoName == nil)
        #expect(report.rdpRemoteTerminationDisconnectReason == 3)
        #expect(report.rdpRemoteTerminationDisconnectReasonName == "rn-user-requested")
        #expect(report.error == "server ended the session with rn-user-requested before opening RDPGFX dynamic channel")
    }

    @Test func clientRejectsUserRequestedDisconnectBeforeGraphics() throws {
        let report = try runMock(.init(finalizationBehavior: .userRequestedDisconnectAfterFontMap)).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.nextStage == nil)
        #expect(report.rdpFinalizationResponseTypes?.contains("font-map") == true)
        #expect(report.rdpDynamicChannelRequestTypes == [])
        #expect(report.rdpRemoteTerminationDisconnectReason == 3)
        #expect(report.rdpRemoteTerminationDisconnectReasonName == "rn-user-requested")
        #expect(report.error == "server ended the session with rn-user-requested before opening RDPGFX dynamic channel")
    }

    // MARK: Dynamic channels

    @Test func clientRejectsUnsupportedDynamicChannelsBeforeGraphics() throws {
        let run = try runMock(.init(auxiliaryDynamicChannelBehavior: .unsupportedChannels))

        let dynamicRequestTypes = run.report.rdpDynamicChannelRequestTypes ?? []
        let statuses = run.transcript.dynamicCreateStatuses
        #expect(run.report.status == "success")
        for (channelID, channelName) in MockKRDPAuxiliaryDynamicChannelBehavior.unsupportedChannels.createRequests {
            #expect(dynamicRequestTypes.contains("dynvc-create-request:\(channelName)"))
            #expect((statuses[channelID] ?? 0) < 0)
        }
        #expect(statuses[7] == 0)
        #expect(run.report.rdpGraphicsChannelName == RDPGFXChannel.name)
        #expect(run.report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(run.report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(run.report.error == nil)
    }

    @Test func clientCapsDynamicVirtualChannelResponseAtWindowsVersionThree() throws {
        let report = try runMock(.init(dynamicChannelVersion: 3)).report

        #expect(report.status == "success")
        #expect(report.rdpDynamicChannelCapabilitiesVersion == 3)
        #expect(report.rdpDynamicChannelCapabilitiesResponseHex?.contains("50 00 03 00") == true)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientAcceptsFragmentedStaticDynamicChannelCreateRequest() throws {
        let report = try runMock(.init(auxiliaryDynamicChannelBehavior: .fragmentedGraphicsCreate)).report

        #expect(report.status == "success")
        #expect(report.rdpGraphicsChannelName == RDPGFXChannel.name)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientDecodesCompressedDynamicVirtualChannelGraphicsData() throws {
        let report = try runMock(.init(
            graphicsBehavior: .sendCompressedCAVideoRemoteFXFrame,
            dynamicChannelVersion: 3
        )).report

        #expect(report.status == "success")
        #expect(report.rdpDynamicChannelCapabilitiesVersion == 3)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "surface-bgra")
        #expect(report.rdpGraphicsUpdateMessages?.contains(where: { $0.codecName == "cavideo" }) == true)
        #expect(report.error == nil)
    }

    @Test func clientRejectsUnsupportedCompressedDynamicVirtualChannelData() throws {
        let report = try runMock(.init(
            graphicsBehavior: .sendUnsupportedCompressedDynamicData,
            dynamicChannelVersion: 3
        )).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.error == "invalid RDP Dynamic Virtual Channel PDU")
    }

    /// Decompressed DVC data can exceed one 1,600-byte PDU; it once went through
    /// an encoding initializer that trapped. Here it reaches the graphics decoder,
    /// which rejects the 0x41 bytes as RDPGFX data.
    @Test func clientHandlesCompressedDynamicDataLargerThanOnePDU() throws {
        let report = try runMock(.init(
            graphicsBehavior: .sendCompressedDataLargerThanOnePDU,
            dynamicChannelVersion: 3
        )).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.error == "invalid RDP Graphics Pipeline PDU")
    }

    @Test func clientIgnoresDynamicVirtualChannelSoftSyncRequest() throws {
        let report = try runMock(.init(graphicsBehavior: .sendSoftSyncBeforeFrame)).report

        #expect(report.status == "success")
        #expect(report.rdpDynamicChannelRequestTypes?.contains("dynvc-soft-sync-request") == true)
        #expect(report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientIgnoresUnknownDynamicVirtualChannelClose() throws {
        let report = try runMock(.init(graphicsBehavior: .sendUnknownCloseBeforeFrame)).report

        #expect(report.status == "success")
        #expect(report.rdpDynamicChannelRequestTypes?.contains("dynvc-close") == true)
        #expect(report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    // MARK: RDPGFX capabilities

    @Test func clientAdvertisesGraphicsProfilesToMockServer() throws {
        let cases: [(profile: RDPGraphicsCapabilityProfile, selectedVersion: UInt32, selectedFlags: UInt32)] = [
            (.automatic, RDPGFXCapabilityVersion.version107, RDPGFXCapabilityFlags.defaultVersion107),
            (.avcThinClient, RDPGFXCapabilityVersion.version107, RDPGFXCapabilityFlags.defaultVersion107),
            (.avc420, RDPGFXCapabilityVersion.version81, RDPGFXCapabilityFlags.defaultVersion81),
            (.legacy, RDPGFXCapabilityVersion.version8, RDPGFXCapabilityFlags.defaultVersion8),
        ]

        for testCase in cases {
            let report = try runMock(.init(graphicsCapabilitySelection: .firstAdvertised)) {
                $0.graphicsCapabilityProfile = testCase.profile
            }.report

            let advertisedCaps = RDPGFXCapsAdvertisePDU(
                capabilitySets: testCase.profile.capabilitySets
            ).encoded().rdpHexString

            #expect(report.status == "success")
            #expect(report.rdpGraphicsCapabilityProfile == testCase.profile)
            #expect(report.rdpGraphicsCapsAdvertiseHex?.contains(advertisedCaps) == true)
            #expect(report.rdpGraphicsSelectedCapabilityVersion == testCase.selectedVersion)
            #expect(report.rdpGraphicsSelectedCapabilityFlags == testCase.selectedFlags)
            #expect(report.error == nil)
        }
    }

    @Test func clientAcceptsAdvertisedIntermediateGraphicsCapabilityConfirm() throws {
        let report = try runMock(.init(graphicsCapabilitySelection: .version10)).report

        #expect(report.status == "success")
        #expect(report.rdpGraphicsSelectedCapabilityVersion == RDPGFXCapabilityVersion.version10)
        #expect(report.rdpGraphicsSelectedCapabilityFlags == RDPGFXCapabilityFlags.smallCache)
        #expect(report.rdpGraphicsFirstFrame != nil)
        #expect(report.error == nil)
    }

    @Test func clientAcceptsGraphicsCapabilityConfirmWithDifferentValidFlags() throws {
        let report = try runMock(.init(graphicsCapabilitySelection: .firstAdvertisedDifferentFlags)).report

        #expect(report.status == "success")
        #expect(report.rdpGraphicsSelectedCapabilityVersion == RDPGFXCapabilityVersion.version107)
        #expect(report.rdpGraphicsSelectedCapabilityFlags == RDPGFXCapabilityFlags.smallCache)
        #expect(report.rdpGraphicsFirstFrame != nil)
        #expect(report.error == nil)
    }

    @Test func clientRejectsKnownUnadvertisedGraphicsCapabilityConfirm() throws {
        let report = try runMock(.init(graphicsCapabilitySelection: .version10)) {
            $0.graphicsCapabilityProfile = .legacy
        }.report

        #expect(report.status == "failure")
        #expect(report.rdpGraphicsSelectedCapabilityVersion == RDPGFXCapabilityVersion.version10)
        #expect(report.rdpGraphicsSelectedCapabilityFlags == RDPGFXCapabilityFlags.smallCache)
        #expect(report.rdpGraphicsFirstFrame == nil)
        #expect(report.error == "server confirmed an RDPGFX capability version that the client did not advertise")
    }

    @Test func clientAcceptsCompressedDataFirstGraphicsCapsConfirm() throws {
        let report = try runMock(.init(
            graphicsBehavior: .sendCompressedCapsConfirmFirstFrame,
            dynamicChannelVersion: 3
        )).report

        #expect(report.status == "success")
        #expect(report.rdpDynamicChannelCapabilitiesResponseHex?.contains("50 00 03 00") == true)
        #expect(report.rdpDynamicChannelRequestTypes?.contains("dynvc-data-first-compressed") == true)
        #expect(report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    @Test func clientRejectsCompressedGraphicsCapsConfirmWithoutVersion3() throws {
        let report = try runMock(.init(
            graphicsBehavior: .sendCompressedCapsConfirmFirstFrame,
            dynamicChannelVersion: 2
        )).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpDynamicChannelCapabilitiesVersion == 2)
        #expect(report.rdpDynamicChannelCapabilitiesResponseHex?.contains("50 00 02 00") == true)
        #expect(report.rdpGraphicsResponseType == nil)
        #expect(report.error == "invalid RDP Dynamic Virtual Channel PDU")
    }

    @Test func clientAcceptsFragmentedMixedCompressedGraphicsCapsConfirm() throws {
        let report = try runMock(.init(
            graphicsBehavior: .sendFragmentedCompressedCapsConfirmFirstFrame,
            dynamicChannelVersion: 3
        )).report

        #expect(report.status == "success")
        #expect(report.rdpDynamicChannelRequestTypes?.contains("dynvc-data-first-compressed") == true)
        #expect(report.rdpDynamicChannelRequestTypes?.contains("dynvc-data") == true)
        #expect(report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    /// The mock sends the first fragment and stops; the client gives up at its
    /// receive timeout. A live session that times out there has shown no frame; a capture run
    /// simply timed out.
    @Test(arguments: [1, nil] as [Int?])
    func clientReportsIncompleteFragmentedGraphicsCapsConfirm(frameCaptureLimit: Int?) throws {
        let report = try runMock(.init(
            graphicsBehavior: .stallAfterFragmentedCapsConfirm,
            dynamicChannelVersion: 3
        )) {
            $0.timeoutSeconds = 1
            $0.graphicsFrameCaptureLimit = frameCaptureLimit
        }.report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpDynamicChannelRequestTypes?.contains("dynvc-data-first-compressed") == true)
        #expect(report.rdpGraphicsResponseType == nil)
        #expect(report.error == "server did not complete fragmented RDPGFX capabilities data")
        #expect(report.failure == (frameCaptureLimit == nil
            ? .noFramePresented(framesReceived: 0, lastNotPresentedReason: nil)
            : .timedOut))
    }

    // MARK: Graphics updates

    @Test func clientResolvesPointerCacheUpdatesFromMockKRDPServer() throws {
        let pointerUpdates = Locked<[RDPRemotePointerUpdate]>([])
        let report = try runMock(.init(graphicsBehavior: .sendPointerUpdatesBeforeFirstFrame), client: {
            RDPSessionClient().run(configuration: $0, onRemotePointer: { update in
                pointerUpdates.withLock { $0.append(update) }
            })
        }).report

        let image = RDPRemotePointerImage(
            cacheIndex: 2,
            hotSpot: RDPRemotePoint(x: 0, y: 0),
            width: 1,
            height: 1,
            xorBitsPerPixel: 24,
            xorMaskData: Data([0xaa, 0xbb, 0xcc, 0x00]),
            andMaskData: Data([0xff, 0x00])
        )
        #expect(report.status == "success")
        #expect(pointerUpdates.value == [.image(image), .cachedImage(image)])
        #expect(report.error == nil)
    }

    /// gnome-remote-desktop in extend mode hides the client's pointer before it opens the RDPGFX
    /// channel (PR #5); a pointer the server cached then still resolves afterwards.
    @Test func clientForwardsPointerUpdatesSentBeforeTheGraphicsChannelOpens() throws {
        let pointerUpdates = Locked<[RDPRemotePointerUpdate]>([])
        let report = try runMock(.init(graphicsBehavior: .sendFastPathPointerUpdatesBeforeGraphicsChannel), client: {
            RDPSessionClient().run(configuration: $0, onRemotePointer: { update in
                pointerUpdates.withLock { $0.append(update) }
            })
        }).report

        let image = RDPRemotePointerImage(
            cacheIndex: 2,
            hotSpot: RDPRemotePoint(x: 0, y: 0),
            width: 1,
            height: 1,
            xorBitsPerPixel: 24,
            xorMaskData: Data([0xaa, 0xbb, 0xcc, 0x00]),
            andMaskData: Data([0xff, 0x00])
        )
        #expect(report.status == "success")
        #expect(pointerUpdates.value == [.hidden, .image(image), .cachedImage(image)])
        #expect(report.error == nil)
    }

    @Test func clientReportsFailingGraphicsUpdateFromMockServer() throws {
        let report = try runMock(.init(graphicsBehavior: .sendInvalidGraphicsPDU)).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpGraphicsFailureUpdateResponseHex != nil)
        #expect(report.rdpGraphicsFailureUpdatePayloadHex == "12 00 00")
        #expect(report.rdpGraphicsFailureUpdateMessages == [])
        #expect(report.rdpGraphicsFailureUpdateMessageIndex == nil)
        #expect(report.error == "invalid RDP Graphics Pipeline PDU")
    }

    @Test func clientRejectsMalformedAVCFrameFromMockServer() throws {
        let report = try runMock(.init(graphicsBehavior: .sendMalformedAVCFrame)).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpGraphicsFailureUpdateMessages?.map(\.typeName) == [
            "rdpgfx-create-surface",
            "rdpgfx-start-frame",
            "rdpgfx-wire-to-surface-1",
            "rdpgfx-end-frame",
        ])
        #expect(report.rdpGraphicsFailureUpdateMessageIndex == 2)
        #expect(report.error == "truncated input: needed 4 bytes, had 1")
    }

    @Test func clientVerifiesFragmentedBitmapGraphicsWithMockServer() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendFragmentedBitmapCompositionFrame), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        let frame = try #require(report.rdpGraphicsFirstFrame)
        let bitmapData = try #require(frame.decodedBitmapData)
        let messageNames = report.rdpGraphicsUpdateMessages?.map(\.typeName) ?? []

        #expect(report.status == "success")
        #expect(report.rdpGraphicsUpdateResponseCount ?? 0 >= 1)
        #expect(report.rdpGraphicsFrameAcknowledgeHexes?.isEmpty == false)
        #expect(messageNames.contains("rdpgfx-create-surface"))
        #expect(messageNames.contains("rdpgfx-map-surface-to-output"))
        #expect(messageNames.contains("rdpgfx-solid-fill"))
        #expect(messageNames.contains("rdpgfx-surface-to-cache"))
        #expect(messageNames.contains("rdpgfx-cache-to-surface"))
        #expect(messageNames.contains("rdpgfx-wire-to-surface-1"))
        #expect(messageNames.contains("rdpgfx-end-frame"))
        #expect(frame.frameID == 2)
        #expect(frame.codecName == "surface-bgra")
        #expect(frame.contentKind == .bitmap)
        #expect(frame.destinationRect == RDPFrameRect(left: 10, top: 20, right: 14, bottom: 24))
        // The second fill, less the cache copy's block; ClearCodec drew inside the fill.
        #expect(frame.regionRects == [
            RDPFrameRect(left: 10, top: 20, right: 14, bottom: 22),
            RDPFrameRect(left: 10, top: 22, right: 12, bottom: 24),
            RDPFrameRect(left: 12, top: 22, right: 14, bottom: 24),
        ])
        #expect(frame.decodedBitmapBytesPerRow == 16)
        #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 16) == [0x09, 0x08, 0x07, 0xFF])
        #expect(pixel(atX: 2, y: 2, data: bitmapData, bytesPerRow: 16) == [0x01, 0x02, 0x03, 0xFF])
        #expect(pixel(atX: 1, y: 1, data: bitmapData, bytesPerRow: 16) == [0x10, 0x20, 0x30, 0xFF])
        #expect(pixel(atX: 2, y: 1, data: bitmapData, bytesPerRow: 16) == [0x40, 0x50, 0x60, 0xFF])
        #expect(observed.value.frames == report.rdpGraphicsFrames)
        #expect(report.error == nil)
    }

    /// xrdp sends RDPGFX messages in a DVC Data First shorter than the PDU allows and Data
    /// PDUs as short; the client reassembles the message instead of ending the session.
    @Test func clientReassemblesGraphicsFromAShortDataFirst() throws {
        let report = try runMock(.init(graphicsBehavior: .sendBitmapCompositionFrameInShortDataFirst)).report

        #expect(report.status == "success")
        #expect(report.rdpGraphicsFirstFrame?.frameID == 2)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "surface-bgra")
        #expect(report.rdpGraphicsFirstFrame?.destinationRect == RDPFrameRect(left: 10, top: 20, right: 14, bottom: 24))
        #expect(report.error == nil)
    }

    /// xrdp's layout for an RDPGFX message longer than a PDU (xrdp_egfx_send_data): a 1500-byte
    /// Data First, then Data PDUs carrying 1500 bytes each. Each pixel checked came in another PDU.
    @Test func clientReassemblesGraphicsInXRDPBlocks() throws {
        let report = try runMock(.init(graphicsBehavior: .sendUncompressedFrameInXRDPBlocks), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { _ in })
        }).report

        let frame = try #require(report.rdpGraphicsFirstFrame)
        let bitmapData = try #require(frame.decodedBitmapData)

        #expect(report.status == "success")
        #expect(frame.frameID == 14)
        #expect(frame.codecName == "surface-bgra")
        #expect(frame.destinationRect == RDPFrameRect(left: 0, top: 0, right: 32, bottom: 32))
        #expect(frame.decodedBitmapBytesPerRow == 128)
        #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 128) == [0x00, 0x00, 0x5A, 0xFF])
        #expect(pixel(atX: 20, y: 15, data: bitmapData, bytesPerRow: 128) == [0xF4, 0x01, 0x5A, 0xFF])
        #expect(pixel(atX: 31, y: 31, data: bitmapData, bytesPerRow: 128) == [0xFF, 0x03, 0x5A, 0xFF])
        #expect(report.error == nil)
    }

    @Test func clientDecodesClearCodecBandsFrameFromMockServer() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendClearCodecBandsFrame), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        let frame = try #require(report.rdpGraphicsFirstFrame)
        let bitmapData = try #require(frame.decodedBitmapData)
        let messageNames = report.rdpGraphicsUpdateMessages?.map(\.typeName) ?? []
        let wireMessage = try #require(report.rdpGraphicsUpdateMessages?.first {
            $0.typeName == "rdpgfx-wire-to-surface-1"
        })

        #expect(report.status == "success")
        #expect(messageNames.contains("rdpgfx-wire-to-surface-1"))
        #expect(messageNames.contains("rdpgfx-surface-to-cache"))
        #expect(messageNames.contains("rdpgfx-cache-to-surface"))
        #expect(wireMessage.clearCodecResidualByteCount == 0)
        #expect(wireMessage.clearCodecBandsByteCount == 24)
        #expect(wireMessage.clearCodecSubcodecByteCount == 0)
        #expect(frame.frameID == 3)
        #expect(frame.codecName == "surface-bgra")
        #expect(frame.contentKind == .bitmap)
        #expect(frame.destinationRect == RDPFrameRect(left: 0, top: 0, right: 2, bottom: 3))
        #expect(frame.decodedBitmapBytesPerRow == 8)
        #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 8) == [0x00, 0x00, 0x00, 0xFF])
        #expect(pixel(atX: 1, y: 0, data: bitmapData, bytesPerRow: 8) == [0x70, 0x80, 0x90, 0xFF])
        #expect(pixel(atX: 0, y: 1, data: bitmapData, bytesPerRow: 8) == [0x10, 0x20, 0x30, 0xFF])
        #expect(pixel(atX: 1, y: 1, data: bitmapData, bytesPerRow: 8) == [0x00, 0x00, 0x00, 0xFF])
        #expect(pixel(atX: 0, y: 2, data: bitmapData, bytesPerRow: 8) == [0x40, 0x50, 0x60, 0xFF])
        #expect(pixel(atX: 1, y: 2, data: bitmapData, bytesPerRow: 8) == [0x00, 0x00, 0x00, 0xFF])
        #expect(observed.value.frames == report.rdpGraphicsFrames)
        #expect(report.error == nil)
    }

    @Test func clientDecodesCAVideoRemoteFXProfilesFromMockServer() throws {
        let cases: [(profile: RDPGraphicsCapabilityProfile, selectedVersion: UInt32, selectedFlags: UInt32)] = [
            (.avc420, RDPGFXCapabilityVersion.version81, RDPGFXCapabilityFlags.defaultVersion81),
            (.legacy, RDPGFXCapabilityVersion.version8, RDPGFXCapabilityFlags.defaultVersion8),
        ]

        for testCase in cases {
            let observed = Locked(Observed())
            let report = try runMock(
                .init(graphicsBehavior: .sendCAVideoRemoteFXFrame, graphicsCapabilitySelection: .firstAdvertised),
                { $0.graphicsCapabilityProfile = testCase.profile },
                client: {
                    RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                        observed.withLock { $0.frames.append(frame) }
                    })
                }
            ).report

            let frame = try #require(report.rdpGraphicsFirstFrame)
            let bitmapData = try #require(frame.decodedBitmapData)
            let wireMessage = try #require(report.rdpGraphicsUpdateMessages?.first {
                $0.codecName == "cavideo"
            })

            #expect(report.status == "success")
            #expect(report.rdpGraphicsCapabilityProfile == testCase.profile)
            #expect(report.rdpGraphicsSelectedCapabilityVersion == testCase.selectedVersion)
            #expect(report.rdpGraphicsSelectedCapabilityFlags == testCase.selectedFlags)
            #expect(wireMessage.cavideoTileCount == 1)
            #expect(wireMessage.cavideoTileSetEntropyAlgorithms == ["rlgr3"])
            #expect(frame.frameID == 4)
            #expect(frame.codecName == "surface-bgra")
            #expect(frame.contentKind == .bitmap)
            #expect(frame.destinationRect == RDPFrameRect(left: 10, top: 20, right: 74, bottom: 84))
            #expect(frame.regionRects == [RDPFrameRect(left: 10, top: 20, right: 74, bottom: 84)])
            #expect(frame.decodedBitmapBytesPerRow == 256)
            #expect(frame.bitmapByteCount == 64 * 64 * 4)
            #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
            #expect(pixel(atX: 63, y: 63, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
            #expect(RDPGraphicsPathDescription.describe(report: report).contains("cavideo remotefx"))
            #expect(observed.value.frames == report.rdpGraphicsFrames)
            #expect(report.error == nil)
        }
    }

    @Test func clientDecodesCAProgressiveFrameFromMockServer() throws {
        let observed = Locked(Observed())
        let report = try runMock(
            .init(graphicsBehavior: .sendCAProgressiveFrame, graphicsCapabilitySelection: .firstAdvertised),
            client: {
                RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                    observed.withLock { $0.frames.append(frame) }
                })
            }
        ).report

        let frame = try #require(report.rdpGraphicsFirstFrame)
        let bitmapData = try #require(frame.decodedBitmapData)
        let wireMessage = try #require(report.rdpGraphicsUpdateMessages?.first {
            $0.codecName == "caprogressive"
        })

        #expect(report.status == "success")
        #expect(report.error == nil)
        #expect(report.rdpGraphicsCapabilityProfile == .automatic)
        #expect(report.rdpGraphicsSelectedCapabilityVersion == RDPGFXCapabilityVersion.version107)
        #expect(report.rdpGraphicsSelectedCapabilityFlags == RDPGFXCapabilityFlags.defaultVersion107)
        #expect(wireMessage.typeName == "rdpgfx-wire-to-surface-2")
        #expect(wireMessage.progressiveBlockTypeNames == ["sync", "context", "frame-begin", "region", "frame-end"])
        #expect(wireMessage.progressiveContextTileSizes == [64])
        #expect(wireMessage.progressiveContextFlags == [1])
        #expect(wireMessage.progressiveFrameIndexes == [1])
        #expect(wireMessage.progressiveFrameRegionCounts == [1])
        #expect(wireMessage.progressiveRegionRects == [
            RDPFrameRect(left: 0, top: 0, right: 64, bottom: 64),
        ])
        #expect(wireMessage.progressiveRegionTileCount == 1)
        #expect(wireMessage.progressiveTileSimpleCount == 1)
        #expect(wireMessage.progressiveTileFirstCount == 0)
        #expect(wireMessage.progressiveTileUpgradeCount == 0)
        #expect(frame.frameID == 10)
        #expect(frame.codecName == "surface-bgra")
        #expect(frame.contentKind == .bitmap)
        #expect(frame.destinationRect == RDPFrameRect(left: 0, top: 0, right: 64, bottom: 64))
        #expect(frame.regionRects == [RDPFrameRect(left: 0, top: 0, right: 64, bottom: 64)])
        #expect(frame.decodedBitmapBytesPerRow == 256)
        #expect(frame.bitmapByteCount == 64 * 64 * 4)
        #expect(pixel(atX: 0, y: 0, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
        #expect(pixel(atX: 63, y: 63, data: bitmapData, bytesPerRow: 256) == [0x80, 0x80, 0x80, 0xFF])
        #expect(RDPGraphicsPathDescription.describe(report: report) == """
        RDPGFX v10.7 AVC thin-client flags=0x00000042 -> rdpgfx-wire-to-surface-2 caprogressive tiles=1 -> surface-bgra
        """.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(observed.value.frames == report.rdpGraphicsFrames)
    }

    /// ClearCodec drawn over AVC on the same surface in one frame (Windows mixed mode) follows
    /// the video as a snapshot whose regions are only what ClearCodec drew.
    @Test func clientDeliversTextDrawnOverVideoAsItsRegionOnly() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendVideoBeforeBitmapCompositionFrame), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        #expect(observed.value.frames.map(\.codecName) == ["avc420", "surface-bgra"])
        #expect(observed.value.frames.map(\.contentKind) == [.video, .bitmap])
        #expect(observed.value.frames.last?.regionRects == [RDPFrameRect(left: 1, top: 1, right: 3, bottom: 2)])
        #expect(report.error == nil)
    }

    @Test func clientEmitsEveryVideoUpdateWithinOneRDPGFXFrame() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendMultipleVideoUpdatesInFrame), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        #expect(report.rdpGraphicsFirstFrame?.surfaceID == 1)
        #expect(report.rdpGraphicsFrames?.map(\.frameID) == [11])
        #expect(report.rdpGraphicsFrames?.map(\.surfaceID) == [2])
        #expect(observed.value.frames.map(\.frameID) == [11, 11])
        #expect(observed.value.frames.map(\.surfaceID) == [1, 2])
    }

    /// Two complete frames in one DVC message are each delivered and acknowledged
    /// ([MS-RDPEGFX] 3.2.5.12).
    @Test func clientDeliversAndAcknowledgesTwoFramesFromOnePayload() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendTwoFramesInOnePayload), { $0.graphicsFrameCaptureLimit = 2 }, client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        #expect(observed.value.frames.map(\.frameID) == [1, 2])
        let acknowledgedFrameIDs = try (report.rdpGraphicsFrameAcknowledgeHexes ?? []).map { hex in
            let packet = try #require(Data(rdpHexString: hex))
            // RDPGFX_FRAME_ACKNOWLEDGE_PDU ends with frameId, totalFramesDecoded.
            return packet.littleEndianUInt32(at: packet.count - 8)
        }
        #expect(acknowledgedFrameIDs == [1, 2])
    }

    @Test func clientEmitsEveryDirtyBitmapSurfaceWithinOneRDPGFXFrame() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendMultipleBitmapSurfacesInFrame), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        #expect(report.rdpGraphicsFirstFrame?.surfaceID == 1)
        #expect(report.rdpGraphicsFrames?.map(\.surfaceID) == [2])
        #expect(observed.value.frames.map(\.frameID) == [12, 12])
        #expect(observed.value.frames.map(\.surfaceID) == [1, 2])
        #expect(observed.value.frames.map(\.contentKind) == [.bitmap, .bitmap])
    }

    /// Regions covering the update five times over reach the decoder as their bounding box.
    @Test func clientCollapsesVideoRegionsCoveringTheSurfaceManyTimesOver() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendVideoRegionsCoveringTheSurfaceFiveTimes), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        #expect(observed.value.frames.map(\.regionRects) == [[RDPFrameRect(left: 0, top: 0, right: 64, bottom: 32)]])
    }

    /// gnome-remote-desktop copies each damage rectangle of its staging surface to the mapped
    /// one. The mapped surface's decoder gets each frame's video with those rectangles as its
    /// regions, and nothing paints the copied areas black.
    @Test func clientRetargetsStagedVideoToItsCopiedDamageRectangles() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .copyVideoFromStagingSurfacePerDamageRect), {
            $0.graphicsFrameCaptureLimit = 2
        }, client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        let frames = observed.value.frames
        #expect(frames.map(\.frameID) == [1, 2])
        #expect(frames.map(\.surfaceID) == [1, 1])
        #expect(frames.map(\.contentKind) == [.video, .video])
        #expect(frames.map(\.regionRects) == [
            [RDPFrameRect(left: 0, top: 0, right: 64, bottom: 32)],
            [RDPFrameRect(left: 0, top: 0, right: 16, bottom: 8), RDPFrameRect(left: 32, top: 16, right: 64, bottom: 32)],
        ])
    }

    /// Copies of decoded video, through the cache too, go to the decoder in wire order, ahead
    /// of the bitmap of what the session drew; evictions go with the next snapshot.
    @Test func clientHandsCopiesOfDecodedVideoToTheDecoderInOrder() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .copyDecodedVideoThroughSurfacesAndCache), {
            $0.graphicsFrameCaptureLimit = 3
        }, client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        let frames = observed.value.frames
        #expect(frames.map(\.frameID) == [1, 2, 2, 2, 2, 2, 3])
        #expect(frames.map(\.contentKind) == [.video, .surfaceCopy, .surfaceCopy, .surfaceCopy, .surfaceCopy, .bitmap, .video])
        #expect(frames.compactMap(\.surfaceCopy).map { [$0.source, $0.destination] } == [
            [.surface(1), .surface(1)],
            [.surface(1), .cacheSlot(3)],
            [.cacheSlot(3), .surface(1)],
            [.surface(1), .cacheSlot(4)],
        ])
        #expect(frames.map(\.evictedCacheSlots) == [[], [], [], [], [3], [4], []])
        // The text, and where the decoder's copies of it lack it.
        #expect(frames.first { $0.contentKind == .bitmap }?.regionRects == [
            RDPFrameRect(left: 0, top: 0, right: 8, bottom: 8),
            RDPFrameRect(left: 0, top: 16, right: 8, bottom: 24),
            RDPFrameRect(left: 48, top: 0, right: 56, bottom: 8),
        ])
    }

    /// Once the decoder holds an unmapped surface, because a copy it made wrote there, it
    /// gets the surface's video too, for the copies out of it.
    @Test func clientHandsVideoOfHiddenSurfacesTheDecoderHoldsToIt() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .copyVideoThroughHiddenSurface), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        let frames = observed.value.frames
        #expect(frames.map(\.contentKind) == [.video, .surfaceCopy, .video, .surfaceCopy])
        #expect(frames.map(\.surfaceID) == [1, 2, 2, 1])
        // Not mapped: the decoder keeps it and presents nothing.
        let hiddenVideo = frames.first { $0.contentKind == .video && $0.surfaceID == 2 }
        #expect(hiddenVideo?.graphicsOutputRect != nil)
        #expect(hiddenVideo?.surfaceRect == nil)
    }

    /// Copies out of a surface deleted later in the frame still copy it: the decoder forgets the
    /// surface only after them, from the next snapshot on.
    @Test func clientCopiesOutOfSurfacesBeforeDeletingThem() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .deleteSurfacesAfterCopyingOutOfThem), {
            $0.graphicsFrameCaptureLimit = 3
        }, client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        let frames = observed.value.frames
        #expect(frames.map(\.frameID) == [1, 1, 2, 3])
        #expect(frames.map(\.contentKind) == [.video, .surfaceCopy, .video, .video])
        #expect(frames.map(\.surfaceID) == [2, 1, 1, 1])
        #expect(frames.map(\.deletedSurfaceIDs) == [[], [], [2], [3]])
    }

    /// A deletion maps only the deleted surface's queued updates early; the others are mapped
    /// as the frame ends, after a mapping that came later in it.
    @Test func clientMapsUpdatesOfOtherSurfacesAtTheFrameEndAfterADeletion() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .mapSurfaceAfterDeletingAnotherInTheFrame), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        let frames = observed.value.frames
        #expect(frames.map(\.contentKind) == [.video, .video, .surfaceCopy])
        #expect(frames.map(\.surfaceID) == [3, 2, 1])
        #expect(frames.map { $0.surfaceRect != nil } == [true, true, true])
    }

    /// A hidden surface's video goes to the decoder from a keyframe on: before one it has
    /// nothing to decode against.
    @Test func clientHandsHiddenSurfaceVideoToTheDecoderFromAKeyframeOn() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendHiddenSurfaceVideoBeforeAKeyframe), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        let frames = observed.value.frames
        #expect(frames.map(\.contentKind) == [.video, .surfaceCopy, .video, .video])
        #expect(frames.map(\.surfaceID) == [1, 2, 2, 2])
        #expect(frames.filter { $0.surfaceID == 2 && $0.contentKind == .video }.map(\.videoNalUnitTypes) == [[7, 8, 5], [1]])
    }

    /// Video the decoder drops changes nothing: a fill it covered on a hidden surface is
    /// still the session's, so a copy of it is the session's to paint, not a decoder copy
    /// of pixels the decoder never had.
    @Test func clientCopiesWhatHiddenSurfaceVideoBeforeAKeyframeLeft() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .copyOutOfHiddenSurfaceAfterVideoBeforeAKeyframe), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        let frames = observed.value.frames
        #expect(frames.map(\.contentKind) == [.video, .surfaceCopy, .bitmap])
        #expect(frames.map(\.surfaceID) == [1, 2, 1])
        let bitmap = try #require(frames.last)
        #expect(bitmap.regionRects == [RDPFrameRect(left: 32, top: 16, right: 48, bottom: 24)])
        #expect(pixel(atX: 40, y: 20, data: try #require(bitmap.decodedBitmapData), bytesPerRow: 64 * 4) == [0x01, 0x02, 0x03, 0xFF])
    }

    /// Alpha over video goes to the decoder, which has the video's colour, instead of
    /// painting the session's never decoded pixels.
    @Test func clientHandsAlphaOverVideoToTheDecoder() throws {
        let observed = Locked(Observed())
        let report = try runMock(.init(graphicsBehavior: .sendAlphaOverVideo), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { frame in
                observed.withLock { $0.frames.append(frame) }
            })
        }).report

        #expect(report.status == "success")
        #expect(observed.value.frames.map(\.contentKind) == [.video, .alpha])
        #expect(observed.value.frames.map(\.frameID) == [1, 1])
    }

    // MARK: Live sessions

    /// An empty frame is acknowledged but delivers no image; with no frame to
    /// show, the live session gives up at its receive timeout.
    @Test func liveSessionTimesOutWhenAcknowledgedGraphicsFrameHasNoImageData() throws {
        let report = try runMock(.init(graphicsBehavior: .sendEmptyFrameThenStall)) {
            $0.timeoutSeconds = 1
            $0.graphicsFrameCaptureLimit = nil
        }.report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(report.rdpGraphicsUpdateMessages?.map(\.typeName) == [
            "rdpgfx-create-surface",
            "rdpgfx-start-frame",
            "rdpgfx-wire-to-surface-1",
            "rdpgfx-end-frame",
        ])
        #expect(report.rdpGraphicsFrames == [])
        #expect(report.rdpGraphicsFrameAcknowledgeHexes?.isEmpty == false)
        #expect(report.error == "receive failed: RDP Graphics Update timed out after 1 seconds")
        #expect(report.failure == .noFramePresented(framesReceived: 0, lastNotPresentedReason: nil))
        #expect(report.presentedFrameCount == nil)
    }

    /// A fast-path frame marker End needs its acknowledgement even when the frame changed
    /// no pixels, or the server stalls at its unacknowledged-frame limit ([MS-RDPRFX] 2.2.3.3).
    @Test func clientAcknowledgesFastPathFramesThatChangedNoPixels() throws {
        let run = try runMock(.init(graphicsBehavior: .sendFastPathEmptyFramesBeforeFirstFrame))

        #expect(run.report.status == "success")
        #expect(run.transcript.frameAcknowledgeIDs == [5, 6])
        // Those two, and the RDPGFX frame's.
        #expect(run.report.rdpGraphicsFrameAcknowledgeCount == 3)
        #expect(run.report.error == nil)
    }

    /// A deleted surface's queued video is dropped, and the next snapshot names the
    /// surface so decoders do not carry its state into the one recreated with its ID.
    @Test func deletedSurfacesAreNamedOnTheNextSnapshot() throws {
        let report = try runMock(.init(graphicsBehavior: .deleteAndRecreateSurfaceInSecondFrame)) {
            $0.graphicsFrameCaptureLimit = 2
        }.report

        #expect(report.status == "success")
        #expect(report.rdpGraphicsFrames?.map(\.deletedSurfaceIDs) == [[], [1]])
        #expect(report.rdpGraphicsFrames?.last?.frameID == 2)
    }

    @Test func clientDoesNotAcknowledgeFrameWhenGraphicsHandlerFails() throws {
        let report = try runMock(.init(graphicsBehavior: .closeAfterFirstFrame), client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { _ in
                throw MockGraphicsFrameHandlerError.failed
            })
        }).report

        #expect(report.status == "failure")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpGraphicsFrames?.isEmpty == false)
        #expect(report.rdpGraphicsFrameAcknowledgeHexes == [])
        #expect(report.rdpGraphicsFrameAcknowledgeCount == 0)
        #expect(report.error?.contains("mock graphics frame handler failed") == true)
        #expect(report.failure == .graphicsFrameHandler)
    }

    @Test func liveSessionTreatsRemoteCloseAfterFrameAsCleanDisconnect() throws {
        let run = try runMock(.init(graphicsBehavior: .closeAfterFirstFrame)) {
            $0.graphicsFrameCaptureLimit = nil
        }
        let report = run.report

        #expect(report.status == "success")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.rdpGraphicsFrameAcknowledgeHexes?.isEmpty == false)
        #expect(report.error == nil)
        // The server ended the session, so the client sends no ultimatum of its own.
        #expect(run.transcript.disconnectUltimatumReasons.isEmpty)
    }

    /// A session the client ends, at its frame target or by cancelling, says so with
    /// the Disconnect Provider Ultimatum before closing ([MS-RDPBCGR] 1.3.1.4.1).
    @Test func clientEndsItsSessionWithTheDisconnectUltimatum() throws {
        let captured = try runMock()
        #expect(captured.report.status == "success")
        #expect(captured.transcript.disconnectUltimatumReasons == [3])

        let cancellation = RDPConnectionCancellation()
        let cancelled = try runMock(.init(), { $0.graphicsFrameCaptureLimit = nil }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onGraphicsFrame: { _ in cancellation.cancel() },
                cancellation: cancellation
            )
        })
        #expect(cancelled.report.error == "cancelled")
        #expect(cancelled.transcript.disconnectUltimatumReasons == [3])
    }

    /// The answer comes while the connection closes. It ended the run as a success, as if the
    /// server had ended the session.
    @Test func cancelledSessionIsCancelledWhateverTheServerAnswers() throws {
        let cancellation = RDPConnectionCancellation()
        let run = try runMock(.init(answersDisconnectUltimatum: true), { $0.graphicsFrameCaptureLimit = nil }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onGraphicsFrame: { _ in
                    Thread.detachNewThread {
                        // Once the session loop waits again.
                        Thread.sleep(forTimeInterval: 0.2)
                        cancellation.cancel()
                    }
                },
                cancellation: cancellation
            )
        })
        #expect(run.report.failure == .cancelled)
        #expect(run.transcript.disconnectUltimatumReasons == [3])
    }

    /// A cancelled session stops a CAPROGRESSIVE upgrade pass between tiles. Its tiles decode
    /// one after another, so a debug build took seconds over Windows 11's upgrade of a
    /// 5560x720 desktop before the cancelled session ended (observed live, 2026-10-29).
    @Test func cancellingStopsAProgressiveUpgradeBetweenTiles() throws {
        let cancellation = RDPConnectionCancellation()
        let cancelledAt = Locked<Date?>(nil)
        let returnedAt = Locked<Date?>(nil)
        let frameIDs = Locked<[UInt32?]>([])
        let run = try runMock(.init(graphicsBehavior: .sendProgressiveRefinementAfterFirstFrame), {
            $0.graphicsFrameCaptureLimit = nil
        }, client: {
            let report = RDPSessionClient().run(
                configuration: $0,
                onGraphicsFrame: { frame in
                    frameIDs.withLock { $0.append(frame.frameID) }
                    // The first pass ended; the upgrade, in the next message, decodes next.
                    guard frame.frameID == 5 else {
                        return
                    }
                    Thread.detachNewThread {
                        Thread.sleep(forTimeInterval: 0.2)
                        cancelledAt.withLock { $0 = Date() }
                        cancellation.cancel()
                    }
                },
                cancellation: cancellation
            )
            returnedAt.withLock { $0 = Date() }
            return report
        })

        #expect(run.report.failure == .cancelled)
        // The upgrade's frame never ends, and the pass it stopped is no decode error.
        #expect(frameIDs.value == [1, 5])
        #expect(!run.report.warnings.contains { $0.code == "graphics-decode-error" })
        let cancelled = try #require(cancelledAt.value)
        let returned = try #require(returnedAt.value)
        #expect(returned.timeIntervalSince(cancelled) < 1)
    }

    /// The server ends the session while the client still handles its frame: the frame
    /// acknowledgement then meets a closed connection, which must not hide the clean end
    /// the server sent before closing.
    @Test func liveSessionEndsCleanlyWhenTheServerEndsItDuringAFrame() throws {
        let report = try runMock(.init(graphicsBehavior: .endSessionLikeGnomeAfterFirstFrame), {
            $0.graphicsFrameCaptureLimit = nil
        }, client: {
            RDPSessionClient().run(configuration: $0, onGraphicsFrame: { _ in Thread.sleep(forTimeInterval: 0.3) })
        }).report

        #expect(report.status == "success")
        #expect(report.error == nil)
        #expect(report.rdpRemoteTerminationErrorInfoName == "ERRINFO_RPC_INITIATED_DISCONNECT")
        #expect(report.rdpRemoteTerminationDisconnectReason == 3)
        #expect(report.remoteTermination?.category == .admin)
    }

    /// A close after a Set Error Info is the server ending the session for that
    /// reason ([MS-RDPBCGR] 2.2.5.1.1); another connection taking the session
    /// over ends a running session normally.
    @Test func liveSessionEndsWhenAnotherConnectionTakesItOver() throws {
        let report = try runMock(.init(graphicsBehavior: .setErrorInfoThenCloseAfterFirstFrame)) {
            $0.graphicsFrameCaptureLimit = nil
        }.report

        #expect(report.status == "success")
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.rdpRemoteTerminationErrorInfo == 0x0000_0005)
        #expect(report.rdpRemoteTerminationErrorInfoName == "ERRINFO_DISCONNECTED_BY_OTHERCONNECTION")
        #expect(report.nextStage == "rdp-session-ended")
        #expect(report.error == nil)
        #expect(report.failure == nil)
        #expect(report.remoteTermination?.category == .replaced)
    }

    /// Logoff is a clean end of the session, live or while capturing frames.
    @Test(arguments: [1, nil] as [Int?])
    func clientTreatsSetErrorInfoLogoffBeforeFrameAsCleanDisconnect(captureLimit: Int?) throws {
        let report = try runMock(.init(graphicsBehavior: .setErrorInfoLogoffBeforeFrame)) {
            $0.graphicsFrameCaptureLimit = captureLimit
        }.report

        #expect(report.status == "success")
        #expect(report.stage == "rdp-graphics-dynamic-channel")
        #expect(report.nextStage == "rdp-session-ended")
        #expect(report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(report.rdpGraphicsFrames == [])
        #expect(report.rdpGraphicsFrameAcknowledgeHexes == [])
        #expect(report.error == nil)
        #expect(report.failure == nil)
        #expect(report.remoteTermination?.category == .user)
    }

    // MARK: Clipboard, input, display control, device redirection and audio

    /// `downloadRemoteFiles` fetches a remote copy's files over the connection, a file of
    /// several ranges too, under the number the file list's handler got; its answers never reach
    /// `onClipboardFileContents`.
    @Test func clientDownloadsRemoteClipboardFilesFromMockKRDPServer() throws {
        let remoteFiles = [
            RDPClipboardLocalFile(fileName: "notes.txt", contents: Data("hello from remote".utf8)),
            RDPClipboardLocalFile(fileName: "large.bin", contents: Data((0 ..< 700_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })),
        ]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let clipboard = Locked<RDPClipboardSession?>(nil)
        let downloaded = Locked<Result<RDPClipboardDownload, Error>?>(nil)
        let fileContentsCount = Locked(0)
        let cancellation = RDPConnectionCancellation()
        _ = try runMock(.init(clipboardFiles: remoteFiles), {
            $0.clipboardEnabled = true
            $0.graphicsFrameCaptureLimit = nil
        }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onClipboardReady: { session in clipboard.withLock { $0 = session } },
                onClipboardFileGroupDescriptor: { list, copyNumber in
                    guard let session = clipboard.value else {
                        return
                    }
                    Task {
                        do {
                            let download = try await session.downloadRemoteFiles(list.downloadPlan(), copyNumber: copyNumber, into: directory)
                            downloaded.withLock { $0 = .success(download) }
                        } catch {
                            downloaded.withLock { $0 = .failure(error) }
                        }
                        cancellation.cancel()
                    }
                    // Ends a session whose download never ends, so the test fails rather than hangs.
                    Thread.detachNewThread {
                        Thread.sleep(forTimeInterval: 20)
                        cancellation.cancel()
                    }
                },
                onClipboardFileContents: { _ in fileContentsCount.withLock { $0 += 1 } },
                cancellation: cancellation
            )
        })

        let download = try #require(downloaded.value).get()
        #expect(download.fileURLs.map(\.lastPathComponent) == ["notes.txt", "large.bin"])
        #expect(try download.fileURLs.map { try Data(contentsOf: $0) } == remoteFiles.map(\.contents))
        #expect(fileContentsCount.value == 0)
    }

    @Test func clientTransfersRemoteClipboardFileFromMockKRDPServer() throws {
        let remoteFile = RDPClipboardLocalFile(
            fileName: "notes.txt",
            contents: Data("hello from remote".utf8)
        )
        let observed = Locked(Observed())
        let liveReport = RDPLiveConnectionReport()
        let liveSentNames = Locked<[String]>([])
        let report = try runMock(.init(clipboardFiles: [remoteFile]), { $0.clipboardEnabled = true }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onGraphicsFrame: { frame in observed.withLock { $0.frames.append(frame) } },
                onClipboardReady: { session in observed.withLock { $0.clipboardSession = session } },
                onClipboardFileGroupDescriptor: { descriptor, _ in
                    observed.withLock { $0.fileDescriptor = descriptor }
                    observed.recordClipboardErrors { session in
                        try session.requestRemoteFileSize(streamID: 1, fileIndex: 0)
                    }
                },
                onClipboardFileContents: { response in
                    switch response.streamID {
                    case 1:
                        observed.recordClipboardErrors { session in
                            let size = try response.decodedFileSize()
                            observed.withLock { $0.remoteFileSize = size }
                            guard let byteCount = UInt32(exactly: size) else {
                                throw MockClipboardTestError.fileTooLarge
                            }
                            try session.requestRemoteFileRange(
                                streamID: 2,
                                fileIndex: 0,
                                position: 0,
                                requestedByteCount: byteCount
                            )
                        }
                    case 2:
                        observed.withLock { $0.remoteFileData = response.data }
                        liveSentNames.withLock { $0 = liveReport.snapshot?.rdpClipboardSentMessages?.map(\.typeName) ?? [] }
                    default:
                        break
                    }
                },
                liveReport: liveReport
            )
        }).report

        // The clipboard PDUs sent so far are in the live report before the run returns.
        #expect(liveSentNames.value.contains("clipboard-file-contents-request"))
        #expect(liveReport.snapshot == report)
        let sentNames = report.rdpClipboardSentMessages?.map(\.typeName) ?? []
        let receivedNames = report.rdpClipboardMessages?.map(\.typeName) ?? []
        #expect(report.status == "success")
        #expect(report.mcsStaticChannels == [
            RDPStaticVirtualChannelAssignment(name: "drdynvc", channelID: 1004),
            RDPStaticVirtualChannelAssignment(name: "cliprdr", channelID: 1007),
        ])
        #expect(report.rdpClipboardChannelID == 1007)
        for name in ["monitor-ready", "format-list", "format-data-response", "file-contents-response"] {
            #expect(receivedNames.contains("clipboard-\(name)"))
        }
        for name in [
            "capabilities",
            "temporary-directory",
            "format-list-response",
            "format-data-request",
            "file-contents-request",
        ] {
            #expect(sentNames.contains("clipboard-\(name)"))
        }
        #expect(observed.value.clipboardErrors.isEmpty)
        #expect(observed.value.fileDescriptor == RDPClipboardFileGroupDescriptorW(descriptors: [remoteFile.descriptor]))
        #expect(observed.value.remoteFileSize == UInt64(remoteFile.contents.count))
        #expect(observed.value.remoteFileData == remoteFile.contents)
        #expect(observed.value.frames == report.rdpGraphicsFrames)
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.error == nil)
    }

    /// After Monitor Ready the client MUST send a Format List ([MS-RDPECLIP]
    /// 3.2.5.1.2), with or without an onClipboardReady handler.
    @Test func clientAnswersClipboardMonitorReadyWithoutHandlers() throws {
        let run = try runMock(.init(remoteClipboardText: "remote")) { $0.clipboardEnabled = true }

        #expect(run.report.status == "success")
        let sent = run.transcript.clientClipboardMessages.map(\.typeName)
        #expect(Array(sent.prefix(3)) == [
            "clipboard-capabilities",
            "clipboard-temporary-directory",
            "clipboard-format-list",
        ])
        #expect(sent.contains("clipboard-format-list-response"))
    }

    /// A configuration that starts the clipboard session with fetching off fetches none of the
    /// server's copy, though the session answers its Format List.
    @Test func clientWithFetchingOffFromTheStartFetchesNoRemoteCopy() throws {
        let fetchedAtReady = Locked<Bool?>(nil)
        let texts = Locked<[String]>([])
        let run = try runMock(.init(remoteClipboardText: "remote"), {
            $0.clipboardEnabled = true
            $0.clipboardFetchesRemoteCopies = false
        }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onClipboardReady: { session in fetchedAtReady.withLock { $0 = session.fetchesRemoteCopies } },
                onClipboardText: { text, _ in texts.withLock { $0.append(text) } }
            )
        })

        #expect(run.report.status == "success")
        #expect(fetchedAtReady.value == false)
        #expect(texts.value.isEmpty)
        let sent = run.transcript.clientClipboardMessages.map(\.typeName)
        #expect(sent.contains("clipboard-format-list-response"))
        #expect(!sent.contains("clipboard-format-data-request"))
    }

    /// With onClipboardContent the client asks for each format of a remote copy in
    /// turn and delivers them together; onClipboardText still gets the text. Both get the
    /// copy's number, the session's `deliveredRemoteCopyNumber`.
    @Test func clientReceivesEveryFormatOfARemoteCopy() throws {
        let observed = Locked(Observed())
        let clipboard = Locked<RDPClipboardSession?>(nil)
        let copyNumbers = Locked<[Int]>([])
        let run = try runMock(
            .init(remoteClipboardText: "remote", remoteClipboardHTML: "<b>remote</b>"),
            { $0.clipboardEnabled = true },
            client: {
                RDPSessionClient().run(
                    configuration: $0,
                    onClipboardReady: { session in clipboard.withLock { $0 = session } },
                    onClipboardText: { text, copyNumber in
                        observed.withLock { $0.clipboardTexts.append(text) }
                        copyNumbers.withLock { $0 += [copyNumber, clipboard.value?.deliveredRemoteCopyNumber ?? -1] }
                    },
                    onClipboardContent: { content, copyNumber in
                        observed.withLock { $0.clipboardContents.append(content) }
                        copyNumbers.withLock { $0.append(copyNumber) }
                    }
                )
            }
        )

        #expect(run.report.status == "success")
        let copyNumber = try #require(copyNumbers.value.first)
        #expect(copyNumber > 0)
        #expect(copyNumbers.value == [copyNumber, copyNumber, copyNumber])
        #expect(observed.value.clipboardTexts == ["remote"])
        #expect(observed.value.clipboardContents == [RDPClipboardContent(
            text: "remote",
            html: "<html><body><!--StartFragment--><b>remote</b><!--EndFragment--></body></html>"
        )])
    }

    /// A Format Data Response the client cannot read, such as one longer than a channel
    /// message may be, one whose only chunk the channel layer rejects, one with a bad last
    /// chunk, or one whose header does not parse, is dropped whole, but it still answers its
    /// request: the client asks for the copy's next format, and the copy arrives without the
    /// text.
    @Test(arguments: MockKRDPBrokenClipboardResponse.allCases)
    func clientFetchesOnAfterAResponseItCannotRead(_ broken: MockKRDPBrokenClipboardResponse) throws {
        let observed = Locked(Observed())
        let run = try runMock(
            .init(remoteClipboardText: "remote", remoteClipboardHTML: "<b>remote</b>", brokenRemoteClipboardText: broken),
            { $0.clipboardEnabled = true },
            client: {
                RDPSessionClient().run(
                    configuration: $0,
                    onClipboardText: { text, _ in observed.withLock { $0.clipboardTexts.append(text) } },
                    onClipboardContent: { content, _ in observed.withLock { $0.clipboardContents.append(content) } }
                )
            }
        )

        #expect(run.report.status == "success")
        #expect(observed.value.clipboardTexts.isEmpty)
        #expect(observed.value.clipboardContents == [RDPClipboardContent(
            html: "<html><body><!--StartFragment--><b>remote</b><!--EndFragment--></body></html>"
        )])
    }

    /// A client with no handler for file lists is never sent one it would drop: a remote copy
    /// of files is fetched as any other, here as the text and HTML offered beside the files.
    @Test func clientWithoutAFileListHandlerFetchesTheRestOfARemoteCopyOfFiles() throws {
        let observed = Locked(Observed())
        let run = try runMock(
            .init(
                clipboardFiles: [RDPClipboardLocalFile(fileName: "notes.txt", contents: Data("hello".utf8))],
                remoteClipboardText: "remote",
                remoteClipboardHTML: "<b>remote</b>"
            ),
            { $0.clipboardEnabled = true },
            client: {
                RDPSessionClient().run(
                    configuration: $0,
                    onClipboardText: { text, _ in observed.withLock { $0.clipboardTexts.append(text) } },
                    onClipboardContent: { content, _ in observed.withLock { $0.clipboardContents.append(content) } }
                )
            }
        )

        #expect(run.report.status == "success")
        #expect(observed.value.clipboardTexts == ["remote"])
        #expect(observed.value.clipboardContents == [RDPClipboardContent(
            text: "remote",
            html: "<html><body><!--StartFragment--><b>remote</b><!--EndFragment--></body></html>"
        )])
    }

    /// A server whose clipboard is emptied sends a Format List with no formats; the
    /// application hears of it, as nothing would be fetched.
    @Test func clientReportsAnEmptiedRemoteClipboard() throws {
        let unavailable = Locked<[Bool]>([])
        let run = try runMock(.init(emptyRemoteClipboard: true), { $0.clipboardEnabled = true }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onClipboardRemoteCopyUnavailable: { isEmpty, _ in unavailable.withLock { $0.append(isEmpty) } }
            )
        })

        #expect(run.report.status == "success")
        #expect(unavailable.value == [true])
        #expect(!run.transcript.clientClipboardMessages.map(\.typeName).contains("clipboard-format-data-request"))
    }

    /// A client that turns fetching off in onClipboardReady, as one that starts with it off
    /// until it decides on the main thread has it, still hears at once of a clipboard emptied
    /// meanwhile, which brings nothing of the server's clipboard. The report comes on the
    /// session's thread, like every handler.
    @Test func clientReportsAClipboardEmptiedWhileFetchingWasOff() throws {
        let unavailable = Locked<[Bool]>([])
        let copyNumbers = Locked<[Int]>([])
        let clipboard = Locked<(session: RDPClipboardSession, thread: Thread)?>(nil)
        let reportedWhileFetchingWasOff = Locked<Bool?>(nil)
        let reportedOnSessionThread = Locked<Bool?>(nil)
        let run = try runMock(.init(emptyRemoteClipboard: true), { $0.clipboardEnabled = true }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onClipboardReady: { session in
                    session.fetchesRemoteCopies = false
                    clipboard.withLock { $0 = (session, Thread.current) }
                },
                onClipboardRemoteCopyUnavailable: { isEmpty, copyNumber in
                    unavailable.withLock { $0.append(isEmpty) }
                    copyNumbers.withLock { $0 += [copyNumber, clipboard.value?.session.deliveredRemoteCopyNumber ?? -1] }
                    reportedWhileFetchingWasOff.withLock { $0 = clipboard.value?.session.fetchesRemoteCopies == false }
                    reportedOnSessionThread.withLock { $0 = Thread.current === clipboard.value?.thread }
                }
            )
        })

        #expect(run.report.status == "success")
        #expect(unavailable.value == [true])
        let copyNumber = try #require(copyNumbers.value.first)
        #expect(copyNumber > 0)
        #expect(copyNumbers.value == [copyNumber, copyNumber])
        #expect(reportedWhileFetchingWasOff.value == true)
        #expect(reportedOnSessionThread.value == true)
    }

    /// A client that turns fetching off in onClipboardReady and back on from another thread,
    /// as RDPClient does on its main thread, hears of a copy it fetches nothing of that came
    /// in between. The report comes on the session's thread, like every handler, though no
    /// more traffic does.
    @Test func clientReportsACopyItFetchesNothingOfThatCameWhileFetchingWasOff() throws {
        let unavailable = Locked<[Bool]>([])
        let clipboard = Locked<(session: RDPClipboardSession, thread: Thread)?>(nil)
        let reportedOnSessionThread = Locked<Bool?>(nil)
        let cancellation = RDPConnectionCancellation()
        _ = try runMock(.init(bitmapRemoteClipboard: true), {
            $0.clipboardEnabled = true
            $0.graphicsFrameCaptureLimit = nil
        }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onGraphicsFrame: { _ in
                    // The bitmap's Format List came before the frame.
                    guard let session = clipboard.value?.session, !session.fetchesRemoteCopies else {
                        return
                    }
                    Thread.detachNewThread {
                        session.fetchesRemoteCopies = true
                    }
                    // Ends a session the report never reaches, so the test fails rather than hangs.
                    Thread.detachNewThread {
                        Thread.sleep(forTimeInterval: 5)
                        cancellation.cancel()
                    }
                },
                onClipboardReady: { session in
                    session.fetchesRemoteCopies = false
                    clipboard.withLock { $0 = (session, Thread.current) }
                },
                onClipboardRemoteCopyUnavailable: { isEmpty, _ in
                    unavailable.withLock { $0.append(isEmpty) }
                    reportedOnSessionThread.withLock { $0 = Thread.current === clipboard.value?.thread }
                    cancellation.cancel()
                },
                cancellation: cancellation
            )
        })

        #expect(unavailable.value == [false])
        #expect(reportedOnSessionThread.value == true)
    }

    /// A shared folder missing at User Logged On is left out of the drive announce, which goes
    /// out from the drive I/O queue; that queue wakes the session thread, which reports the
    /// folder while the session runs, with no more traffic from the server.
    @Test func clientWarnsOfASharedFolderMissingAtLogon() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("rdpkit-missing-\(UUID().uuidString)")
        let liveReport = RDPLiveConnectionReport()
        let cancellation = RDPConnectionCancellation()
        let run = try runMock(.init(audioEnabled: true), {
            $0.sharedDrives = [RDPSharedDrive(name: "Gone", url: missing)]
            $0.graphicsFrameCaptureLimit = nil
        }, client: { configuration in
            // The live session runs until the warning shows, or for 10 seconds.
            Thread.detachNewThread {
                let deadline = Date() + 10
                while Date() < deadline,
                      liveReport.snapshot?.warnings.contains(where: { $0.code == "shared-drive-unavailable" }) != true
                {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                cancellation.cancel()
            }
            return RDPSessionClient().run(configuration: configuration, liveReport: liveReport, cancellation: cancellation)
        })

        #expect(run.report.warnings.filter { $0.code == "shared-drive-unavailable" }.map(\.message) == [
            "Gone: the shared folder does not exist",
        ])
        #expect(run.report.error == "cancelled")
        #expect(run.transcript.deviceRedirectionClientMessages.last == "rdpdr-device-list-announce")
    }

    /// xrdp sends audio to a client that answers its formats, whatever its Client Info PDU says:
    /// with audio off, the rdpsnd channel that shared drives join goes unanswered.
    @Test(arguments: [true, false])
    func rdpsndIsAnsweredOnlyWithAudioOn(isAudioOn: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rdpkit-drive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try runMock(.init(audioEnabled: true, staticAudio: true)) {
            $0.audioPlaybackEnabled = isAudioOn
            $0.sharedDrives = [RDPSharedDrive(name: "Drive", url: folder)]
        }

        #expect(run.report.status == "success")
        #expect(run.report.mcsStaticChannels?.map(\.name) == ["drdynvc", "rdpdr", "rdpsnd"])
        #expect(run.report.rdpAudioChannelID == (isAudioOn ? 1009 : nil))
        #expect(run.transcript.audioClientMessages.isEmpty != isAudioOn)
        #expect((run.report.rdpAudioMessages ?? []).isEmpty != isAudioOn)
        // The drives are there either way.
        #expect(run.transcript.deviceRedirectionClientMessages.contains("rdpdr-client-name"))
    }

    /// The traffic a Windows server sees once a session is up: input, clipboard
    /// both ways, display control, device redirection and audio. The mock
    /// sends the first frame only after all of it arrived.
    @Test func clientVerifiesWindowsCompatibilityBehaviorsWithMockServer() throws {
        let localClipboardText = "mock_local_clip"
        // About 4 KB of UTF-16: the Format Data Response arrives as FIRST, middle and LAST chunks.
        let remoteClipboardText = String(repeating: "mock_remote_clip ", count: 120)
        let inputText = "mock_input"
        let observed = Locked(Observed())
        let clipboard = Locked<RDPClipboardSession?>(nil)
        let run = try runMock(
            .init(remoteClipboardText: remoteClipboardText, audioEnabled: true, waitForCompatibilityTraffic: true),
            {
                $0.clipboardEnabled = true
                $0.audioPlaybackEnabled = true
            },
            client: {
                RDPSessionClient().run(
                    configuration: $0,
                    onGraphicsFrame: { frame in observed.withLock { $0.frames.append(frame) } },
                    onInputReady: { session in
                        var events: [RDPSlowPathInputEvent] = [.pointerMove(x: 640, y: 360)]
                        for codeUnit in inputText.utf16 {
                            events.append(.unicode(codeUnit: codeUnit, isReleased: false))
                            events.append(.unicode(codeUnit: codeUnit, isReleased: true))
                        }
                        session.send(events)
                    },
                    onDisplayControlReady: { session in
                        observed.withLock { $0.framesBeforeDisplayControl = $0.frames.count }
                        session.sendSingleMonitorLayout(
                            width: 1440,
                            height: 900,
                            desktopScaleFactor: 150,
                            deviceScaleFactor: 140
                        )
                    },
                    onClipboardReady: { session in clipboard.withLock { $0 = session } },
                    onClipboardText: { text, _ in
                        observed.withLock { $0.clipboardTexts.append(text) }
                        // Published once the server's copy is here: the mock announces that copy
                        // right after Monitor Ready, as KRdp does, so a copy published before the
                        // server answered it would cross it, and the server would keep ours.
                        clipboard.value?.publishLocalUnicodeText(localClipboardText)
                    },
                    onAudioSample: { sample in observed.withLock { $0.audioSamples.append(sample) } },
                    // Asked before the sample is handed on, so it counts only the audio ahead.
                    audioPlaybackDelay: { observed.value.audioSamples.isEmpty ? .milliseconds(500) : .zero }
                )
            }
        )

        let report = run.report
        let transcript = run.transcript
        let clipboardSentNames = report.rdpClipboardSentMessages?.map(\.typeName) ?? []
        let clipboardReceivedNames = report.rdpClipboardMessages?.map(\.typeName) ?? []
        let audioReceivedNames = report.rdpAudioMessages?.map(\.typeName) ?? []
        let audioClientNames = transcript.audioClientMessages.map(\.typeName)
        let dynamicRequestTypes = report.rdpDynamicChannelRequestTypes ?? []
        let complete = RDPStaticVirtualChannelFlags.complete

        #expect(report.status == "success")
        #expect(report.selectedProtocols == ["tls"])
        #expect(report.mcsStaticChannels == [
            RDPStaticVirtualChannelAssignment(name: "drdynvc", channelID: 1004),
            RDPStaticVirtualChannelAssignment(name: "cliprdr", channelID: 1007),
            RDPStaticVirtualChannelAssignment(name: "rdpdr", channelID: 1008),
            RDPStaticVirtualChannelAssignment(name: "rdpsnd", channelID: 1009),
        ])
        #expect(report.rdpClipboardChannelID == 1007)
        #expect(report.rdpAudioChannelID == 1009)
        #expect(report.rdpDisplayControlChannelID == 17)
        #expect(report.rdpDisplayControlCaps == RDPDisplayControlCapabilities(
            maxNumMonitors: 16,
            maxMonitorAreaFactorA: 8192,
            maxMonitorAreaFactorB: 8192
        ))
        #expect(dynamicRequestTypes.contains("dynvc-create-request:\(RDPDisplayControlChannel.name)"))
        #expect(dynamicRequestTypes.contains("dynvc-data:display-control"))
        #expect(dynamicRequestTypes.contains("dynvc-create-request:\(RDPAudioDynamicChannel.name)"))
        #expect(dynamicRequestTypes.contains("dynvc-data:audio"))

        // Every client DRDYNVC PDU goes out as one complete SVC chunk.
        #expect(report.rdpGraphicsChannelName == RDPGFXChannel.name)
        #expect(report.rdpGraphicsResponseType == "rdpgfx-caps-confirm")
        #expect(report.rdpGraphicsFirstFrame?.codecName == "avc420")
        #expect(report.rdpGraphicsFrameAcknowledgeHexes?.isEmpty == false)
        for hex in (report.rdpGraphicsFrameAcknowledgeHexes ?? []) + [
            report.rdpDynamicChannelCapabilitiesResponseHex,
            report.rdpGraphicsChannelCreateResponseHex,
            report.rdpGraphicsCapsAdvertiseHex,
            report.rdpDisplayControlChannelCreateResponseHex,
        ] {
            #expect(try staticChannelFlags(fromTPKTHex: hex) == complete)
        }
        #expect(report.rdpGraphicsCapsAdvertiseHex?.contains(
            RDPGFXCapsAdvertisePDU(
                capabilitySets: RDPGraphicsCapabilityProfile.automatic.capabilitySets
            ).encoded().rdpHexString
        ) == true)
        #expect(transcript.dynamicCreateResponseStaticFlags.count == 2)
        #expect(transcript.dynamicCreateResponseStaticFlags.allSatisfy { $0 == complete })
        #expect(transcript.displayControlStaticFlags.isEmpty == false)
        #expect(transcript.displayControlStaticFlags.allSatisfy { $0 == complete })
        #expect(transcript.audioDynamicStaticFlags.isEmpty == false)
        #expect(transcript.audioDynamicStaticFlags.allSatisfy { $0 == complete })

        for name in ["monitor-ready", "format-list", "format-data-response"] {
            #expect(clipboardReceivedNames.contains("clipboard-\(name)"))
        }
        for name in [
            "capabilities",
            "temporary-directory",
            "format-list",
            "format-list-response",
            "format-data-request",
            "format-data-response",
        ] {
            #expect(clipboardSentNames.contains("clipboard-\(name)"))
        }
        #expect(observed.value.clipboardTexts == [remoteClipboardText])
        #expect(transcript.receivedLocalClipboardText == localClipboardText)
        #expect(transcript.clipboardStaticFlags.allSatisfy {
            $0 == RDPStaticVirtualChannelFlags.first
                | RDPStaticVirtualChannelFlags.last
                | RDPStaticVirtualChannelFlags.showProtocol
        })

        #expect(transcript.inputEvents.contains(.pointerMove(x: 640, y: 360)))
        #expect(transcript.inputEvents.filter {
            if case .unicode = $0 { true } else { false }
        }.count == inputText.utf16.count * 2)

        // KRdp ignores a layout sent before its video stream starts. The session goes out once
        // the first frame has arrived, before the handler gets it.
        #expect(transcript.displayControlLayoutsBeforeGraphicsFrame == 0)
        #expect(observed.withLock(\.framesBeforeDisplayControl) == 0)
        #expect(transcript.displayControlLayouts == [
            MockDisplayControlLayoutSummary(
                monitorCount: 1,
                primaryWidth: 1440,
                primaryHeight: 900,
                primaryDesktopScaleFactor: 150,
                primaryDeviceScaleFactor: 140
            ),
        ])
        for name in ["client-id-confirm", "client-name", "client-capability", "device-list-announce"] {
            #expect(transcript.deviceRedirectionClientMessages.contains("rdpdr-\(name)"))
        }

        for name in ["formats", "training", "wave2"] {
            #expect(audioReceivedNames.contains("audio-\(name)"))
        }
        for name in ["formats", "quality-mode", "training", "wave-confirm"] {
            #expect(audioClientNames.contains("audio-\(name)"))
        }
        #expect(observed.value.audioSamples.count == 1)
        #expect(observed.value.audioSamples.first?.format == .pcmStereo48k16Bit)
        #expect(observed.value.audioSamples.first?.data == Data([0x11, 0x22, 0x33, 0x44]))
        // The Wave2's timestamp, 0x2233, plus the 500 ms before the sample is heard and the
        // moment it took to hand on ([MS-RDPEA] 2.2.3.8).
        let confirmDelay = transcript.audioWaveConfirmTimestamps.map { Int($0) - 0x2233 }
        #expect(confirmDelay.count == 1)
        #expect(confirmDelay.allSatisfy { (500 ..< 1_000).contains($0) })
        #expect(report.error == nil)
    }

    // MARK: RemoteApp

    @Test func remoteAppRunsItsProgramAndEndsWithoutAFrame() throws {
        let events = Locked<[RDPRemoteAppEvent]>([])
        let isEnhanced = Locked<Bool?>(nil)
        let run = try runMock(.init(remoteApp: .init()), {
            $0.graphicsFrameCaptureLimit = nil
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onRemoteAppReady: { session in isEnhanced.withLock { $0 = session.isEnhanced } },
                onRemoteAppEvent: { event in events.withLock { $0.append(event) } }
            )
        })

        var window = RDPRemoteAppWindow(id: 0x0003_0024)
        window.showState = .normal
        window.title = "Untitled - Notepad"
        window.size = RDPRemoteAppSize(width: 8, height: 8)
        let result = RDPRemoteAppLaunchResult(program: "||Notepad", code: .success)
        #expect(events.value == [
            .launchCompleted(result),
            .desktopMonitoringChanged(isMonitored: true),
            .synchronizationBegan,
            .windowCreated(window),
            .synchronizationCompleted,
            .windowDeleted(id: 0x0003_0024),
        ])
        #expect(isEnhanced.value == true)
        #expect(run.report.status == "success")
        #expect(run.report.failure == nil)
        #expect(run.report.rdpRemoteTerminationErrorInfo == 0x0000_000C)
        #expect(run.report.rdpRemoteAppEnhanced == true)
        #expect(run.report.rdpRemoteAppServerBuild == 20_348)
        #expect(run.report.rdpRemoteAppLaunchResults == [result])
        #expect(run.report.warnings.isEmpty)
        #expect(run.report.mcsStaticChannels?.map(\.name) == ["drdynvc", "rdpsnd", "rail"])
        #expect(run.report.rdpConfirmActiveCapabilitySets?.suffix(2).map(\.type) == [0x17, 0x18])
        let clientInfo = try #require(run.transcript.clientInfo)
        #expect(clientInfo.littleEndianUInt32(at: 8) & 0x0200_8000 == 0x0200_8000)
        #expect(run.transcript.remoteAppPDUs.map { $0.littleEndianUInt16(at: 0) }
            == [0x05, 0x0B, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03, 0x01])
    }

    /// The mock sends no window until it has launched something, so nothing but the wait's end,
    /// with nothing received, brings the launch.
    @Test func remoteAppReconnectLaunchesOnceTheServerHasHadTimeToSendWindows() throws {
        let run = try runMock(.init(remoteApp: .init()), {
            $0.graphicsFrameCaptureLimit = nil
            $0.timeoutSeconds = 1
            $0.autoReconnectCookie = RDPAutoReconnectCookie(logonID: 1, arcRandomBits: Data(count: 16))
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        })
        #expect(run.report.failure == nil)
        #expect(run.report.rdpRemoteAppLaunchResults?.count == 1)
    }

    /// The server says nothing after it has opened the window, so only the move ends the wait.
    @Test func remoteAppMoveFromAnotherThreadUpdatesTheWindow() throws {
        let cancellation = RDPConnectionCancellation()
        let session = Locked<RDPRemoteAppSession?>(nil)
        let updates = Locked<[RDPRemoteAppWindow]>([])
        let run = try runMock(.init(remoteApp: .init(staysOpen: true)), {
            $0.graphicsFrameCaptureLimit = nil
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onRemoteAppReady: { ready in session.withLock { $0 = ready } },
                onRemoteAppEvent: { event in
                    if case let .windowCreated(window) = event, let session = session.value {
                        Thread.detachNewThread {
                            // Once the session loop waits again.
                            Thread.sleep(forTimeInterval: 0.2)
                            session.moveWindow(window, to: .init(x: 10, y: 20), size: .init(width: 300, height: 200))
                            Thread.sleep(forTimeInterval: 10)
                            cancellation.cancel()
                        }
                    }
                    if case let .windowUpdated(window) = event {
                        updates.withLock { $0.append(window) }
                        cancellation.cancel()
                    }
                },
                cancellation: cancellation
            )
        })
        #expect(updates.value.map(\.origin) == [.init(x: 10, y: 20)])
        #expect(run.transcript.remoteAppPDUs.last?.littleEndianUInt16(at: 0) == RDPRemoteAppOrderType.windowMove)
        #expect(run.report.failure == .cancelled)
    }

    @Test func remoteAppLaunchFailureEndsTheRunAsSuch() throws {
        let run = try runMock(.init(remoteApp: .init(launchCodes: [1, 3])), {
            $0.graphicsFrameCaptureLimit = nil
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        })
        // Tried again once the server watches a desktop, and then refused for good.
        let refused = RDPRemoteAppLaunchResult(program: "||Notepad", code: .notInAllowlist, systemError: 5)
        #expect(run.report.failure == .remoteAppLaunch(result: refused))
        #expect(run.report.rdpRemoteAppLaunchResults?.map(\.code) == [.hookNotLoaded, .notInAllowlist])
    }

    /// A live RemoteApp session waits for its server in silence, for longer than for the desktop.
    @Test func remoteAppStartsWithALateHandshake() throws {
        let run = try runMock(.init(remoteApp: .init(start: .after(1.5))), {
            $0.graphicsFrameCaptureLimit = nil
            $0.timeoutSeconds = 1
            $0.remoteAppStartSeconds = 10
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        }, client: runLimited)
        #expect(run.report.failure == nil)
        #expect(run.transcript.remoteAppLaunchCount == 1)
    }

    /// With a picture shown, the wait ends only once the user has logged on.
    @Test(arguments: [false, true]) func remoteAppThatNeverStartsEndsTheRun(showsLogonScreen: Bool) throws {
        let behavior = MockRemoteAppBehavior(
            start: .never,
            showsPictureFirst: showsLogonScreen,
            logonDelay: showsLogonScreen ? 1.3 : nil
        )
        let start = ContinuousClock.now
        let run = try runMock(.init(remoteApp: behavior), {
            $0.graphicsFrameCaptureLimit = nil
            $0.timeoutSeconds = 1
            $0.remoteAppStartSeconds = 1
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        }, client: runLimited)
        #expect(run.report.failure == .timedOut)
        #expect(run.report.error == "server did not start RemoteApp: no handshake on the rail channel within 1 seconds")
        #expect(run.transcript.remoteAppPDUs.isEmpty)
        #expect(ContinuousClock.now - start > .seconds(showsLogonScreen ? 2 : 1))
    }

    @Test(arguments: [true, false]) func remoteAppOnXrdpIsLaunchedOnceItsSessionRuns(speaksOnClipboard: Bool) throws {
        let behavior = MockRemoteAppBehavior(
            start: .onceLaunched(speaksOnClipboard: speaksOnClipboard),
            showsPictureFirst: true
        )
        let run = try runMock(.init(remoteApp: behavior), {
            $0.graphicsFrameCaptureLimit = nil
            $0.clipboardEnabled = speaksOnClipboard
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        }, client: runLimited)
        #expect(run.report.failure == nil)
        #expect(run.report.rdpRemoteAppServerBuild == 1)
        #expect(run.transcript.remoteAppPDUs.map { $0.littleEndianUInt16(at: 0) }
            == [0x01, 0x05, 0x0B, 0x03, 0x03, 0x03, 0x03, 0x03, 0x03])
        // xrdp sends sound to whoever takes its formats, though the client asked for none.
        #expect(run.report.rdpAudioMessages?.isEmpty == true)
    }

    /// The picture before the window is not one of the program's.
    @Test func captureRunCountsTheFramesOfTheProgram() throws {
        let run = try runMock(.init(remoteApp: .init(showsPictureFirst: true, staysOpen: true)), {
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        }, client: runLimited)
        #expect(run.report.failure == nil)
        #expect(run.report.status == "success")
        #expect(run.report.rdpRemoteAppLaunchResults?.count == 1)
        #expect(run.report.rdpGraphicsFrames?.map(\.regionRects) == [[RDPFrameRect(left: 0, top: 0, right: 8, bottom: 1)]])
    }

    @Test func captureRunWithoutAWindowFails() throws {
        let run = try runMock(.init(remoteApp: .init(showsPictureFirst: true, opensWindow: false)), {
            $0.timeoutSeconds = 1
            $0.remoteAppStartSeconds = 2
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        }, client: runLimited)
        #expect(run.report.failure == .timedOut)
        #expect(run.report.error == "receive failed: RemoteApp window timed out after 2 seconds")
        #expect(run.report.rdpGraphicsFirstFrame == nil)
        #expect(run.report.rdpRemoteAppLaunchResults?.map(\.succeeded) == [true])
    }

    /// A connection closed without a word is the normal end of a session that ran, which a
    /// RemoteApp session does from its handshake on. A run that captures frames still wants one.
    @Test func closedConnectionEndsARemoteAppSessionThatRan() throws {
        let runs: [(MockRemoteAppBehavior.Start, limit: Int?, RDPConnectionFailure?)] = [
            (.after(0), nil, nil),
            (.never, nil, .connectionClosed),
            (.after(0), 1, .connectionClosed),
        ]
        for (start, limit, failure) in runs {
            let run = try runMock(.init(remoteApp: .init(start: start, closesOnceStarted: true)), {
                $0.graphicsFrameCaptureLimit = limit
                $0.remoteApp = RDPRemoteApp(program: "||Notepad")
            }, client: runLimited)
            #expect(run.report.failure == failure)
        }
    }

    @Test func sessionJoinedWithoutALaunchSendsNone() throws {
        let cancellation = RDPConnectionCancellation()
        let run = try runMock(.init(remoteApp: .init()), {
            $0.graphicsFrameCaptureLimit = nil
            $0.remoteApp = RDPRemoteApp(program: "")
            $0.remoteAppLaunchCondition = .never
        }, client: {
            RDPSessionClient().run(
                configuration: $0,
                onRemoteAppReady: { _ in
                    Thread.detachNewThread {
                        Thread.sleep(forTimeInterval: 0.5)
                        cancellation.cancel()
                    }
                },
                cancellation: cancellation
            )
        })
        #expect(run.report.failure == .cancelled)
        #expect(run.transcript.remoteAppPDUs.count == 8)
        #expect(run.transcript.remoteAppLaunchCount == 0)
    }

    @Test func serverWithoutRemoteAppIsRefusedBeforeTheConfirmActive() throws {
        let run = try runMock(.init(remoteApp: .init(isOffered: false)), {
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        })
        #expect(run.report.failure == .remoteAppNotSupported)
        #expect(run.report.stage == "rdp-confirm-active")
        #expect(run.report.rdpConfirmActiveRequestHex == nil)
        #expect(run.transcript.remoteAppPDUs.isEmpty)
    }

    @Test func redirectionKeepsRemoteAppAndStartsWithNoWindow() throws {
        let events = Locked<[RDPRemoteAppEvent]>([])
        let run = try runMock(.init(redirectionBehavior: .redirectFirstConnection, remoteApp: .init()), {
            $0.graphicsFrameCaptureLimit = nil
            $0.remoteApp = RDPRemoteApp(program: "||Notepad")
        }, client: {
            RDPSessionClient().run(configuration: $0, onRemoteAppEvent: { event in events.withLock { $0.append(event) } })
        })
        #expect(run.connectionCount == 2)
        #expect(run.report.failure == nil)
        #expect(run.transcript.remoteAppLaunchCount == 2)
        let windowEvents = events.value.compactMap { event in
            switch event {
            case .windowCreated: "created"
            case .windowDeleted: "deleted"
            default: nil
            }
        }
        #expect(windowEvents == ["created", "deleted", "created", "deleted"])
    }

    /// The desktop's packets are what they were before RemoteApp.
    @Test func desktopSessionSendsNothingOfRemoteApp() throws {
        let run = try runMock()
        #expect(run.report.mcsStaticChannels?.map(\.name) == ["drdynvc"])
        #expect(run.report.rdpConfirmActiveCapabilitySets?.contains { [0x17, 0x18].contains($0.type) } == false)
        #expect(run.report.rdpRemoteAppEnhanced == nil && run.report.rdpRemoteAppLaunchResults == nil)
        let clientInfo = try #require(run.transcript.clientInfo)
        #expect(clientInfo.littleEndianUInt32(at: 8) & 0x0200_8000 == 0)
    }
}

// MARK: Helpers

private let mockCredentials = RDPCredentials(username: "rdp-user", password: "secret")

private struct MockRun {
    var report: RDPConnectionReport
    var transcript: MockKRDPServerTranscript
    var connectionCount: Int
}

/// Starts a mock server with `options`, runs `client` against it with the
/// usual test configuration (changed by `configure`) and returns the client's
/// report and what the server received.
/// The RDSTLS Authentication Request for `redirectLikeGnomeHandover`'s hand-over `handover`:
/// its GUID, one-time user name, no domain and password.
private func gnomeHandoverAuthenticationRequest(_ handover: Int) -> Data {
    var request = hexData("01 00 02 00 01 00")
    for field in [
        MockGnomeHandover.redirectionGuid(handover),
        utf16LENullTerminated(MockGnomeHandover.username(handover)),
        hexData("00 00"),
        utf16LENullTerminated(MockGnomeHandover.password(handover)),
    ] {
        request.appendLittleEndianUInt16(UInt16(field.count))
        request.append(field)
    }
    return request
}

/// Forty Alt-F4 chords, which take two seconds to go out with their pauses, longer than the
/// tests that end a session behind them wait. Each ends with Alt down until the next goes.
private let waitingAltChords = (0 ..< 40).flatMap { _ -> [RDPSlowPathInputEvent] in
    let alt = RDPKeyboardScancode(code: 0x38)
    let f4 = RDPKeyboardScancode(code: 0x3E)
    return [
        .keyboard(scancode: alt, isReleased: false),
        .keyboard(scancode: f4, isReleased: false),
        .keyboard(scancode: f4, isReleased: true),
        .keyboard(scancode: alt, isReleased: true),
    ]
}

private func runMock(
    _ options: MockKRDPServer.Options = .init(),
    _ configure: (inout RDPConnectionConfiguration) -> Void = { _ in },
    client: (RDPConnectionConfiguration) -> RDPConnectionReport = { RDPSessionClient().run(configuration: $0) }
) throws -> MockRun {
    let server = try MockKRDPServer(options)
    defer { server.stop() }

    var configuration = RDPConnectionConfiguration(
        host: "127.0.0.1",
        port: server.port,
        credentials: mockCredentials,
        timeoutSeconds: 5,
        hideCertificateWarnings: true,
        clipboardEnabled: false
    )
    configure(&configuration)
    let report = client(configuration)
    server.waitForClientsToClose()
    return MockRun(report: report, transcript: server.transcript.value, connectionCount: server.connectionCount)
}

/// A run that is cancelled when it has not ended after 15 seconds, for behavior that would keep it
/// going when broken.
private func runLimited(_ configuration: RDPConnectionConfiguration) -> RDPConnectionReport {
    let cancellation = RDPConnectionCancellation()
    Thread.detachNewThread {
        Thread.sleep(forTimeInterval: 15)
        cancellation.cancel()
    }
    return RDPSessionClient().run(configuration: configuration, cancellation: cancellation)
}

private extension MockKRDPServerTranscript {
    var remoteAppLaunchCount: Int {
        remoteAppPDUs.count { $0.littleEndianUInt16(at: 0) == RDPRemoteAppOrderType.execute }
    }
}

/// What the client's callbacks delivered.
private struct Observed {
    var frames: [RDPGraphicsFrameSnapshot] = []
    var wireBytes = 0
    var clipboardSession: RDPClipboardSession?
    var fileDescriptor: RDPClipboardFileGroupDescriptorW?
    var remoteFileSize: UInt64?
    var remoteFileData: Data?
    var clipboardTexts: [String] = []
    var clipboardContents: [RDPClipboardContent] = []
    var clipboardErrors: [String] = []
    var framesBeforeDisplayControl: Int?
    var audioSamples: [RDPAudioSample] = []
}

private extension Locked where Value == Observed {
    /// Runs a clipboard request with the session from onClipboardReady and
    /// records any error.
    func recordClipboardErrors(_ request: (RDPClipboardSession) throws -> Void) {
        do {
            guard let session = value.clipboardSession else {
                throw MockClipboardTestError.sessionNotReady
            }
            try request(session)
        } catch {
            withLock { $0.clipboardErrors.append(String(describing: error)) }
        }
    }
}

private enum MockClipboardTestError: Error {
    case sessionNotReady
    case fileTooLarge
}

private enum MockGraphicsFrameHandlerError: Error, CustomStringConvertible {
    case failed

    var description: String {
        "mock graphics frame handler failed"
    }
}

private func clientCoreData(fromMCSConnectInitialHex hex: String?) throws -> Data {
    let data = try #require(hex.flatMap(Data.init(rdpHexString:)))
    let marker = Data([0x01, 0xC0, 0xEA, 0x00])
    let range = try #require(data.range(of: marker))
    let end = try #require(data.index(range.lowerBound, offsetBy: 234, limitedBy: data.endIndex))
    return data.subdata(in: range.lowerBound ..< end)
}

/// The channel flags of a client PDU on the drdynvc channel (1004).
private func staticChannelFlags(fromTPKTHex hex: String?) throws -> UInt32 {
    let request = try mcsSendDataRequest(fromTPKT: #require(hex.flatMap(Data.init(rdpHexString:))))
    #expect(request.channelID == 1004)
    return try RDPStaticVirtualChannelPDU.parse(
        fromUserData: request.userData,
        maximumChunkByteCount: RDPStaticVirtualChannelPDU.maximumPayloadByteCount
    ).flags
}
