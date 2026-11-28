import Foundation
import Testing
@testable import Flightdeck

/// Inter-Session Messaging, Slice A: the two new routes in
/// `HookRequestParser` (plan section 8). `POST /deliver` and `POST /mcp`
/// each get their own outcome under exactly `/hook`'s gates, in the same
/// order (path, method, token, length), with no prefix matching. Rows T6
/// (GET/DELETE are 405 before the token is read), D16 and T18 (413, token
/// before length), and the path's trailing-junk rows.
///
/// `/hook` and `/statusline` keep their outcomes (the characterisation
/// halves), so no existing route changes.
@Suite("HookRequestParser messaging routes")
struct MessagingRequestParserTests {
    private let validToken = String(repeating: "b", count: 64)
    private let maxBody = 262_144

    private func request(method: String = "POST", path: String, token: String?, body: String, contentLength: Int? = nil) -> [UInt8] {
        var text = "\(method) \(path) HTTP/1.1\r\n"
        if let token { text += "X-Flightdeck-Token: \(token)\r\n" }
        text += "Content-Type: application/json\r\n"
        text += "Content-Length: \(contentLength ?? body.utf8.count)\r\n"
        text += "Connection: close\r\n\r\n"
        text += body
        return Array(text.utf8)
    }

    /// `POST /deliver` is `.authorizedDelivery` and `POST /mcp` is
    /// `.authorizedMCP`, each carrying the lowercased token and the body
    /// unchanged. `/hook` and `/statusline` are unchanged.
    ///
    /// Production edit that makes this fail: leave either path a 404; map
    /// `/deliver` to `.authorized` (it would feed attention).
    @Test func eachMessagingPathIsItsOwnOutcome() {
        let body = #"{"hook_event_name":"PostToolUse"}"#
        let deliver = HookRequestParser.parse(request(path: "/deliver", token: validToken.uppercased(), body: body), maxBody: maxBody)
        #expect(deliver == .authorizedDelivery(token: SpawnToken(hex: validToken), body: Data(body.utf8)))
        let mcp = HookRequestParser.parse(request(path: "/mcp", token: validToken, body: #"{"jsonrpc":"2.0"}"#), maxBody: maxBody)
        #expect(mcp == .authorizedMCP(token: SpawnToken(hex: validToken), body: Data(#"{"jsonrpc":"2.0"}"#.utf8)))

        let hook = HookRequestParser.parse(request(path: "/hook", token: validToken, body: "{}"), maxBody: maxBody)
        #expect(hook == .authorized(token: SpawnToken(hex: validToken), body: Data("{}".utf8)))
        let statusLine = HookRequestParser.parse(request(path: "/statusline", token: validToken, body: "{}"), maxBody: maxBody)
        #expect(statusLine == .authorizedStatusLine(token: SpawnToken(hex: validToken), body: Data("{}".utf8)))
    }

    /// The path's trailing-junk rows: only the exact paths are routes. The
    /// paired positives are in the same body, so the negatives cannot pass
    /// on a parser that routes neither.
    ///
    /// Production edit that makes this fail: `hasPrefix` matching.
    @Test func onlyTheExactMessagingPathsAreRoutes() {
        for path in ["/mcp/", "/mcpx", "/mcp?x=1", "/MCP", "/mcp/tools", "/deliver/", "/deliverx", "/deliver?e=1", "/DELIVER"] {
            let outcome = HookRequestParser.parse(request(path: path, token: validToken, body: "{}"), maxBody: maxBody)
            #expect(outcome == .reject(status: 404, reason: "unknown path \(path)"), "\(path) is not a route")
        }
        let exactDeliver = HookRequestParser.parse(request(path: "/deliver", token: validToken, body: "{}"), maxBody: maxBody)
        let exactMCP = HookRequestParser.parse(request(path: "/mcp", token: validToken, body: "{}"), maxBody: maxBody)
        #expect(exactDeliver == .authorizedDelivery(token: SpawnToken(hex: validToken), body: Data("{}".utf8)))
        #expect(exactMCP == .authorizedMCP(token: SpawnToken(hex: validToken), body: Data("{}".utf8)))
    }

    /// **Row T6.** `GET /mcp` (Claude's SSE probe, M8) and `DELETE /mcp`
    /// are 405, decided before the token: a GET with no token is still 405.
    ///
    /// Production edit that makes this fail: check the token before the
    /// method (401); accept GET.
    @Test func getAndDeleteAre405() {
        for method in ["GET", "DELETE"] {
            let outcome = HookRequestParser.parse(request(method: method, path: "/mcp", token: nil, body: ""), maxBody: maxBody)
            #expect(outcome == .reject(status: 405, reason: "method \(method) not allowed"))
        }
        let deliverGet = HookRequestParser.parse(request(method: "GET", path: "/deliver", token: validToken, body: ""), maxBody: maxBody)
        #expect(deliverGet == .reject(status: 405, reason: "method GET not allowed"))
    }

    /// **Rows D16 and T18.** A `Content-Length` over 262,144 on either route
    /// is 413, but only behind a well-formed token: the same oversize
    /// request with no token is 401. Nothing past the headers is needed to
    /// decide either.
    ///
    /// Production edit that makes this fail: skip the cap on the new
    /// routes; check length before the token.
    @Test func anOversizedMessagingBodyIs413OnlyBehindAToken() {
        for path in ["/deliver", "/mcp"] {
            let oversized = HookRequestParser.parse(request(path: path, token: validToken, body: "", contentLength: 262_145), maxBody: maxBody)
            guard case .reject(413, _) = oversized else {
                Issue.record("\(path): expected 413, got \(oversized)")
                continue
            }
            let noToken = HookRequestParser.parse(request(path: path, token: nil, body: "", contentLength: 262_145), maxBody: maxBody)
            guard case .reject(401, _) = noToken else {
                Issue.record("\(path): expected 401 without a token, got \(noToken)")
                continue
            }
        }
    }
}
