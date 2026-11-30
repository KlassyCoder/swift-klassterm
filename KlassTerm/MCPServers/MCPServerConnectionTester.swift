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

    var message: String? {
        switch self {
        case .idle: return nil
        case .testing: return "Testing connection"
        case .connected: return "Connection successful"
        case .failed(.invalidConfiguration): return "Check the connection fields and try again."
        case .failed(.missingCredential): return "Enter the missing secure value and try again."
        case .failed(.credentialDestinationChanged): return "Re-enter the secure values to test this destination."
        case .failed(.settingsChanged): return "The saved settings changed. Reopen the editor to test them."
        case .failed(.launchFailed): return "Could not start the server. Check the command and environment."
        case .failed(.unreachable): return "Could not reach the server. Check the endpoint and server availability."
        case .failed(.authenticationRequired): return "The server refused authentication. Check the configured credentials."
        case .failed(.redirectRefused): return "The endpoint redirected. Enter the final endpoint to test it."
        case .failed(.protocolError): return "The server did not complete MCP initialization."
        case .failed(.unsupportedVersion): return "The server uses an unsupported MCP protocol version."
        case .failed(.responseTooLarge): return "The server response exceeded the connection test limit."
        case .failed(.timedOut): return "The connection test timed out."
        case .failed(.cancelled): return "Connection test cancelled."
        case .failed(.notImplemented): return nil
        }
    }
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
