import Foundation
import Network
import os

/// The loopback HTTP listener every pane's curl-based hook POSTs to. P3 plan
/// sections 1.4/3.1.
///
/// **`NWListener`, TCP, bound to `127.0.0.1`, port 0 (kernel-assigned).**
/// Port 0 removes "port already in use" entirely (matrix row 1) - the real
/// port is read from `listener.port` once `.ready` fires and interpolated
/// into each pane's `--settings` file at spawn time
/// (`HookConfigWriter.write`).
///
/// **`@MainActor`, and every `NWListener`/`NWConnection` callback is
/// explicitly queued onto `.main`** (`listener.start(queue: .main)`,
/// `connection.start(queue: .main)`) so this class's own methods can safely
/// call into them via `MainActor.assumeIsolated` - the same "delivery is
/// genuinely guaranteed on main" pattern `PaneWorkspace.bootstrap()`'s
/// `didBecomeActive` observer and `FakeChildProcessPort`'s `Timer` already
/// use in this codebase, not a novel one. This keeps every hook delivery on
/// the SAME queue `PaneSession`/`PaneWorkspace` already run on, so
/// `AttentionCenter.route`'s eventual `PaneSession` mutation needs no
/// further actor hop.
///
/// **Rule 8: the response is written BEFORE `onRequest` is invoked**, in
/// `processBuffer(_:)` below - see that method's own comment. A slow UI
/// observing `AttentionCenter`'s `@Observable` state can therefore never
/// delay curl's own return, which is what keeps a hook's wall-clock cost
/// bounded by curl's `--max-time 4`, not by anything this app's UI does.
@MainActor
final class HookListener {
    enum State: Equatable {
        case idle
        case starting
        case ready(port: UInt16)
        case failed(String)
    }

    private(set) var state: State = .idle

    /// Fired once per successfully-authorized, successfully-decoded hook
    /// request - AFTER the response has already been handed to the
    /// connection (rule 8). `AttentionCenter.route(token:event:)` is the one
    /// production assignment.
    var onRequest: ((SpawnToken, HookEvent) -> Void)?

    /// Slice F: fired once per authorized `POST /statusline` whose body is a
    /// JSON object, AFTER the response has been handed to the connection
    /// (the same rule 8 ordering as `onRequest`). `AttentionCenter` is the
    /// one production assignment.
    var onStatusLine: ((SpawnToken, Data) -> Void)?

    /// Inter-Session Messaging: answers one authorized, decoded `/deliver`
    /// request. The `Data` is the raw request body (Amendment 2, F6: the
    /// `UserPromptSubmit` prompt classifier reads it); the `Date` is the
    /// connection's accept time (the response budget, SP-6). `/deliver`
    /// never reaches `onRequest`.
    var onDeliveryRequest: ((SpawnToken, HookEvent, Data, Date) -> DeliveryAnswer)?

    /// Inter-Session Messaging: the ids a `/deliver` or `/mcp` answer
    /// carried when its send completion reported an error (row D14;
    /// Amendment 2, F8b renames it and adds `/mcp`).
    var onResponseSendFailed: (([PeerMessageID]) -> Void)?

    /// Amendment 2's injectable response writer: writes the response bytes
    /// to the connection and reports whether the write succeeded. `nil`
    /// means the real `NWConnection.send`.
    typealias ResponseSender = (NWConnection, Data, @escaping @MainActor (Bool) -> Void) -> Void

    private let responseSender: ResponseSender?

    init(responseSender: ResponseSender? = nil) {
        self.responseSender = responseSender
    }

    /// Inter-Session Messaging: answers one `/mcp` request whose token is
    /// registered. An unknown token gets `403`, never `401` (row T8).
    var onMCPRequest: ((SpawnToken, Data) -> MCPHTTPResponse)?

    /// Inter-Session Messaging, SP-6 testability seam: the clock a
    /// `PendingConnection` stamps its `acceptedAt` from. Real `Date()` in
    /// production (this default is never overridden outside a test) -
    /// `AttentionCenter.now` forwards its own (also-defaulted-to-real)
    /// clock here, so a test that overrides `AttentionCenter.now` controls
    /// BOTH the accept-time stamp here and the build-time read
    /// `PaneWorkspace`'s `onDeliveryRequest` wiring takes from that same
    /// `AttentionCenter.now`, rather than two independently-drifting
    /// clocks. Does not change the SP-6 budget or which span it measures -
    /// only what `Date()` means while a test holds it fixed.
    var now: () -> Date = { Date() }

