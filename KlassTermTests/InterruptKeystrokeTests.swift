import Foundation
import Testing
@testable import KlassTerm

/// Idle Reconcile Delivery, Amendment 2, batch B10 (row AK1, D12, SPB2,
/// SPB3): the pure predicate `PaneSession.isInterruptKeystroke(_:)`, which
/// decides whether one keystroke slice is a lone Esc or Ctrl-C.
///
/// **Byte provenance.** Every input is a literal byte array written out
/// here, never produced by the predicate or by SwiftTerm at run time. The
/// kitty forms follow SwiftTerm 1.20.0 at `5d14406` (the revision pinned in
/// `Package.resolved`), read in `Sources/SwiftTerm/KittyKeyboardEncoder.swift`
/// and `Sources/SwiftTerm/Mac/MacTerminalView.swift`:
///
/// - Esc under the disambiguate flag: `encodeFunctionalKey` `.escape` goes to
///   `encodeCsiU(overrideKeyCode: 27)`, so the body is `27` and the slice is
///   `ESC [ 2 7 u` (`buildCsi` prefixes `ESC [`, payload ends `u`).
/// - Ctrl-C: `kittyTextEvent` lowercases the key to `c` (U+0063 = 99) and
///   `encodeNonText` `.unicode` with disambiguate calls
///   `encodeCsiU(overrideKeyCode: 99)`.
/// - The modifier field is the modifier bits plus 1 (`modValue = modifiers
///   + 1`), with `KittyKeyboardModifiers` shift 1, alt 2, ctrl 4, super 8,
///   hyper 16, meta 32, capsLock 64, numLock 128. So Ctrl is `;5`, Caps Lock
///   alone `;65`, Ctrl plus Caps Lock `;69`, Shift `;2`, Shift plus Caps
///   Lock `;66`, Ctrl plus Alt `;7`, Ctrl plus Super `;13`, Ctrl plus Shift
///   plus Caps Lock `;70`, Num Lock alone `;129`. Lock bits are included
///   whenever any kitty flag is set (`includeLocks: !flags.isEmpty`).
/// - An event type is appended as `;<mod>:<type>` only under the report
///   events flag and never for a press (`includeType = includeEventType &&
///   event.eventType != .press`); `:1` press, `:2` repeat, `:3` release.
/// - The alternates field is `:<shifted>` then `:<base>` under the report
///   alternates flag; with no shifted key it is `::<base>`, and the base comes
///   from `kittyBaseLayoutKeyMap`, ASCII scalars only (at most 3 decimal
///   digits).
///
/// ASCII used: ESC 0x1b, `[` 0x5b, `;` 0x3b, `:` 0x3a, `u` 0x75, `~` 0x7e,
/// `X` 0x58, `a` 0x61, digits `0`-`9` are 0x30-0x39. 8-bit CSI is 0x9b.
@MainActor
@Suite("Interrupt keystroke forms (Amendment 2, D12)")
struct InterruptKeystrokeTests {

    /// One named slice.
    nonisolated struct Form: Sendable, CustomTestStringConvertible {
        let name: String
        let bytes: [UInt8]
        var testDescription: String { name }
    }

