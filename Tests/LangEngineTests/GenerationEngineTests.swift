import Testing
import Foundation
import LangCore
@testable import LangEngine

private func failure<T>(_ body: () async throws -> T) async -> LangError? {
    do { _ = try await body() } catch let e as LangError { return e } catch { return nil }
    Issue.record("expected a LangError")
    return nil
}

@Suite("E-GEN generation engine and error classification")
struct GenerationEngineTests {
    @Test("E-GEN-1 the mock echoes the prompt, with the instructions in parentheses")
    func mockOutput() async throws {
        let engine = MockGenerationEngine()
        #expect(try await engine.generate(instructions: "be brief", prompt: "hi", temperature: 0.5, maxTokens: 10) == "[mock] (be brief) hi")
        #expect(try await engine.generate(instructions: nil, prompt: "hi", temperature: nil, maxTokens: nil) == "[mock] hi")
    }

    @Test("E-GEN-1 [[blocked]] and [[unavailable]] simulate the two framework failures")
    func mockFailures() async {
        let engine = MockGenerationEngine()
        let blocked = await failure { try await engine.generate(instructions: nil, prompt: "x [[blocked]]", temperature: nil, maxTokens: nil) }
        #expect(blocked?.code == .contentBlocked)
        let unavailable = await failure { try await engine.generate(instructions: nil, prompt: "[[unavailable]]", temperature: nil, maxTokens: nil) }
        #expect(unavailable?.code == .modelUnavailable)
        #expect(unavailable?.message == "model unavailable (mock 1013)")
    }

    @Test("E-GEN-1 the factory picks the mock for MACLANG_ENGINE=mock")
    func factory() {
        #expect(EngineFactory.makeGeneration(env: ["MACLANG_ENGINE": "mock"]) is MockGenerationEngine)
    }

    @Test("E-GEN-1 a chat request becomes instructions plus prompt")
    func chatRequest() async throws {
        let request = ChatRequest(messages: [ChatMessage(role: .system, content: "s"), ChatMessage(role: .user, content: "u")])
        #expect(try await MockGenerationEngine().generate(request) == "[mock] (s) u")
    }

    // MARK: E-GEN-2 classifier

    private static let nested = #"Error Domain=FoundationModels.LanguageModelSession.GenerationError Code=-1 "failed" UserInfo={NSUnderlyingError=0x1 {Error Domain=ModelManagerServices.ModelManagerError Code=1013 "(null)"}}"#

    @Test("E-GEN-2 a ModelManagerError code stays in the message and maps to model_unavailable")
    func modelManager() {
        let e = GenerationErrorClassifier.classify(description: Self.nested, domain: "outer", code: -1)
        #expect(e.code == .modelUnavailable)
        #expect(e.message == "model unavailable (ModelManagerServices.ModelManagerError 1013)")
        #expect(e.fix == ErrorCode.modelUnavailable.defaultFix)
    }

    @Test("E-GEN-2 SensitiveContentAnalysisML maps to model_unavailable too")
    func sensitiveContent() {
        let d = #"Error Domain=SensitiveContentAnalysisML.Error Code=7 "x""#
        let e = GenerationErrorClassifier.classify(description: d, domain: "outer", code: 1)
        #expect(e.code == .modelUnavailable)
        #expect(e.message == "model unavailable (SensitiveContentAnalysisML.Error 7)")
    }

    @Test("E-GEN-2 a keyword without a parsable pair falls back to the reported domain and code")
    func keywordOnly() {
        let e = GenerationErrorClassifier.classify(description: "ModelManagerError something", domain: "Dom.Err", code: 3)
        #expect(e.code == .modelUnavailable)
        #expect(e.message == "model unavailable (Dom.Err 3)")
    }

    @Test("E-GEN-2 anything else is internal and keeps domain and code but never the description")
    func other() {
        let e = GenerationErrorClassifier.classify(description: "secret prompt text leaked in a description", domain: "Some.Domain", code: 42)
        #expect(e.code == .internalError)
        #expect(e.message == "generation failed (Some.Domain 42)")
        #expect(!e.message.contains("secret"))
    }

    @Test("E-GEN-2 typed failures map to their table entries")
    func typed() {
        let blocked = GenerationErrorClassifier.classify(.guardrail)
        #expect(blocked.code == .contentBlocked)
        #expect(blocked.fix == "rephrase the prompt; Apple's on-device safety guardrails blocked this request or its response")
        #expect(GenerationErrorClassifier.classify(.refusal).code == .contentBlocked)
        let ctx = GenerationErrorClassifier.classify(.contextExceeded)
        #expect(ctx.code == .invalidRequest)
        #expect(ctx.field == "messages")
        #expect(ctx.fix == "shorten the conversation; the on-device model's context is 8192 tokens (prompt plus response)")
        let lang = GenerationErrorClassifier.classify(.unsupportedLanguage)
        #expect(lang.code == .unsupportedLanguage)
        #expect(lang.fix == "write the prompt in a language Apple Intelligence supports")
        let rate = GenerationErrorClassifier.classify(.unavailable("rateLimited"))
        #expect(rate.code == .modelUnavailable)
        #expect(rate.message == "model unavailable (rateLimited)")
    }

    @Test("E-GEN-2 availability reasons name themselves")
    func availability() {
        let e = GenerationErrorClassifier.unavailable(reason: "appleIntelligenceNotEnabled")
        #expect(e.code == .modelUnavailable)
        #expect(e.message == "model unavailable (appleIntelligenceNotEnabled)")
    }

    // MARK: E-GEN-3 timeout

    @Test("E-GEN-3 a delayed mock bounded by a shorter timeout fails with timeout")
    func timeout() async {
        let engine = MockGenerationEngine(delayMs: 2000)
        let start = ContinuousClock.now
        let e = await failure { try await withTimeout(seconds: 0.3) { try await engine.generate(instructions: nil, prompt: "x", temperature: nil, maxTokens: nil) } }
        #expect(e?.code == .timeout)
        #expect(ContinuousClock.now - start < .seconds(1.5))
    }
}
