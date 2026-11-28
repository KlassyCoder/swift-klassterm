import Foundation
import Testing
@testable import Flightdeck

@Suite("API chat codecs")
struct APIChatCodecTests {
    private static let paneID = PaneID(UUID(uuidString: "11111111-2222-3333-4444-555555555555") ?? UUID())
    private static let providerID = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee") ?? UUID()

    /// Amendment 8 allocation measurement using the real codec and encoder.
    /// Production edit that makes this fail: permit an escaping-heavy body
    /// above the wire cap or exceed the derived 32 MiB encoder ceiling.
    @Test func escapingHeavyMaximumIsMeasuredAndRefusedBeforeTransport() async throws {
        let snapshot = try Self.snapshot(kind: .openAICompatible, base: "https://example.com/v1", credential: nil, model: "m")
        let assistant = String(repeating: "\u{0001}", count: APIChatLimits.requestSourceBytes - 3)
        let complete = APIChatTurnRecord(paneId: Self.paneID, ordinal: 0, userText: "u",
                                         assistantText: assistant, assistantBytes: assistant.utf8.count,
                                         state: .complete, providerNameAtSend: "Provider", modelAtSend: "m")
        let sourceBytes = snapshot.model.utf8.count + complete.userText.utf8.count + assistant.utf8.count + 1
        try #require(sourceBytes == APIChatLimits.requestSourceBytes)
        var encodedBytes = 0
        let start = ProcessInfo.processInfo.systemUptime
        let result = APIChatCodec.request(snapshot: snapshot, completedTurns: [complete], pendingUserText: "p") { body in
            let data = try JSONSerialization.data(withJSONObject: body)
            encodedBytes = data.count
            return data
        }
        let durationMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
        print("API_CHAT_COST source=\(sourceBytes) encoded=\(encodedBytes) milliseconds=\(durationMs)")
        #expect(encodedBytes > APIChatLimits.encodedRequestBytes)
        #expect(encodedBytes <= APIChatLimits.encoderTemporaryOutputBytes)
        #expect(result == .failure(.requestTooLarge))

        let client = APIChatClient(transport: BoundedURLSessionChatTransport())
        let actorResult = await client.prepare(snapshot: snapshot, completedTurns: [complete], pendingUserText: "p")
        guard case .failure(.requestTooLarge) = actorResult else {
            Issue.record("actor preparation accepted an oversized wire body")
            return
        }
    }

    /// Amendment 8 F1 exact source boundary. Production edit that makes this
    /// fail: count after encoding, omit a dynamic field from the source sum,
    /// or make the 4 MiB source boundary exclusive.
    @Test func exactRequestSourceCapReachesTheInjectedEncoderOnce() throws {
        let snapshot = try Self.snapshot(
            kind: .openAICompatible,
            base: "https://example.com/v1",
            credential: nil,
            model: "m"
        )
        let pending = "p"
        let assistant = String(
            repeating: "a",
            count: APIChatLimits.requestSourceBytes
                - snapshot.model.utf8.count
                - 1
                - pending.utf8.count
        )
        let completed = APIChatTurnRecord(
            paneId: Self.paneID,
            ordinal: 0,
            userText: "u",
            assistantText: assistant,
            assistantBytes: assistant.utf8.count,
            state: .complete,
            providerNameAtSend: "Provider",
            modelAtSend: "m"
        )
        let sourceBytes = snapshot.model.utf8.count
            + completed.userText.utf8.count
            + assistant.utf8.count
            + pending.utf8.count
        try #require(sourceBytes == 4_194_304, "premise: exact source fixture drifted")
        var encoderCalls = 0

        let result = APIChatCodec.request(
            snapshot: snapshot,
            completedTurns: [completed],
            pendingUserText: pending
        ) { _ in
            encoderCalls += 1
            return Data("{}".utf8)
        }

        #expect(encoderCalls == 1)
        guard case .success = result else {
            Issue.record("exact-cap source did not produce the injected encoder's bounded request")
            return
        }
    }