    /// Fired on every `state` transition, so `AttentionCenter` (which is
    /// NOT itself informed of listener state any other way - `HookListener`
    /// is a plain `@MainActor` class, not `@Observable`) can mirror it into
    /// its own `@Observable` `listenerState` for the UI to bind to.
    var onStateChange: ((State) -> Void)?

    /// A SYNCHRONOUS, in-memory registry check - "is this specific,
    /// well-FORMED token currently registered" - queried right after
    /// `HookRequestParser` returns `.authorized(token:body:)` and BEFORE
    /// this listener decides between `204` and `401`. `AttentionCenter`
    /// wires this to its own token table. This does NOT violate rule 8's
    /// "204 written before the event is applied": a dictionary lookup is
    /// not "applying the event" (mutating a `PaneSession`) - only
    /// `onRequest` above does that, and it still runs strictly AFTER the
    /// response is written. Matrix row 4 (a retired token) and property
    /// P2's "unknown token -> no state change" both depend on THIS check
    /// existing - without it, `HookRequestParser`'s own token check (which
    /// only validates SHAPE, not registration) would let any syntactically
    /// valid 64-hex-character string through to a `204` regardless of
    /// whether it was ever minted.
    var isTokenAuthorized: ((SpawnToken) -> Bool)?

    private var listener: NWListener?
    private var pendingConnections: [ObjectIdentifier: PendingConnection] = [:]

    /// Matrix row 3: one automatic retry on `.waiting`, then `.failed`.
    /// Reset back to `false` ONLY in `handleListenerState(.ready)` below, so
    /// a LATER `.waiting` (e.g. the network genuinely drops and comes back)
    /// gets its own single retry rather than being permanently spent by an
    /// earlier, unrelated one.
    ///
    /// **P3 review F4: `start()` must NOT also reset this to `false`.**
    /// `.waiting`'s handler sets this `true` and calls `retry()`, which
    /// calls `stop()` then `start()` - if `start()` cleared the flag right
    /// back to `false` on the way in, a persistently `.waiting` listener
    /// would retry FOREVER (never reaching `.failed`, so `lastListenerFailure`
    /// never surfaces and matrix row 2's banner never appears) while the
    /// main queue loops constructing `NWListener`s. `handleListenerState
    /// (.ready)` already clears this flag on the one occasion clearing it is
    /// actually correct - `start()` doing it too was both redundant AND the
    /// bug.
    private var hasRetriedSinceLastReady = false

    private let maxBody = 262_144
    /// Matrix row 16: connection-level flood defence, independent of
    /// `AttentionCenter`'s per-token rate limiter (which only applies AFTER
    /// a token has been validated).
    private let maxInFlightConnections = 32
    /// F11: how long one connection may hold a slot without completing a
    /// request. Longer than our own curl's `--max-time 4` on purpose.
    static let connectionDeadline: Duration = .seconds(6)
    /// Defensive total-buffer ceiling, larger than `maxBody` alone, so a
    /// client that never sends a `Content-Length` at all (and therefore
    /// never trips `HookRequestParser`'s own 413 check, which requires
    /// having already parsed a `Content-Length` header) cannot make this
    /// listener accumulate an unbounded buffer while waiting for a header
    /// terminator that never arrives at a reasonable size.
    private let maxTotalBufferBytes = 262_144 + 8192

