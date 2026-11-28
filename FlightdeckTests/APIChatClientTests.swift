import Foundation
import Testing
@testable import Flightdeck

@Suite("API chat client network policy")
struct APIChatClientTests {
    /// SP26. Production edit that makes this fail: omit or swap the reviewed
    /// send/listing deadlines, or transpose either deadline with the
    /// operation's independently reviewed response-byte cap.
    @Test func clientPassesDifferentReviewedTimeoutsForSendAndModelListing() async throws {
        let sendResponse = APIChatHTTPResponse(
            statusCode: 200,
            data: Data(#"{"choices":[{"message":{"content":"answer"}}]}"#.utf8)
        )
        let listResponse = APIChatHTTPResponse(
            statusCode: 200,
            data: Data(#"{"data":[{"id":"model-a"}]}"#.utf8)
        )
        let transport = TimeoutRecordingTransport(responses: [sendResponse, listResponse])
        let client = APIChatClient(transport: transport)
        let baseURL = try #require(URL(string: "https://example.com/v1"))
        let paneID = PaneID()
        let providerID = UUID()
        let snapshot = APIChatSendSnapshot(
            paneID: paneID,
            providerID: providerID,
            providerName: "Provider",
            kind: .openAICompatible,
            endpoint: AIProviderEndpoint(baseURL: baseURL),
            credential: nil,
            model: "model-a"
        )
        let pending = APIChatTurnRecord(
            paneId: paneID,
            ordinal: 0,
            userText: "hello",
            providerNameAtSend: "Provider",
            modelAtSend: "model-a"
        )
        let provider = AIProviderRecord(
            id: providerID,
            name: "Provider",
            kind: .openAICompatible,
            baseURL: "https://example.com/v1",
            defaultModel: "model-a"
        )

        let sendResult = await client.send(snapshot: snapshot, turns: [pending])
        let listResult = await client.listModels(provider: provider, credential: nil)
        #expect(sendResult == .success(APIChatReply(text: "answer")))
        #expect(listResult == .success([AIModelDescriptor(id: "model-a")]))

        let calls = await transport.recordedCalls()
        try #require(calls.count == 2, "premise: send and listing both reached the transport")
        let sendCall = try #require(calls.first)
        let listCall = try #require(calls.last)
        #expect(sendCall.responseByteLimit == 8_388_608)
        #expect(sendCall.timeoutSeconds == 120)
        #expect(listCall.responseByteLimit == 2_097_152)
        #expect(listCall.timeoutSeconds == 15)
    }

    /// C1/C2 anonymous Anthropic discovery through the real client. Production
    /// edit that makes this fail: short-circuit before transport, attach an
    /// empty API key, or drop the required version header on the anonymous call.
    @Test func clientSendsAnonymousAnthropicProbeWithVersionHeaderOnly() async throws {
        let listResponse = APIChatHTTPResponse(
            statusCode: 200,
            data: Data(#"{"data":[{"id":"claude-model"}]}"#.utf8)
        )
        let transport = TimeoutRecordingTransport(responses: [listResponse])
        let client = APIChatClient(transport: transport)
        let provider = AIProviderRecord(
            name: "Custom Anthropic",
            kind: .anthropic,
            baseURL: "https://custom.example",
            defaultModel: "claude-model",
            maxOutputTokens: 4_096
        )

        let result = await client.listModels(provider: provider, credential: nil)
        #expect(result == .success([AIModelDescriptor(id: "claude-model")]))
        let calls = await transport.recordedCalls()
        try #require(calls.count == 1, "premise: the anonymous probe reached transport")
        let call = try #require(calls.first)
        #expect(call.request.url?.absoluteString == "https://custom.example/v1/models")
        #expect(call.request.value(forHTTPHeaderField: "x-api-key") == nil)
        #expect(call.request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
    }
}

private actor TimeoutRecordingTransport: APIChatTransport {
    struct Call: Sendable {
        let request: URLRequest
        let responseByteLimit: Int
        let timeoutSeconds: TimeInterval
    }

    private var responses: [APIChatHTTPResponse]
    private var calls: [Call] = []

    init(responses: [APIChatHTTPResponse]) {
        self.responses = responses
    }

    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse {
        calls.append(Call(request: request, responseByteLimit: responseByteLimit, timeoutSeconds: timeoutSeconds))
        guard !responses.isEmpty else { throw APIChatTransportError.invalidResponse }
        return responses.removeFirst()
    }

    func recordedCalls() -> [Call] { calls }
}
