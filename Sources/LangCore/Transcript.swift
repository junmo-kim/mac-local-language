import Foundation

// Timed transcripts: what the recognizer returns (results with word runs), how they become sentence
// segments, and the OpenAI verbose_json, SubRip and WebVTT renderings. Pure logic (Foundation only).

/// A piece of recognized text with its audio time range in seconds (nil when the recognizer gave none).
public struct TimedRun: Sendable, Equatable {
    public var text: String
    public var start: Double?
    public var end: Double?
    public init(text: String, start: Double?, end: Double?) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// One recognizer result: its audio range and its runs, in order.
public struct TranscriptResult: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var runs: [TimedRun]
    public init(start: Double, end: Double, runs: [TimedRun]) {
        self.start = start
        self.end = end
        self.runs = runs
    }
    public var text: String { runs.map(\.text).joined() }
}

/// A recognized recording.
public struct Transcript: Sendable, Equatable {
    /// The recognizer's BCP-47 locale (`ko-KR`).
    public var locale: String
    /// Length of the audio in seconds.
    public var duration: Double
    public var results: [TranscriptResult]
    public init(locale: String, duration: Double, results: [TranscriptResult]) {
        self.locale = locale
        self.duration = duration
        self.results = results
    }

    /// All results joined, without surrounding whitespace (the `json` and `text` formats).
    public var text: String { results.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) }
    public var segments: [TranscriptSegment] { TranscriptSegmenter.segments(results: results, duration: duration) }
}

public struct TranscriptSegment: Sendable, Equatable {
    public var id: Int
    public var start: Double
    public var end: Double
    public var text: String
    public init(id: Int, start: Double, end: Double, text: String) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
    }
}

public enum TranscriptSegmenter {
    static let sentenceEnds: Set<Character> = [".", "?", "!", "。", "？", "！", "…"]

    /// Sentence segments: a segment ends after a run whose text ends a sentence and at the end of every
    /// result. Its times are those of its first and last timed runs (blank runs do not count), or the
    /// result's range when none is timed. Times are rounded to milliseconds and clamped so segments
    /// never overlap, never run backwards and stay within `duration`; segments without text are dropped.
    public static func segments(results: [TranscriptResult], duration: Double) -> [TranscriptSegment] {
        let limit = ms(max(0, duration))
        var out: [TranscriptSegment] = []
        var previousEnd = 0.0
        for result in results {
            var pending: [TimedRun] = []
            func close() {
                defer { pending.removeAll() }
                let text = pending.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                let timed = pending.filter { $0.start != nil && $0.end != nil && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                let rawStart = timed.first?.start ?? result.start
                let rawEnd = timed.last?.end ?? result.end
                let start = min(max(ms(rawStart), previousEnd), limit)
                let end = min(max(ms(rawEnd), start), limit)
                out.append(TranscriptSegment(id: out.count, start: start, end: end, text: text))
                previousEnd = end
            }
            for run in result.runs {
                pending.append(run)
                let trimmed = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let last = trimmed.last, sentenceEnds.contains(last) { close() }
            }
            close()
        }
        return out
    }

    static func ms(_ seconds: Double) -> Double { (seconds * 1000).rounded() / 1000 }
}

/// The verbose transcription as served: what `verbose_json` carries and `srt`/`vtt` render. The CLI's
/// server route decodes it back from the server's body, so both routes print the same bytes.
public struct TranscriptionOutput: Sendable, Equatable {
    /// English language name in lowercase, as OpenAI reports it (`korean`).
    public var language: String
    public var duration: Double
    public var text: String
    public var segments: [TranscriptSegment]

    public init(language: String, duration: Double, text: String, segments: [TranscriptSegment]) {
        self.language = language
        self.duration = duration
        self.text = text
        self.segments = segments
    }

    public init(_ transcript: Transcript) {
        self.init(language: Self.languageName(transcript.locale), duration: TranscriptSegmenter.ms(transcript.duration),
                  text: transcript.text, segments: transcript.segments)
    }

    /// `ko-KR` -> `korean`; the language code itself when it has no English name.
    public static func languageName(_ locale: String) -> String {
        let code = VoiceLanguage.primary(locale)
        return Locale(identifier: "en_US_POSIX").localizedString(forLanguageCode: code)?.lowercased() ?? code
    }
}

public enum Subtitles {
    /// SubRip: numbered cues from 1, `HH:MM:SS,mmm`, a blank line after each.
    public static func srt(_ segments: [TranscriptSegment]) -> String {
        segments.map { "\($0.id + 1)\n\(time($0.start, ",")) --> \(time($0.end, ","))\n\($0.text)\n\n" }.joined()
    }

    /// WebVTT: the header, then cues with `HH:MM:SS.mmm`.
    public static func vtt(_ segments: [TranscriptSegment]) -> String {
        "WEBVTT\n\n" + segments.map { "\(time($0.start, ".")) --> \(time($0.end, "."))\n\($0.text)\n\n" }.joined()
    }

    static func time(_ seconds: Double, _ separator: String) -> String {
        let total = Int((max(0, seconds) * 1000).rounded())
        let h = total / 3_600_000, m = total / 60_000 % 60, s = total / 1000 % 60, f = total % 1000
        return String(format: "%02d:%02d:%02d%@%03d", h, m, s, separator, f)
    }
}

extension Wire {
    /// OpenAI `verbose_json` (fixed key order).
    public static func verboseTranscription(_ out: TranscriptionOutput) -> YAMLValue {
        .dict([
            ("task", .string("transcribe")),
            ("language", .string(out.language)),
            ("duration", .double(out.duration)),
            ("text", .string(out.text)),
            ("segments", .array(out.segments.map { s in
                .dict([("id", .int(s.id)), ("start", .double(s.start)), ("end", .double(s.end)), ("text", .string(s.text))])
            })),
        ])
    }

    /// A server's `verbose_json` body.
    public static func decodeVerboseTranscription(_ data: Data) throws(LangError) -> TranscriptionOutput {
        guard let d = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let language = d["language"] as? String, let duration = (d["duration"] as? NSNumber)?.doubleValue,
              let text = d["text"] as? String, let rawSegments = d["segments"] as? [[String: Any]] else {
            throw LangError(.internalError, "malformed server response", fix: malformedResponseFix)
        }
        var segments: [TranscriptSegment] = []
        for s in rawSegments {
            guard let id = (s["id"] as? NSNumber)?.intValue, let start = (s["start"] as? NSNumber)?.doubleValue,
                  let end = (s["end"] as? NSNumber)?.doubleValue, let t = s["text"] as? String else {
                throw LangError(.internalError, "malformed server response", fix: malformedResponseFix)
            }
            segments.append(TranscriptSegment(id: id, start: start, end: end, text: t))
        }
        return TranscriptionOutput(language: language, duration: duration, text: text, segments: segments)
    }
}
