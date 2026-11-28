import Foundation

/// Where a secure environment variable's value lives. Pane Actions slice 4.
///
/// `account` is the variable row's id as a lowercase UUID string. No value
/// ever appears in any attribute (the label carries the name and scope
/// only). `allowUserInteraction == false` everywhere Flightdeck reads
/// (coordinator decision, review finding 7): no Keychain call this app
/// makes may show a prompt, the spawn path (row V14) included.
///
/// **Deliberately no `allAccounts()`** (coordinator decision, the sweep
/// review defect): the orphan sweep visits only tombstoned accounts
/// (`EnvironmentVariableStore.loadTombstones()`), never the Keychain's own
/// list, so nothing in this app can enumerate a service's items at all.
/// `KeychainCallSiteScanTests.theSecureStoreCannotEnumerateTheKeychain`
/// keeps this protocol from growing it back.
@MainActor
protocol SecureValueStore: AnyObject {
    func read(account: String, allowUserInteraction: Bool) -> Result<String, SecureValueError>
    func write(account: String, value: String, label: String) throws
    func delete(account: String) throws
}

nonisolated enum SecureValueError: Error, Equatable, Sendable {
    case notFound
    case interactionRequired
    case denied(Int32)
    case unexpected(Int32)
}

/// The secure store under the test host (row V26: tests never touch the
/// real Keychain), and for tests. Process memory only.
@MainActor
final class InMemorySecureValueStore: SecureValueStore {
    private var items: [String: String] = [:]

    init() {}

    func read(account: String, allowUserInteraction: Bool) -> Result<String, SecureValueError> {
        guard let value = items[account] else { return .failure(.notFound) }
        return .success(value)
    }

    func write(account: String, value: String, label: String) throws {
        items[account] = value
    }

    func delete(account: String) throws {
        items.removeValue(forKey: account)
    }
}
