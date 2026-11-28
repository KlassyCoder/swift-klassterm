import Foundation

nonisolated struct APIChatSendSnapshot: Equatable, Sendable {
    let paneID: PaneID
    let providerID: UUID
    let providerName: String
    let kind: AIProviderKind
    let endpoint: AIProviderEndpoint
    let credential: String?
    let model: String
    let systemPrompt: String?
    let maxOutputTokens: Int?

    init(
        paneID: PaneID,
        providerID: UUID,
        providerName: String,
        kind: AIProviderKind,
        endpoint: AIProviderEndpoint,
        credential: String?,
        model: String,
        systemPrompt: String? = nil,
        maxOutputTokens: Int? = nil
    ) {
        self.paneID = paneID
        self.providerID = providerID
        self.providerName = providerName
        self.kind = kind
        self.endpoint = endpoint
        self.credential = credential
        self.model = model
        self.systemPrompt = systemPrompt
        self.maxOutputTokens = maxOutputTokens
    }
}

nonisolated struct APIChatHTTPResponse: Equatable, Sendable {
    let statusCode: Int
    let data: Data

    init(statusCode: Int, data: Data) {
        self.statusCode = statusCode
        self.data = data
    }
}

nonisolated struct APIChatReply: Equatable, Sendable {
    let text: String
}

nonisolated struct AIModelDescriptor: Equatable, Sendable {
    let id: String
    let displayName: String

    init(id: String, displayName: String? = nil) {
        self.id = id
        self.displayName = displayName ?? id
    }
}

nonisolated enum APIChatFailure: Error, Equatable, Sendable {
    case credentialRejected
    case contextTooLarge
    case rateLimited
    case responseTooLarge
    case invalidResponse
    case timeout
    case offline
    case tlsFailure
    case remoteFailure(Int)
    case transportFailure(String)
    case requestTooLarge
    case tooManyModels
}

typealias APIChatBodyEncoder = ([String: Any]) throws -> Data

nonisolated enum APIChatRequestPreflight {
    static func validate(snapshot: APIChatSendSnapshot, completedTurns: [APIChatTurnRecord], pendingUserText: String) -> Result<Int, APIChatFailure> {
        guard completedTurns.count < APIChatLimits.turnsPerPane,
              !snapshot.model.isEmpty,
              snapshot.model.utf8.count <= APIChatLimits.modelIdentifierBytes,
              pendingUserText.utf8.count <= APIChatLimits.userMessageBytes,
              (snapshot.systemPrompt?.utf8.count ?? 0) <= APIChatLimits.systemPromptBytes else {
            return .failure(.requestTooLarge)
        }
        var sourceBytes = 0
        func include(_ value: String) -> Bool {
            guard case .accepted(let next) = CheckedByteBudget.adding(
                current: sourceBytes, increment: value.utf8.count, limit: APIChatLimits.requestSourceBytes
            ) else { return false }
            sourceBytes = next
            return true
        }
        guard include(snapshot.model), include(snapshot.systemPrompt ?? ""), include(pendingUserText) else {
            return .failure(.requestTooLarge)
        }
        for turn in completedTurns {
            guard turn.state == .complete, let assistant = turn.assistantText else { return .failure(.invalidResponse) }
            guard turn.userText.utf8.count <= APIChatLimits.userMessageBytes,
                  include(turn.userText), include(assistant) else { return .failure(.requestTooLarge) }
        }
        return .success(sourceBytes)
    }
}

