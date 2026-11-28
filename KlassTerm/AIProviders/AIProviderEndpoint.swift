import Foundation

nonisolated struct AIProviderEndpoint: Equatable, Sendable {
    let baseURL: URL

    static func parse(kind: AIProviderKind, baseURL: String) -> Result<AIProviderEndpoint, AIProviderValidationError> {
        guard case .unsupported = kind else {
            guard rawURLIsValid(baseURL), let components = URLComponents(string: baseURL),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  components.host != nil,
                  components.user == nil,
                  components.password == nil,
                  components.query == nil,
                  components.fragment == nil,
                  let parsed = components.url else { return .failure(.invalidURL) }
            var normalized = parsed
            if kind == .openAICompatible {
                let parts = components.path.split(separator: "/", omittingEmptySubsequences: true)
                if parts.last != "v1" { normalized.appendPathComponent("v1") }
            }
            return .success(AIProviderEndpoint(baseURL: normalized))
        }
        return .failure(.unsupportedKind)
    }

    private static func rawURLIsValid(_ value: String) -> Bool {
        guard let schemeEnd = value.range(of: "://"), schemeEnd.lowerBound != value.startIndex else { return false }
        let authorityAndRest = value[schemeEnd.upperBound...]
        let authority = authorityAndRest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard !authority.isEmpty else { return false }
        let bytes = Array(value.utf8)
        for index in bytes.indices where bytes[index] == 37 {
            guard index + 2 < bytes.count,
                  Self.isHex(bytes[index + 1]), Self.isHex(bytes[index + 2]) else { return false }
        }
        return true
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    func appending(pathComponents: [String]) -> URL {
        pathComponents.reduce(baseURL) { $0.appendingPathComponent($1) }
    }
}
