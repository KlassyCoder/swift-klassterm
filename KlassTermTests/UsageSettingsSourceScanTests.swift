import Foundation
import Testing
@testable import KlassTerm

/// Usage Threshold Preferences, source contract for the Usage Settings tab
/// (rows R44, R46, R47 and the Settings half of R45): what
/// `UI/UsageSettingsView.swift` draws and calls, that it has one write
/// route and no workspace or defaults access, that `SettingsView` hosts it
/// as a tab after Messaging, and that `KlassTermApp` hands it the
/// workspace's store. Rendering, layout at the window minimum and
/// VoiceOver output are manual checks M1, M5 and M6.
///
/// Every scan is over comment-stripped source
/// (`LaunchWiringSourceScanTests.strippingComments`), and every scan first
/// `#require`s that it read the right file and found its anchor, so a
/// renamed file or block fails loudly instead of passing an absence check
/// against nothing. Presence pins for chained code are matched with all
/// whitespace removed from both sides, so a line break between modifiers
/// does not matter; absence checks are case-insensitive over the stripped
/// text.
@Suite("Usage settings source scan")
struct UsageSettingsSourceScanTests {
    private static let viewPath = "UI/UsageSettingsView.swift"
    private static let settingsPath = "UI/SettingsView.swift"
    private static let appPath = "KlassTermApp.swift"

    /// Comment-stripped source of a file under `KlassTerm/`, after
    /// requiring that it exists, is not empty, and contains `anchor`.
    private static func source(_ relativePath: String, anchor: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("KlassTerm")
            .appendingPathComponent(relativePath)
        try #require(FileManager.default.fileExists(atPath: url.path), "scan premise: \(relativePath) does not exist under KlassTerm/")
        let stripped = LaunchWiringSourceScanTests.strippingComments(try String(contentsOf: url, encoding: .utf8))
        try #require(!stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "scan premise: \(relativePath) is empty")
        try #require(stripped.contains(anchor), "scan premise: \(relativePath) does not contain its anchor")
        return stripped
    }

