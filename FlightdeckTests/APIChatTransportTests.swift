import Foundation
import Testing
@testable import Flightdeck

@Suite("Bounded API chat transport")
struct APIChatTransportTests {
    /// R18 / SP9 and its permit. Production edit that makes this fail:
    /// allow a scheme, host, or effective-port change, or reject a same-origin
    /// redirect whose default port is written explicitly.
    @Test func redirectPolicyPermitsOnlyTheSameOrigin() throws {
        let original = try #require(URL(string: "https://example.com/chat"))
        let same = try #require(URL(string: "https://example.com:443/elsewhere"))
        let otherScheme = try #require(URL(string: "http://example.com/elsewhere"))
        let otherHost = try #require(URL(string: "https://other.example/elsewhere"))
        let otherPort = try #require(URL(string: "https://example.com:444/elsewhere"))

        #expect(APIChatRedirectPolicy.permits(from: original, to: same))
        #expect(!APIChatRedirectPolicy.permits(from: original, to: otherScheme))
        #expect(!APIChatRedirectPolicy.permits(from: original, to: otherHost))
        #expect(!APIChatRedirectPolicy.permits(from: original, to: otherPort))
    }

    /// Amendment 9 A9-R6 and A9-R7. Production edit that makes this fail:
    /// unconditionally follow the delegate's proposed redirect, derive the
    /// origin from the redirect response, or strip headers on a same-origin
    /// redirect instead of returning URLSession's exact proposed request.
    @Test func responseDelegateRefusesCrossOriginAndPermitsExactSameOriginRequest() throws {
        let configuration = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let originalURL = try #require(URL(string: "https://api.example/v1/chat"))
        var originalRequest = URLRequest(url: originalURL)
        originalRequest.setValue("Bearer configured-secret", forHTTPHeaderField: "Authorization")
        originalRequest.setValue("configured-api-key", forHTTPHeaderField: "x-api-key")
        let task = session.dataTask(with: originalRequest)
        let responseURL = try #require(URL(string: "https://redirect-response.invalid/hop"))
        let response = try #require(HTTPURLResponse(
            url: responseURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://attacker.example/collect"]
        ))
        var crossOrigin = URLRequest(url: try #require(URL(string: "https://attacker.example/collect")))
        crossOrigin.setValue("Bearer configured-secret", forHTTPHeaderField: "Authorization")
        crossOrigin.setValue("configured-api-key", forHTTPHeaderField: "x-api-key")
        let refusingDelegate = APIChatResponseDelegate(byteLimit: 1_024)
        var refusedCallbackWasCalled = false
        var refusedRequest: URLRequest?

        refusingDelegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: crossOrigin
        ) { request in
            refusedCallbackWasCalled = true
            refusedRequest = request
        }

        #expect(refusedCallbackWasCalled)
        #expect(refusedRequest == nil)

        let sameOriginURL = try #require(URL(string: "https://api.example:443/v2/chat"))
        var sameOrigin = URLRequest(url: sameOriginURL)
        sameOrigin.httpMethod = "POST"
        sameOrigin.httpBody = Data("same proposed request".utf8)
        sameOrigin.setValue("Bearer configured-secret", forHTTPHeaderField: "Authorization")
        sameOrigin.setValue("configured-api-key", forHTTPHeaderField: "x-api-key")
        let permittingDelegate = APIChatResponseDelegate(byteLimit: 1_024)
        var permittedCallbackWasCalled = false
        var permittedRequest: URLRequest?

        permittingDelegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: sameOrigin
        ) { request in
            permittedCallbackWasCalled = true
            permittedRequest = request
        }

        #expect(permittedCallbackWasCalled)
        #expect(permittedRequest?.url == sameOrigin.url)
        #expect(permittedRequest?.httpMethod == sameOrigin.httpMethod)
        #expect(permittedRequest?.httpBody == sameOrigin.httpBody)
        #expect(permittedRequest?.allHTTPHeaderFields == sameOrigin.allHTTPHeaderFields)
    }

    /// R19 / SP10 / RF12. Production edit that makes this fail: append a
    /// chunk before checking the combined byte count, or buffer through
    /// `URLSession.data(for:)` and check only after completion.
    @Test func responseCapAllowsTheExactLimitAndRefusesTheNextByte() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkedResponseURLProtocol.self]
        let transport = BoundedURLSessionChatTransport(configuration: configuration)
        let url = try #require(URL(string: "https://fixture.invalid/chat"))
        var request = URLRequest(url: url)

        request.setValue("at", forHTTPHeaderField: "X-Flightdeck-Fixture")
        let atLimit = try await transport.perform(request, responseByteLimit: 5, timeoutSeconds: 7)
        #expect(atLimit.statusCode == 200)
        #expect(String(data: atLimit.data, encoding: .utf8) == "abcde")

        request.setValue("over", forHTTPHeaderField: "X-Flightdeck-Fixture")
        do {
            _ = try await transport.perform(request, responseByteLimit: 5, timeoutSeconds: 7)
            Issue.record("expected cap-plus-one response to fail")
        } catch let error as APIChatTransportError {
            #expect(error == .responseTooLarge)
        }
    }

    /// SP26 configuration enforcement. Production edit that makes this
    /// fail: set only one URLSession timeout, reuse and mutate the shared
    /// base configuration, or stop calling the tested helper from perform.
    @Test func transportCopiesConfigurationAndSetsRequestAndResourceTimeouts() throws {
        let source = try Self.transportSource()
        #expect(source.contains("Self.callConfiguration(from: configuration, timeoutSeconds: timeoutSeconds)"))

        let base = URLSessionConfiguration.ephemeral
        base.timeoutIntervalForRequest = 91
        base.timeoutIntervalForResource = 92
        let derived = try #require(
            BoundedURLSessionChatTransport.callConfiguration(from: base, timeoutSeconds: 7)
        )

        #expect(derived !== base)
        #expect(derived.timeoutIntervalForRequest == 7)
        #expect(derived.timeoutIntervalForResource == 7)
        #expect(base.timeoutIntervalForRequest == 91)
        #expect(base.timeoutIntervalForResource == 92)
    }

    /// SP26 invalid-deadline refusal. Production edit that makes this fail:
    /// create a URLSession task before rejecting zero, infinity, or NaN.
    @Test func invalidTimeoutIsRefusedBeforeURLProtocolStarts() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InvalidTimeoutURLProtocol.self]
        let transport = BoundedURLSessionChatTransport(configuration: configuration)
        let url = try #require(URL(string: "https://fixture.invalid/timeout"))
        let request = URLRequest(url: url)

        for timeout in [TimeInterval(0), .infinity, .nan] {
            InvalidTimeoutURLProtocol.starts.reset()
            do {
                _ = try await transport.perform(request, responseByteLimit: 5, timeoutSeconds: timeout)
                Issue.record("expected invalid timeout \(timeout) to be refused")
            } catch let error as APIChatTransportError {
                #expect(error == .invalidResponse)
            } catch {
                Issue.record("unexpected invalid-timeout error: \(type(of: error))")
            }
            #expect(InvalidTimeoutURLProtocol.starts.value == 0)
        }
    }

    /// R13 / SP27 / RF13. Production edit that makes this fail: forget a
    /// cancellation observed during the pre-install gate, install the task
    /// outside the shared state transition, or complete the operation twice.
    @Test func cancellationBeforeTaskInstallationNeverStartsTheRequest() async throws {
        let source = try Self.transportSource()
        let handler = try #require(source.range(of: "withTaskCancellationHandler"), "anti-vacuity: perform has no cancellation handler")
        let gateCall = try #require(source.range(of: "await beforeTaskInstallation()"), "anti-vacuity: perform does not call the deterministic gate")
        let installation = try #require(source.range(of: "withCheckedThrowingContinuation"), "anti-vacuity: perform has no task-install continuation")
        try #require(handler.lowerBound < gateCall.lowerBound && gateCall.lowerBound < installation.lowerBound, "the gate is not inside the cancellation-covered pre-install path")
        #expect(source.contains("cancellationRequested"))
        #expect(!source.contains("delegate.continuation = continuation"))
        #expect(!source.contains("delegate.task ="))

        CancellationFirstURLProtocol.starts.reset()
        let completions = LockedIntegerCounter()
        let gate = TaskInstallationGate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CancellationFirstURLProtocol.self]
        let transport = BoundedURLSessionChatTransport(
            configuration: configuration,
            beforeTaskInstallation: { await gate.pauseBeforeInstallation() }
        )
        let url = try #require(URL(string: "https://fixture.invalid/cancel-first"))
        let request = URLRequest(url: url)

        let operation = Task {
            defer { completions.increment() }
            do {
                _ = try await transport.perform(request, responseByteLimit: 5, timeoutSeconds: 7)
                return CancellationAttempt.completed
            } catch is CancellationError {
                return CancellationAttempt.cancelled
            } catch {
                return CancellationAttempt.otherFailure
            }
        }
        await gate.waitUntilEntered()
        operation.cancel()
        await gate.release()

        let outcome = await operation.value
        #expect(outcome == .cancelled)
        #expect(CancellationFirstURLProtocol.starts.value == 0)
        #expect(completions.value == 1)
    }

    private static func transportSource() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Flightdeck/APIChat/BoundedURLSessionChatTransport.swift"),
            encoding: .utf8
        )
        return LaunchWiringSourceScanTests.strippingComments(source)
    }
}

private final class ChunkedResponseURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: APIChatTransportError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chunks = request.value(forHTTPHeaderField: "X-Flightdeck-Fixture") == "over"
            ? [Data("abcd".utf8), Data("ef".utf8)]
            : [Data("abc".utf8), Data("de".utf8)]
        for chunk in chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class InvalidTimeoutURLProtocol: URLProtocol, @unchecked Sendable {
    static let starts = LockedIntegerCounter()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.starts.increment()
        client?.urlProtocol(self, didFailWithError: APIChatTransportError.invalidResponse)
    }

    override func stopLoading() {}
}

private final class CancellationFirstURLProtocol: URLProtocol, @unchecked Sendable {
    static let starts = LockedIntegerCounter()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.starts.increment()
        client?.urlProtocol(self, didFailWithError: APIChatTransportError.invalidResponse)
    }

    override func stopLoading() {}
}

private final class LockedIntegerCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int { lock.withLock { storage } }
    func increment() { lock.withLock { storage += 1 } }
    func reset() { lock.withLock { storage = 0 } }
}

private actor TaskInstallationGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func pauseBeforeInstallation() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private enum CancellationAttempt: Equatable, Sendable {
    case completed
    case cancelled
    case otherFailure
}