nonisolated enum APIChatCodec {
    static func request(
        snapshot: APIChatSendSnapshot,
        completedTurns: [APIChatTurnRecord],
        pendingUserText: String,
        encodeBody: APIChatBodyEncoder
    ) -> Result<URLRequest, APIChatFailure> {
        if case .failure(let failure) = APIChatRequestPreflight.validate(
            snapshot: snapshot, completedTurns: completedTurns, pendingUserText: pendingUserText
        ) { return .failure(failure) }
        switch snapshot.kind {
        case .openAICompatible:
            var messages: [[String: String]] = []
            if let system = snapshot.systemPrompt, !system.isEmpty { messages.append(["role": "system", "content": system]) }
            for turn in completedTurns {
                messages.append(["role": "user", "content": turn.userText])
                messages.append(["role": "assistant", "content": turn.assistantText ?? ""])
            }
            messages.append(["role": "user", "content": pendingUserText])
            var body: [String: Any] = ["model": snapshot.model, "messages": messages, "stream": false]
            if let max = snapshot.maxOutputTokens { body["max_tokens"] = max }
            return encodedRequest(url: snapshot.endpoint.appending(pathComponents: ["chat", "completions"]), headers: openAIHeaders(credential: snapshot.credential), body: body, encodeBody: encodeBody)
        case .anthropic:
            guard let credential = snapshot.credential, !credential.isEmpty,
                  let max = snapshot.maxOutputTokens else { return .failure(.credentialRejected) }
            var messages: [[String: String]] = []
            for turn in completedTurns {
                messages.append(["role": "user", "content": turn.userText])
                messages.append(["role": "assistant", "content": turn.assistantText ?? ""])
            }
            messages.append(["role": "user", "content": pendingUserText])
            var body: [String: Any] = ["model": snapshot.model, "messages": messages, "max_tokens": max, "stream": false]
            if let system = snapshot.systemPrompt, !system.isEmpty { body["system"] = system }
            return encodedRequest(url: snapshot.endpoint.appending(pathComponents: ["v1", "messages"]), headers: ["Content-Type": "application/json", "x-api-key": credential, "anthropic-version": "2023-06-01"], body: body, encodeBody: encodeBody)
        case .unsupported:
            return .failure(.invalidResponse)
        }
    }

    static func request(snapshot: APIChatSendSnapshot, turns: [APIChatTurnRecord]) -> Result<URLRequest, APIChatFailure> {
        let complete = turns.filter { $0.state == .complete }
        guard let pending = turns.last(where: { $0.state == .pending }) else { return .failure(.invalidResponse) }
        return request(snapshot: snapshot, completedTurns: complete, pendingUserText: pending.userText,
                       encodeBody: { try JSONSerialization.data(withJSONObject: $0) })
    }

    static func reply(kind: AIProviderKind, response: APIChatHTTPResponse) -> Result<APIChatReply, APIChatFailure> {
        guard (200...299).contains(response.statusCode) else { return .failure(statusFailure(response.statusCode)) }
        switch kind {
        case .openAICompatible:
            guard let object = jsonObject(response.data),
                  let choices = object["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let text = message["content"] as? String,
                  !text.isEmpty else { return .failure(.invalidResponse) }
            return .success(APIChatReply(text: text))
        case .anthropic:
            guard let object = jsonObject(response.data), let content = object["content"] as? [[String: Any]] else { return .failure(.invalidResponse) }
            let text = content.compactMap { item -> String? in item["type"] as? String == "text" ? item["text"] as? String : nil }.joined()
            return text.isEmpty ? .failure(.invalidResponse) : .success(APIChatReply(text: text))
        case .unsupported:
            return .failure(.invalidResponse)
        }
    }

    static func models(kind: AIProviderKind, response: APIChatHTTPResponse) -> Result<[AIModelDescriptor], APIChatFailure> {
        guard (200...299).contains(response.statusCode) else { return .failure(statusFailure(response.statusCode)) }
        guard response.data.count <= APIChatLimits.modelListResponseBytes else { return .failure(.responseTooLarge) }
        guard let object = jsonObject(response.data), let entries = object["data"] as? [[String: Any]] else { return .failure(.invalidResponse) }
        guard entries.count <= APIChatLimits.modelDescriptors else { return .failure(.tooManyModels) }
        var models: [AIModelDescriptor] = []
        for entry in entries {
            guard let id = entry["id"] as? String, !id.isEmpty, id.utf8.count <= APIChatLimits.modelDescriptorFieldBytes else { return .failure(.invalidResponse) }
            let display = entry["display_name"] as? String
            if let display, display.utf8.count > APIChatLimits.modelDescriptorFieldBytes { return .failure(.invalidResponse) }
            models.append(AIModelDescriptor(id: id, displayName: display))
        }
        return .success(models)
    }

    static func modelListRequest(provider: AIProviderRecord, credential: String?) -> Result<URLRequest, APIChatFailure> {
        guard case .unsupported = provider.kind else {
            guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: provider.kind, baseURL: provider.baseURL) else { return .failure(.invalidResponse) }
            switch provider.kind {
            case .openAICompatible:
                var request = URLRequest(url: endpoint.appending(pathComponents: ["models"]))
                request.httpMethod = "GET"
                for (name, value) in openAIHeaders(credential: credential) { request.setValue(value, forHTTPHeaderField: name) }
                return .success(request)
            case .anthropic:
                var request = URLRequest(url: endpoint.appending(pathComponents: ["v1", "models"]))
                request.httpMethod = "GET"
                if let credential, !credential.isEmpty {
                    request.setValue(credential, forHTTPHeaderField: "x-api-key")
                }
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                return .success(request)
            case .unsupported: return .failure(.invalidResponse)
            }
        }
        return .failure(.invalidResponse)
    }

    private static func encodedRequest(url: URL, headers: [String: String], body: [String: Any], encodeBody: APIChatBodyEncoder) -> Result<URLRequest, APIChatFailure> {
        guard JSONSerialization.isValidJSONObject(body), let data = try? encodeBody(body),
              data.count <= APIChatLimits.encoderTemporaryOutputBytes,
              data.count <= APIChatLimits.encodedRequestBytes else { return .failure(.requestTooLarge) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return .success(request)
    }

    private static func openAIHeaders(credential: String?) -> [String: String] {
        var headers = ["Content-Type": "application/json"]
        if let credential, !credential.isEmpty { headers["Authorization"] = "Bearer \(credential)" }
        return headers
    }

    private static func jsonObject(_ data: Data) -> [String: Any]? {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: []), let object = value as? [String: Any] else { return nil }
        return object
    }

    private static func statusFailure(_ status: Int) -> APIChatFailure {
        switch status {
        case 401, 403: .credentialRejected
        case 408: .timeout
        case 413: .contextTooLarge
        case 429: .rateLimited
        default: .remoteFailure(status)
        }
    }

}
