import Foundation

/// The durable kind of a pane. Unknown raw values remain representable so a
/// newer database can be opened without accidentally launching a terminal.
nonisolated enum PaneKind: Equatable, Sendable, Codable {
    case terminal
    case apiChat
    case unsupported(String)

    init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "terminal": self = .terminal
        case "apiChat": self = .apiChat
        default: self = .unsupported(rawValue)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .terminal: try container.encode("terminal")
        case .apiChat: try container.encode("apiChat")
        case .unsupported(let rawValue): try container.encode(rawValue)
        }
    }
}
