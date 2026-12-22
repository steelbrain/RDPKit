import CoreGraphics
import CoreImage
import Darwin
import Foundation
import ImageIO
import RDPKit
import RDPKitAVD
import UniformTypeIdentifiers

/// Headless AVD probe: connects using a `.rdp` file, a Windows username, and a file
/// holding a Microsoft Entra refresh token (either plain text or an IronRDP token-cache JSON),
/// prompts for the Windows password on the terminal, and saves the latest decoded frame as a PNG.
///
/// Usage:
///   swift run --package-path Examples RDPAVDProbe <file.rdp> <windows-username> <refresh-token-file> <out.png>
@main
struct RDPAVDProbe {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 4 else {
            fputs("Usage: RDPAVDProbe <file.rdp> <windows-username> <refresh-token-file> <out.png>\n", stderr)
            exit(2)
        }
        let rdpPath = args[0]
        let username = args[1]
        let tokenFilePath = args[2]
        let outputPath = args[3]

        do {
            let rdpData = try Data(contentsOf: URL(fileURLWithPath: rdpPath))
            guard let rdpText = RDPFileProperties.decodeText(from: rdpData) else {
                throw ProbeError("could not decode \(rdpPath) as UTF-16 or UTF-8")
            }
            let refreshToken = try loadRefreshToken(from: tokenFilePath)
            let password = readPassword()

            let tokenBox = TokenBox(refreshToken)
            fputs("[probe] brokering AVD connection...\n", stderr)
            let prepared = try await RDPAVDConnection.prepare(
                rdpFileText: rdpText,
                username: username,
                password: password,
                desktopWidth: 1280,
                desktopHeight: 800,
                clientName: "RDPAVDProbe",
                tokenProvider: { request in
                    fputs("[token] authority=\(request.authority) scope=\(request.scope)\n", stderr)
                    let current = tokenBox.value
                    let reply = try await redeemRefreshToken(current, for: request)
                    if let rotated = reply.refreshToken, rotated != current {
                        fputs("[token] refresh token rotated\n", stderr)
                        tokenBox.value = rotated
                    }
                    return reply.accessToken
                }
            )
            fputs("[probe] target=\(prepared.configuration.host):\(prepared.configuration.port) avd=\(prepared.isAVDBrokered) pin=\(prepared.expectedCertificateSHA256 ?? "none")\n", stderr)

            let imageContext = CIContext()
            let frameBox = CapturedFrameBox()
            let pinErrorBox = ErrorBox()
            let cancellation = RDPConnectionCancellation()
            let decodeQueue = RDPFrameDecodeQueue(
                shouldCancel: { cancellation.isCancelled },
                onDecoded: { presentation, _, _, _ in
                    // The desktop, not a RemoteApp window's picture.
                    guard presentation.frame.windowMapping == nil else {
                        return
                    }
                    let image = CIImage(cvImageBuffer: presentation.imageBuffer)
                    let height = CGFloat(presentation.frame.height)
                    let shown = CGRect(
                        x: image.extent.minX,
                        y: image.extent.maxY - height,
                        width: CGFloat(presentation.frame.width),
                        height: height
                    ).intersection(image.extent)
                    guard let cgImage = imageContext.createCGImage(image, from: shown) else {
                        return
                    }
                    let count = frameBox.record(cgImage, frame: presentation.frame)
                    if count == 1 {
                        fputs("[frame] first frame \(presentation.frame.width)x\(presentation.frame.height) (\(presentation.frame.codecName))\n", stderr)
                        Thread.detachNewThread {
                            Thread.sleep(forTimeInterval: 5)
                            cancellation.cancel()
                        }
                    }
                },
                onDecodeFailed: { _, message in
                    fputs("[decode] failed: \(message)\n", stderr)
                }
            )

            // Safety cap in case no frame ever arrives.
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 60)
                cancellation.cancel()
            }

            let certHandler = prepared.makeCertificateHandler(cancellation: cancellation) { error in
                fputs("[cert] rejected: \(error.localizedDescription)\n", stderr)
                pinErrorBox.value = error
            }

            // run blocks for the whole session, and the redirection handler blocks on the broker
            // too: both need a thread of their own, never one of Swift concurrency's.
            let report = await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(returning: RDPSessionClient().run(
                        configuration: prepared.configuration,
                        onGraphicsFrame: { frame in
                            try decodeQueue.submitAndWait(
                                frame,
                                receivedAt: Date(),
                                shouldContinue: { !cancellation.isCancelled }
                            ).requirePresented()
                        },
                        onCertificate: { info in
                            fputs("[cert] host=\(info.host) sha256=\(info.sha256 ?? "none") trusted=\(info.trusted)\n", stderr)
                            certHandler(info)
                        },
                        onServerRedirection: prepared.onServerRedirection,
                        cancellation: cancellation
                    ))
                }
            }
            decodeQueue.cancel()

            for warning in report.warnings {
                fputs("[warning] \(warning.code): \(warning.message)\n", stderr)
            }
            if let pinError = pinErrorBox.value {
                throw pinError
            }
            if let captured = frameBox.latest {
                try writePNG(captured.image, to: outputPath)
                fputs("[probe] saved \(outputPath) (\(captured.frame.width)x\(captured.frame.height), \(captured.count) frames)\n", stderr)
                exit(0)
            }
            throw ProbeError(report.error ?? "no frame decoded (status=\(report.status), stage=\(report.stage))")
        } catch {
            fputs("[error] \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func loadRefreshToken(from path: String) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let entries = json["entries"] as? [String: Any] {
                for case let entry as [String: Any] in entries.values {
                    if let rt = entry["refresh_token"] as? String, !rt.isEmpty {
                        return rt
                    }
                }
            }
            if let rt = json["refresh_token"] as? String, !rt.isEmpty {
                return rt
            }
        }
        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        throw ProbeError("no refresh token found in \(path)")
    }

    private static func redeemRefreshToken(
        _ refreshToken: String,
        for request: RDPAVDTokenRequest
    ) async throws -> (accessToken: String, refreshToken: String?) {
        let authority = request.authority.hasSuffix("/") ? String(request.authority.dropLast()) : request.authority
        guard let url = URL(string: "\(authority)/oauth2/v2.0/token") else {
            throw ProbeError("invalid authority URL \(authority)")
        }
        var form: [(String, String)] = [
            ("client_id", request.clientID),
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("scope", request.scope),
        ]
        if let claims = request.claims {
            form.append(("claims", claims))
        }
        var httpRequest = URLRequest(url: url, timeoutInterval: 30)
        httpRequest.httpMethod = "POST"
        httpRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = form.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
        }.joined(separator: "&")
        httpRequest.httpBody = Data(body.utf8)

        let (data, _) = try await URLSession.shared.data(for: httpRequest)
        struct TokenReply: Decodable {
            let access_token: String?
            let refresh_token: String?
            let error: String?
            let error_description: String?
        }
        let reply = try JSONDecoder().decode(TokenReply.self, from: data)
        if let error = reply.error {
            throw ProbeError("\(error): \(reply.error_description ?? "")")
        }
        guard let accessToken = reply.access_token, !accessToken.isEmpty else {
            throw ProbeError("OAuth token endpoint returned no access_token")
        }
        return (accessToken, reply.refresh_token)
    }

    private static func readPassword() -> String {
        fputs("Windows password: ", stderr)
        fflush(stderr)
        var original = termios()
        let isTTY = tcgetattr(STDIN_FILENO, &original) == 0
        if isTTY {
            var noEcho = original
            noEcho.c_lflag &= ~UInt(ECHO)
            tcsetattr(STDIN_FILENO, TCSANOW, &noEcho)
        }
        let line = readLine(strippingNewline: true) ?? ""
        if isTTY {
            tcsetattr(STDIN_FILENO, TCSANOW, &original)
            fputs("\n", stderr)
        }
        return line
    }

    private static func writePNG(_ image: CGImage, to path: String) throws {
        let url = URL(fileURLWithPath: path)
        let directory = url.deletingLastPathComponent()
        if directory.path != "." {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ProbeError("failed to create PNG destination at \(path)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ProbeError("failed to finalize PNG at \(path)")
        }
    }
}

private struct ProbeError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String
    init(_ value: String) { storage = value }
    var value: String {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Error?
    var value: Error? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class CapturedFrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CGImage?
    private var frame: RDPGraphicsFrameSnapshot?
    private var count = 0

    func record(_ image: CGImage, frame: RDPGraphicsFrameSnapshot) -> Int {
        lock.withLock {
            self.image = image
            self.frame = frame
            self.count += 1
            return self.count
        }
    }

    var latest: (image: CGImage, frame: RDPGraphicsFrameSnapshot, count: Int)? {
        lock.withLock {
            guard let image, let frame else { return nil }
            return (image, frame, count)
        }
    }
}
