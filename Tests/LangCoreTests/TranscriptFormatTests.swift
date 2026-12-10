import Testing
import Foundation
@testable import LangCore

@Suite("U-STT response formats")
struct TranscriptFormatTests {
    @Test("U-STT-8 verbose_json, srt and vtt are accepted; anything else lists all five")
    func formats() throws {
        #expect(try TranscriptionFormat.decode("verbose_json") == .verboseJSON)
        #expect(try TranscriptionFormat.decode("srt") == .srt)
        #expect(try TranscriptionFormat.decode("vtt") == .vtt)
        #expect(TranscriptionFormat.srt.contentType == "text/plain; charset=utf-8")
        #expect(TranscriptionFormat.vtt.contentType == "text/vtt; charset=utf-8")
        #expect(TranscriptionFormat.verboseJSON.contentType == "application/json; charset=utf-8")
        do { _ = try TranscriptionFormat.decode("xml"); Issue.record("expected a failure") } catch {
            #expect(error.field == "response_format")
            #expect(error.received == "xml")
            #expect(error.fix == #"use "response_format": json (default), text, verbose_json, srt or vtt"#)
        }
    }
}
