import Foundation

nonisolated struct APIChatOrigin: Equatable, Hashable, Sendable {
    let scheme: String
    let host: String
    let effectivePort: Int

    init(scheme: String, host: String, effectivePort: Int) {
        self.scheme = scheme.lowercased()
        self.host = Self.normalizedHost(host)
        self.effectivePort = effectivePort
    }

    var displayName: String {
        let renderedHost = host.contains(":") ? "[\(host)]" : host
        let defaultPort = scheme == "https" ? 443 : 80
        return effectivePort == defaultPort ? "\(scheme)://\(renderedHost)" : "\(scheme)://\(renderedHost):\(effectivePort)"
    }

    static func isLoopback(host: String) -> Bool {
        let normalized = normalizedHost(host)
        if normalized == "localhost" || normalized == "::1" { return true }
        let octets = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4,
              octets.allSatisfy({ !$0.isEmpty && ($0 == "0" || !$0.hasPrefix("0")) }),
              let first = UInt8(octets[0]), first == 127
        else { return false }
        return octets.dropFirst().allSatisfy { UInt8($0) != nil }
    }

    static func normalizedHost(_ host: String) -> String {
        let lower = host.lowercased()
        guard lower.count >= 2, lower.first == "[", lower.last == "]" else { return lower }
        return String(lower.dropFirst().dropLast())
    }
}

nonisolated enum APIChatDestinationClass: Equatable, Sendable {
    case officialOpenAI(APIChatOrigin)
    case officialAnthropic(APIChatOrigin)
    case custom(APIChatOrigin, isLoopback: Bool)
}

nonisolated enum APIChatPayloadClass: String, Equatable, Sendable {
    case modelDiscoveryCredential
    case conversationHistoryAndConfiguredCredential
}

nonisolated struct APIChatDestinationConsent: Identifiable, Equatable, Sendable {
    let id: UUID
    let origin: APIChatOrigin
    let payloadClass: APIChatPayloadClass
}

nonisolated enum APIChatActionResult: Equatable, Sendable {
    case started
    case consentRequired(APIChatDestinationConsent)
    case refused
}

nonisolated enum APIChatDestinationPolicy {
    static func classify(kind: AIProviderKind, endpoint: AIProviderEndpoint) -> APIChatDestinationClass? {
        guard let components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let rawHost = components.host, scheme == "http" || scheme == "https"
        else { return nil }
        let host = APIChatOrigin.normalizedHost(rawHost)
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        let origin = APIChatOrigin(scheme: scheme, host: host, effectivePort: port)
        let path = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if kind == .openAICompatible, scheme == "https", host == "api.openai.com", port == 443, path == ["v1"] {
            return .officialOpenAI(origin)
        }
        if kind == .anthropic, scheme == "https", host == "api.anthropic.com", port == 443, path.isEmpty {
            return .officialAnthropic(origin)
        }
        return .custom(origin, isLoopback: APIChatOrigin.isLoopback(host: host))
    }
}
