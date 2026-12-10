import Foundation

/// One part of a `multipart/form-data` body.
public struct MultipartPart: Sendable, Equatable {
    public let name: String
    public let filename: String?
    public let contentType: String?
    public let data: Data

    public init(name: String, filename: String?, contentType: String?, data: Data) {
        self.name = name
        self.filename = filename
        self.contentType = contentType
        self.data = data
    }
}

/// Minimal `multipart/form-data` reader (RFC 7578 subset) for the transcription upload.
/// Part payloads are taken verbatim, so binary audio containing CRLF survives.
public enum MultipartParser {
    static let curlExample = "curl -F file=@speech.wav -F model=whisper-1 http://127.0.0.1:9091/v1/audio/transcriptions"

    private static func broken(_ message: String) -> LangError {
        LangError(.invalidRequest, message,
                  fix: "send a well-formed multipart/form-data body with a closing boundary, e.g. `\(curlExample)`",
                  field: "body")
    }

    /// `boundary` parameter of a `multipart/form-data` Content-Type (quotes allowed).
    public static func boundary(contentType: String) throws(LangError) -> String {
        let pieces = contentType.split(separator: ";", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
        for piece in pieces.dropFirst() {
            guard let eq = piece.firstIndex(of: "=") else { continue }
            guard piece[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == "boundary" else { continue }
            var value = piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            if !value.isEmpty { return value }
        }
        throw LangError(.invalidRequest, "multipart Content-Type has no boundary",
                        fix: "send Content-Type: multipart/form-data; boundary=<token> (curl -F adds it), e.g. `\(curlExample)`",
                        field: "Content-Type", received: contentType)
    }

    public static func parse(body: Data, contentType: String) throws(LangError) -> [MultipartPart] {
        let boundary = try boundary(contentType: contentType)
        let dash = Data("--\(boundary)".utf8)
        let delimiter = Data("\r\n--\(boundary)".utf8)
        let crlf = Data("\r\n".utf8)
        let headerEnd = Data("\r\n\r\n".utf8)

        // Position just after the first delimiter (a preamble before it is ignored).
        var cursor: Data.Index
        if body.starts(with: dash) {
            cursor = body.startIndex + dash.count
        } else if let first = body.range(of: delimiter) {
            cursor = first.upperBound
        } else {
            throw broken("multipart body has no opening boundary")
        }

        var parts: [MultipartPart] = []
        while true {
            // After a delimiter: `--` closes the body, otherwise optional spaces and CRLF start a part.
            if body[cursor...].starts(with: Data("--".utf8)) { return parts }
            var lineEnd = cursor
            while lineEnd < body.endIndex, body[lineEnd] == 0x20 || body[lineEnd] == 0x09 { lineEnd += 1 }
            guard body[lineEnd...].starts(with: crlf) else { throw broken("multipart boundary line is malformed") }
            let partStart = lineEnd + crlf.count

            guard let next = body.range(of: delimiter, in: partStart..<body.endIndex) else {
                throw broken("multipart body is missing the closing boundary")
            }
            let section = body[partStart..<next.lowerBound]
            // A part without headers starts with the blank line itself.
            let headEnd: Range<Data.Index>
            if section.starts(with: crlf) {
                headEnd = section.startIndex..<(section.startIndex + crlf.count)
            } else if let r = section.range(of: headerEnd) {
                headEnd = r
            } else {
                throw broken("multipart part has no header terminator")
            }
            let headers = String(decoding: section[section.startIndex..<headEnd.lowerBound], as: UTF8.self)
            if let part = makePart(headers: headers, data: Data(section[headEnd.upperBound...])) { parts.append(part) }
            cursor = next.upperBound
        }
    }

    /// Parts without a `name` cannot be addressed and are dropped.
    private static func makePart(headers: String, data: Data) -> MultipartPart? {
        var name: String?
        var filename: String?
        var contentType: String?
        for line in headers.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "content-disposition":
                let params = parameters(value)
                name = params["name"]
                filename = params["filename"]
            case "content-type":
                contentType = value
            default:
                break
            }
        }
        guard let name else { return nil }
        return MultipartPart(name: name, filename: filename, contentType: contentType, data: data)
    }

    /// `form-data; name="a"; filename="b;c.wav"` -> [name: a, filename: b;c.wav] (quoted values may hold `;`).
    private static func parameters(_ header: String) -> [String: String] {
        var out: [String: String] = [:]
        var current = ""
        var quoted = false
        var pieces: [String] = []
        for ch in header {
            if ch == "\"" { quoted.toggle() }
            if ch == ";", !quoted { pieces.append(current); current = "" } else { current.append(ch) }
        }
        pieces.append(current)
        for piece in pieces.dropFirst() {
            guard let eq = piece.firstIndex(of: "=") else { continue }
            let key = piece[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var value = piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
            if out[key] == nil { out[key] = value }
        }
        return out
    }
}