    /// One accepted connection's accumulated state - the receive buffer
    /// (re-parsed from scratch on every new chunk, matching
    /// `HookRequestParser`'s own re-parse-from-scratch design) and the
    /// `NWConnection` itself. A plain class, not a struct: identity (via
    /// `ObjectIdentifier`) is what keys `pendingConnections`.
    private final class PendingConnection {
        let connection: NWConnection
        /// Inter-Session Messaging: stamped when the connection is accepted
        /// (SP-6's response budget) - `/deliver`'s `onDeliveryRequest` gets
        /// this, never a time read later inside `processBuffer`, so the
        /// budget measures wall-clock time actually spent waiting, not just
        /// time spent parsing.
        let acceptedAt: Date
        var buffer: [UInt8] = []
        /// **P3 review F11.** Bounds how long one connection may occupy a
        /// slot against `maxInFlightConnections`. Without it, 32 peers that
        /// connect and then send nothing (a local port scanner, a wedged
        /// client, an unrelated process probing the port) hold every slot
        /// forever: each subsequent real hook gets a 503, attention stops
        /// app-wide, and `listenerState` stays `.ready` so NO banner fires.
        /// That is a silent failure of the exact kind this whole phase
        /// exists to prevent, so it gets a hard bound rather than trust.
        var deadline: Task<Void, Never>?
        init(_ connection: NWConnection, acceptedAt: Date = Date()) {
            self.connection = connection
            self.acceptedAt = acceptedAt
        }
    }

    // MARK: - Start / stop

    func start() {
        guard state == .idle || isTerminal(state) else {
            Log.attention.info("HookListener: start() called while already \(String(describing: self.state), privacy: .public); ignoring")
            return
        }
        setState(.starting)

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            setState(.failed("could not create listener: \(error)"))
            Log.attention.error("HookListener: NWListener(using:) threw: \(String(describing: error), privacy: .public)")
            return
        }

