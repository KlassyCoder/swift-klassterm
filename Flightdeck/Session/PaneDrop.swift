import AppKit
import Foundation

/// The pure, SwiftTerm-free seam behind dropping files, web links, or plain
/// text onto a pane. See the run record's plan ("File Drop Into Panes") and
/// its Amendment 1 for the full recovery matrix and safety-property table;
/// this file is the implementation those documents were written against.
///
/// A drag carries one or more pasteboard items, each with up to three
/// representations Flightdeck reads: a file URL, a web URL, and plain text.
/// HTML, RTF, images, and file promises are never read. The drag's KIND
/// (`PaneDropKind`) is decided once, over every item, by precedence: files,
/// then links, then text - never per item - and an item that lacks the
/// drag's own kind's representation refuses the whole drop rather than
/// silently degrading to a lesser kind.
nonisolated enum PaneDropRefusal: Error, Equatable, Sendable {
    case paneUnavailable
    case paneNotRunning
    /// No items at all, or (for a text drag) text that is empty once
    /// normalised.
    case noUsableContent
    /// An item carrying none of the three representations Flightdeck reads
    /// (an image-only item, a file promise, RTF with no plain text).
    case unsupportedContent
    /// An item that lacks the drag's own kind's representation - a file
    /// item beside a web-link item, a link item beside a text-only item.
    case mixedContent
    case tooManyItems(count: Int)
    case notALocalFileURL
    case unrepresentablePath
    case controlCharacter
    case unsupportedLinkScheme
    case malformedLink
    /// Text containing a line feed or a tab while the child has not
    /// enabled bracketed paste (mode 2004): typed outside a paste, either
    /// one would act on the child rather than merely being inserted.
    case needsBracketedPaste
    case tooLarge(byteCount: Int)
}

nonisolated enum PaneDropKind: Equatable, Sendable {
    case files
    case links
    case text
}

/// One pasteboard item's three usable representations, as raw strings taken
/// directly off the pasteboard - never through `NSPasteboard.readObjects`,
/// which silently skips an item carrying none of the requested classes
/// (measured: a two-item pasteboard with one URL item and one text-only
/// item yields only the URL, with no way to tell the text item was there at
/// all). Reading per item, per representation, is what lets a mixed drag be
/// refused instead of silently and partially delivered.
nonisolated struct PaneDropItem: Equatable, Sendable {
    /// `public.file-url`.
    var fileURLString: String?
    /// `public.url`.
    var urlString: String?
    /// `public.utf8-plain-text`.
    var text: String?

    init(fileURLString: String? = nil, urlString: String? = nil, text: String? = nil) {
        self.fileURLString = fileURLString
        self.urlString = urlString
        self.text = text
    }
}

nonisolated enum PaneDropDecision: Equatable, Sendable {
    case deliver(payload: [UInt8])
    case refuse(PaneDropRefusal)
}

