import Foundation
import LocalAuthentication
import Security

/// The login-keychain `SecureValueStore`: generic-password items under
/// `service`, one per secure variable. Pane Actions slice 4.
///
/// This must be the ONLY file in the app that calls the Security
/// framework's item functions (`KeychainCallSiteScanTests`), and no test
/// file may construct it (row V26). Uses the login keychain (the default
/// for a generic-password item with no `kSecUseDataProtectionKeychain`
/// attribute), not the data-protection keychain, which needs an entitlement
/// this app does not carry.
///
/// **Coordinator decision (review finding 7): no Keychain call this app
/// makes may ever show a prompt.** Every query - read, write, and delete
/// alike - carries `kSecUseAuthenticationContext` set to an `LAContext`
/// whose `interactionNotAllowed` is `true`, and never the deprecated
/// `kSecUseAuthenticationUI`/`kSecUseAuthenticationUIFail` pair (deprecated
/// since macOS 11). `allowUserInteraction` is still threaded through
/// `read(account:allowUserInteraction:)` for `SecureValueStore` conformance
/// and for `KeychainQueryTests`' call shape, but every query this store
/// builds refuses interaction unconditionally - there is no caller anywhere
/// in this app, after this decision, that is allowed to ask for a prompt.
///
/// **Measured 2026-09-23, standalone probe: `SecItemAdd`/`SecItemUpdate`/
/// `SecItemCopyMatching`/`SecItemDelete` all accept `kSecUseAuthenticationContext`
/// on a legacy (non-data-protection) login-keychain item - it is not
/// silently ignored there.** But per `SecItem.h`/`LAContext.h`,
/// `interactionNotAllowed` is documented to suppress UI only for
/// data-protection-keychain items; for a legacy item it governs the
/// `LAContext`'s OWN authentication (irrelevant here, since these queries
/// never call `LAContext.evaluatePolicy`), not whether `Security.framework`
/// itself may prompt for that item's ACL. **Accepted as a coordinator
/// decision, verified manually, not closed by a test**: a legacy item whose
/// access control list excludes Flightdeck - for example after a Developer
/// ID re-signing that changed its designated requirement - can still show a
/// system prompt despite this context, because the ACL check happens before
/// `interactionNotAllowed` would apply to it. `MP-V3` (manual verification)
/// is what actually exercises this path; nothing here can.
@MainActor
final class KeychainSecureValueStore: SecureValueStore {
    let service: String

    init(service: String) {
        self.service = service
    }

    // MARK: - Pure query builders (review finding 7)

    /// A fresh, non-interactive `LAContext` for `kSecUseAuthenticationContext`.
    /// A new instance per query, never shared or cached: `LAContext` is not
    /// documented as safe to reuse across independent Keychain calls.
    private nonisolated static func nonInteractiveContext() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    /// The read query: the generic-password class, service and account, one
    /// item's data, and the no-interaction context. `allowUserInteraction`
    /// is accepted for the protocol's shape but never changes the query -
    /// see this type's own header comment.
    nonisolated static func readQuery(service: String, account: String, allowUserInteraction: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: nonInteractiveContext(),
        ]
    }

    /// The write (add) query: the item's identity, its value as UTF-8 data,
    /// the label (never the value), and the no-interaction context.
    nonisolated static func writeQuery(service: String, account: String, value: String, label: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(value.utf8),
            kSecAttrLabel as String: label,
            kSecUseAuthenticationContext as String: nonInteractiveContext(),
        ]
    }

    /// The delete (and update-search) query: the item's identity only, no
    /// data attributes, and the no-interaction context. Naming the account
    /// is load-bearing - without it this would match and delete or update
    /// every item of the service.
    nonisolated static func deleteQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationContext as String: nonInteractiveContext(),
        ]
    }

    /// Not found, interaction required, the two denials (`SecAuthFailed`,
    /// `errSecUserCanceled`), and anything else as `.unexpected` carrying
    /// the status.
    nonisolated static func error(for status: OSStatus) -> SecureValueError {
        switch status {
        case errSecItemNotFound:
            return .notFound
        case errSecInteractionNotAllowed:
            return .interactionRequired
        case errSecAuthFailed, errSecUserCanceled:
            return .denied(status)
        default:
            return .unexpected(status)
        }
    }

    func read(account: String, allowUserInteraction: Bool) -> Result<String, SecureValueError> {
        let query = Self.readQuery(service: service, account: account, allowUserInteraction: allowUserInteraction)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else {
            return .failure(Self.error(for: status))
        }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            return .failure(.unexpected(status))
        }
        return .success(value)
    }

    /// Update-then-add, matching the sibling project's `KeychainStore`
    /// mechanics (plan section 1.7): `SecItemAdd` first; on
    /// `errSecDuplicateItem`, `SecItemUpdate` the existing item instead of
    /// failing.
    func write(account: String, value: String, label: String) throws {
        let addQuery = Self.writeQuery(service: service, account: account, value: value, label: label)
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }
        guard addStatus == errSecDuplicateItem else {
            throw Self.error(for: addStatus)
        }
        let searchQuery = Self.deleteQuery(service: service, account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrLabel as String: label,
        ]
        let updateStatus = SecItemUpdate(searchQuery as CFDictionary, attributes as CFDictionary)
        guard updateStatus == errSecSuccess else {
            throw Self.error(for: updateStatus)
        }
    }

    /// Idempotent: deleting an item that is already gone is not an error.
    func delete(account: String) throws {
        let query = Self.deleteQuery(service: service, account: account)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Self.error(for: status)
        }
    }
}