        listener = newListener
        newListener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                self?.accept(connection)
            }
        }
        newListener.stateUpdateHandler = { [weak self] newState in
            MainActor.assumeIsolated {
                self?.handleListenerState(newState)
            }
        }
        newListener.start(queue: .main)
    }

    /// Stops the listener and cancels every in-flight connection. Used both
    /// by the automatic single retry (`.waiting` -> `stop()` + `start()`)
    /// and by `PaneCommands`'s manually-triggered "Retry Attention Listener"
    /// item (matrix row 2's clearer for a `.failed` listener).
    func stop() {
        listener?.cancel()
        listener = nil
        for pending in pendingConnections.values {
            pending.connection.cancel()
        }
        pendingConnections.removeAll()
        setState(.idle)
    }

    func retry() {
        stop()
        start()
    }

    private func isTerminal(_ state: State) -> Bool {
        switch state {
        case .idle, .failed:
            return true
        case .starting, .ready:
            return false
        }
    }

    /// The one place `state` is ever mutated - so `onStateChange` (the
    /// mechanism `AttentionCenter` mirrors this into its own `@Observable`
    /// `listenerState`) can never drift from what `state` itself reports.
    private func setState(_ newState: State) {
        state = newState
        onStateChange?(newState)
    }

    // MARK: - Listener state

    /// Internal, not `private` - purely so `HookListenerTests` can drive
    /// this state machine directly with a synthetic `NWListener.State`
    /// (e.g. `.waiting(NWError.posix(.EADDRINUSE))`) rather than only
    /// through a real socket, which is what P3 review F4 names as the
    /// reason the `start()` double-reset bug shipped with zero coverage in
    /// the first place.
    func handleListenerState(_ newState: NWListener.State) {
        switch newState {
        case .ready:
            hasRetriedSinceLastReady = false
            guard let port = listener?.port?.rawValue else {
                setState(.failed("listener reached .ready with no assigned port"))
                return
            }
            setState(.ready(port: port))
            Log.attention.info("HookListener: ready on 127.0.0.1:\(port, privacy: .public)")
        case .waiting(let error):
            if hasRetriedSinceLastReady {
                setState(.failed("listener stuck waiting: \(error)"))
                Log.attention.error("HookListener: .waiting again after the one automatic retry; giving up: \(String(describing: error), privacy: .public)")
            } else {
                hasRetriedSinceLastReady = true
                Log.attention.error("HookListener: .waiting (\(String(describing: error), privacy: .public)); retrying once")
                retry()
            }
        case .failed(let error):
            setState(.failed("listener failed: \(error)"))
            Log.attention.error("HookListener: .failed: \(String(describing: error), privacy: .public)")
        case .cancelled:
            break
        case .setup:
            break
        @unknown default:
            break
        }
    }

    // MARK: - Accepting connections

    private func accept(_ connection: NWConnection) {
        guard pendingConnections.count < maxInFlightConnections else {
            // Matrix row 16's connection-level half: respond 503 and close
            // without ever registering this connection in
            // `pendingConnections` (it was never counted against the cap in
            // the first place, so there is nothing to remove on cleanup).
            connection.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    if case .ready = state {
                        self?.sendFixedResponseAndCancel(connection, status: 503, reason: "in-flight connection cap exceeded")
                    }
                }
            }
            connection.start(queue: .main)
            return
        }

        let pending = PendingConnection(connection, acceptedAt: now())
        pendingConnections[ObjectIdentifier(connection)] = pending
        // F11: reap a connection that never completes a request. The bound is
        // deliberately longer than the `--max-time 4` our own curl invocation
        // carries, so a legitimate slow-but-valid hook is never cut off by us
        // first; anything still here past it is not one of our hooks.
        pending.deadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: Self.connectionDeadline) } catch { return }
            guard let self else { return }
            guard self.pendingConnections[ObjectIdentifier(pending.connection)] != nil else { return }
            Log.attention.notice("HookListener: connection exceeded the request deadline with no complete request; closing to free its slot")
            self.respond(pending, status: 408, reason: "request deadline exceeded")
        }
        connection.stateUpdateHandler = { [weak self] newState in
            MainActor.assumeIsolated {
                self?.handleConnectionState(newState, pending: pending)
            }
        }
        connection.start(queue: .main)
    }

    private func handleConnectionState(_ newState: NWConnection.State, pending: PendingConnection) {
        switch newState {
        case .ready:
            receiveMore(pending)
        case .failed, .cancelled:
            pendingConnections.removeValue(forKey: ObjectIdentifier(pending.connection))
        default:
            break
        }
    }

    private func receiveMore(_ pending: PendingConnection) {
        pending.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.pendingConnections[ObjectIdentifier(pending.connection)] != nil else {
                    // Already cleaned up (e.g. a response was already sent
                    // and the connection cancelled) - a late receive
                    // callback racing that teardown has nothing left to do.
                    return
                }
                if let data, !data.isEmpty {
                    pending.buffer.append(contentsOf: data)
                }
                if error != nil {
                    self.finish(pending)
                    return
                }
                // F11: a peer that half-closes mid-request yields
                // `isComplete == true` with a nil error. Re-arming a receive
                // on a finished stream either spins the callback or parks the
                // entry forever, and neither is intended. Whatever is in the
                // buffer is all we will ever get, so parse it once and, if it
                // is still incomplete, say so rather than waiting for bytes
                // that cannot arrive.
                self.processBuffer(pending, streamFinished: isComplete)
            }
        }
    }

    private func processBuffer(_ pending: PendingConnection, streamFinished: Bool = false) {
        guard pending.buffer.count <= maxTotalBufferBytes else {
            respond(pending, status: 413, reason: "request too large")
            return
        }

        switch HookRequestParser.parse(pending.buffer, maxBody: maxBody) {
        case .needMoreData:
            if streamFinished {
                // F11: the peer will send nothing further, so this request is
                // permanently incomplete. 400 rather than a silent park.
                respond(pending, status: 400, reason: "incomplete request before end of stream")
            } else {
                receiveMore(pending)
            }
        case .reject(let status, let reason):
            respond(pending, status: status, reason: reason)
        case .authorized(let token, let body):
            // Matrix row 4 / property P2: `HookRequestParser` validated only
            // the token's SHAPE - the registry check (unknown or retired)
            // happens here, synchronously, before either a 401 or a 204 is
            // decided. See `isTokenAuthorized`'s own doc comment for why
            // this does not violate rule 8.
            guard isTokenAuthorized?(token) ?? false else {
                respond(pending, status: 401, reason: "unknown or retired token")
                return
            }
            guard let event = HookEvent.decode(body) else {
                // Matrix row 10: malformed/non-JSON body -> 400, no state
                // change - `onRequest` is never called on this path.
                respond(pending, status: 400, reason: "malformed JSON body")
                return
            }
            // **Rule 8, the load-bearing ordering in this whole file**: the
            // response is written to the connection FIRST, and `onRequest`
            // (which ultimately reaches `AttentionCenter.route` and mutates
            // an `@Observable` `PaneSession`) is called SECOND. A slow
            // SwiftUI re-render observing that mutation can therefore never
            // delay curl's own return.
            respond(pending, status: 204, reason: nil)
            onRequest?(token, event)
        case .authorizedStatusLine(let token, let body):
            // Amendment 7 finding 11: only an O(1) SHAPE check here, never a
            // full parse - the listener must not spend the rate limiter's
            // or the token registry's work on a body that then goes nowhere.
            // Full validity (and the pane-liveness/kind check) is decided
            // downstream, in `AttentionCenter.routeStatusLine` and
            // `UsageMonitor`, strictly AFTER the response is written (rule
            // 8, same ordering as `onRequest` below). The response never
            // reveals attribution (F14/F17): a shaped body always gets 204,
            // whatever the token's own registration state turns out to be.
            guard Self.statusLineShapeOnly(body) else {
                respond(pending, status: 400, reason: "malformed JSON body")
                return
            }
            respond(pending, status: 204, reason: nil)
            onStatusLine?(token, body)
        case .authorizedDelivery(let token, let body):
            // Row T8: an unknown or retired token on `/deliver` is `401`,
            // like `/hook` - never `403` (that is `/mcp`'s own answer).
            guard isTokenAuthorized?(token) ?? false else {
                respond(pending, status: 401, reason: "unknown or retired token")
                return
            }
            guard let event = HookEvent.decode(body) else {
                // Row D17: malformed/trailing-junk body -> 400, nothing
                // offered, and `/deliver` never reaches `onRequest` either
                // way - it does not feed attention (SP-14/SP-18).
                respond(pending, status: 400, reason: "malformed JSON body")
                return
            }
            guard let onDeliveryRequest else {
                respond(pending, status: 204, reason: nil)
                return
            }
            let answer = onDeliveryRequest(token, event, body, pending.acceptedAt)
            respondJSON(pending, status: answer.body == nil ? 204 : 200, body: answer.body, offeredOnFailure: answer.offered)
        case .authorizedMCP(let token, let body):
            // Row T8: an unknown or retired token on `/mcp` is `403`, never
            // `401` - a `401` invites an MCP client's own OAuth discovery
            // flow. The router is never called on this path.
            guard isTokenAuthorized?(token) ?? false else {
                respond(pending, status: 403, reason: "unknown or retired token")
                return
            }
            guard let onMCPRequest else {
                respond(pending, status: 404, reason: "messaging routes not implemented")
                return
            }
            let answer = onMCPRequest(token, body)
            // Amendment 2 (F8b, SP-24): `/mcp`'s own tool offers (from
            // `receive_messages`) requeue on a failed write too, the same
            // as `/deliver`'s.
            respondJSON(pending, status: answer.status, body: answer.body, offeredOnFailure: answer.offered)
        }
    }

    private func respond(_ pending: PendingConnection, status: Int, reason: String?) {
        sendFixedResponseAndCancel(pending.connection, status: status, reason: reason)
        finish(pending)
    }

    /// Inter-Session Messaging: writes a JSON body (or an empty one) for
    /// `/deliver`/`/mcp`. `offeredOnFailure` is whichever route's own ids
    /// (row D14, and Amendment 2's F8b for `/mcp`) - reported to
    /// `onResponseSendFailed` only if the write itself fails; empty for
    /// every other tool call, which has nothing to requeue.
    private func respondJSON(_ pending: PendingConnection, status: Int, body: Data?, offeredOnFailure: [PeerMessageID]) {
        sendResponseAndCancel(pending.connection, status: status, body: body, contentType: "application/json") { [weak self] succeeded in
            guard !succeeded, !offeredOnFailure.isEmpty else { return }
            // Matches this file's own established pattern for a
            // Network-framework completion callback: the connection was
            // started on `.main` (`connection.start(queue: .main)`), so its
            // send completion always fires there too.
            MainActor.assumeIsolated {
                self?.onResponseSendFailed?(offeredOnFailure)
            }
        }
        finish(pending)
    }

    private func finish(_ pending: PendingConnection) {
        // F11: the deadline must be cancelled here, not merely allowed to
        // fire into a guard. A slot freed normally should not leave a live
        // Task holding a reference to the connection for the rest of the
        // deadline window.
        pending.deadline?.cancel()
        pending.deadline = nil
        pendingConnections.removeValue(forKey: ObjectIdentifier(pending.connection))
    }

    /// Used both from `accept(_:)`'s over-capacity branch (a connection
    /// deliberately never registered in `pendingConnections`) and from
    /// `respond(_:status:reason:)` for a tracked connection. Always
    /// `Connection: close`, matching the wire contract (plan section 1.4) -
    /// this listener never keeps a connection alive past one request.
    /// Instance, not `static` (Amendment 2): routes through `responseSender`
    /// when one is injected.
    private func sendFixedResponseAndCancel(_ connection: NWConnection, status: Int, reason: String?) {
        let statusText = Self.httpStatusText(for: status)
        let responseText = "HTTP/1.1 \(status) \(statusText)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
        writeResponse(connection, data: Data(responseText.utf8), status: status)
    }

    /// Inter-Session Messaging: writes an arbitrary body (or none) with an
    /// arbitrary status, unlike `sendFixedResponseAndCancel` above (which is
    /// kept byte-identical and handles only the fixed, empty-body statuses
    /// every existing route answers with). `contentType` is only ever
    /// written when there is a non-empty body - an empty `204`/`403`/`401`
    /// answer carries none, matching the fixed responder's own shape.
    /// `completion` reports whether the send succeeded, so a caller (row
    /// D14) can requeue whatever the answer claimed to have offered.
    private func sendResponseAndCancel(_ connection: NWConnection, status: Int, body: Data?, contentType: String?, completion: ((Bool) -> Void)? = nil) {
        let statusText = Self.httpStatusText(for: status)
        var header = "HTTP/1.1 \(status) \(statusText)\r\nConnection: close\r\n"
        if let body, !body.isEmpty, let contentType {
            header += "Content-Type: \(contentType)\r\n"
        }
        header += "Content-Length: \(body?.count ?? 0)\r\n\r\n"
        var responseData = Data(header.utf8)
        if let body {
            responseData.append(body)
        }
        writeResponse(connection, data: responseData, status: status, completion: completion)
    }

    /// Amendment 2: the one place a response's bytes are actually handed to
    /// the connection - `responseSender` when injected (rows RD3/RD4: a
    /// write that fails at the socket, without a real network failure),
    /// the real `NWConnection.send` otherwise. The injected sender is
    /// responsible for cancelling the connection itself (matching
    /// `FailingResponseSender`'s own shape); the real path cancels here,
    /// as it always did.
    private func writeResponse(_ connection: NWConnection, data: Data, status: Int, completion: ((Bool) -> Void)? = nil) {
        if let responseSender {
            responseSender(connection, data) { succeeded in
                completion?(succeeded)
            }
            return
        }
        connection.send(content: data, completion: .contentProcessed { error in
            if let error {
                Log.attention.error("HookListener: response send failed for status \(status, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            completion?(error == nil)
            connection.cancel()
        })
    }

    private static func httpStatusText(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 503: return "Service Unavailable"
        default: return "Error"
        }
    }

    /// Amendment 7 finding 11: the listener's only check on a `/statusline`
    /// body, O(1): after trimming ASCII whitespace it starts with `{` and
    /// ends with `}`. Full validity is decided later, by
    /// `UsageParsers.claudeReading`, after the token, rate-limit and kind
    /// checks.
    nonisolated static func statusLineShapeOnly(_ body: Data) -> Bool {
        let whitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        var bytes = ArraySlice(body)
        while let first = bytes.first, whitespace.contains(first) { bytes.removeFirst() }
        while let last = bytes.last, whitespace.contains(last) { bytes.removeLast() }
        guard let first = bytes.first, let last = bytes.last else { return false }
        return first == UInt8(ascii: "{") && last == UInt8(ascii: "}")
    }
}