    /// D12's accepted forms, plus two alternate lengths D12's grammar
    /// accepts (1 and 2 digits) so an implementation that demands exactly
    /// 3 digits fails.
    nonisolated static let accepted: [Form] = [
        Form(name: "legacy Esc 0x1b", bytes: [0x1b]),
        Form(name: "legacy Ctrl-C 0x03", bytes: [0x03]),
        // ESC [ 2 7 u
        Form(name: "kitty Esc ESC[27u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x75]),
        // ESC [ 2 7 ; 6 5 u  (Caps Lock 64 + 1)
        Form(name: "Caps Lock Esc ESC[27;65u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x36, 0x35, 0x75]),
        // ESC [ 9 9 ; 5 u  (Ctrl 4 + 1)
        Form(name: "kitty Ctrl-C ESC[99;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x35, 0x75]),
        // ESC [ 9 9 ; 6 9 u  (Ctrl 4 + Caps Lock 64 + 1)
        Form(name: "Caps Lock Ctrl-C ESC[99;69u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x36, 0x39, 0x75]),
        // ESC [ 9 9 : : 1 0 5 ; 5 u  (base-layout alternate `i` = 105)
        Form(name: "Ctrl-C with base alternate ESC[99::105;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x31, 0x30, 0x35, 0x3b, 0x35, 0x75]),
        // ESC [ 9 9 : : 1 2 6 ; 6 9 u  (13 bytes, the longest accepted form)
        Form(name: "Caps Lock Ctrl-C with base alternate ESC[99::126;69u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x31, 0x32, 0x36, 0x3b, 0x36, 0x39, 0x75]),
        // ESC [ 9 9 : : 9 ; 5 u  (1-digit alternate, `\t` = 9 is ASCII)
        Form(name: "Ctrl-C with 1-digit alternate ESC[99::9;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x39, 0x3b, 0x35, 0x75]),
        // ESC [ 9 9 : : 5 9 ; 6 9 u  (2-digit alternate, `;` = 59 is ASCII)
        Form(name: "Caps Lock Ctrl-C with 2-digit alternate ESC[99::59;69u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x35, 0x39, 0x3b, 0x36, 0x39, 0x75]),
    ]

    /// D12's rejected forms (the amendment's AK1 reject list, in order), then
    /// extra arms for each grammar clause the list leaves unpinned.
    nonisolated static let rejected: [Form] = [
        Form(name: "empty", bytes: []),
        Form(name: "Esc Esc", bytes: [0x1b, 0x1b]),
        // ESC [ 2 7  (prefix, no final u)
        Form(name: "prefix ESC[27", bytes: [0x1b, 0x5b, 0x32, 0x37]),
        // ESC [ 2 7 u X
        Form(name: "trailing junk ESC[27uX", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x75, 0x58]),
        // ESC [ 2 7 u ESC [ 2 7 u
        Form(name: "concatenation ESC[27uESC[27u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x75, 0x1b, 0x5b, 0x32, 0x37, 0x75]),
        // ;1 = no modifiers spelled out
        Form(name: "explicit no-modifier ESC[27;1u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x31, 0x75]),
        // ;2 = Shift
        Form(name: "Shift Esc ESC[27;2u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x32, 0x75]),
        // ;66 = Shift 1 + Caps Lock 64 + 1
        Form(name: "Shift Caps Lock Esc ESC[27;66u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x36, 0x36, 0x75]),
        // ;129 = Num Lock 128 + 1
        Form(name: "Num Lock Esc ESC[27;129u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x31, 0x32, 0x39, 0x75]),
        // ;1:3 = release event
        Form(name: "Esc release ESC[27;1:3u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x31, 0x3a, 0x33, 0x75]),
        // ;65:2 = Caps Lock repeat
        Form(name: "Caps Lock Esc repeat ESC[27;65:2u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x36, 0x35, 0x3a, 0x32, 0x75]),
        // plain `c`, no Ctrl
        Form(name: "plain c ESC[99u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x75]),
        // ;6 = Ctrl 4 + Shift 1 + 1
        Form(name: "Ctrl-Shift-C ESC[99;6u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x36, 0x75]),
        // ;7 = Ctrl 4 + Alt 2 + 1
        Form(name: "Ctrl-Alt-C ESC[99;7u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x37, 0x75]),
        // ;13 = Ctrl 4 + Super 8 + 1
        Form(name: "Ctrl-Super-C ESC[99;13u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x31, 0x33, 0x75]),
        // ;70 = Ctrl 4 + Shift 1 + Caps Lock 64 + 1
        Form(name: "Ctrl-Shift-C with Caps Lock ESC[99;70u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x37, 0x30, 0x75]),
        // ;5:1 = explicit press event type
        Form(name: "Ctrl-C press type ESC[99;5:1u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x35, 0x3a, 0x31, 0x75]),
        // no final byte
        Form(name: "prefix ESC[99;5", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x35]),
        // wrong final byte
        Form(name: "tilde final ESC[99;5~", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x35, 0x7e]),
        // alternate 0 (leading zero rule)
        Form(name: "zero alternate ESC[99::0;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x30, 0x3b, 0x35, 0x75]),
        // alternate 0105 (leading zero, 4 digits)
        Form(name: "leading-zero alternate ESC[99::0105;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x30, 0x31, 0x30, 0x35, 0x3b, 0x35, 0x75]),
        // alternate 1050 (4 digits). 13 bytes: ESC [ 9 9 : : 1 0 5 0 ; 5 u.
        Form(name: "4-digit alternate ESC[99::1050;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x31, 0x30, 0x35, 0x30, 0x3b, 0x35, 0x75]),
        // shifted-key alternate `C` = 67
        Form(name: "shifted alternate ESC[99:67:99;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x36, 0x37, 0x3a, 0x39, 0x39, 0x3b, 0x35, 0x75]),
        // empty base alternate
        Form(name: "empty alternate ESC[99::;5u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x3b, 0x35, 0x75]),
        // Cyrillic `с` = U+0441 = 1089 with base `c` (residual RK5)
        Form(name: "non-Latin Ctrl-C ESC[1089::99;5u", bytes: [0x1b, 0x5b, 0x31, 0x30, 0x38, 0x39, 0x3a, 0x3a, 0x39, 0x39, 0x3b, 0x35, 0x75]),
        // uppercase `C` = 67 with Ctrl
        Form(name: "uppercase key code ESC[67;5u", bytes: [0x1b, 0x5b, 0x36, 0x37, 0x3b, 0x35, 0x75]),
        // 8-bit CSI 0x9b then `27u`
        Form(name: "8-bit CSI 0x9b 27u", bytes: [0x9b, 0x32, 0x37, 0x75]),
        // Extra: 14 bytes, ESC [ 9 9 : : 1 0 5 0 ; 6 9 u (over the 13-byte cap)
        Form(name: "over-length 4-digit alternate ESC[99::1050;69u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x31, 0x30, 0x35, 0x30, 0x3b, 0x36, 0x39, 0x75]),
        // Extra: Ctrl modifier on Esc (Esc accepts only `;65`)
        Form(name: "Ctrl-Esc ESC[27;5u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x35, 0x75]),
        // Extra: Caps Lock alone on `c` (Ctrl-C requires Ctrl)
        Form(name: "Caps Lock c ESC[99;65u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3b, 0x36, 0x35, 0x75]),
        // Extra: alternate on Esc (alternates are for 99 only)
        Form(name: "alternate on Esc ESC[27::105u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3a, 0x3a, 0x31, 0x30, 0x35, 0x75]),
        // Extra: alternate with no modifier on 99 (99 requires one)
        Form(name: "alternate without Ctrl ESC[99::105u", bytes: [0x1b, 0x5b, 0x39, 0x39, 0x3a, 0x3a, 0x31, 0x30, 0x35, 0x75]),
        // Extra: junk before a kitty Esc
        Form(name: "leading junk aESC[27u", bytes: [0x61, 0x1b, 0x5b, 0x32, 0x37, 0x75]),
        // Extra: two legacy Ctrl-C bytes in one slice
        Form(name: "Ctrl-C Ctrl-C", bytes: [0x03, 0x03]),
        // Row 23: `;6` is Shift plus Ctrl (1 + 1 + 4); on Esc only `;65` is
        // accepted, so a `;6` whose `5` is missing must not pass. ESC [ 2 7 ; 6 u
        Form(name: "Esc with modifier 6 ESC[27;6u", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x36, 0x75]),
        // Row 23: ESC [ 2 7 ; 6  (modifier cut short, no final byte)
        Form(name: "Esc modifier 6 with no final byte ESC[27;6", bytes: [0x1b, 0x5b, 0x32, 0x37, 0x3b, 0x36]),
    ]

    /// **Fixture premise, green by design.** The two length-cap arms have the
    /// byte counts the amendment's cap rests on (13 accepted, 14 rejected),
    /// and no form is listed as both accepted and rejected.
    ///
    /// Production edit that makes this fail: none; it fails only if a
    /// fixture above is mistyped, which would make AK1's cap arms vacuous.
    @Test func fixturePremises() throws {
        let longest = try #require(Self.accepted.first { $0.name.hasPrefix("Caps Lock Ctrl-C with base alternate") }, "the 13-byte accept arm is listed")
        #expect(longest.bytes.count == 13, "the longest accepted form is not 13 bytes")
        #expect(Self.accepted.allSatisfy { $0.bytes.count <= 13 }, "an accepted form is over 13 bytes")
        let over = try #require(Self.rejected.first { $0.name.hasPrefix("over-length") }, "the 14-byte reject arm is listed")
        #expect(over.bytes.count == 14, "the over-length arm is not 14 bytes")
        for form in Self.rejected {
            #expect(!Self.accepted.contains { $0.bytes == form.bytes }, "a rejected form is also listed as accepted")
        }
    }

    /// **Row AK1, accept arms (RK1).** Each D12 form is a lone interrupt.
    /// Red on the six kitty arms and the two extra alternate-length arms at
    /// the I10 stub (the predicate is still 1-byte only); the two legacy arms
    /// are green throughout.
    ///
    /// Production edit that makes this fail: leave `isInterruptKeystroke`
    /// matching only `count == 1`; drop the Caps Lock modifier values `65`
    /// or `69`; require exactly 3 alternate digits; or omit the `::B` clause.
    @Test(arguments: Self.accepted)
    func anAcceptedFormIsAnInterrupt(_ form: Form) {
        #expect(PaneSession.isInterruptKeystroke(form.bytes[...]) == true, "an accepted interrupt form is not recognised")
    }

    /// **Row AK1, reject arms (RK3, SPB2, SPB3), guards: green at the stub
    /// by design.** Each form is not a lone interrupt.
    ///
    /// Production edit that makes this fail: a prefix match (`ESC[27`, the
    /// concatenation, trailing junk); a suffix match (leading junk); accept
    /// any `;N` (Shift, Shift plus Caps Lock `;66`, `;70`, `;7`, `;13`, Num
    /// Lock); accept event types; accept a leading-zero, empty, 4-digit or
    /// shifted alternate; accept an alternate on 27 or a 99 with no
    /// modifier; accept 8-bit CSI; drop the length cap together with the
    /// digit limit.
    @Test(arguments: Self.rejected)
    func aRejectedFormIsNotAnInterrupt(_ form: Form) {
        #expect(PaneSession.isInterruptKeystroke(form.bytes[...]) == false, "a rejected form was recognised as an interrupt")
    }

    /// **Row AK1, slice indexing.** The keystroke path hands the predicate a
    /// slice, which need not start at index 0. Each accepted form preceded
    /// by one byte in a larger buffer, passed as `dropFirst()`, is still an
    /// interrupt; the same with a rejected form is not. Red on the kitty
    /// accept arms at the stub (as above).
    ///
    /// Production edit that makes this fail: index the slice from 0 (reads
    /// the wrong byte, or traps); compare against the whole base buffer.
    @Test func theSliceNeedNotStartAtIndexZero() throws {
        for form in Self.accepted {
            let buffer: [UInt8] = [0x00] + form.bytes
            let slice = buffer.dropFirst()
            try #require(slice.startIndex == 1, "premise: the slice starts at index 1")
            #expect(PaneSession.isInterruptKeystroke(slice) == true, "an accepted form at a non-zero start index is not recognised")
        }
        for form in Self.rejected {
            let buffer: [UInt8] = [0x1b] + form.bytes
            let slice = buffer.dropFirst()
            #expect(PaneSession.isInterruptKeystroke(slice) == false, "a rejected form at a non-zero start index was recognised")
        }
    }
}
