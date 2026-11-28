import Foundation
import Testing
@testable import KlassTerm

/// KlassTerm's Debug and Release builds each have their own macOS identity
/// and state. Both are separate from the existing Flightdeck app.
@Suite("Build identity separation")
struct BuildIdentitySeparationTests {

    private static let appSupport = URL(fileURLWithPath: "/Users/tester/Library/Application Support", isDirectory: true)

    private static let flightdeckReleaseID = "com.klassconcepts.Flightdeck"
    private static let flightdeckDebugID = "com.klassconcepts.Flightdeck.debug"
    private static let klassTermReleaseID = "com.klassconcepts.KlassTerm"
    private static let klassTermDebugID = "com.klassconcepts.KlassTerm.debug"

    @Test func allFourAppIdentitiesHaveSeparateStateDirectories() {
        let identities = [Self.flightdeckReleaseID, Self.flightdeckDebugID, Self.klassTermReleaseID, Self.klassTermDebugID]
        let paths = identities.map { KlassTermDatabase.stateDirectory(appSupport: Self.appSupport, bundleIdentifier: $0).path }
        #expect(Set(paths).count == identities.count)
        #expect(paths[2] == "/Users/tester/Library/Application Support/com.klassconcepts.KlassTerm")
        #expect(paths[3] == "/Users/tester/Library/Application Support/com.klassconcepts.KlassTerm.debug")
    }

    @Test func aMissingBundleIdentifierFallsBackToTheReleaseDirectory() {
        let dir = KlassTermDatabase.stateDirectory(appSupport: Self.appSupport, bundleIdentifier: nil)
        #expect(dir.path == "/Users/tester/Library/Application Support/com.klassconcepts.KlassTerm")
    }

    @MainActor
    @Test func keychainServicesAreSeparateAcrossAppIdentities() {
        let identities = [Self.flightdeckReleaseID, Self.flightdeckDebugID, Self.klassTermReleaseID, Self.klassTermDebugID]
        let services = identities.flatMap { identity in
            [
                EnvironmentRegistry.keychainService(bundleIdentifier: identity),
                AIProviderRegistry.keychainService(bundleIdentifier: identity),
                MCPServerRegistry.keychainService(bundleIdentifier: identity),
            ]
        }
        #expect(Set(services).count == services.count)
    }

    @Test func theHostedAppUsesAKlassTermBundleIdentity() throws {
        let identifier = try #require(Bundle.main.bundleIdentifier)
        #expect([Self.klassTermReleaseID, Self.klassTermDebugID].contains(identifier))
    }

    @Test func theAppTargetsDebugAndReleaseConfigurationsHaveDistinctIdentities() throws {
        let settings = try Self.appTargetSettingsByConfiguration()
        // Vacuity guard: exactly the app target's two configurations were
        // found, so an empty or mis-parsed project cannot pass the rule.
        try #require(Set(settings.keys) == ["Debug", "Release"], "expected the app target's Debug and Release configurations, found \(settings.keys.sorted())")
        let debug = try #require(settings["Debug"])
        let release = try #require(settings["Release"])

        #expect(release["PRODUCT_BUNDLE_IDENTIFIER"] == "com.klassconcepts.KlassTerm")
        #expect(debug["PRODUCT_BUNDLE_IDENTIFIER"] == "com.klassconcepts.KlassTerm.debug")
        #expect(debug["PRODUCT_BUNDLE_IDENTIFIER"] != release["PRODUCT_BUNDLE_IDENTIFIER"])
        #expect(debug["INFOPLIST_KEY_CFBundleDisplayName"] == "\"KlassTerm Debug\"")
        #expect(release["INFOPLIST_KEY_CFBundleDisplayName"] == nil, "Release must keep the plain product name")
    }

