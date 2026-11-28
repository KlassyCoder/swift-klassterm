import Foundation
import Testing
@testable import Flightdeck

@Suite("AI provider endpoints")
struct AIProviderEndpointTests {
    /// OpenAI endpoint normalization. Production edit that makes this fail:
    /// append `v1` by string suffix or drop an existing path prefix.
    @Test func openAICompatiblePreservesPrefixesAndAppendsOneV1Component() throws {
        let plain = try #require(Self.endpoint(.openAICompatible, "https://api.openai.com"))
        let alreadyV1 = try #require(Self.endpoint(.openAICompatible, "https://api.openai.com/v1/"))
        let prefix = try #require(Self.endpoint(.openAICompatible, "http://localhost:1234/team/gateway"))

        #expect(plain.appending(pathComponents: ["chat", "completions"]).absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(alreadyV1.appending(pathComponents: ["models"]).absoluteString == "https://api.openai.com/v1/models")
        #expect(prefix.appending(pathComponents: ["models"]).absoluteString == "http://localhost:1234/team/gateway/v1/models")
    }

    /// Anthropic path construction. Production edit that makes this fail:
    /// reuse OpenAI normalization and create `/v1/v1/messages`.
    @Test func anthropicAppendsTheReviewedV1PathsExactlyOnce() throws {
        let root = try #require(Self.endpoint(.anthropic, "https://api.anthropic.com"))
        #expect(root.appending(pathComponents: ["v1", "messages"]).absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(root.appending(pathComponents: ["v1", "models"]).absoluteString == "https://api.anthropic.com/v1/models")
    }

    /// URL component refusals and permit. Production edit that makes this
    /// fail: accept userinfo, a query, a fragment, or a missing host.
    @Test func ambiguousOrCredentialBearingBaseURLsAreRefused() throws {
        try #require(Self.endpoint(.openAICompatible, "https://example.com") != nil, "permit premise: ordinary HTTPS URL")
        for text in [
            "https://user:pass@example.com",
            "https://example.com?tenant=one",
            "https://example.com#fragment",
            "https:///missing-host",
            "ftp://example.com",
            "https://example.com/%ZZ",
        ] {
            #expect(Self.failure(.openAICompatible, text) == .invalidURL, "expected refusal for \(text)")
        }
    }

    /// HTTP local-server permit and credentialed remote refusal. Production
    /// edit that makes this fail: require HTTPS for LM Studio, or send a
    /// credential over non-loopback plaintext HTTP.
    @Test func plaintextPolicyDistinguishesLoopbackFromRemoteCredentials() throws {
        let localhost = try #require(Self.endpoint(.openAICompatible, "http://localhost:1234"))
        let ipv4 = try #require(Self.endpoint(.openAICompatible, "http://127.8.9.10:1234"))
        let ipv6 = try #require(Self.endpoint(.openAICompatible, "http://[::1]:1234"))
        #expect(localhost.baseURL.host == "localhost")
        #expect(ipv4.baseURL.host == "127.8.9.10")
        #expect(ipv6.baseURL.host == "::1")

        // Endpoint syntax permits a keyless LAN endpoint. The codec test
        // pairs this with the refusal once a credential is present.
        #expect(Self.endpoint(.openAICompatible, "http://192.168.1.12:1234") != nil)
    }

    private static func endpoint(_ kind: AIProviderKind, _ text: String) -> AIProviderEndpoint? {
        guard case .success(let endpoint) = AIProviderEndpoint.parse(kind: kind, baseURL: text) else { return nil }
        return endpoint
    }

    private static func failure(_ kind: AIProviderKind, _ text: String) -> AIProviderValidationError? {
        guard case .failure(let failure) = AIProviderEndpoint.parse(kind: kind, baseURL: text) else { return nil }
        return failure
    }
}
