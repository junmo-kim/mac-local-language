import Testing
import Foundation
import Synchronization
import LangCore
@testable import LangEngine

/// Collects deltas and when each arrived.
private final class Sink: Sendable {
    private let state = Mutex<[(String, ContinuousClock.Instant)]>([])
    var pieces: [String] { state.withLock { $0.map(\.0) } }
    var times: [ContinuousClock.Instant] { state.withLock { $0.map(\.1) } }
    func add(_ s: String) { state.withLock { $0.append((s, .now)) } }
}

private struct Gone: Error {}

@Suite("E-GEN streamed generation")
struct GenerationStreamTests {
    @Test("E-GEN-4 the mock streams pieces that join to the whole completion")
    func joins() async throws {
        let engine = MockGenerationEngine()
        let sink = Sink()
        let whole = try await engine.generate(instructions: "be brief", prompt: "hi there", temperature: nil, maxTokens: nil,
                                              onDelta: { sink.add($0) })
        #expect(whole == "[mock] (be brief) hi there")
        #expect(sink.pieces == ["[mock] ", "(be ", "brief) ", "hi ", "there"])
        #expect(sink.pieces.joined() == whole)
    }

    @Test("E-GEN-4 the first piece arrives well before the stream ends")
    func spread() async throws {
        let engine = MockGenerationEngine(delayMs: 400)
        let sink = Sink()
        let start = ContinuousClock.now
        _ = try await engine.generate(instructions: nil, prompt: "a b c d", temperature: nil, maxTokens: nil, onDelta: { sink.add($0) })
        let end = ContinuousClock.now
        let first = try #require(sink.times.first)
        #expect(sink.pieces.count == 5)
        #expect(end - first >= .milliseconds(250))
        #expect(end - start >= .milliseconds(400))
    }

    @Test("E-GEN-4 [[midfail]] fails with content_blocked after the first piece")
    func midStreamFailure() async {
        let engine = MockGenerationEngine()
        let sink = Sink()
        do {
            _ = try await engine.generate(instructions: nil, prompt: "x [[midfail]]", temperature: nil, maxTokens: nil, onDelta: { sink.add($0) })
            Issue.record("expected a failure")
        } catch {
            #expect(error.code == .contentBlocked)
        }
        #expect(sink.pieces == ["[mock] "])
        // Without streaming the same prompt fails before any output, like [[blocked]].
        await #expect(throws: EngineError.self) {
            try await engine.generate(instructions: nil, prompt: "x [[midfail]]", temperature: nil, maxTokens: nil)
        }
    }

    @Test("E-GEN-4 a sink that throws stops the stream")
    func sinkStops() async {
        let engine = MockGenerationEngine()
        let sink = Sink()
        do {
            _ = try await engine.generate(instructions: nil, prompt: "a b c", temperature: nil, maxTokens: nil,
                                          onDelta: { piece in sink.add(piece); throw Gone() })
            Issue.record("expected a failure")
        } catch {
            #expect(error.code == .timeout)
        }
        #expect(sink.pieces.count == 1)
    }

    @Test("E-GEN-4 a chat request streams through the same engine call")
    func chatRequest() async throws {
        let sink = Sink()
        let request = ChatRequest(messages: [ChatMessage(role: .user, content: "u v")], stream: true)
        #expect(try await MockGenerationEngine().generate(request, onDelta: { sink.add($0) }) == "[mock] u v")
        #expect(sink.pieces == ["[mock] ", "u ", "v"])
    }
}
