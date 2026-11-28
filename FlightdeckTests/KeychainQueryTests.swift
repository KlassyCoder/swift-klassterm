import Foundation
import LocalAuthentication
import Security
import Testing
@testable import Flightdeck

/// Pane Actions slice 4 review, finding 7: the Keychain store's queries are
/// pure dictionaries, built by static functions, so their content is
/// testable without touching the Keychain and without constructing the
/// store (row V26; `KeychainCallSiteScanTests` forbids that in tests).
///
/// **Coordinator decision: no Keychain call in Flightdeck may show a
/// prompt.** So every query, read, write and delete alike, carries
/// `kSecUseAuthenticationContext` set to an `LAContext` whose
/// `interactionNotAllowed` is `true`, and never the deprecated
/// `kSecUseAuthenticationUI` / `kSecUseAuthenticationUIFail` pair
/// (deprecated since macOS 11; coordinator decision 5).
///
/// **The builders are static, taking `service`, rather than the instance
/// methods the coordinator named:** a test may not construct the store, so
/// an instance method would be untestable here.
///
/// Expected OSStatus values are literals from `SecBase.h`
/// (`errSecItemNotFound` = -25300, `errSecInteractionNotAllowed` = -25308,
/// `errSecAuthFailed` = -25293, `errSecUserCanceled` = -128), each checked
/// against the SDK constant as a premise.
@MainActor
@Suite("Keychain query builders (Pane Actions slice 4 review)")
struct KeychainQueryTests {

    private static let service = "com.klassconcepts.Flightdeck.debug.environment"
    private static let account = "0000000a-0000-0000-0000-00000000000a"

    private static func string(_ query: [String: Any], _ key: CFString) -> String? {
        query[key as String] as? String
    }

    /// The no-prompt contract: an `LAContext` under
    /// `kSecUseAuthenticationContext` with `interactionNotAllowed == true`,
    /// and no deprecated `kSecUseAuthenticationUI` key at all.
    private static func refusesUI(_ query: [String: Any]) -> Bool {
        guard let context = query[kSecUseAuthenticationContext as String] as? LAContext else { return false }
        return context.interactionNotAllowed && query[kSecUseAuthenticationUI as String] == nil
    }

    /// **The read query** names the generic-password class, the service and
    /// the account, asks for the data (`kSecReturnData`) of one item, and
    /// refuses UI when interaction is not allowed.
    ///
    /// Production edit that makes this fail: drop the `LAContext` on the
    /// no-interaction path, or build it with `interactionNotAllowed` false;
    /// use the deprecated `kSecUseAuthenticationUIFail`; or omit the service (the read would match
    /// another app's item with the same account).
    @Test func theReadQueryRefusesUIAndNamesItsItem() {
        let query = KeychainSecureValueStore.readQuery(service: Self.service, account: Self.account, allowUserInteraction: false)

        #expect(Self.string(query, kSecClass) == (kSecClassGenericPassword as String))
        #expect(Self.string(query, kSecAttrService) == Self.service)
        #expect(Self.string(query, kSecAttrAccount) == Self.account)
        #expect(query[kSecReturnData as String] as? Bool == true)
        #expect(Self.string(query, kSecMatchLimit) == (kSecMatchLimitOne as String))
        #expect(Self.refusesUI(query))
    }

    /// **The write query** names the item, carries the value as UTF-8 data
    /// and the label (the label never carries the value), and never allows
    /// UI.
    ///
    /// Production edit that makes this fail: a write query without the
    /// no-interaction `LAContext`; or the value in the label.
    @Test func theWriteQueryNeverAllowsUI() {
        let query = KeychainSecureValueStore.writeQuery(service: Self.service, account: Self.account, value: "fixture-secret", label: "Flightdeck: TOKEN (global)")

        #expect(Self.string(query, kSecClass) == (kSecClassGenericPassword as String))
        #expect(Self.string(query, kSecAttrService) == Self.service)
        #expect(Self.string(query, kSecAttrAccount) == Self.account)
        #expect(query[kSecValueData as String] as? Data == Data("fixture-secret".utf8))
        #expect(Self.string(query, kSecAttrLabel) == "Flightdeck: TOKEN (global)")
        #expect(Self.refusesUI(query))
    }

    /// **The delete query** names the item, carries no data, and never
    /// allows UI.
    ///
    /// Production edit that makes this fail: a delete query without the
    /// no-interaction `LAContext`; or one without the account (it would
    /// delete every item of the service).
    @Test func theDeleteQueryNeverAllowsUIAndNamesOneItem() {
        let query = KeychainSecureValueStore.deleteQuery(service: Self.service, account: Self.account)

        #expect(Self.string(query, kSecClass) == (kSecClassGenericPassword as String))
        #expect(Self.string(query, kSecAttrService) == Self.service)
        #expect(Self.string(query, kSecAttrAccount) == Self.account)
        #expect(query[kSecValueData as String] == nil)
        #expect(Self.refusesUI(query))
    }

    /// **The status mapping.** Not found, interaction required, the two
    /// denials, and anything else as `.unexpected` carrying the status.
    ///
    /// Production edit that makes this fail: map `errSecInteractionNotAllowed`
    /// to `.unexpected` (a locked Keychain would then read as a corrupt
    /// item in the spawn banner); or lose the status.
    @Test func theStatusMappingNamesEachCase() {
        // Premises: the literals are the SDK's.
        #expect(errSecItemNotFound == -25_300)
        #expect(errSecInteractionNotAllowed == -25_308)
        #expect(errSecAuthFailed == -25_293)
        #expect(errSecUserCanceled == -128)

        #expect(KeychainSecureValueStore.error(for: -25_300) == .notFound)
        #expect(KeychainSecureValueStore.error(for: -25_308) == .interactionRequired)
        #expect(KeychainSecureValueStore.error(for: -25_293) == .denied(-25_293))
        #expect(KeychainSecureValueStore.error(for: -128) == .denied(-128))
        #expect(KeychainSecureValueStore.error(for: -50) == .unexpected(-50))
    }
}
