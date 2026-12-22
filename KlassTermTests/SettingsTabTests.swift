import Foundation
import Testing
@testable import KlassTerm

/// Project Settings Modal plan, matrix row P27 and safety property SP11:
/// the Settings window's selected tab is a string in `UserDefaults`
/// (written through `@AppStorage(SettingsTab.storageKey)` by both
/// `SettingsView` and the project modal's "Open MCP Servers Settings…"
/// button), and `SettingsTab(storedValue:)` turns whatever is stored back
/// into a tab. Every valid raw value must round-trip; every other string
/// (empty, junk, wrong case, a valid value with leading or trailing junk)
/// must fall back to `.environment`, so an unknown stored value never
/// leaves Settings with no tab selected.
///
/// `init(storedValue:)` is pure and takes no `UserDefaults`, so nothing
/// here reads or writes any defaults domain. The wiring from `@AppStorage`
/// to this initializer is source-scanned by batch B5 (row P26) and checked
/// by hand in manual pass M3.
///
/// Expected values are string literals typed from the plan's section 6
/// case list, never `SettingsTab.<case>.rawValue` fed back into the
/// function under test (except in the every-case loop, which exists to
/// catch a case added later without a table row).
@Suite("Settings tab stored value")
struct SettingsTabTests {

    /// P27, round-trip half (and Usage Threshold Preferences R45): each
    /// persisted raw value maps back to its own tab, including the sixth
    /// tab's "usage". Production edit that makes a row fail: parse case-insensitively
    /// against display labels instead of raw values, return the fallback
    /// unconditionally, or map by any rule other than exact raw-value
    /// equality (for example `SettingsTab(rawValue:) ?? .environment`
    /// replaced by a lookup table missing a case).
    @Test(arguments: [
        ("environment", SettingsTab.environment),
        ("displayProfiles", SettingsTab.displayProfiles),
        ("aiProviders", SettingsTab.aiProviders),
        ("mcpServers", SettingsTab.mcpServers),
        ("messaging", SettingsTab.messaging),
        ("usage", SettingsTab.usage),
    ])
    func aStoredRawValueRoundTripsToItsTab(stored: String, expected: SettingsTab) {
        // Premise: the literal really is that case's persisted form, so a
        // red below is the parser's fault, not the fixture's.
        #expect(expected.rawValue == stored, "premise: the literal is the case's raw value")
        #expect(SettingsTab(storedValue: stored) == expected)
    }

    /// P27, round-trip half, over every case the enum declares: catches a
    /// case added to `SettingsTab` that the parser does not recognise (the
    /// literal table above would not know about it). Usage Threshold
    /// Preferences (R45) adds the sixth tab, Usage; Codex Network Access
    /// (N65, D10) adds the seventh, Codex, so this count is red until
    /// `SettingsTab.codex` exists (I5). Production edit that makes this
    /// fail: a hand-written `switch` over strings that omits a case, or any
    /// constant result; drop or add a tab without updating this count
    /// (including leaving `codex` out).
    @Test func everyDeclaredCaseRoundTrips() {
        #expect(SettingsTab.allCases.count == 7, "premise: five Project Settings Modal tabs plus Usage and Codex")
        for tab in SettingsTab.allCases {
            #expect(SettingsTab(storedValue: tab.rawValue) == tab, "round trip for \(tab.rawValue)")
        }
    }

    /// P27 / SP11, fallback half: a stored value that is not exactly a raw
    /// value falls back to `.environment`. `nearMiss` is the tab a lenient
    /// parser (trimming, case-folding, label or prefix matching, or reading
    /// the string as an index into `allCases`) would pick instead; each
    /// non-nil near miss differs from `.environment`, so the row tells a
    /// lenient parser apart from the fallback.
    ///
    /// Production edit that makes this fail: fall back to anything but
    /// `.environment` (SP11's pre-registered falsifier is
    /// `SettingsTab(rawValue: s) ?? .messaging`), trim whitespace or
    /// newlines before matching, compare case-insensitively, match a
    /// prefix, match a display label, or accept a numeric index.
    @Test(arguments: [
        ("", nil),
        ("junk", nil),
        ("MCPSERVERS", SettingsTab.mcpServers),        // case-folding
        ("mcpServers ", SettingsTab.mcpServers),       // trailing space
        ("mcpServers\n", SettingsTab.mcpServers),      // trailing newline
        (" mcpServers", SettingsTab.mcpServers),       // leading space
        ("mcpServersjunk", SettingsTab.mcpServers),    // valid prefix, trailing junk
        ("mcpServers\u{0}", SettingsTab.mcpServers),   // trailing NUL
        ("MCP Servers", SettingsTab.mcpServers),       // the tab's display label
        ("3", SettingsTab.mcpServers),                 // index into allCases
        ("messaging\n", SettingsTab.messaging),        // trailing junk on SP11's wrong fallback
        ("aiProviders ", SettingsTab.aiProviders),     // trailing junk on another case
        ("usage ", SettingsTab.usage),                 // R45: trailing space on the sixth tab
        ("Usage", SettingsTab.usage),                  // R45: the sixth tab's display label
    ] as [(String, SettingsTab?)])
    func aStoredValueThatIsNotExactlyARawValueFallsBackToEnvironment(
        stored: String,
        nearMiss: SettingsTab?
    ) {
        // Premise: the compiler-synthesised raw-value init rejects it, so
        // the fixture is genuinely not a valid stored value.
        #expect(SettingsTab(rawValue: stored) == nil, "premise: not a raw value")
        // Premise: the row discriminates; a lenient parser's answer is not
        // the fallback itself.
        #expect(nearMiss != .environment, "premise: the near miss is not the fallback")
        #expect(SettingsTab(storedValue: stored) == .environment)
    }

    /// The persisted format. The raw values and the key are what a user's
    /// `UserDefaults` already holds after one launch; renaming a case or
    /// the key silently drops every user back to the fallback tab. This
    /// pins the declaration, not the parser. Usage Threshold Preferences
    /// (R45) appended "usage" after "messaging"; Codex Network Access (N65,
    /// D10) appends "codex" after "usage", so no existing raw value or
    /// position changes. Red by design until `SettingsTab.codex` exists
    /// (I5). Production edit that makes this fail: rename or reorder a case
    /// (inserting `codex` anywhere but last), leave `codex` out, or change
    /// `storageKey`.
    @Test func thePersistedFormatIsTheDeclaredRawValuesAndKey() {
        #expect(
            SettingsTab.allCases.map(\.rawValue)
                == ["environment", "displayProfiles", "aiProviders", "mcpServers", "messaging", "usage", "codex"]
        )
        #expect(SettingsTab.storageKey == "settings.selectedTab")
    }
}