    /// API chat providers may be plain-HTTP hosts on the user's network
    /// (2026-09-25). Fails if either app configuration stops merging
    /// `KlassTerm-Info.plist`, or if the built app's ATS exception is lost,
    /// which would make every HTTP domain provider fail with an ATS error.
    @Test func bothAppConfigurationsAllowPlainHTTPProviders() throws {
        let settings = try Self.appTargetSettingsByConfiguration()
        try #require(Set(settings.keys) == ["Debug", "Release"])
        for (name, values) in settings {
            #expect(values["INFOPLIST_FILE"] == "\"KlassTerm-Info.plist\"", "\(name) must merge KlassTerm-Info.plist")
        }
        let ats = try #require(Bundle.main.infoDictionary?["NSAppTransportSecurity"] as? [String: Any])
        #expect(ats["NSAllowsArbitraryLoads"] as? Bool == true)
    }

    /// The parser's self-test, so a failure of the rule above can never be
    /// a broken parser. It is fed a synthetic project file containing an app
    /// target pair and a test target pair, and must return only the app
    /// target's two configurations with their values.
    @Test func theProjectFileParserFindsOnlyTheAppTargetsConfigurations() {
        let sample = """
            A /* Debug */ = {
                isa = XCBuildConfiguration;
                buildSettings = {
                    INFOPLIST_KEY_CFBundleDisplayName = "KlassTerm Debug";
                    PRODUCT_BUNDLE_IDENTIFIER = com.klassconcepts.KlassTerm.debug;
                };
                name = Debug;
            };
            B /* Release */ = {
                isa = XCBuildConfiguration;
                buildSettings = {
                    PRODUCT_BUNDLE_IDENTIFIER = com.klassconcepts.KlassTerm;
                };
                name = Release;
            };
            C /* Debug */ = {
                isa = XCBuildConfiguration;
                buildSettings = {
                    PRODUCT_BUNDLE_IDENTIFIER = com.klassconcepts.KlassTermTests;
                };
                name = Debug;
            };
            """
        let parsed = Self.appTargetSettings(inProjectFile: sample)
        #expect(Set(parsed.keys) == ["Debug", "Release"])
        #expect(parsed["Debug"]?["PRODUCT_BUNDLE_IDENTIFIER"] == "com.klassconcepts.KlassTerm.debug")
        #expect(parsed["Debug"]?["INFOPLIST_KEY_CFBundleDisplayName"] == "\"KlassTerm Debug\"")
        #expect(parsed["Release"]?["PRODUCT_BUNDLE_IDENTIFIER"] == "com.klassconcepts.KlassTerm")
    }

    // MARK: - Project file reading

    private static func appTargetSettingsByConfiguration() throws -> [String: [String: String]] {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let pbxproj = testsDir.deletingLastPathComponent()
            .appendingPathComponent("KlassTerm.xcodeproj/project.pbxproj")
        let text = try String(contentsOf: pbxproj, encoding: .utf8)
        return appTargetSettings(inProjectFile: text)
    }

    /// The app target's configurations are the `XCBuildConfiguration` blocks
    /// whose bundle id is `com.klassconcepts.KlassTerm` or a dotted suffix
    /// of it. The test targets use `com.klassconcepts.KlassTermTests` and
    /// `...KlassTermUITests`, which do not match `KlassTerm` followed by a
    /// dot or the end of the value.
    static func appTargetSettings(inProjectFile text: String) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for block in text.components(separatedBy: "isa = XCBuildConfiguration;").dropFirst() {
            var settings: [String: String] = [:]
            var name: String?
            for rawLine in block.components(separatedBy: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("name = "), line.hasSuffix(";") {
                    name = String(line.dropFirst("name = ".count).dropLast())
                    break
                }
                guard line.hasSuffix(";"), let eq = line.range(of: " = ") else { continue }
                let key = String(line[..<eq.lowerBound])
                let value = String(line[eq.upperBound...].dropLast())
                settings[key] = value
            }
            guard let name, let id = settings["PRODUCT_BUNDLE_IDENTIFIER"] else { continue }
            let isAppTarget = id == "com.klassconcepts.KlassTerm" || id.hasPrefix("com.klassconcepts.KlassTerm.")
            if isAppTarget { result[name] = settings }
        }
        return result
    }
}
