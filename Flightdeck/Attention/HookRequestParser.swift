import Foundation

/// Parses one HTTP/1.1 request against the P3 plan's deliberately minimal,
/// strict wire contract (section 1.4):
/// ```
/// POST /hook HTTP/1.1
/// X-Flightdeck-Token: <64 hex chars>
/// Content-Type: application/json
/// Content-Length: <= 262144
/// Connection: close
///
/// <the raw hook JSON, unmodified>
/// ```
/// **Pure. No socket, no `NWConnection`, no knowledge of which tokens are
/// currently registered or retired.** This is the seam that makes every
/// malformed-input recovery-matrix row (10, 14, 15) and the wire-level half
/// of falsifiability property P5 testable with a plain byte array, no
/// listener required. `HookListener`/`AttentionCenter` layer on top of this:
/// they own the actual token REGISTRY (so "is this SPECIFIC token known, or
/// was it retired" - matrix rows 4/7, property P2's falsification - is
/// `AttentionCenter.register`/`.retire`'s job, exercised by
/// `AttentionCenterTests`, not this file) and the 503 in-flight/rate-limit
/// statuses, which are connection- and token-bucket-level concerns this pure
/// function has no state to track.
///
/// **Property P5's core claim - "the token check runs before the body is
/// surfaced" - is enforced by CONTROL FLOW, not merely by convention**: the
/// `X-Flightdeck-Token` header is validated for presence and shape
/// immediately after the request line/method/path are confirmed, and
/// strictly BEFORE `Content-Length` is even inspected for the 411/413
/// checks, and long before the body bytes (whether complete or not) are
/// ever sliced out of `buffer`. A malformed/oversized body behind a missing
/// or malformed token therefore always surfaces as `401`, never `411`/`413`.
nonisolated enum HookRequestParser {
    enum Outcome: Equatable {
        /// The one success case: a syntactically well-formed
        /// `X-Flightdeck-Token` header was present and the full body (per
        /// `Content-Length`) has arrived. Whether this SPECIFIC token is
        /// actually registered (vs. unknown or retired) is NOT this type's
        /// concern - see this enum's own header comment.
        case authorized(token: SpawnToken, body: Data)
        /// Slice F: the same token gate and body rules, for
        /// `POST /statusline` (a Claude pane's injected status line). `/hook`
        /// is unchanged.
        case authorizedStatusLine(token: SpawnToken, body: Data)
        /// Inter-Session Messaging: `POST /deliver`, the synchronous
        /// delivery hooks' route. Same gates as `/hook`.
        ///
        /// Test-first checkpoint: declared, never produced yet; `/deliver`
        /// still falls through to the unknown-path `404`.
        case authorizedDelivery(token: SpawnToken, body: Data)
        /// Inter-Session Messaging: `POST /mcp`, the `flightdeck` MCP
        /// server. Same gates as `/hook`.
        case authorizedMCP(token: SpawnToken, body: Data)
        case reject(status: Int, reason: String)
        /// The header block, or the body per `Content-Length`, has not
        /// fully arrived yet. `HookListener` accumulates more bytes and
        /// calls `parse(_:maxBody:)` again with the larger buffer - this
        /// case carries no partial state of its own, so re-parsing from
        /// scratch on every call is the whole design; a raw TCP byte stream
        /// gives no cheaper alternative anyway.
        case needMoreData
    }

    /// A defensive ceiling on the HEADER block alone, independent of
    /// `maxBody` (which caps only the body per `Content-Length`). Not named
    /// in the plan's recovery matrix, but with no cap here a client that
    /// never sends `\r\n\r\n` would make `HookListener` accumulate an
    /// unbounded buffer waiting for a header terminator that never arrives.
    private static let maxHeaderBytes = 8192

    private static let tokenHeaderName = "x-flightdeck-token"
    private static let contentLengthHeaderName = "content-length"
    private static let transferEncodingHeaderName = "transfer-encoding"
    private static let allowedPath = "/hook"
    /// Slice F: `POST /statusline` (a Claude pane's injected status line)
    /// shares every gate `/hook` has - method, token, `Content-Length` -
    /// differing only in which `Outcome` case a successful parse produces.
    /// Only this EXACT path is the route (no prefix match): a suffix, a
    /// trailing slash, or a query string is a 404, same as any other unknown
    /// path.
    private static let statusLinePath = "/statusline"
    /// Inter-Session Messaging: the synchronous delivery hooks' route. Same
    /// gates as `/hook`, no prefix matching.
    private static let deliverPath = "/deliver"
    /// Inter-Session Messaging: the `flightdeck` MCP server's route. Same
    /// gates as `/hook`, no prefix matching.
    private static let mcpPath = "/mcp"
    private static let headerTerminator = Data([0x0d, 0x0a, 0x0d, 0x0a]) // "\r\n\r\n"

    static func parse(_ buffer: [UInt8], maxBody: Int) -> Outcome {
        let data = Data(buffer)

        guard let headerEnd = data.range(of: headerTerminator) else {
            if data.count > maxHeaderBytes {
                return .reject(status: 400, reason: "header block exceeds \(maxHeaderBytes) bytes with no terminator")
            }
            return .needMoreData
        }

        let headerBlock = data.subdata(in: data.startIndex..<headerEnd.lowerBound)
        guard let headerText = String(data: headerBlock, encoding: .utf8) else {
            return .reject(status: 400, reason: "headers are not valid UTF-8")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .reject(status: 400, reason: "empty request line")
        }
        let requestLineParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestLineParts.count >= 2 else {
            return .reject(status: 400, reason: "malformed request line: \(requestLine)")
        }
        let method = String(requestLineParts[0])
        let path = String(requestLineParts[1])

        // Path before method, matching the plan's own listed order (section
        // 1.4): a request to the wrong path is "not found" regardless of
        // method. Slice F: exactly `/statusline` is the other route - no
        // prefix match, so `/statusline/claude`, `/statuslinex`,
        // `/statusline/` and `/statusline?x=1` are all 404s.
        guard path == allowedPath || path == statusLinePath || path == deliverPath || path == mcpPath else {
            return .reject(status: 404, reason: "unknown path \(path)")
        }
        guard method == "POST" else {
            return .reject(status: 405, reason: "method \(method) not allowed")
        }

        // Headers, keyed lowercase - deliberately NOT scanning the request
        // line itself for a header-shaped substring, so a request that
        // smuggles `X-Flightdeck-Token: ...` into the request line instead
        // of a real header line is never authorized on that basis (one of
        // the "token on the wrong line" shapes `HookRequestParserTests`
        // covers).
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            // First occurrence wins; a duplicated header is not this
            // parser's problem to disambiguate, and nothing in the wire
            // contract ever sends the same header twice.
            if headers[name] == nil {
                headers[name] = value
            }
        }

        // The token gate. Property P5: this runs BEFORE `Content-Length` is
        // even read (the 411/413 checks below), and long before any body
        // byte is sliced out of `data` - a missing/malformed token is
        // rejected without this function ever looking at the body at all,
        // complete or not.
        guard let tokenValue = headers[tokenHeaderName], isWellFormedTokenHex(tokenValue) else {
            return .reject(status: 401, reason: "missing or malformed \(tokenHeaderName) header")
        }

        // Never attempt chunked decoding (CLAUDE.md/plan section 1.4,
        // matrix row 15) - `Transfer-Encoding`'s mere PRESENCE is rejected,
        // regardless of its value.
        guard headers[transferEncodingHeaderName] == nil else {
            return .reject(status: 400, reason: "Transfer-Encoding is not supported")
        }

        guard let contentLengthText = headers[contentLengthHeaderName], let contentLength = Int(contentLengthText), contentLength >= 0 else {
            return .reject(status: 411, reason: "missing or malformed Content-Length")
        }
        guard contentLength <= maxBody else {
            return .reject(status: 413, reason: "Content-Length \(contentLength) exceeds the \(maxBody)-byte cap")
        }

        let bodyStart = headerEnd.upperBound
        let availableBodyBytes = data.count - bodyStart
        guard availableBodyBytes >= contentLength else {
            return .needMoreData
        }

        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))
        let token = SpawnToken(hex: tokenValue.lowercased())
        switch path {
        case statusLinePath:
            return .authorizedStatusLine(token: token, body: body)
        case deliverPath:
            return .authorizedDelivery(token: token, body: body)
        case mcpPath:
            return .authorizedMCP(token: token, body: body)
        default:
            return .authorized(token: token, body: body)
        }
    }

    /// 64 lowercase-or-uppercase hex characters - matching
    /// `SpawnToken.mint()`'s exact output shape (32 bytes, hex-encoded).
    /// Deliberately a SHAPE check only: this function has no registry to
    /// check the value against, so a syntactically valid but never-minted
    /// token still reaches `.authorized` here - `AttentionCenter.route`
    /// is where an unknown value is actually refused.
    private static func isWellFormedTokenHex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isHexDigit }
    }
}
