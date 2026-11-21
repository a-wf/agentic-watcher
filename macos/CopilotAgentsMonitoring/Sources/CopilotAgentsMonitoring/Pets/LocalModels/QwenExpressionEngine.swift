import CAMCore
import CLlamaBridge
import Foundation

/// Swift owner of one native cancellation flag. Shared by the request, its
/// deadline timers and the native callbacks; freed when the last owner
/// releases it (after the native call that uses it has returned).
final class LlamaCancelToken: @unchecked Sendable {
    let raw: OpaquePointer?

    init() { raw = aw_llama_cancel_create() }
    deinit { aw_llama_cancel_free(raw) }

    func cancel() { aw_llama_cancel_request(raw) }
    var isCancelled: Bool { aw_llama_cancel_is_requested(raw) }
}

/// What the engine reports to its owner (delivered on its private queue).
enum QwenEngineEvent: Equatable, Sendable {
    case loaded
    case unloaded
    /// The bundled runtime failed validation or could not be opened.
    case runtimeUnavailable(String)
    /// The model file could not be loaded (not cancelled).
    case loadFailed
}

/// The integrated Qwen engine: one serialized owner of the native model.
///
/// - All native work (runtime open, load, generate, free) runs on one
///   private serial queue, never on the main thread or the Swift
///   concurrency pool. A request returns only after its native call has
///   actually returned; `unload()` is enqueued behind any running call, so
///   awaiting it joins that work before the model is freed.
/// - Lazy: nothing is opened or loaded until the first eligible request
///   after the user activated the engine. The first load is bounded
///   (`loadDeadline`) and cancellable through llama.cpp's progress
///   callback; a cold start that took longer than the request deadline only
///   warms the model (no inference for that stale event).
/// - Inference is CPU-only with bounded threads, context (1,024 tokens),
///   prompt (768 tokens), output (32 tokens, 256 bytes) and the shared 3 s
///   deadline, enforced by the native abort callback and a per-token check.
/// - Energy and memory: skipped in Low Power Mode or under serious/critical
///   thermal pressure; the model is freed after `idleUnload` without use,
///   on a memory-pressure warning, when disabled and at shutdown.
/// - At most one request at a time (another caller gets nil immediately);
///   `setEnabled(false)` cancels the running one.
final class QwenExpressionEngine: @unchecked Sendable {
    static let contextTokens: UInt32 = 1_024
    static let maxPromptTokens: Int32 = 768
    static let topK: Int32 = 40
    static let loadDeadline: TimeInterval = 20
    static let idleUnload: TimeInterval = 120
    static var threadCount: Int32 {
        Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2)))
    }

    private let queue = DispatchQueue(label: "com.a-wf.CopilotAgentsMonitoring.qwen-engine", qos: .utility)
    private let modelPath: @Sendable () -> String?
    private let openRuntime: @Sendable () -> LlamaRuntimeAvailability
    private let onEvent: @Sendable (QwenEngineEvent) -> Void

    // Guarded by `lock`.
    private let lock = NSLock()
    private var enabled = false
    private var shutDown = false
    private var current: LlamaCancelToken?

    // Confined to `queue`.
    private var session: OpaquePointer?
    private var idleWork: DispatchWorkItem?
    private var pressure: DispatchSourceMemoryPressure?

    init(
        modelPath: @escaping @Sendable () -> String?,
        openRuntime: @escaping @Sendable () -> LlamaRuntimeAvailability = { LlamaRuntime.open() },
        onEvent: @escaping @Sendable (QwenEngineEvent) -> Void
    ) {
        self.modelPath = modelPath
        self.openRuntime = openRuntime
        self.onEvent = onEvent
        queue.async { [weak self] in
            guard let self else { return }
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: self.queue)
            source.setEventHandler { [weak self] in self?.unloadOnQueue() }
            source.resume()
            self.pressure = source
        }
    }

    /// Allows requests (only while the user's choice, installation and
    /// activation all permit them). Disabling cancels the running request.
    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value && !shutDown
        if !enabled { current?.cancel() }
        lock.unlock()
    }

    /// Cancels the running request, waits for it to return, then frees the
    /// model. Safe to call at any time.
    func unload() async {
        lock.lock()
        current?.cancel()
        lock.unlock()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.unloadOnQueue()
                continuation.resume()
            }
        }
    }

    /// Final, synchronous stop for app termination: cancels, then waits at
    /// most `timeout` for running native work to return and the model to be
    /// freed.
    func shutdown(timeout: TimeInterval = 2) {
        lock.lock()
        shutDown = true
        enabled = false
        current?.cancel()
        lock.unlock()
        let done = DispatchSemaphore(value: 0)
        queue.async {
            self.unloadOnQueue()
            self.pressure?.cancel()
            self.pressure = nil
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// The validated expression, or nil (never throws). Cancelling the
    /// calling task cancels native work; the call returns after it stopped.
    /// Legacy form (strict single-key answer).
    func expression(for event: PetExpressionEvent, prompt: String) async -> PetExpression? {
        guard let text = await generate(prompt) else { return nil }
        return PetExpressionResponse.expression(fromModelText: text, event: event)
    }

    /// The validated choice (accent and optional animation from the query's
    /// closed lists; same shared prompt and validation as every engine).
    func choice(for query: PetExpressionQuery, prompt: String) async -> PetExpressionChoice? {
        guard let text = await generate(prompt) else { return nil }
        return PetExpressionResponse.choice(fromModelText: text, query: query)
    }

    /// Raw generated text, or nil (cancelled, refused or failed).
    private func generate(_ prompt: String) async -> String? {
        guard let chat = PetExpressionLocalPrompt.qwenChatML(prompt) else { return nil }
        let token = LlamaCancelToken()
        guard token.raw != nil, begin(token) else { return nil }
        let text: String? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                queue.async { continuation.resume(returning: self.run(chat, token: token)) }
            }
        } onCancel: {
            token.cancel()
        }
        end(token)
        guard let text, !token.isCancelled, !Task.isCancelled else { return nil }
        return text
    }

    // MARK: - Internals

    private func begin(_ token: LlamaCancelToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, !shutDown, current == nil else { return false }
        current = token
        return true
    }

    private func end(_ token: LlamaCancelToken) {
        lock.lock()
        if current === token { current = nil }
        lock.unlock()
    }

    private var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled && !shutDown
    }

    static var energyAllows: Bool {
        let info = ProcessInfo.processInfo
        guard !info.isLowPowerModeEnabled else { return false }
        switch info.thermalState {
        case .serious, .critical: return false
        default: return true
        }
    }

    /// Cancels `token` after `seconds` unless the returned item is cancelled.
    private static func arm(_ token: LlamaCancelToken, after seconds: TimeInterval) -> DispatchWorkItem {
        let item = DispatchWorkItem { token.cancel() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: item)
        return item
    }

    /// On `queue`.
    private func run(_ chat: String, token: LlamaCancelToken) -> String? {
        guard !token.isCancelled, isEnabled, Self.energyAllows else { return nil }
        idleWork?.cancel()
        idleWork = nil
        defer {
            if isEnabled { scheduleIdleUnload() } else { unloadOnQueue() }
        }
        if session == nil {
            let runtime = openRuntime()
            guard runtime == .ready else {
                onEvent(.runtimeUnavailable(runtime.message ?? "The integrated model runtime is unavailable."))
                return nil
            }
            guard !token.isCancelled, let path = modelPath() else { return nil }
            let started = DispatchTime.now()
            let deadline = Self.arm(token, after: Self.loadDeadline)
            var loaded: OpaquePointer?
            let status = aw_llama_session_load(path, Self.threadCount, Self.contextTokens, token.raw, &loaded)
            deadline.cancel()
            guard status == AW_LLAMA_OK, let loaded else {
                if status != AW_LLAMA_ERR_CANCELLED, !token.isCancelled {
                    onEvent(.loadFailed)
                }
                return nil
            }
            session = loaded
            onEvent(.loaded)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
            guard !token.isCancelled, elapsed <= PetLocalEngineLimits.deadline else { return nil }
        }
        guard let session else { return nil }
        let deadline = Self.arm(token, after: PetLocalEngineLimits.deadline)
        defer { deadline.cancel() }
        var output = [CChar](repeating: 0, count: PetExpressionResponse.maxModelTextBytes)
        let capacity = Int32(output.count)
        var length: Int32 = 0
        let promptBytes = Int32(chat.utf8.count)
        let seed = UInt32.random(in: 0..<UInt32.max)
        let status = chat.withCString { prompt in
            aw_llama_session_generate(
                session, prompt, promptBytes, Self.maxPromptTokens,
                Int32(PetLocalEngineLimits.maxGeneratedTokens), Float(PetLocalEngineLimits.temperature),
                Self.topK, seed, token.raw, &output, capacity, &length
            )
        }
        guard status == AW_LLAMA_OK, !token.isCancelled, length >= 0, Int(length) <= output.count else { return nil }
        return String(bytes: output.prefix(Int(length)).map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    /// On `queue`.
    private func scheduleIdleUnload() {
        idleWork?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.unloadOnQueue() }
        idleWork = item
        queue.asyncAfter(deadline: .now() + Self.idleUnload, execute: item)
    }

    /// On `queue`.
    private func unloadOnQueue() {
        idleWork?.cancel()
        idleWork = nil
        guard let loaded = session else { return }
        session = nil
        aw_llama_session_free(loaded)
        onEvent(.unloaded)
    }
}
