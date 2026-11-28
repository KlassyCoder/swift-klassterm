import Foundation

enum PaneRuntime: Identifiable {
    case terminal(PaneSession)
    case apiChat(APIChatSession)
    case unavailable(PaneRecord, String)

    var id: PaneID {
        switch self {
        case .terminal(let session): session.id
        case .apiChat(let session): session.id
        case .unavailable(let record, _): record.id
        }
    }

    var displayName: String {
        switch self {
        case .terminal(let session): session.displayName
        case .apiChat(let session): session.pane.displayName
        case .unavailable(let record, _): record.displayName
        }
    }

    var folderPath: String {
        switch self {
        case .terminal(let session): session.identity.folderPath
        case .apiChat(let session): session.pane.folderPath
        case .unavailable(let record, _): record.folderPath
        }
    }

    var kind: PaneKind {
        switch self {
        case .terminal: .terminal
        case .apiChat: .apiChat
        case .unavailable(_, let reason): .unsupported(reason)
        }
    }
}
