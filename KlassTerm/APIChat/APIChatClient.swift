import Foundation

nonisolated protocol APIChatTransport: Sendable {
    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse
}

actor APIChatClient {
    struct PreparedRequest: Sendable {
        let request: URLRequest
        let kind: AIProviderKind
    }
    private let transport: any APIChatTransport
    private let beforePreparation: @Sendable () async -> Void

    init(
        transport: any APIChatTransport,
        beforePreparation: @escaping @Sendable () async -> Void = {}
    ) {
        self.transport = transport
        self.beforePreparation = beforePreparation
    }

    func prepare(snapshot: APIChatSendSnapshot, completedTurns: [APIChatTurnRecord], pendingUserText: String) async -> Result<PreparedRequest, APIChatFailure> {
        await beforePreparation()
        switch APIChatCodec.request(snapshot: snapshot, completedTurns: completedTurns, pendingUserText: pendingUserText,
                                    encodeBody: { try JSONSerialization.data(withJSONObject: $0) }) {
        case .success(let request): return .success(PreparedRequest(request: request, kind: snapshot.kind))
        case .failure(let failure): return .failure(failure)
        }
    }

    func send(prepared: PreparedRequest, responseByteLimit: Int) async -> Result<APIChatReply, APIChatFailure> {
        guard responseByteLimit > 0 else { return .failure(.responseTooLarge) }
        do {
            let response = try await transport.perform(prepared.request, responseByteLimit: responseByteLimit,
                                                       timeoutSeconds: TimeInterval(APIChatLimits.sendTimeoutSeconds))
            return APIChatCodec.reply(kind: prepared.kind, response: response)
        } catch {
            return .failure(Self.failure(for: error))
        }
    }

    func send(snapshot: APIChatSendSnapshot, turns: [APIChatTurnRecord]) async -> Result<APIChatReply, APIChatFailure> {
        let request: URLRequest
        switch APIChatCodec.request(snapshot: snapshot, turns: turns) {
        case .success(let value): request = value
        case .failure(let failure): return .failure(failure)
        }
        do {
            let response = try await transport.perform(
                request,
                responseByteLimit: APIChatLimits.responseBytes,
                timeoutSeconds: TimeInterval(APIChatLimits.sendTimeoutSeconds)
            )
            return APIChatCodec.reply(kind: snapshot.kind, response: response)
        } catch {
            return .failure(Self.failure(for: error))
        }
    }

    func listModels(provider: AIProviderRecord, credential: String?) async -> Result<[AIModelDescriptor], APIChatFailure> {
        let request: URLRequest
        switch APIChatCodec.modelListRequest(provider: provider, credential: credential) {
        case .success(let value): request = value
        case .failure(let failure): return .failure(failure)
        }
        do {
            let response = try await transport.perform(
                request,
                responseByteLimit: APIChatLimits.modelListResponseBytes,
                timeoutSeconds: TimeInterval(APIChatLimits.modelListTimeoutSeconds)
            )
            return APIChatCodec.models(kind: provider.kind, response: response)
        } catch {
            return .failure(Self.failure(for: error))
        }
    }

    private static func failure(for error: Error) -> APIChatFailure {
        if let transport = error as? APIChatTransportError {
            switch transport {
            case .responseTooLarge: return .responseTooLarge
            case .redirectRefused, .invalidResponse: return .invalidResponse
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .timedOut: return .timeout
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost: return .offline
            case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: return .tlsFailure
            default: return .transportFailure("network")
            }
        }
        return .transportFailure("network")
    }
}
