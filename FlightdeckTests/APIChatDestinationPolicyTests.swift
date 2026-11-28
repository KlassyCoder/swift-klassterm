import Foundation
import Testing
@testable import Flightdeck

@Suite("API chat destination consent policy")
struct APIChatDestinationPolicyTests {
    /// DC-SP11 green-by-design value-shape guard. Production edit that makes
    /// this fail: store a credential, message, history, or other sensitive
    /// payload inside the consent value instead of only its destination and
    /// payload classification.
    @Test func consentValueContainsOnlyIdentityOriginAndPayloadClass() {
        let consent = APIChatDestinationConsent(
            id: UUID(),
            origin: APIChatOrigin(scheme: "https", host: "custom.example", effectivePort: 443),
            payloadClass: .conversationHistoryAndConfiguredCredential
        )
        let labels = Set(Mirror(reflecting: consent).children.compactMap(\.label))
        #expect(labels == ["id", "origin", "payloadClass"])
    }

    /// C24 / DC-SP1 / DC-SP12. Production edit that makes this fail: require
    /// custom consent for an exact official base, reject explicit default
    /// port 443, or include a trailing slash in normalized path identity.
    @Test(arguments: [
        (kind: AIProviderKind.openAICompatible, baseURL: "https://api.openai.com/v1", expectedPath: "/v1", expectedDisplay: "https://api.openai.com"),
        (kind: AIProviderKind.openAICompatible, baseURL: "https://api.openai.com:443/v1/", expectedPath: "/v1", expectedDisplay: "https://api.openai.com"),
        (kind: AIProviderKind.anthropic, baseURL: "https://api.anthropic.com", expectedPath: "", expectedDisplay: "https://api.anthropic.com"),
        (kind: AIProviderKind.anthropic, baseURL: "https://api.anthropic.com:443/", expectedPath: "/", expectedDisplay: "https://api.anthropic.com"),
    ])
    func exactOfficialDestinationsRemainDirectPermits(
        kind: AIProviderKind,
        baseURL: String,
        expectedPath: String,
        expectedDisplay: String
    ) throws {
        let endpoint: AIProviderEndpoint
        switch AIProviderEndpoint.parse(kind: kind, baseURL: baseURL) {
        case .success(let parsed): endpoint = parsed
        case .failure(let error):
            Issue.record("premise: official endpoint did not parse: \(error)")
            return
        }
        #expect(endpoint.baseURL.path == expectedPath, "premise: normalized path drifted")

        let classification = APIChatDestinationPolicy.classify(kind: kind, endpoint: endpoint)
        let origin: APIChatOrigin
        switch (kind, classification) {
        case (.openAICompatible, .officialOpenAI(let value)):
            origin = value
        case (.anthropic, .officialAnthropic(let value)):
            origin = value
        default:
            Issue.record("exact official destination was not classified official: \(String(describing: classification))")
            return
        }
        #expect(origin.scheme == "https")
        #expect(origin.effectivePort == 443)
        #expect(origin.displayName == expectedDisplay)
    }

    /// C25 / DC-SP1. Production edit that makes this fail: use a suffix host
    /// check, ignore scheme/port/path/provider kind, or treat loopback as an
    /// official destination that may receive payload without consent.
    @Test(arguments: [
        (kind: AIProviderKind.openAICompatible, baseURL: "https://api.openai.com.evil.example/v1", loopback: false, display: "https://api.openai.com.evil.example"),
        (kind: AIProviderKind.openAICompatible, baseURL: "https://api.openai.com:444/v1", loopback: false, display: "https://api.openai.com:444"),
        (kind: AIProviderKind.openAICompatible, baseURL: "http://api.openai.com/v1", loopback: false, display: "http://api.openai.com"),
        (kind: AIProviderKind.openAICompatible, baseURL: "https://api.openai.com/proxy/v1", loopback: false, display: "https://api.openai.com"),
        (kind: AIProviderKind.anthropic, baseURL: "https://api.anthropic.com/v1", loopback: false, display: "https://api.anthropic.com"),
        (kind: AIProviderKind.openAICompatible, baseURL: "https://api.openai.com./v1", loopback: false, display: "https://api.openai.com."),
        (kind: AIProviderKind.openAICompatible, baseURL: "http://localhost:1234/v1", loopback: true, display: "http://localhost:1234"),
        (kind: AIProviderKind.openAICompatible, baseURL: "https://127.0.0.1/v1", loopback: true, display: "https://127.0.0.1"),
        (kind: AIProviderKind.openAICompatible, baseURL: "http://127.42.3.9:8080/v1", loopback: true, display: "http://127.42.3.9:8080"),
        (kind: AIProviderKind.openAICompatible, baseURL: "http://[::1]:1234/v1", loopback: true, display: "http://[::1]:1234"),
        (kind: AIProviderKind.anthropic, baseURL: "https://api.openai.com/v1", loopback: false, display: "https://api.openai.com"),
    ])
    func officialLookingAndLoopbackDestinationsRemainCustom(
        kind: AIProviderKind,
        baseURL: String,
        loopback: Bool,
        display: String
    ) {
        let endpoint: AIProviderEndpoint
        switch AIProviderEndpoint.parse(kind: kind, baseURL: baseURL) {
        case .success(let parsed): endpoint = parsed
        case .failure(let error):
            Issue.record("premise: custom endpoint did not parse: \(error)")
            return
        }
        let components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)
        #expect(components?.host != nil, "premise: custom endpoint has no normalized host")

        guard case .custom(let origin, let classifiedLoopback) = APIChatDestinationPolicy.classify(kind: kind, endpoint: endpoint) else {
            Issue.record("custom destination was not classified custom")
            return
        }
        #expect(classifiedLoopback == loopback)
        #expect(origin.displayName == display)
        #expect(!origin.displayName.contains(endpoint.baseURL.path))
    }
}