nonisolated enum PaneDropFormatter {
    /// Bounds the number of path/link/text tokens handed to the child per
    /// drop.
    static let maxItemCount = 1_000
    /// Bounds the UTF-8 bytes of the formatted text per write (markers
    /// excluded).
    static let maxByteCount = 262_144
    /// Bounds the raw UTF-8 bytes of a text drag BEFORE normalising, so a
    /// pathological drag cannot make normalisation itself expensive.
    /// Normalising can only shrink text (every CRLF becomes one LF), so
    /// anything that will end up under `maxByteCount` is already under this.
    static let maxRawTextByteCount = 2 * maxByteCount

    static let bracketedPasteStart: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E]
    static let bracketedPasteEnd: [UInt8] = [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]

    /// U+0000-U+001F, U+007F, U+0080-U+009F, as an explicit list rather
    /// than a Unicode category - a category (`CharacterSet.controlCharacters`)
    /// also covers format characters like ZWJ/ZWNJ, which are legitimate in
    /// Persian and Indic filenames and must pass through unchanged.
    static func isForbiddenScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if value <= 0x1F { return true }
        if value == 0x7F { return true }
        if value >= 0x80 && value <= 0x9F { return true }
        return false
    }

    private static let unescapedSafePunctuation: Set<Unicode.Scalar> = ["/", ".", "_", "-", "+", ",", ":", "@", "%"]

    /// Backslash-escapes every printable-ASCII scalar that is not
    /// alphanumeric and not one of `/ . _ - + , : @ %` (Terminal.app's own
    /// convention). Everything else, including all non-ASCII, is emitted
    /// unchanged.
    static func escape(_ path: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in path.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value <= 0x7E {
                let isAlphanumeric = (scalar.value >= 0x30 && scalar.value <= 0x39)
                    || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                    || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                if !isAlphanumeric && !unescapedSafePunctuation.contains(scalar) {
                    result.append("\\")
                }
            }
            result.append(scalar)
        }
        return String(result)
    }

    /// A local, absolute file path from a raw `public.file-url` string.
    /// Order, first failure wins: parse; if the parse is not itself a file
    /// URL, fall back to `NSURL(string:)?.filePathURL`; a non-local host
    /// refuses; an empty decoded path refuses; a relative path refuses;
    /// any forbidden scalar refuses; one trailing `/` is dropped (except
    /// the root `/` itself).
    ///
    /// **The `NSURL` fallback branch is not the one a live Finder
    /// file-reference URL actually takes, measured on macOS 26.** A live
    /// reference URL (`file:///.file/id=...`, e.g. from
    /// `CFURLCreateFileReferenceURL`) already has `isFileURL == true`
    /// through plain `URL(string:)`, and its `path(percentEncoded:)` is
    /// already the canonical, symlink-resolved path - so `isFileURL` never
    /// reads `false` for it here, and the fallback branch is never entered
    /// on this OS. **[M]** Only a DEAD reference (its file deleted or moved)
    /// has `isFileURL == false`, with scheme
    /// `com-apple-unresolvable-file-reference-url`; for it the
    /// `NSURL(string:)?.filePathURL` fallback also resolves to `nil`,
    /// **[M]** so a dead reference is refused `.notALocalFileURL` either
    /// way. The fallback is kept as an **unmeasured** defensive branch for
    /// the macOS 14 floor - `URL` bridges to `NSURL` underneath, and older
    /// Foundation resolving a live reference differently than macOS 26 does
    /// is not ruled out, just never observed. **[I]**
    static func path(fromFileURLString string: String) -> Result<String, PaneDropRefusal> {
        guard let parsed = URL(string: string) else {
            return .failure(.notALocalFileURL)
        }
        var url = parsed
        if !url.isFileURL {
            guard let resolved = NSURL(string: string)?.filePathURL else {
                return .failure(.notALocalFileURL)
            }
            url = resolved
        }
        if let host = url.host(percentEncoded: false), !host.isEmpty, host.lowercased() != "localhost" {
            return .failure(.notALocalFileURL)
        }
        let decodedPath = url.path(percentEncoded: false)
        if decodedPath.isEmpty {
            return .failure(.unrepresentablePath)
        }
        if !decodedPath.hasPrefix("/") {
            return .failure(.notALocalFileURL)
        }
        for scalar in decodedPath.unicodeScalars {
            if isForbiddenScalar(scalar) {
                return .failure(.controlCharacter)
            }
        }
        if decodedPath.count > 1 && decodedPath.hasSuffix("/") {
            return .success(String(decodedPath.dropLast()))
        }
        return .success(decodedPath)
    }

    /// A web link from a raw `public.url` string. Trims surrounding
    /// whitespace and newlines, then requires an `http`/`https` scheme
    /// (case-insensitive) and a non-empty host. The inserted form is
    /// `absoluteString`, which `URL(string:)` already percent-encodes on
    /// this SDK (spaces, control characters, non-ASCII); the forbidden-
    /// scalar and space check afterward is defence in depth, not the
    /// primary guard.
    static func link(fromURLString string: String) -> Result<String, PaneDropRefusal> {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            return .failure(.malformedLink)
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .failure(.unsupportedLinkScheme)
        }
        guard let host = url.host(percentEncoded: false), !host.isEmpty else {
            return .failure(.malformedLink)
        }
        let absolute = url.absoluteString
        for scalar in absolute.unicodeScalars {
            if isForbiddenScalar(scalar) || scalar.value == 0x20 {
                return .failure(.malformedLink)
            }
        }
        return .success(absolute)
    }

    /// Plain text, the injection surface. In order: normalise line endings
    /// (CRLF then any remaining lone CR become LF), trim a trailing run of
    /// LF, refuse if now empty, refuse (never strip) any forbidden scalar
    /// other than LF/TAB, refuse LF or TAB while bracketed paste is off,
    /// then bound the final UTF-8 byte count. A raw text far larger than
    /// the final cap is refused before normalising at all, so a
    /// pathological drag cannot make normalising itself expensive.
    static func normalizedText(_ raw: String, bracketedPaste: Bool) -> Result<String, PaneDropRefusal> {
        let rawByteCount = raw.utf8.count
        if rawByteCount > maxRawTextByteCount {
            return .failure(.tooLarge(byteCount: rawByteCount))
        }

        var normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        normalized = normalized.replacingOccurrences(of: "\r", with: "\n")
        while normalized.hasSuffix("\n") {
            normalized.removeLast()
        }
        if normalized.isEmpty {
            return .failure(.noUsableContent)
        }

        var containsLineFeed = false
        var containsTab = false
        for scalar in normalized.unicodeScalars {
            if scalar.value == 0x0A {
                containsLineFeed = true
                continue
            }
            if scalar.value == 0x09 {
                containsTab = true
                continue
            }
            if isForbiddenScalar(scalar) {
                return .failure(.controlCharacter)
            }
        }
        if !bracketedPaste && (containsLineFeed || containsTab) {
            return .failure(.needsBracketedPaste)
        }

        let byteCount = normalized.utf8.count
        if byteCount > maxByteCount {
            return .failure(.tooLarge(byteCount: byteCount))
        }
        return .success(normalized)
    }

    /// The drag's kind, decided once over every item, and whether it is
    /// mixed. Precedence, first failure wins: no items; more than
    /// `maxItemCount` items; any item with none of the three
    /// representations; then the kind itself (files, else links, else
    /// text, by precedence over the whole drag); then, only once the kind
    /// is settled, any item that lacks THAT kind's own representation.
    static func kind(of items: [PaneDropItem]) -> Result<PaneDropKind, PaneDropRefusal> {
        if items.isEmpty {
            return .failure(.noUsableContent)
        }
        if items.count > maxItemCount {
            return .failure(.tooManyItems(count: items.count))
        }
        for item in items where item.fileURLString == nil && item.urlString == nil && item.text == nil {
            return .failure(.unsupportedContent)
        }

        let resolvedKind: PaneDropKind
        if items.contains(where: { $0.fileURLString != nil }) {
            resolvedKind = .files
        } else if items.contains(where: { $0.urlString != nil }) {
            resolvedKind = .links
        } else {
            resolvedKind = .text
        }

        for item in items {
            switch resolvedKind {
            case .files where item.fileURLString == nil,
                 .links where item.urlString == nil,
                 .text where item.text == nil:
                return .failure(.mixedContent)
            default:
                continue
            }
        }
        return .success(resolvedKind)
    }

    /// Runs `kind(of:)`, then per-item validation in pasteboard order (first
    /// failure wins), then the kind's join rule, then the byte cap. Files
    /// and links are space-joined with one trailing space; text items are
    /// joined with `"\n"` and handed to `normalizedText`.
    static func content(for items: [PaneDropItem], bracketedPaste: Bool) -> Result<String, PaneDropRefusal> {
        switch kind(of: items) {
        case .failure(let refusal):
            return .failure(refusal)
        case .success(.files):
            var escapedPaths: [String] = []
            for item in items {
                guard let fileURLString = item.fileURLString else { continue }
                switch path(fromFileURLString: fileURLString) {
                case .failure(let refusal):
                    return .failure(refusal)
                case .success(let resolvedPath):
                    escapedPaths.append(escape(resolvedPath))
                }
            }
            let text = escapedPaths.joined(separator: " ") + " "
            let byteCount = text.utf8.count
            if byteCount > maxByteCount {
                return .failure(.tooLarge(byteCount: byteCount))
            }
            return .success(text)
        case .success(.links):
            var links: [String] = []
            for item in items {
                guard let urlString = item.urlString else { continue }
                switch link(fromURLString: urlString) {
                case .failure(let refusal):
                    return .failure(refusal)
                case .success(let formattedLink):
                    links.append(formattedLink)
                }
            }
            let text = links.joined(separator: " ") + " "
            let byteCount = text.utf8.count
            if byteCount > maxByteCount {
                return .failure(.tooLarge(byteCount: byteCount))
            }
            return .success(text)
        case .success(.text):
            let joined = items.compactMap { $0.text }.joined(separator: "\n")
            return normalizedText(joined, bracketedPaste: bracketedPaste)
        }
    }

    static func payload(text: String, bracketedPaste: Bool) -> [UInt8] {
        let utf8Bytes = Array(text.utf8)
        guard bracketedPaste else { return utf8Bytes }
        return bracketedPasteStart + utf8Bytes + bracketedPasteEnd
    }
}