    /// Amendment 8 F1 cap-plus-one refusal. Production edit that makes this
    /// fail: invoke Foundation encoding before validating the source sum or
    /// count String characters instead of UTF-8 bytes.
    @Test func requestSourceCapPlusOneRefusesBeforeTheInjectedEncoder() throws {
        let snapshot = try Self.snapshot(
            kind: .openAICompatible,
            base: "https://example.com/v1",
            credential: nil,
            model: "m"
        )
        let pending = "p"
        let assistant = String(
            repeating: "a",
            count: APIChatLimits.requestSourceBytes
                - snapshot.model.utf8.count
                - 1
                - pending.utf8.count
                + 1
        )
        let completed = APIChatTurnRecord(
            paneId: Self.paneID,
            ordinal: 0,
            userText: "u",
            assistantText: assistant,
            assistantBytes: assistant.utf8.count,
            state: .complete,
            providerNameAtSend: "Provider",
            modelAtSend: "m"
        )
        let sourceBytes = snapshot.model.utf8.count
            + completed.userText.utf8.count
            + assistant.utf8.count
            + pending.utf8.count
        try #require(sourceBytes == 4_194_305, "premise: cap-plus-one source fixture drifted")
        var encoderCalls = 0

        let result = APIChatCodec.request(
            snapshot: snapshot,
            completedTurns: [completed],
            pendingUserText: pending
        ) { _ in
            encoderCalls += 1
            return Data("{}".utf8)
        }

        #expect(result == .failure(.requestTooLarge))
        #expect(encoderCalls == 0)
    }

