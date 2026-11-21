import Foundation
import XCTest
@testable import CAMCore

// Every client has an injected closure. No URLSession/URLProtocol, HTTP
// service, Ollama process, download, real inference, or benchmark is used.
// The closure returns Data only: production HTTP-status, redirect, challenge,
// proxy and incremental-stream enforcement remain outside this fake seam.
final class OllamaExpressionClientC1Tests: XCTestCase {
    private func reply(_ expression: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "model": OllamaExpressionClient.model, "done": true,
            "response": "{\"expression\":\"\(expression)\"}"
        ])
    }

    func testInjectedTransportReceivesExactLoopbackModelNonStreamingBoundedRequestWithoutTools() async throws {
        let prompt = try XCTUnwrap(PetExpressionPrompt.make(
            event: .workStarted, status: .working, sequence: [.workStarted], recent: [(.workStarted, "1")]
        ))
        let recording = ExpressionTransportRecording()
        let body = try reply("focus")
        let client = OllamaExpressionClient(transport: .init { request, bound in
            recording.record(request, bound: bound)
            return body
        })
        let result = await client.expression(for: .workStarted, prompt: prompt)
        XCTAssertEqual(result, .focus, "This proves fake-response integration, not real model understanding")
        let (request, bound) = try XCTUnwrap(recording.requests.first)
        XCTAssertEqual(recording.requests.count, 1)
        XCTAssertEqual(bound, 4_096)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:11434/api/generate")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.timeoutInterval, 3)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.allHTTPHeaderFields?.count, 2)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        for header in ["Authorization", "Proxy-Authorization", "Cookie"] {
            XCTAssertNil(request.value(forHTTPHeaderField: header))
        }
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["model", "prompt", "stream", "format", "keep_alive", "options"])
        XCTAssertEqual(payload["model"] as? String, "qwen2.5:1.5b")
        XCTAssertEqual(payload["prompt"] as? String, prompt)
        XCTAssertEqual(payload["stream"] as? Bool, false)
        XCTAssertEqual(payload["format"] as? String, "json")
        XCTAssertEqual(payload["keep_alive"] as? String, "60s")
        let options = try XCTUnwrap(payload["options"] as? [String: Any])
        XCTAssertEqual(Set(options.keys), ["num_predict", "num_ctx", "temperature"])
        XCTAssertEqual(options["num_predict"] as? Int, 32)
        XCTAssertEqual(options["num_ctx"] as? Int, 1_024)
        XCTAssertEqual(options["temperature"] as? Double, 0.7)
        XCTAssertNil(payload["tools"])
        XCTAssertNil(payload["system"])
        for url in [
            "https://127.0.0.1:11434/api/generate", "http://localhost:11434/api/generate",
            "http://127.0.0.2:11434/api/generate", "http://127.0.0.1:11435/api/generate",
            "http://127.0.0.1:11434/api/chat", "http://example.invalid:11434/api/generate"
        ] {
            XCTAssertFalse(OllamaExpressionClient.isLocalEndpoint(URL(string: url)))
        }
        XCTAssertFalse(OllamaExpressionClient.isLocalEndpoint(nil))
    }

    func testChoiceTransportUsesSameBoundedRolePromptAndAcceptsLegacyAndNewJSONOnly() async throws {
        let query = PetExpressionQuery(event: .subagentActive, agentRole: .planTest)
        let prompt = try XCTUnwrap(PetExpressionPrompt.make(
            query: query, status: .working, sequence: [.subagentActive], recent: [(.subagentActive, "1")]
        ))
        for (text, expected) in [
            (#"{"expression":"focus"}"#, PetExpressionChoice(expression: .focus)),
            (#"{"expression":"none","animation":"wait"}"#, .init(expression: .none, animation: .wait))
        ] {
            let body = try JSONSerialization.data(withJSONObject: ["done": true, "response": text])
            let recording = ExpressionTransportRecording()
            let client = OllamaExpressionClient(transport: .init { request, bound in
                recording.record(request, bound: bound)
                return body
            })
            let result = await client.choice(for: query, prompt: prompt)
            XCTAssertEqual(result, expected)
            let (request, bound) = try XCTUnwrap(recording.requests.first)
            XCTAssertEqual(bound, 4096)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(payload["prompt"] as? String, prompt)
            XCTAssertTrue(prompt.contains("Agent type: plan_test"))
            XCTAssertFalse(prompt.contains("tester"))
            XCTAssertEqual(PetExpressionLocalPrompt.qwenChatML(prompt),
                           "<|im_start|>system\nYou are a helpful assistant.<|im_end|>\n<|im_start|>user\n\(prompt)<|im_end|>\n<|im_start|>assistant\n")
        }
    }

    func testUTF8PromptBoundRejectsBeforeTransportAndAcceptsExactlyOneKiB() async throws {
        let recording = ExpressionTransportRecording()
        let body = try reply("nod")
        let client = OllamaExpressionClient(transport: .init { request, bound in
            recording.record(request, bound: bound)
            return body
        })
        for oversized in [String(repeating: "x", count: 1_025), String(repeating: "é", count: 513)] {
            XCTAssertNil(OllamaExpressionClient.request(prompt: oversized))
            let result = await client.expression(for: .sessionOpened, prompt: oversized)
            XCTAssertNil(result)
        }
        XCTAssertTrue(recording.requests.isEmpty)
        let exact = String(repeating: "é", count: 512)
        XCTAssertEqual(exact.utf8.count, 1_024)
        let result = await client.expression(for: .sessionOpened, prompt: exact)
        XCTAssertEqual(result, .nod)
        XCTAssertEqual(recording.requests.count, 1)
    }

    func testBadOversizedAndEventMismatchedFakeRepliesAndTransportFailuresYieldNilWithoutRetry() async throws {
        let bodies = [
            Data("not-json".utf8), Data(repeating: 0x20, count: 4_097),
            try reply("sparkle"), try reply("unexpected"),
            Data("{\"done\":false,\"response\":\"{\\\"expression\\\":\\\"nod\\\"}\"}".utf8)
        ]
        for body in bodies {
            let recording = ExpressionTransportRecording()
            let client = OllamaExpressionClient(transport: .init { request, bound in
                recording.record(request, bound: bound)
                return body
            })
            let result = await client.expression(for: .workStarted, prompt: "synthetic category-only prompt")
            XCTAssertNil(result)
            XCTAssertEqual(recording.requests.count, 1)
        }
        for code in [URLError.Code.badServerResponse, .cannotConnectToHost, .timedOut, .cancelled, .dataLengthExceedsMaximum] {
            let recording = ExpressionTransportRecording()
            let client = OllamaExpressionClient(transport: .init { request, bound in
                recording.record(request, bound: bound)
                throw URLError(code)
            })
            let result = await client.expression(for: .workStarted, prompt: "synthetic category-only prompt")
            XCTAssertNil(result)
            XCTAssertEqual(recording.requests.count, 1, "\(code): no retries or fallback")
        }
    }

    func testZeroDeadlineCancelsAndJoinsTheFakeExchange() async {
        let recording = ExpressionTransportRecording()
        let client = OllamaExpressionClient(transport: .init { request, bound in
            recording.record(request, bound: bound)
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
                XCTFail("The zero deadline must cancel this fake, never wait a minute")
                return Data()
            } catch {
                recording.noteCancellation()
                throw error
            }
        }, deadline: 0)
        let result = await client.expression(for: .workStarted, prompt: "synthetic category-only prompt")
        XCTAssertNil(result)
        XCTAssertEqual(recording.requests.count, 1)
        XCTAssertEqual(recording.cancellations, 1, "The deadline must cancel and await the transport task")
    }

    func testCallerCancellationCancelsFakeTransportAndCannotApplyItsReply() async {
        let recording = ExpressionTransportRecording()
        let started = expectation(description: "Fake exchange started")
        let client = OllamaExpressionClient(transport: .init { request, bound in
            recording.record(request, bound: bound)
            started.fulfill()
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
                return Data()
            } catch {
                recording.noteCancellation()
                throw error
            }
        })
        let task = Task { await client.expression(for: .workStarted, prompt: "synthetic category-only prompt") }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertEqual(recording.requests.count, 1)
        XCTAssertEqual(recording.cancellations, 1)
    }
}

private final class ExpressionTransportRecording: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(URLRequest, Int)] = []
    private var cancelled = 0

    var requests: [(URLRequest, Int)] { lock.lock(); defer { lock.unlock() }; return stored }
    var cancellations: Int { lock.lock(); defer { lock.unlock() }; return cancelled }

    func record(_ request: URLRequest, bound: Int) {
        lock.lock(); defer { lock.unlock() }
        stored.append((request, bound))
    }

    func noteCancellation() {
        lock.lock(); defer { lock.unlock() }
        cancelled += 1
    }
}
