import Foundation

// Server-sent events for streamed chat completions: the server's framing, the client's incremental
// decoder and the snapshot-to-delta rule. Pure logic (Foundation only).

public enum SSE {
    public static let contentType = "text/event-stream; charset=utf-8"

    /// One event carrying `json` as its data.
    public static func event(_ json: String) -> Data { Data("data: \(json)\n\n".utf8) }

    /// The OpenAI end-of-stream marker.
    public static let done = Data("data: [DONE]\n\n".utf8)
}

/// Incremental decoder for an event stream: feed bytes as they arrive, get back the data of every
/// event that is complete (its blank line has arrived). Comment lines and fields other than `data`
/// are ignored; several `data` lines of one event are joined with a newline.
public struct SSEDecoder: Sendable {
    private var buffer = Data()
    private var lines: [String] = []

    public init() {}

    public mutating func feed(_ bytes: Data) -> [String] {
        buffer.append(bytes)
        var events: [String] = []
        // Lines end at LF; a preceding CR is dropped. Bytes after the last LF wait for more input, so a
        // UTF-8 sequence split across reads is decoded only once it is whole.
        while let newline = buffer.firstIndex(of: 0x0A) {
            var line = buffer[buffer.startIndex..<newline]
            if line.last == 0x0D { line = line.dropLast() }
            buffer = Data(buffer[buffer.index(after: newline)...])
            let text = String(decoding: line, as: UTF8.self)
            if text.isEmpty {
                if !lines.isEmpty { events.append(lines.joined(separator: "\n")) }
                lines.removeAll()
            } else if text.hasPrefix("data:") {
                var value = text.dropFirst(5)
                if value.first == " " { value = value.dropFirst() }
                lines.append(String(value))
            }
        }
        return events
    }
}

/// FoundationModels streams cumulative snapshots; clients want what each one adds.
public enum StreamDelta {
    /// The text `snapshot` adds after `sent`, compared by Unicode scalars so a grapheme that grows
    /// across snapshots (an emoji sequence) still yields its new scalars. Nil when nothing was added or
    /// the snapshot does not extend what was already sent (such a snapshot is skipped).
    public static func next(sent: String, snapshot: String) -> String? {
        let old = sent.unicodeScalars
        let new = snapshot.unicodeScalars
        guard new.count > old.count, new.starts(with: old) else { return nil }
        var added = String.UnicodeScalarView()
        added.append(contentsOf: new.dropFirst(old.count))
        return String(added)
    }
}
