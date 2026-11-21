import CAMCore
import Foundation
#if canImport(FoundationModels)
// Weak-linked: the app's launch minimum stays macOS 13.0, so the framework
// must never be a hard load dependency (packaging verifies this).
@_weakLinked import FoundationModels
#endif

/// Apple Intelligence state for the pet expression option. Only Apple's
/// on-device `SystemLanguageModel` is used (no Private Cloud Compute, no
/// other model or network path).
enum AppleIntelligenceAvailability: Equatable, Sendable {
    case available
    /// macOS before 26.
    case unsupportedOS
    /// Built with an SDK that has no FoundationModels framework.
    case notInThisBuild
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unavailable

    var message: String? {
        switch self {
        case .available: return nil
        case .unsupportedOS: return "Apple Intelligence expressions need macOS 26 or later."
        case .notInThisBuild: return "This build of the app does not include Apple Intelligence support."
        case .deviceNotEligible: return "This Mac does not support Apple Intelligence."
        case .appleIntelligenceNotEnabled: return "Apple Intelligence is turned off in System Settings."
        case .modelNotReady: return "Apple Intelligence is not ready yet (for example, still downloading). Nothing is requested until it is."
        case .unavailable: return "Apple Intelligence is unavailable right now."
        }
    }
}

/// One bounded, category-only request to Apple's on-device model. Same
/// contract as the other engines: the fixed prompt (≤ 1 KiB), at most 32
/// generated tokens, a 3 s deadline, strict output validation, nil on any
/// failure; nothing is retried, logged or stored. Cancelling the caller
/// cancels the request, and the call returns only after it has returned.
enum AppleIntelligenceExpressionEngine {
    static func availability() -> AppleIntelligenceAvailability {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            return FoundationModelsBridge.availability()
        }
        return .unsupportedOS
        #else
        return .notInThisBuild
        #endif
    }

    /// Legacy form (strict single-key answer).
    static func expression(for event: PetExpressionEvent, prompt: String) async -> PetExpression? {
        guard let text = await respond(prompt) else { return nil }
        return PetExpressionResponse.expression(fromModelText: text, event: event)
    }

    /// The validated choice (accent and optional animation from the query's
    /// closed lists, same shared prompt and validation as every engine).
    static func choice(for query: PetExpressionQuery, prompt: String) async -> PetExpressionChoice? {
        guard let text = await respond(prompt) else { return nil }
        return PetExpressionResponse.choice(fromModelText: text, query: query)
    }

    private static func respond(_ prompt: String) async -> String? {
        guard !prompt.isEmpty, prompt.utf8.count <= PetExpressionPrompt.maxBytes else { return nil }
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            let text = await PetLocalDeadline.run(seconds: PetLocalEngineLimits.deadline) {
                await FoundationModelsBridge.respond(prompt)
            }
            guard let text, !Task.isCancelled else { return nil }
            return text
        }
        #endif
        return nil
    }
}

/// Runs `work` against a deadline. On timeout the work is cancelled and
/// still awaited: the call returns only after the work has returned.
enum PetLocalDeadline {
    static func run<T: Sendable>(seconds: TimeInterval, _ work: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

#if canImport(FoundationModels)
@available(macOS 26, *)
private enum FoundationModelsBridge {
    static func availability() -> AppleIntelligenceAvailability {
        let availability = SystemLanguageModel.default.availability
        if case .available = availability { return .available }
        if case .unavailable(.deviceNotEligible) = availability { return .deviceNotEligible }
        if case .unavailable(.appleIntelligenceNotEnabled) = availability { return .appleIntelligenceNotEnabled }
        if case .unavailable(.modelNotReady) = availability { return .modelNotReady }
        return .unavailable
    }

    /// A fresh session per request (no transcript is kept between events).
    static func respond(_ prompt: String) async -> String? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability, !Task.isCancelled else { return nil }
        let session = LanguageModelSession(model: model)
        let options = GenerationOptions(
            temperature: PetLocalEngineLimits.temperature,
            maximumResponseTokens: PetLocalEngineLimits.maxGeneratedTokens
        )
        do {
            let response = try await session.respond(to: prompt, options: options)
            return response.content
        } catch {
            return nil
        }
    }
}
#endif
