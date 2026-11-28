import Foundation
import Testing
@testable import Flightdeck

/// Debug and Release builds must never share an identity or a state
/// directory.
///
/// Before 2026-09-22 both configurations used the bundle id
/// `com.klassconcepts.Flightdeck` and the same hardcoded
/// `<Application Support>/com.klassconcepts.Flightdeck` state directory.
/// A Debug build run for a manual pass therefore migrated the user's real
/// database (to `v5_pane_cli`, irreversibly), and would have shared
/// preferences, notification permission and LaunchServices identity with an
/// installed Release build. Debug is now `com.klassconcepts.Flightdeck.debug`,
/// and the state directory is derived from the running bundle id.
///
/// The load-bearing half is the Release pin. The Release identity must keep
/// resolving to the exact directory every existing install already uses,
/// or upgrading looks like data loss: an empty database where the user's
/// workstreams were.
@Suite("Build identity separation")
struct BuildIdentitySeparationTests {

    private static let appSupport = URL(fileURLWithPath: "/Users/tester/Library/Application Support", isDirectory: true)

    /// Characterisation pin, green by design both before and after the
    /// change: the Release identity resolves to the directory existing
    /// installs already hold their data in. Fails if the derivation ever
    /// maps the Release id anywhere else, for example by appending a suffix
    /// or a configuration name.
    @Test func theReleaseIdentityKeepsTheDirectoryExistingInstallsUse() {
        let dir = FlightdeckDatabase.stateDirectory(appSupport: Self.appSupport, bundleIdentifier: "com.klassconcepts.Flightdeck")
        #expect(dir.path == "/Users/tester/Library/Application Support/com.klassconcepts.Flightdeck")
    }

    /// Fails if the state directory ignores the bundle id, which is the
    /// pre-2026-09-22 behaviour of hardcoding
    /// `com.klassconcepts.Flightdeck`, so a Debug build shares Release's
    /// database.
    @Test func theDebugIdentityGetsItsOwnDirectory() {
        let debug = FlightdeckDatabase.stateDirectory(appSupport: Self.appSupport, bundleIdentifier: "com.klassconcepts.Flightdeck.debug")
        let release = FlightdeckDatabase.stateDirectory(appSupport: Self.appSupport, bundleIdentifier: "com.klassconcepts.Flightdeck")
        #expect(debug.path == "/Users/tester/Library/Application Support/com.klassconcepts.Flightdeck.debug")
        #expect(debug != release, "Debug and Release resolved to the same state directory; a Debug run would read and migrate the user's real data")
    }

    /// Characterisation pin: a process with no bundle id (a command-line
    /// host, never the app itself) keeps the pre-change directory. Fails if
    /// the fallback is changed to anything else.
    @Test func aMissingBundleIdentifierFallsBackToTheReleaseDirectory() {
        let dir = FlightdeckDatabase.stateDirectory(appSupport: Self.appSupport, bundleIdentifier: nil)
        #expect(dir.path == "/Users/tester/Library/Application Support/com.klassconcepts.Flightdeck")
    }

    /// The app target's two configurations must carry different bundle
    /// ids, with Release unchanged and Debug visibly named. Read from the
    /// project file, because the test host only ever runs one configuration
    /// and so cannot observe the other.
    ///
    /// Fails if Debug's `PRODUCT_BUNDLE_IDENTIFIER` is set back to
    /// Release's, if Release's is changed (a Gatekeeper and data-location
    /// identity change for every existing install), or if Debug loses its
    /// display name.
    @Test func theAppTargetsDebugAndReleaseConfigurationsHaveDistinctIdentities() throws {
        let settings = try Self.appTargetSettingsByConfiguration()
        // Vacuity guard: exactly the app target's two configurations were
        // found, so an empty or mis-parsed project cannot pass the rule.
        try #require(Set(settings.keys) == ["Debug", "Release"], "expected the app target's Debug and Release configurations, found \(settings.keys.sorted())")
        let debug = try #require(settings["Debug"])
        let release = try #require(settings["Release"])

        #expect(release["PRODUCT_BUNDLE_IDENTIFIER"] == "com.klassconcepts.Flightdeck")
        #expect(debug["PRODUCT_BUNDLE_IDENTIFIER"] == "com.klassconcepts.Flightdeck.debug")
        #expect(debug["PRODUCT_BUNDLE_IDENTIFIER"] != release["PRODUCT_BUNDLE_IDENTIFIER"])
        #expect(debug["INFOPLIST_KEY_CFBundleDisplayName"] == "\"Flightdeck Debug\"")
        #expect(release["INFOPLIST_KEY_CFBundleDisplayName"] == nil, "Release must keep the plain product name")
    }

    /// API chat providers may be plain-HTTP hosts on the user's network
    /// (2026-09-25). Fails if either app configuration stops merging
    /// `Flightdeck-Info.plist`, or if the built app's ATS exception is lost,
    /// which would make every HTTP domain provider fail with an ATS error.
    @Test func bothAppConfigurationsAllowPlainHTTPProviders() throws {
        let settings = try Self.appTargetSettingsByConfiguration()
        try #require(Set(settings.keys) == ["Debug", "Release"])
        for (name, values) in settings {
            #expect(values["INFOPLIST_FILE"] == "\"Flightdeck-Info.plist\"", "\(name) must merge Flightdeck-Info.plist")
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
                    INFOPLIST_KEY_CFBundleDisplayName = "Flightdeck Debug";
                    PRODUCT_BUNDLE_IDENTIFIER = com.klassconcepts.Flightdeck.debug;
                };
                name = Debug;
            };
            B /* Release */ = {
                isa = XCBuildConfiguration;
                buildSettings = {
                    PRODUCT_BUNDLE_IDENTIFIER = com.klassconcepts.Flightdeck;
                };
                name = Release;
            };
            C /* Debug */ = {
                isa = XCBuildConfiguration;
                buildSettings = {
                    PRODUCT_BUNDLE_IDENTIFIER = com.klassconcepts.FlightdeckTests;
                };
                name = Debug;
            };
            """
        let parsed = Self.appTargetSettings(inProjectFile: sample)
        #expect(Set(parsed.keys) == ["Debug", "Release"])
        #expect(parsed["Debug"]?["PRODUCT_BUNDLE_IDENTIFIER"] == "com.klassconcepts.Flightdeck.debug")
        #expect(parsed["Debug"]?["INFOPLIST_KEY_CFBundleDisplayName"] == "\"Flightdeck Debug\"")
        #expect(parsed["Release"]?["PRODUCT_BUNDLE_IDENTIFIER"] == "com.klassconcepts.Flightdeck")
    }

    // MARK: - Project file reading

    private static func appTargetSettingsByConfiguration() throws -> [String: [String: String]] {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let pbxproj = testsDir.deletingLastPathComponent()
            .appendingPathComponent("Flightdeck.xcodeproj/project.pbxproj")
        let text = try String(contentsOf: pbxproj, encoding: .utf8)
        return appTargetSettings(inProjectFile: text)
    }

    /// The app target's configurations are the `XCBuildConfiguration` blocks
    /// whose bundle id is `com.klassconcepts.Flightdeck` or a dotted suffix
    /// of it. The test targets use `com.klassconcepts.FlightdeckTests` and
    /// `...FlightdeckUITests`, which do not match `Flightdeck` followed by a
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
            let isAppTarget = id == "com.klassconcepts.Flightdeck" || id.hasPrefix("com.klassconcepts.Flightdeck.")
            if isAppTarget { result[name] = settings }
        }
        return result
    }
}
