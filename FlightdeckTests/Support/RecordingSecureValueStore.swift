import Foundation
@testable import Flightdeck

@MainActor
final class RecordingSecureValueStore: SecureValueStore {
    struct Write: Equatable {
        let account: String
        let value: String
        let label: String
    }

    var items: [String: String]
    private(set) var reads: [(account: String, allowUserInteraction: Bool)] = []
    private(set) var writes: [Write] = []
    private(set) var deletes: [String] = []
    var readFailures: [String: SecureValueError] = [:]
    var writeError: SecureValueError?
    var deleteError: SecureValueError?

    init(items: [String: String] = [:]) {
        self.items = items
    }

    func read(account: String, allowUserInteraction: Bool) -> Result<String, SecureValueError> {
        reads.append((account, allowUserInteraction))
        if let failure = readFailures[account] { return .failure(failure) }
        guard let value = items[account] else { return .failure(.notFound) }
        return .success(value)
    }

    func write(account: String, value: String, label: String) throws {
        writes.append(Write(account: account, value: value, label: label))
        if let writeError { throw writeError }
        items[account] = value
    }

    func delete(account: String) throws {
        deletes.append(account)
        if let deleteError { throw deleteError }
        guard items.removeValue(forKey: account) != nil else { throw SecureValueError.notFound }
    }
}
