import Testing
import Foundation
@testable import LangCore

private func run(_ text: String, _ start: Double?, _ end: Double?) -> TimedRun { TimedRun(text: text, start: start, end: end) }

/// The shape SpeechTranscriber returns for three spoken sentences: one result, word runs with times.
private let measured = TranscriptResult(start: 0, end: 9.853, runs: [
    run("오늘", 0, 0.24), run(" 저녁", 0.24, 0.6), run(" 7시에", 0.6, 1.32), run(" 거실", 1.32, 1.92), run(" 불을", 1.92, 2.34),
    run(" 켜", 2.34, 2.58), run(" 드릴게요.", 2.58, 3.3), run(" 내일", 3.3, 3.78), run(" 아침", 3.78, 4.14), run(" 날씨는", 4.14, 4.68),
    run(" 맑고", 4.68, 5.16), run(" 기온은", 5.16, 5.88), run(" 영하", 5.88, 6.24), run(" 3도입니다.", 6.24, 7.08), run(" 다른", 7.08, 7.62),
    run(" 도움이", 7.62, 8.04), run(" 필요하면", 8.04, 8.64), run(" 말씀해", 8.64, 9.12), run(" 주세요.", 9.12, 9.54),
])

private func segment(_ id: Int, _ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
    TranscriptSegment(id: id, start: start, end: end, text: text)
}

@Suite("U-STT timestamps: segments, verbose json, srt, vtt")
struct TranscriptTests {
    // MARK: U-STT-6 segmentation

    @Test("U-STT-6 sentences inside one result become segments with word times")
    func sentences() {
        #expect(TranscriptSegmenter.segments(results: [measured], duration: 9.853) == [
            segment(0, 0, 3.3, "오늘 저녁 7시에 거실 불을 켜 드릴게요."),
            segment(1, 3.3, 7.08, "내일 아침 날씨는 맑고 기온은 영하 3도입니다."),
            segment(2, 7.08, 9.54, "다른 도움이 필요하면 말씀해 주세요."),
        ])
        let t = Transcript(locale: "ko-KR", duration: 9.853, results: [measured])
        #expect(t.text == "오늘 저녁 7시에 거실 불을 켜 드릴게요. 내일 아침 날씨는 맑고 기온은 영하 3도입니다. 다른 도움이 필요하면 말씀해 주세요.")
        #expect(t.segments.count == 3)
    }

    @Test("U-STT-6 result boundaries split, untimed runs fall back to the result range, ? ! and CJK marks end sentences")
    func boundaries() {
        let results = [
            TranscriptResult(start: 0, end: 2, runs: [run("Hello", 0.1, 0.5), run(" there", 0.5, 0.9)]),
            TranscriptResult(start: 2, end: 4, runs: [run(" untimed", nil, nil)]),
            TranscriptResult(start: 4, end: 7, runs: [run(" Why?", 4.2, 4.6), run(" Stop!", 4.7, 5.0), run(" 好。", 5.1, 5.5), run(" 「x」", 5.6, 6.0)]),
        ]
        #expect(TranscriptSegmenter.segments(results: results, duration: 7) == [
            segment(0, 0.1, 0.9, "Hello there"),
            segment(1, 2, 4, "untimed"),
            segment(2, 4.2, 4.6, "Why?"),
            segment(3, 4.7, 5, "Stop!"),
            segment(4, 5.1, 5.5, "好。"),
            segment(5, 5.6, 6, "「x」"),
        ])
    }

    @Test("U-STT-6 times are clamped to be monotonic and within the duration, in milliseconds; empty text is dropped")
    func normalized() {
        let results = [
            TranscriptResult(start: 0, end: 5, runs: [run("a.", 1.00049, 2.5), run(" b.", 2.0, 1.5), run("   ", 3, 3.2), run(" c.", 4.8, 6.0)]),
        ]
        #expect(TranscriptSegmenter.segments(results: results, duration: 5.0) == [
            segment(0, 1, 2.5, "a."),
            segment(1, 2.5, 2.5, "b."),
            segment(2, 4.8, 5, "c."),
        ])
        #expect(TranscriptSegmenter.segments(results: [], duration: 3) == [])
        #expect(Transcript(locale: "ko-KR", duration: 3, results: []).text == "")
    }

    // MARK: U-STT-7 rendering

    static let two = Transcript(locale: "ko-KR", duration: 3723.5, results: [
        TranscriptResult(start: 0, end: 3, runs: [run("첫 문장.", 0, 2.25)]),
        TranscriptResult(start: 3600, end: 3723.5, runs: [run(" 둘째 \"문장\".", 3661.001, 3723.456)]),
    ])

    @Test("U-STT-7 verbose_json has a fixed key order, English language name and millisecond numbers")
    func verboseJSON() {
        #expect(Wire.jsonBody(Wire.verboseTranscription(TranscriptionOutput(Self.two))) ==
            #"{"task":"transcribe","language":"korean","duration":3723.5,"text":"첫 문장. 둘째 \"문장\".","segments":[{"id":0,"start":0,"end":2.25,"text":"첫 문장."},{"id":1,"start":3661.001,"end":3723.456,"text":"둘째 \"문장\"."}]}"# + "\n")
        #expect(TranscriptionOutput.languageName("en-US") == "english")
        #expect(TranscriptionOutput.languageName("zh-Hans-CN") == "chinese")
        #expect(TranscriptionOutput.languageName("xx") == "xx")
    }

    @Test("U-STT-7 srt and vtt bytes, hours included; no segments gives an empty srt and a bare vtt header")
    func subtitles() {
        let out = TranscriptionOutput(Self.two)
        #expect(Subtitles.srt(out.segments) == "1\n00:00:00,000 --> 00:00:02,250\n첫 문장.\n\n2\n01:01:01,001 --> 01:02:03,456\n둘째 \"문장\".\n\n")
        #expect(Subtitles.vtt(out.segments) == "WEBVTT\n\n00:00:00.000 --> 00:00:02.250\n첫 문장.\n\n01:01:01.001 --> 01:02:03.456\n둘째 \"문장\".\n\n")
        #expect(Subtitles.srt([]) == "")
        #expect(Subtitles.vtt([]) == "WEBVTT\n\n")
    }

    // MARK: U-STT-8 formats and the verbose round trip

    @Test("U-STT-8 a verbose body decodes back to the same output and the same bytes")
    func roundTrip() throws {
        let out = TranscriptionOutput(Self.two)
        let body = Wire.jsonBody(Wire.verboseTranscription(out))
        let back = try Wire.decodeVerboseTranscription(Data(body.utf8))
        #expect(back == out)
        #expect(Wire.jsonBody(Wire.verboseTranscription(back)) == body)
        #expect(throws: LangError.self) { try Wire.decodeVerboseTranscription(Data(#"{"text":"x"}"#.utf8)) }
    }
}
