import Foundation

nonisolated enum MCPConnectionTestConfiguration: Sendable {
    case http(url: URL, headers: [String: String])
    case stdio(command: String, arguments: [String], environment: [String: String], workingDirectory: URL)
}

nonisolated enum MCPConnectionTestFailure: Error, Equatable, Sendable {
    case invalidConfiguration
    case missingCredential
    case credentialDestinationChanged
    case settingsChanged
    case launchFailed
    case unreachable
    case authenticationRequired
    case redirectRefused
    case protocolError
    case unsupportedVersion
    case responseTooLarge
    case timedOut
    case cancelled
    case notImplemented
}

nonisolated enum MCPConnectionTestStatus: Equatable, Sendable {
    case idle
    case testing
    case connected
    case failed(MCPConnectionTestFailure)

    var message: String? { nil }
}

nonisolated protocol MCPServerConnectionTesting: Sendable {
    func test(_ configuration: MCPConnectionTestConfiguration) async -> Result<Void, MCPConnectionTestFailure>
}

nonisolated struct MCPServerConnectionTester: MCPServerConnectionTesting {
    init(timeout: Duration = .seconds(10), responseByteLimit: Int = 65_536, terminationGrace: Duration = .milliseconds(250)) {}

    func test(_ configuration: MCPConnectionTestConfiguration) async -> Result<Void, MCPConnectionTestFailure> {
        .failure(.notImplemented)
    }
}