    /// Amendment 9 A9-R12 codec reader. Production edit that makes this fail:
    /// change `snapshot.systemPrompt?.utf8.count` to `.count` in
    /// `APIChatRequestPreflight.validate`.
    @Test func systemPromptExactUTF8CapEncodesAndMultibyteCapRefusesBeforeEncoding() throws {
        let exactPrompt = String(repeating: "s", count: 65_536)
        let overPrompt = String(repeating: "é", count: 65_536)
        try #require(exactPrompt.count == APIChatLimits.systemPromptBytes)
        try #require(exactPrompt.utf8.count == APIChatLimits.systemPromptBytes)
        try #require(overPrompt.count == APIChatLimits.systemPromptBytes)
        try #require(overPrompt.utf8.count == APIChatLimits.systemPromptBytes * 2)
        let exactSnapshot = try Self.snapshot(
            kind: .openAICompatible,
            base: "https://example.com/v1",
            credential: nil,
            model: "m",
            system: exactPrompt
        )
        let overSnapshot = try Self.snapshot(
            kind: .openAICompatible,
            base: "https://example.com/v1",
            credential: nil,
            model: "m",
            system: overPrompt
        )
        var exactEncoderCalls = 0
        var overEncoderCalls = 0

        #expect(APIChatRequestPreflight.validate(
            snapshot: exactSnapshot, completedTurns: [], pendingUserText: "p"
        ) == .success(exactSnapshot.model.utf8.count + exactPrompt.utf8.count + 1))
        #expect(APIChatRequestPreflight.validate(
            snapshot: overSnapshot, completedTurns: [], pendingUserText: "p"
        ) == .failure(.requestTooLarge))

        let exactResult = APIChatCodec.request(
            snapshot: exactSnapshot,
            completedTurns: [],
            pendingUserText: "p"
        ) { _ in
            exactEncoderCalls += 1
            return Data("{}".utf8)
        }
        let overResult = APIChatCodec.request(
            snapshot: overSnapshot,
            completedTurns: [],
            pendingUserText: "p"
        ) { _ in
            overEncoderCalls += 1
            return Data("{}".utf8)
        }

        guard case .success = exactResult else {
            Issue.record("exact-cap system prompt did not reach the encoder")
            return
        }
        #expect(exactEncoderCalls == 1)
        #expect(overResult == .failure(.requestTooLarge))
        #expect(overEncoderCalls == 0)
    }

    /// OpenAI and LM Studio share one exact wire codec (SP25 request half). Production edit that
    /// makes this fail: use the provider default model, omit a completed
    /// assistant turn, duplicate the pending user, or serialize folder data.
    @Test func openAIRequestCarriesTheSelectedConversationExactlyOnce() throws {
        let snapshot = try Self.snapshot(
            kind: .openAICompatible,
            base: "http://localhost:1234/v1",
            credential: nil,
            model: "selected-model",
            system: "system text",
            maxTokens: 77
        )
        let request = try #require(Self.request(snapshot: snapshot, turns: Self.conversation()))
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "http://localhost:1234/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)

        let object = try Self.jsonObject(request)
        #expect(object["model"] as? String == "selected-model")
        #expect(object["max_tokens"] as? Int == 77)
        #expect(object["stream"] as? Bool == false)
        let messages = try #require(object["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["system", "user", "assistant", "user"])
        #expect(messages.map { $0["content"] as? String } == ["system text", "first user", "first answer", "current user"])
        #expect(messages.filter { ($0["content"] as? String) == "current user" }.count == 1)
        let body = try #require(request.httpBody)
        let bodyText = try #require(String(data: body, encoding: .utf8))
        #expect(!bodyText.contains("/private/project-folder"))
    }

    /// OpenAI optional authentication over plain HTTP. Production edit that
    /// makes this fail: emit an empty Authorization header for a keyless
    /// provider, or refuse a credential over non-loopback HTTP (the
    /// loopback-only rule was deliberately removed 2026-09-25 so LAN providers
    /// with a key work; per-origin consent is still the gate).
    @Test func openAIAuthenticationIsOptionalAndSentOverAnyHTTPHost() throws {
        let keyless = try Self.snapshot(kind: .openAICompatible, base: "http://192.168.1.20:1234/v1", credential: nil)
        let permitted = try #require(Self.request(snapshot: keyless, turns: Self.pendingOnly()))
        #expect(permitted.value(forHTTPHeaderField: "Authorization") == nil)

        let lan = try Self.snapshot(kind: .openAICompatible, base: "http://192.168.1.20:1234/v1", credential: "secret")
        let lanRequest = try #require(Self.request(snapshot: lan, turns: Self.pendingOnly()))
        #expect(lanRequest.value(forHTTPHeaderField: "Authorization") == "Bearer secret")

        let secure = try Self.snapshot(kind: .openAICompatible, base: "https://example.com/v1", credential: "secret")
        let secureRequest = try #require(Self.request(snapshot: secure, turns: Self.pendingOnly()))
        #expect(secureRequest.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    /// Credentialed plain-HTTP domain hosts, chat and model list. Production
    /// edit that makes this fail: reintroduce a scheme or loopback check on
    /// either request builder.
    @Test func credentialedHTTPDomainHostFormsChatAndModelListRequests() throws {
        let domainBase = "http://ai-box.lan:1234/v1"
        let snapshot = try Self.snapshot(kind: .openAICompatible, base: domainBase, credential: "secret")
        let request = try #require(Self.request(snapshot: snapshot, turns: Self.pendingOnly()))
        #expect(request.url?.host == "ai-box.lan")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")

        let provider = AIProviderRecord(
            name: "LAN",
            kind: .openAICompatible,
            baseURL: domainBase,
            defaultModel: "model"
        )
        guard case .success(let list) = APIChatCodec.modelListRequest(provider: provider, credential: "secret") else {
            Issue.record("credentialed HTTP domain host did not form a model-list request")
            return
        }
        #expect(list.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    /// Anthropic's required-key request shape. Production edit that makes
    /// this fail: send a system role in `messages`, omit `max_tokens`, or
    /// emit an empty `x-api-key` instead of refusing.
    @Test func anthropicUsesTopLevelSystemAndRequiredHeaders() throws {
        let missing = try Self.snapshot(kind: .anthropic, base: "https://api.anthropic.com", credential: nil, maxTokens: 4_096)
        #expect(Self.requestFailure(snapshot: missing, turns: Self.pendingOnly()) == .credentialRejected)

        let snapshot = try Self.snapshot(
            kind: .anthropic,
            base: "https://api.anthropic.com",
            credential: "anthropic-secret",
            model: "claude-model",
            system: "system text",
            maxTokens: 4_096
        )
        let request = try #require(Self.request(snapshot: snapshot, turns: Self.conversation()))
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "anthropic-secret")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
        let object = try Self.jsonObject(request)
        #expect(object["system"] as? String == "system text")
        #expect(object["max_tokens"] as? Int == 4_096)
        let messages = try #require(object["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "user"])
        #expect(!messages.contains { ($0["role"] as? String) == "system" })
    }

    /// C1/C2 anonymous Anthropic discovery. Production edit that makes this
    /// fail: require a credential before forming the anonymous model-list
    /// probe, emit an empty API-key header, or omit Anthropic's version header.
    @Test func anthropicModelListRequestCanProbeAnonymouslyWithoutAPIKeyHeader() throws {
        let provider = AIProviderRecord(
            name: "Custom Anthropic",
            kind: .anthropic,
            baseURL: "https://custom.example",
            defaultModel: "claude-model",
            maxOutputTokens: 4_096
        )
        let request: URLRequest?
        switch APIChatCodec.modelListRequest(provider: provider, credential: nil) {
        case .success(let value): request = value
        case .failure: request = nil
        }
        let anonymous = try #require(request, "anonymous Anthropic discovery must form a request")

        #expect(anonymous.url?.absoluteString == "https://custom.example/v1/models")
        #expect(anonymous.value(forHTTPHeaderField: "x-api-key") == nil)
        #expect(anonymous.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
    }

    /// R21 / SP12 strict whole-data parsing. Production edit that makes this
    /// fail: decode only a valid JSON prefix or accept an empty reply.
    @Test func replyParsersPermitWhitespaceAndRejectTrailingJunk() {
        let openAI = Data(#"{"choices":[{"message":{"content":"answer"}}]}"#.utf8)
        let anthropic = Data(#"{"content":[{"type":"text","text":"one"},{"type":"tool_use","id":"x"},{"type":"text","text":"two"}]}"#.utf8)

        #expect(Self.reply(.openAICompatible, openAI)?.text == "answer")
        #expect(Self.reply(.openAICompatible, openAI + Data(" \n\t".utf8))?.text == "answer")
        #expect(Self.replyFailure(.openAICompatible, openAI + Data("x".utf8)) == .invalidResponse)
        #expect(Self.replyFailure(.openAICompatible, Data(#"{"choices":[]}"#.utf8)) == .invalidResponse)

        #expect(Self.reply(.anthropic, anthropic)?.text == "onetwo")
        #expect(Self.replyFailure(.anthropic, Data(#"{"content":[]}"#.utf8)) == .invalidResponse)
    }

    /// R21 / SP12 model-list matrix. Production edit that makes this fail:
    /// restore a combined parse/count guard, decode only a valid prefix, or
    /// classify a missing or wrong-shaped `data` member as count overflow.
    @Test func modelListParsersPermitWhitespaceRejectJunkAndClassifyMalformedShapes() {
        let complete = Data(#"{"data":[{"id":"m"}]}"#.utf8)
        let trailingWhitespace = complete + Data(" \n\t".utf8)
        let malformed: [Data] = [
            complete + Data("x".utf8),
            Data("{".utf8),
            Data("{}".utf8),
            Data(#"{"data":{}}"#.utf8),
            Data("[]".utf8),
        ]

        for kind in [AIProviderKind.openAICompatible, .anthropic] {
            #expect(Self.models(kind, .init(statusCode: 200, data: complete)).map(\.id) == ["m"])
            #expect(Self.models(kind, .init(statusCode: 200, data: trailingWhitespace)).map(\.id) == ["m"])
            for data in malformed {
                #expect(Self.modelsFailure(kind, .init(statusCode: 200, data: data)) == .invalidResponse)
            }
        }
    }

    /// R20 category separation. Production edit that makes this fail:
    /// classify 1,001 well-formed descriptors as an invalid body, or route a
    /// valid model-list body over the byte cap through `.tooManyModels`.
    @Test func modelListCapsHaveDistinctFailureCategories() throws {
        let tooManyJSON = "{\"data\":[" + Array(repeating: "{\"id\":\"m\"}", count: 1_001).joined(separator: ",") + "]}"
        let tooMany = APIChatHTTPResponse(statusCode: 200, data: Data(tooManyJSON.utf8))
        #expect(Self.modelsFailure(.openAICompatible, tooMany) == .tooManyModels)

        let complete = Data(#"{"data":[{"id":"m"}]}"#.utf8)
        let overByteLimit = 2_097_153
        try #require(complete.count < overByteLimit, "fixture premise: the complete JSON leaves room for whitespace padding")
        let overBytes = complete + Data(repeating: 0x20, count: overByteLimit - complete.count)
        try #require(overBytes.count == overByteLimit)
        #expect(Self.modelsFailure(.openAICompatible, .init(statusCode: 200, data: overBytes)) == .responseTooLarge)
    }

    /// R4/R5/R9/R17 status mapping. Production edit that makes this fail:
    /// return success for 401/403/408/413/429 or expose a raw error body.
    @Test func nonSuccessStatusesMapToBoundedCategories() {
        let secretBody = Data("credential-secret and private prompt".utf8)
        #expect(Self.replyFailure(.openAICompatible, .init(statusCode: 401, data: secretBody)) == .credentialRejected)
        #expect(Self.replyFailure(.openAICompatible, .init(statusCode: 403, data: secretBody)) == .credentialRejected)
        #expect(Self.replyFailure(.openAICompatible, .init(statusCode: 408, data: secretBody)) == .timeout)
        #expect(Self.replyFailure(.openAICompatible, .init(statusCode: 413, data: secretBody)) == .contextTooLarge)
        #expect(Self.replyFailure(.openAICompatible, .init(statusCode: 429, data: secretBody)) == .rateLimited)
        #expect(Self.replyFailure(.openAICompatible, .init(statusCode: 500, data: secretBody)) == .remoteFailure(500))
    }

    /// R20 model-list shapes and field validation. Production edit that
    /// makes this fail: drop an approved wire shape or accept an overlong id.
    @Test func modelListsUseReviewedShapesAndRejectWholeInvalidLists() {
        let openAI = APIChatHTTPResponse(statusCode: 200, data: Data(#"{"data":[{"id":"model-a"},{"id":"model-b"}]}"#.utf8))
        #expect(Self.models(.openAICompatible, openAI).map(\.id) == ["model-a", "model-b"])

        let anthropic = APIChatHTTPResponse(statusCode: 200, data: Data(#"{"data":[{"id":"claude-a","display_name":"Claude A"}]}"#.utf8))
        #expect(Self.models(.anthropic, anthropic) == [AIModelDescriptor(id: "claude-a", displayName: "Claude A")])

        let longID = String(repeating: "m", count: 513)
        let longJSON = "{\"data\":[{\"id\":\"\(longID)\"}]}"
        #expect(Self.modelsFailure(.openAICompatible, .init(statusCode: 200, data: Data(longJSON.utf8))) == .invalidResponse)
    }

    private static func snapshot(
        kind: AIProviderKind,
        base: String,
        credential: String?,
        model: String = "model",
        system: String? = nil,
        maxTokens: Int? = nil
    ) throws -> APIChatSendSnapshot {
        let url = try #require(URL(string: base))
        return APIChatSendSnapshot(
            paneID: paneID,
            providerID: providerID,
            providerName: "Provider",
            kind: kind,
            endpoint: AIProviderEndpoint(baseURL: url),
            credential: credential,
            model: model,
            systemPrompt: system,
            maxOutputTokens: maxTokens
        )
    }

    private static func conversation() -> [APIChatTurnRecord] {
        [
            APIChatTurnRecord(paneId: paneID, ordinal: 0, userText: "first user", assistantText: "first answer", assistantBytes: 12, state: .complete, providerNameAtSend: "Provider", modelAtSend: "old-model"),
            APIChatTurnRecord(paneId: paneID, ordinal: 1, userText: "current user", state: .pending, providerNameAtSend: "Provider", modelAtSend: "selected-model"),
        ]
    }

    private static func pendingOnly() -> [APIChatTurnRecord] {
        [APIChatTurnRecord(paneId: paneID, ordinal: 0, userText: "current user", state: .pending, providerNameAtSend: "Provider", modelAtSend: "model")]
    }

    private static func request(snapshot: APIChatSendSnapshot, turns: [APIChatTurnRecord]) -> URLRequest? {
        guard case .success(let value) = APIChatCodec.request(snapshot: snapshot, turns: turns) else { return nil }
        return value
    }

    private static func requestFailure(snapshot: APIChatSendSnapshot, turns: [APIChatTurnRecord]) -> APIChatFailure? {
        guard case .failure(let value) = APIChatCodec.request(snapshot: snapshot, turns: turns) else { return nil }
        return value
    }

    private static func jsonObject(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func reply(_ kind: AIProviderKind, _ data: Data) -> APIChatReply? {
        reply(kind, APIChatHTTPResponse(statusCode: 200, data: data))
    }

    private static func reply(_ kind: AIProviderKind, _ response: APIChatHTTPResponse) -> APIChatReply? {
        guard case .success(let value) = APIChatCodec.reply(kind: kind, response: response) else { return nil }
        return value
    }

    private static func replyFailure(_ kind: AIProviderKind, _ data: Data) -> APIChatFailure? {
        replyFailure(kind, APIChatHTTPResponse(statusCode: 200, data: data))
    }

    private static func replyFailure(_ kind: AIProviderKind, _ response: APIChatHTTPResponse) -> APIChatFailure? {
        guard case .failure(let value) = APIChatCodec.reply(kind: kind, response: response) else { return nil }
        return value
    }

    private static func models(_ kind: AIProviderKind, _ response: APIChatHTTPResponse) -> [AIModelDescriptor] {
        guard case .success(let value) = APIChatCodec.models(kind: kind, response: response) else { return [] }
        return value
    }

    private static func modelsFailure(_ kind: AIProviderKind, _ response: APIChatHTTPResponse) -> APIChatFailure? {
        guard case .failure(let value) = APIChatCodec.models(kind: kind, response: response) else { return nil }
        return value
    }
}
