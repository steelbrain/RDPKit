import Foundation
import RDPCommandLineSupport
import RDPKit

struct RemoteAppCaptureOptions: Equatable {
    var connection = RDPCommandLineConnectionOptions(timeoutSeconds: 30)
    var program: String?
    var arguments = ""
    var workingDirectory = ""
    var outputDirectory: String?
    var settleSeconds = 3

    static func parse(_ arguments: [String]) throws -> RemoteAppCaptureOptions {
        var options = RemoteAppCaptureOptions()
        var cursor = RDPCommandLineArguments(arguments)
        while let option = cursor.nextOption() {
            if try options.connection.parse(option, from: &cursor) {
                continue
            }
            switch option {
            case "--program":
                options.program = try cursor.value(for: option)
            case "--arguments":
                options.arguments = try cursor.value(for: option)
            case "--working-directory":
                options.workingDirectory = try cursor.value(for: option)
            case "--output-directory":
                options.outputDirectory = try cursor.value(for: option)
            case "--settle-seconds":
                options.settleSeconds = try cursor.positiveInteger(for: option)
            default:
                throw RDPCommandLineError.unknownOption(option)
            }
        }
        return options
    }

    func requiredOutputDirectory() throws -> URL {
        guard let outputDirectory, outputDirectory.isEmpty == false else {
            throw RDPCommandLineError.missingRequiredOption("--output-directory")
        }
        return URL(fileURLWithPath: outputDirectory, isDirectory: true)
    }

    func configuration(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> RDPConnectionConfiguration {
        guard let program, program.isEmpty == false else {
            throw RDPCommandLineError.missingRequiredOption("--program")
        }
        // The version of Weston in WSL drops a client that does not join the clipboard's channel
        // (live, 2026-12-22: "WTSVirtualChannelOpen for cliprdr failed" in its log). Nothing the
        // server copies is fetched.
        var configuration = try connection.configuration(
            credentials: connection.credentials(environment: environment),
            graphicsFrameCaptureLimit: nil,
            clipboardEnabled: true
        )
        configuration.clipboardFetchesRemoteCopies = false
        configuration.remoteApp = RDPRemoteApp(
            program: program,
            arguments: arguments,
            workingDirectory: workingDirectory
        )
        // The tool launches the program itself, once it knows which windows were there before.
        configuration.remoteAppLaunchCondition = .never
        return configuration
    }
}