    /// The text with every whitespace character removed.
    static func squeezed(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        kept.append(contentsOf: text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        return String(kept)
    }

    /// The forbidden tokens found in `source`, ignoring case.
    static func forbiddenTokens(_ tokens: [String], in source: String) -> [String] {
        let lowered = source.lowercased()
        return tokens.filter { lowered.contains($0.lowercased()) }
    }

    /// The squeezed text split at each `Stepper(`: one segment per stepper,
    /// running to the next stepper or the end of the file.
    static func stepperSegments(_ squeezedSource: String) -> [String] {
        Array(squeezedSource.components(separatedBy: "Stepper(").dropFirst())
    }

    private static let warningTokens = [
        "in:settings.current.warningStepperRange",
        "get:{settings.current.warning}",
        "settings.setWarning(",
        "Text(settings.current.warningText)",
        ".accessibilityLabel(\"Warningthreshold\")",
        ".accessibilityValue(settings.current.warningAccessibilityValue)",
        "swatch(.warning)",
    ]

    private static let criticalTokens = [
        "in:settings.current.criticalStepperRange",
        "get:{settings.current.critical}",
        "settings.setCritical(",
        "Text(settings.current.criticalText)",
        ".accessibilityLabel(\"Criticalthreshold\")",
        ".accessibilityValue(settings.current.criticalAccessibilityValue)",
        "swatch(.critical)",
    ]

    // MARK: - Scanner self-tests

    /// Vacuity guard for the scanners below (green by design: it tests the
    /// test helpers, not the app). The case-insensitive absence matcher
    /// finds `PaneWorkspace`, `@AppStorage(`, `UserDefaults.standard`,
    /// `isReadOnly` and `.tertiary` in a sample and finds nothing in a clean
    /// one; the stepper splitter finds two segments in a two-stepper sample
    /// and none in a sample without steppers; the squeezer removes line
    /// breaks between modifiers.
    ///
    /// Production edit that makes this fail: none in the app; a broken
    /// helper (case-sensitive matching, a splitter that keeps the preamble)
    /// fails here instead of passing the real scans vacuously.
    @Test func theScannersSeeWhatTheyLookFor() {
        let tokens = ["workspace", "UserDefaults", "@AppStorage", "isReadOnly", ".tertiary"]
        let dirty = "let w: PaneWorkspace\n@AppStorage(\"k\") var x = 1\nUserDefaults.standard\nif r.isReadOnly {}\n.foregroundStyle(.tertiary)"
        #expect(Self.forbiddenTokens(tokens, in: dirty) == tokens)
        #expect(Self.forbiddenTokens(tokens, in: "let settings: UsageThresholdSettings").isEmpty)

        let two = Self.squeezed("Form { Stepper(value: a, in: r) { Text(x) }\n Stepper(value: b, in: s) { Text(y) } }")
        #expect(Self.stepperSegments(two).count == 2)
        #expect(Self.stepperSegments(Self.squeezed("Form { Text(x) }")).isEmpty)
        #expect(Self.squeezed("Circle()\n    .fill(level.barColor)") == "Circle().fill(level.barColor)")
    }

    // MARK: - UI/UsageSettingsView.swift

    /// **R46 (steppers), D1.** The view has exactly two steppers, and each
    /// is wired to its own threshold only: the warning stepper's range is
    /// `settings.current.warningStepperRange`, it writes through
    /// `settings.setWarning(`, draws `Text(settings.current.warningText)`
    /// beside a `swatch(.warning)`, and is named "Warning threshold" with
    /// the spoken value `settings.current.warningAccessibilityValue`; the
    /// critical stepper is the same with the critical tokens. Neither
    /// stepper's segment carries any of the other's tokens, so swapped or
    /// crossed wiring fails even though every token is still present
    /// somewhere in the file.
    ///
    /// Production edit that makes this fail: a fixed `1...100` range (a
    /// stepper can reach its partner); write through `@AppStorage` or a
    /// direct `current` mutation; label both steppers "Warning threshold";
    /// give the warning stepper the critical range or setter; drop the
    /// accessibility label or value (VoiceOver reads "stepper" or the label
    /// without the value); draw a constant label; leave the view empty (the
    /// stub).
    @Test func eachStepperIsWiredToItsOwnThreshold() throws {
        let raw = try Self.source(Self.viewPath, anchor: "struct UsageSettingsView")
        let segments = Self.stepperSegments(Self.squeezed(raw))
        try #require(segments.count == 2, "the view does not have exactly two steppers")
        let warning = try #require(segments.first { $0.contains("in:settings.current.warningStepperRange") }, "no stepper ranges over warningStepperRange")
        let critical = try #require(segments.first { $0.contains("in:settings.current.criticalStepperRange") }, "no stepper ranges over criticalStepperRange")

        let warningMissing = Self.warningTokens.filter { !warning.contains($0) }
        #expect(warningMissing.isEmpty, "the warning stepper lacks: \(warningMissing)")
        let warningCrossed = Self.criticalTokens.filter { warning.contains($0) }
        #expect(warningCrossed.isEmpty, "the warning stepper carries critical wiring: \(warningCrossed)")

        let criticalMissing = Self.criticalTokens.filter { !critical.contains($0) }
        #expect(criticalMissing.isEmpty, "the critical stepper lacks: \(criticalMissing)")
        let criticalCrossed = Self.warningTokens.filter { critical.contains($0) }
        #expect(criticalCrossed.isEmpty, "the critical stepper carries warning wiring: \(criticalCrossed)")
    }

    /// **R46 (swatch), D9, U3.** The swatch is a circle filled with the
    /// level's shared `barColor`, and it is hidden from VoiceOver (the
    /// stepper's label and value already say everything): the text from
    /// `Circle().fill(level.barColor)` to the end of its enclosing block
    /// contains `.accessibilityHidden(true)`.
    ///
    /// Production edit that makes this fail: draw the swatch from its own
    /// colour table (it can disagree with the bar); leave it visible to
    /// VoiceOver (an unlabelled image stop beside each stepper); omit the
    /// swatch (the stub).
    @Test func theSwatchUsesTheBarColourAndIsSilent() throws {
        let squeezedView = Self.squeezed(try Self.source(Self.viewPath, anchor: "struct UsageSettingsView"))
        let circle = try #require(squeezedView.range(of: "Circle().fill(level.barColor)"), "the swatch is not a circle filled with level.barColor")
        let tail = squeezedView[circle.upperBound...]
        let blockEnd = tail.firstIndex(of: "}") ?? tail.endIndex
        #expect(tail[..<blockEnd].contains(".accessibilityHidden(true)"), "the swatch is not hidden from VoiceOver")
    }

    /// **R46 (section, captions, restore), D2, D8, SP8.** The tab is one
    /// grouped `Form` with the section "Usage Footer Bars"; the explanatory
    /// caption is drawn in `.caption` and `.secondary` (never the
    /// unreadable `.tertiary`, checked in the absence scan); the unreadable-
    /// values caption is inside `if settings.storedValuesWereInvalid`;
    /// "Restore Defaults" calls `settings.restoreDefaults()` and is
    /// disabled by `!settings.canRestoreDefaults` on the button itself.
    ///
    /// Caption copy (review finding 3): the gated caption must read "A saved
    /// threshold could not be read, so its default is in use. Change a
    /// threshold or restore the defaults to replace it." It is pinned by
    /// its distinguishing sentence, so the old wording ("The saved
    /// thresholds could not be read, so the defaults are in use...") fails.
    /// This test is red against the current head with no mutation, until
    /// the implementer rewords the caption.
    ///
    /// Production edit that makes this fail: restore the old caption text
    /// in `UsageSettingsView.swift`; show the unreadable caption
    /// unconditionally; drop the restore button or its action; enable it
    /// always; disable it on a different condition; put the disable on the
    /// section instead of the button; leave the view empty (the stub).
    @Test func theCaptionsAndRestoreButtonAreConditional() throws {
        let raw = try Self.source(Self.viewPath, anchor: "struct UsageSettingsView")
        let squeezedView = Self.squeezed(raw)
        #expect(squeezedView.contains(".formStyle(.grouped)"), "the tab is not a grouped form")
        #expect(squeezedView.contains("Section(\"UsageFooterBars\")"), "the tab has no Usage Footer Bars section")
        #expect(squeezedView.contains("Eachfooterbarisjudgedonthewholepercentitshows."), "the explanatory caption is missing")
        #expect(squeezedView.contains(".font(.caption)"), "the captions are not caption-sized")
        #expect(squeezedView.contains(".foregroundStyle(.secondary)"), "the captions are not secondary")

        let invalid = try #require(
            ProjectsWindowScanTests.block(after: "if settings.storedValuesWereInvalid", in: raw),
            "the unreadable-values caption is not gated on settings.storedValuesWereInvalid"
        )
        #expect(Self.squeezed(invalid.body).contains("Asavedthresholdcouldnotberead,soitsdefaultisinuse."), "the gated block does not draw the accurate unreadable-values caption")

        let restore = try #require(
            ProjectsWindowScanTests.block(after: "Button(\"Restore Defaults\")", in: raw),
            "there is no Restore Defaults button with an action block"
        )
        #expect(restore.body.contains("settings.restoreDefaults()"), "the Restore Defaults button does not restore")
        let afterButton = Self.squeezed(restore.rest)
        let modifiers = afterButton[..<(afterButton.firstIndex(of: "}") ?? afterButton.endIndex)]
        #expect(modifiers.contains(".disabled(!settings.canRestoreDefaults)"), "the Restore Defaults button is not disabled by canRestoreDefaults")
    }

    /// **R44, SP9.** The view has one write route (the settings object) and
    /// no workspace: no `workspace` in any case, no `UserDefaults`, no
    /// `@AppStorage`, no `isReadOnly` (the controls stay enabled on a
    /// read-only database, R44), and no `.tertiary`. Vacuity: the file
    /// declares `struct UsageSettingsView` holding `let settings:
    /// UsageThresholdSettings`. Paired positive: the view does read its
    /// store (`settings.current`), so the absences are asserted of a view
    /// that is actually wired.
    ///
    /// Production edit that makes this fail: give the view a
    /// `PaneWorkspace`; bind a stepper with
    /// `@AppStorage(UsageThresholdSettings.warningKey)`; disable the
    /// controls on a database's `isReadOnly`; use `.tertiary` captions; or
    /// draw nothing from the store (the stub, through the positive).
    @Test func theViewHasOneWriteRouteAndNoWorkspace() throws {
        let raw = try Self.source(Self.viewPath, anchor: "struct UsageSettingsView")
        try #require(Self.squeezed(raw).contains("letsettings:UsageThresholdSettings"), "scan premise: the view holds the settings store")
        let found = Self.forbiddenTokens(["workspace", "UserDefaults", "@AppStorage", "isReadOnly", ".tertiary"], in: raw)
        #expect(found.isEmpty, "UsageSettingsView reaches past its store: \(found)")
        #expect(raw.contains("settings.current"), "the view never reads its store")
    }

    // MARK: - UI/SettingsView.swift

    /// **R45 (Settings half), R46.** `SettingsView` renders
    /// `UsageSettingsView(settings: usageThresholds)` as a tab labelled
    /// "Usage" with the `chart.bar` symbol and tagged `.tag(SettingsTab.usage)`,
    /// after the Messaging tab, and still contains no `workspace.` (it gets
    /// the store as a parameter). Vacuity: the file declares `struct
    /// SettingsView` and its `let usageThresholds: UsageThresholdSettings`.
    ///
    /// Production edit that makes this fail: leave the Usage tab out (the
    /// stub); insert it before Messaging; tag it with another case; read
    /// `workspace.usageThresholds` in `SettingsView`.
    @Test func settingsHostsTheUsageTabAfterMessaging() throws {
        let raw = try Self.source(Self.settingsPath, anchor: "struct SettingsView")
        let squeezedSettings = Self.squeezed(raw)
        try #require(squeezedSettings.contains("letusageThresholds:UsageThresholdSettings"), "scan premise: SettingsView holds the threshold store")
        let messaging = try #require(squeezedSettings.range(of: ".tag(SettingsTab.messaging)"), "scan premise: the Messaging tab is tagged")
        let usage = try #require(squeezedSettings.range(of: "UsageSettingsView(settings:usageThresholds)"), "SettingsView does not render UsageSettingsView(settings: usageThresholds)")
        #expect(messaging.upperBound <= usage.lowerBound, "the Usage tab is not after Messaging")
        #expect(squeezedSettings.contains("Label(\"Usage\",systemImage:\"chart.bar\")"), "the Usage tab has no Usage label with the chart.bar symbol")
        #expect(squeezedSettings.contains(".tag(SettingsTab.usage)"), "the Usage tab is not tagged .usage")
        #expect(!raw.contains("workspace."), "SettingsView reads workspace.")
    }

    // MARK: - KlassTermApp.swift

    /// **R47.** The one `SettingsView(` call in `KlassTermApp` (identified by
    /// its `setAutoDeliverDefault:` argument) passes
    /// `usageThresholds: appDelegate.workspace.usageThresholds`, the same
    /// store the footer reads. Green before implementation by design: the
    /// stub increment's S8 row already passes this argument. Vacuity: the
    /// call is found exactly once.
    ///
    /// Production edit that makes this fail: pass a fresh
    /// `UsageThresholdSettings(defaults: .standard)` (Settings and the
    /// footer then hold different stores and a change never reaches the
    /// footer).
    @Test func theAppPassesTheWorkspaceStoreToSettings() throws {
        let raw = try Self.source(Self.appPath, anchor: "SettingsView(")
        let calls = ProjectSettingsSourceScanTests.arguments(ofEvery: "SettingsView(", in: raw)
            .filter { $0.contains("setAutoDeliverDefault:") }
        try #require(calls.count == 1, "scan premise: exactly one SettingsView( call with setAutoDeliverDefault:")
        let call = Self.squeezed(calls.first ?? "")
        #expect(call.contains("usageThresholds:appDelegate.workspace.usageThresholds"), "Settings is not handed the workspace's threshold store")
    }

    /// **Real app persistence (review finding 1).** `PaneWorkspace.init`
    /// builds its default store as
    /// `UsageThresholdSettings(defaults: AppRuntimeConfig.isRunningUnderTestHost ? nil : .standard)`:
    /// memory-only under the test host, `UserDefaults.standard` in the real
    /// app. The suite always runs under the test host, so no behavioural
    /// test can see the `.standard` branch; this scan pins the whole
    /// expression (whitespace squeezed). Vacuity: the file exists, is not
    /// empty and contains `UsageThresholdSettings(`, and the expression is
    /// required to be present as a whole, so a renamed or moved block fails
    /// loudly.
    ///
    /// Production edits that make this fail, in
    /// `KlassTerm/Workspace/PaneWorkspace.swift` (the line after
    /// `self.usageThresholds = usageThresholdSettings ??`): (a) before
    /// `UsageThresholdSettings(defaults: AppRuntimeConfig.isRunningUnderTestHost ? nil : .standard)`,
    /// after `UsageThresholdSettings(defaults: nil)` (the app never
    /// persists); (b) swap the branches to
    /// `UsageThresholdSettings(defaults: AppRuntimeConfig.isRunningUnderTestHost ? .standard : nil)`
    /// (tests write the real defaults, the app never persists).
    @Test func theWorkspaceDefaultStorePersistsInTheRealApp() throws {
        let raw = try Self.source("Workspace/PaneWorkspace.swift", anchor: "UsageThresholdSettings(")
        #expect(
            Self.squeezed(raw).contains("UsageThresholdSettings(defaults:AppRuntimeConfig.isRunningUnderTestHost?nil:.standard)"),
            "the workspace's default threshold store is not memory-only under the test host and UserDefaults.standard otherwise"
        )
    }
}
