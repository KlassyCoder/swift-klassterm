import Foundation
import Testing
@testable import Flightdeck

/// Pane Actions slice 4, row V26 and property SP-V8: the Security
/// framework's item functions are called from exactly one file,
/// `Support/KeychainSecureValueStore.swift`, and no test file constructs
/// that store. Together with `aTestHostWorkspaceUsesNoRealKeychain` this
/// is what keeps every test off the user's real Keychain.
///
/// Comments are stripped before matching (the doc comments of the files
/// involved mention the store by name), using the same stripper
/// `LaunchWiringSourceScanTests` uses.
@Suite("Keychain call-site scan (Pane Actions slice 4)")
struct KeychainCallSiteScanTests {

    static let keychainStoreFile = "Support/KeychainSecureValueStore.swift"

    private struct ScannedFile {
        let relativePath: String
        let stripped: String
    }

    private static func repoRoot() -> URL {
        // #filePath -> .../FlightdeckTests/KeychainCallSiteScanTests.swift
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func scan(_ folder: String) throws -> [ScannedFile] {
        let directory = Self.repoRoot().appendingPathComponent(folder, isDirectory: true)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
        try #require(exists && isDirectory.boolValue, "\(folder)/ not found at \(directory.path) - the #filePath layout assumption is stale")
        let enumerator = try #require(
            FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]),
            "could not enumerate \(directory.path)"
        )
        var results: [ScannedFile] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let relativePath = String(url.path.dropFirst(directory.path.count + 1))
            let raw = try String(contentsOf: url, encoding: .utf8)
            results.append(ScannedFile(relativePath: relativePath, stripped: LaunchWiringSourceScanTests.strippingComments(raw)))
        }
        return results.sorted { $0.relativePath < $1.relativePath }
    }

    // MARK: - The matchers

    /// A call to any `SecItem...` function: `SecItemAdd(`,
    /// `SecItemCopyMatching (`, and so on. Identifier-bounded on the left,
    /// so `mySecItemAdd(` is not a match.
    static func callsSecItem(_ stripped: String) -> Bool {
        stripped.range(of: #"(?<![A-Za-z0-9_])SecItem[A-Za-z]*\s*\("#, options: .regularExpression) != nil
    }

    /// Construction of the Keychain store. The needle is assembled so this
    /// file's own source never contains it.
    static let constructionNeedle = "Keychain" + "SecureValueStore("

    static func constructsKeychainStore(_ stripped: String) -> Bool {
        stripped.range(of: #"(?<![A-Za-z0-9_])"# + NSRegularExpression.escapedPattern(for: constructionNeedle), options: .regularExpression) != nil
    }

    // MARK: - Matcher self-tests

    /// The matchers fire on known positives and stay quiet on known
    /// negatives, over literal text, so the properties below cannot pass
    /// because a matcher never matches anything.
    @Test func theMatchersFireOnlyOnRealCalls() {
        #expect(Self.callsSecItem("let status = SecItemAdd(query as CFDictionary, nil)"))
        #expect(Self.callsSecItem("let status = SecItemCopyMatching (query as CFDictionary, &result)"))
        #expect(!Self.callsSecItem("let status = mySecItemAdd(query)"))
        #expect(!Self.callsSecItem(LaunchWiringSourceScanTests.strippingComments("// SecItemDelete(query)\nlet x = 1")))

        #expect(Self.constructsKeychainStore("let store = " + Self.constructionNeedle + "service: s)"))
        #expect(!Self.constructsKeychainStore("let store = In" + "Memory" + "SecureValueStore()"))
        #expect(!Self.constructsKeychainStore(LaunchWiringSourceScanTests.strippingComments("/// see " + Self.constructionNeedle + "service:)\nlet x = 1")))
    }

    // MARK: - Walk non-vacuity

    /// The walk reaches the whole app tree, including the two slice-4
    /// files this suite is about, and the whole test tree including
    /// `Support/`.
    @Test func theWalkReachesBothTrees() throws {
        let app = try scan("Flightdeck")
        #expect(app.count >= 30, "expected the whole Flightdeck/ tree, found \(app.count) files")
        let appPaths = Set(app.map(\.relativePath))
        #expect(appPaths.contains(Self.keychainStoreFile))
        #expect(appPaths.contains("Support/SecureValueStore.swift"))

        let tests = try scan("FlightdeckTests")
        #expect(tests.count >= 30, "expected the whole FlightdeckTests/ tree, found \(tests.count) files")
        #expect(Set(tests.map(\.relativePath)).contains("Support/FakeEnvironmentStores.swift"))
    }

    // MARK: - The properties

    /// **SP-V8, the only call site.** No file but the Keychain store calls
    /// a `SecItem` function.
    ///
    /// Production edit that makes this fail: call `SecItemCopyMatching`
    /// from `EnvironmentRegistry`, a Settings view, or anywhere else.
    @Test func secItemIsCalledOnlyFromTheKeychainStore() throws {
        let callers = try scan("Flightdeck").filter { Self.callsSecItem($0.stripped) }.map(\.relativePath)
        #expect(Set(callers).subtracting([Self.keychainStoreFile]).isEmpty, "SecItem called outside the Keychain store: \(callers)")
    }

    /// **The permitted call site is real** (the anti-vacuity half of the
    /// property above): the Keychain store calls `SecItem` functions, and
    /// refuses user interaction through an `LAContext` with
    /// `interactionNotAllowed` (coordinator decision 5), never through the
    /// deprecated `kSecUseAuthenticationUI` key. `KeychainQueryTests` pins
    /// the dictionaries themselves; this pins that the file has no second,
    /// hand-built query using the old key.
    ///
    /// Production edit that makes this fail: a Keychain store with no
    /// `SecItem` calls; one with no `interactionNotAllowed`; or any use of
    /// `kSecUseAuthenticationUI` (which also matches `...UIFail`).
    @Test func theKeychainStoreItselfCallsSecItem() throws {
        let file = try #require(try scan("Flightdeck").first { $0.relativePath == Self.keychainStoreFile }, "\(Self.keychainStoreFile) not found")
        #expect(Self.callsSecItem(file.stripped))
        #expect(file.stripped.contains("interactionNotAllowed"))
        #expect(!file.stripped.contains("kSecUseAuthenticationUI"))
    }

    /// **Coordinator decision: nothing enumerates the Keychain.** The sweep
    /// visits tombstoned accounts only, so the secure-store protocol has no
    /// `allAccounts()` and the Keychain store never asks for every item of
    /// its service (`kSecMatchLimitAll`). Once the capability is gone, no
    /// future sweep can reintroduce the enumerate-and-delete defect without
    /// visibly adding it back.
    ///
    /// Production edit that makes this fail: keep or re-add `allAccounts()`
    /// to `SecureValueStore`; or query with `kSecMatchLimitAll` anywhere in
    /// `Flightdeck/`.
    @Test func theSecureStoreCannotEnumerateTheKeychain() throws {
        let files = try scan("Flightdeck")
        let protocolFile = try #require(files.first { $0.relativePath == "Support/SecureValueStore.swift" }, "Support/SecureValueStore.swift not found")
        #expect(protocolFile.stripped.contains("protocol SecureValueStore"), "premise: the protocol is declared in this file")
        #expect(!protocolFile.stripped.contains("allAccounts"))
        let enumerators = files.filter { $0.stripped.contains("kSecMatchLimitAll") }.map(\.relativePath)
        #expect(enumerators.isEmpty, "files enumerating the Keychain: \(enumerators)")
    }

    // MARK: - Re-review finding G3: every SecItem call takes a built query

    /// For each `SecItemAdd`/`SecItemCopyMatching`/`SecItemUpdate`/
    /// `SecItemDelete` call in `stripped`, whether its FIRST argument is a
    /// query from `Self.readQuery(`/`Self.writeQuery(`/`Self.deleteQuery(`:
    /// either written inline, or an identifier every one of whose
    /// declarations in the file is `let <identifier> = Self.<builder>(`. A
    /// `var` binding never qualifies (it could be edited after building).
    /// Returns one `BuiltQueryCall` per call found. A struct rather than a
    /// labeled tuple, and every projection of it computed outside
    /// `#expect`: a tuple key path (`\.ok`) passed to `map`/`allSatisfy`
    /// inside `#expect` does not compile ("call can throw").
    struct BuiltQueryCall: Equatable {
        let call: String
        let ok: Bool
    }

    static func secItemCallsUseBuiltQueries(_ stripped: String) -> [BuiltQueryCall] {
        let callPattern = #"(?<![A-Za-z0-9_])(SecItemAdd|SecItemCopyMatching|SecItemUpdate|SecItemDelete)\s*\(\s*([A-Za-z_][A-Za-z0-9_.]*)(\()?"#
        let builder = #"Self\.(readQuery|writeQuery|deleteQuery)"#
        guard let regex = try? NSRegularExpression(pattern: callPattern) else { return [] }
        let text = stripped as NSString
        var results: [BuiltQueryCall] = []
        for match in regex.matches(in: stripped, range: NSRange(location: 0, length: text.length)) {
            let call = text.substring(with: match.range(at: 1))
            let argument = text.substring(with: match.range(at: 2))
            let isCall = match.range(at: 3).location != NSNotFound
            if isCall {
                results.append(BuiltQueryCall(call: call, ok: argument.range(of: "^" + builder + "$", options: .regularExpression) != nil))
                continue
            }
            let escaped = NSRegularExpression.escapedPattern(for: argument)
            let declarationPattern = #"(?<![A-Za-z0-9_])(let|var)\s+"# + escaped + #"\s*(:[^=]*)?=\s*([^\n]*)"#
            guard let declarations = try? NSRegularExpression(pattern: declarationPattern) else {
                results.append(BuiltQueryCall(call: call, ok: false))
                continue
            }
            let found = declarations.matches(in: stripped, range: NSRange(location: 0, length: text.length))
            let ok = !found.isEmpty && found.allSatisfy { declaration in
                text.substring(with: declaration.range(at: 1)) == "let"
                    && text.substring(with: declaration.range(at: 3)).range(of: "^" + builder + #"\("#, options: .regularExpression) != nil
            }
            results.append(BuiltQueryCall(call: call, ok: ok))
        }
        return results
    }

    /// The matcher, over literal text: inline builders and `let` bindings
    /// from them pass; a hand-built dictionary, a `var` binding and a
    /// binding from anything else fail.
    @Test func theBuiltQueryMatcherSelfTest() {
        let good = """
            let query = Self.readQuery(service: service, account: account, allowUserInteraction: false)
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            let deleteStatus = SecItemDelete(Self.deleteQuery(service: service, account: account) as CFDictionary)
            """
        let goodOK = Self.secItemCallsUseBuiltQueries(good).map { $0.ok }
        #expect(goodOK == [true, true])

        let handBuilt = """
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword]
            let status = SecItemDelete(query as CFDictionary)
            """
        let handBuiltOK = Self.secItemCallsUseBuiltQueries(handBuilt).map { $0.ok }
        #expect(handBuiltOK == [false])

        let mutable = """
            var query = Self.readQuery(service: service, account: account, allowUserInteraction: false)
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            """
        let mutableOK = Self.secItemCallsUseBuiltQueries(mutable).map { $0.ok }
        #expect(mutableOK == [false])

        let shadowed = """
            let query = Self.deleteQuery(service: service, account: account)
            let query = baseQuery(account: account)
            let status = SecItemDelete(query as CFDictionary)
            """
        let shadowedOK = Self.secItemCallsUseBuiltQueries(shadowed).map { $0.ok }
        #expect(shadowedOK == [false])
    }

    /// **Re-review finding G3.** Every Security item call in the Keychain
    /// store receives a dictionary built by one of the three pure builders
    /// that `KeychainQueryTests` pins, so the no-prompt `LAContext` those
    /// tests assert is on every query actually sent. Non-vacuity: at least
    /// the four item functions are called.
    ///
    /// **Green before implementation, by design:** head already routes every
    /// call through the builders; this keeps a later hand-built query from
    /// bypassing them.
    ///
    /// Production edit that makes this fail: pass a locally assembled
    /// dictionary (for example the old `baseQuery(account:)`) to any
    /// `SecItem` call.
    @Test func everySecItemCallTakesABuiltQuery() throws {
        let file = try #require(try scan("Flightdeck").first { $0.relativePath == Self.keychainStoreFile }, "\(Self.keychainStoreFile) not found")
        let calls = Self.secItemCallsUseBuiltQueries(file.stripped)
        let names = Set(calls.map { $0.call })
        let offenders = calls.filter { !$0.ok }.map { $0.call }
        let expected: Set<String> = ["SecItemAdd", "SecItemCopyMatching", "SecItemUpdate", "SecItemDelete"]
        #expect(names.isSuperset(of: expected), "calls found: \(names.sorted())")
        #expect(offenders.isEmpty, "SecItem calls not taking a built query: \(offenders)")
    }

    /// **Row V26: no test file constructs the Keychain store**, so no test
    /// can reach the real Keychain even by accident.
    ///
    /// Production edit that makes this fail: none; this guards the test
    /// tree. A test edit constructing the store turns it red.
    @Test func noTestFileConstructsTheKeychainStore() throws {
        let offenders = try scan("FlightdeckTests").filter { Self.constructsKeychainStore($0.stripped) }.map(\.relativePath)
        #expect(offenders.isEmpty, "test files constructing the Keychain store: \(offenders)")
    }
}