/// Main-actor (project default): reads `PaneSessionState`.
enum PaneDropPlanner {
    /// Precedence: no session at all (`nil`) refuses `.paneUnavailable`; a
    /// session whose state is not `.running` refuses `.paneNotRunning`
    /// (checked before any content decision, so a drop's content is never
    /// even inspected on a pane with no live child); otherwise
    /// `PaneDropFormatter.content(for:bracketedPaste:)` decides everything
    /// else.
    static func decide(items: [PaneDropItem], state: PaneSessionState?, bracketedPasteMode: Bool) -> PaneDropDecision {
        guard let state else {
            return .refuse(.paneUnavailable)
        }
        guard state == .running else {
            return .refuse(.paneNotRunning)
        }
        switch PaneDropFormatter.content(for: items, bracketedPaste: bracketedPasteMode) {
        case .failure(let refusal):
            return .refuse(refusal)
        case .success(let text):
            return .deliver(payload: PaneDropFormatter.payload(text: text, bracketedPaste: bracketedPasteMode))
        }
    }

    static func dragOperation(for decision: PaneDropDecision, sourceMask: NSDragOperation) -> NSDragOperation {
        guard case .deliver = decision else {
            return []
        }
        if sourceMask.contains(.copy) { return .copy }
        if sourceMask.contains(.generic) { return .generic }
        if sourceMask.contains(.link) { return .link }
        return []
    }
}
