import Foundation

/// One logical entry of a Zoom chat export. `raw` holds the exact original bytes.
public struct ChatRecord: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case message
        /// Text that could not be recognised as a Zoom record. Compared as a whole block.
        case unparsed
    }

    public var kind: Kind
    public var raw: Data
    public var timestamp: String?
    public var headerText: String?
    public var sender: String?
    public var recipient: String?
    public var isDirect: Bool
    /// Body lines (leading tab and CR removed), excluding trailing reaction lines.
    public var messageLines: [String]
    public var reactionLines: [String]
    public var fingerprint: String
    /// n-th record with this fingerprint inside the same snapshot (0-based).
    public var occurrence: Int
    /// Identifies "same sender/recipient/time" — used to label a missing record as possibly edited.
    public var headerKey: String?

    public var key: String { "\(fingerprint)#\(occurrence)" }
    public var messageText: String { messageLines.joined(separator: "\n") }
    public var rawText: String { String(decoding: raw, as: UTF8.self) }
}

public enum ChatParser {
    public static let watchedFileNames: Set<String> = ["meeting_saved_new_chat.txt", "meeting_saved_chat.txt"]

    public static func parse(_ data: Data) -> [ChatRecord] {
        var records: [ChatRecord] = []
        var current: (start: Int, header: Header?)? = nil
        var counts: [String: Int] = [:]

        func flush(end: Int) {
            guard let c = current, end > c.start else { return }
            var r = makeRecord(raw: data.subdata(in: c.start..<end), header: c.header)
            // Whitespace-only blocks (e.g. a trailing blank line) carry no content.
            if r.kind == .unparsed, let last = records.indices.last,
               r.messageLines.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                // keep the bytes attached to the previous record so nothing is dropped
                records[last].raw.append(r.raw)
                return
            }
            r.occurrence = counts[r.fingerprint, default: 0]
            counts[r.fingerprint] = r.occurrence + 1
            records.append(r)
        }

        let bytes = [UInt8](data)
        var lineStart = 0
        var i = 0
        while lineStart < bytes.count {
            // find end of line (inclusive of \n)
            i = lineStart
            while i < bytes.count && bytes[i] != 0x0A { i += 1 }
            let lineEnd = min(i + 1, bytes.count)
            let header = (bytes[lineStart] != 0x09) ? parseHeader(bytes[lineStart..<lineEnd]) : nil
            if let header {
                flush(end: lineStart)
                current = (lineStart, header)
            } else if current == nil {
                current = (lineStart, nil) // preamble / unrecognised block
            }
            lineStart = lineEnd
        }
        flush(end: bytes.count)
        return records
    }

    // MARK: - internals

    struct Header {
        var timestamp: String
        var text: String
        var sender: String
        var recipient: String
        var isDirect: Bool
    }

    /// Byte-level match of `^\d{1,2}:\d{2}(:\d{2})?( ?[AaPp][Mm])? From (.+):$` (CR/LF stripped).
    static func parseHeader(_ slice: ArraySlice<UInt8>) -> Header? {
        guard slice.count < 4096 else { return nil }
        var end = slice.endIndex
        while end > slice.startIndex, slice[end - 1] == 0x0A || slice[end - 1] == 0x0D { end -= 1 }
        var i = slice.startIndex
        func isDigit(_ j: Int) -> Bool { j < end && slice[j] >= 0x30 && slice[j] <= 0x39 }
        func digits(_ min: Int, _ max: Int) -> Bool {
            var n = 0
            while n < max, isDigit(i) { i += 1; n += 1 }
            return n >= min
        }
        guard digits(1, 2), i < end, slice[i] == 0x3A, { i += 1; return digits(2, 2) }() else { return nil }
        if i < end, slice[i] == 0x3A { i += 1; guard digits(2, 2) else { return nil } }
        var j = i
        if j < end, slice[j] == 0x20 { j += 1 }
        if j + 1 < end, [0x41, 0x61, 0x50, 0x70].contains(slice[j]), [0x4D, 0x6D].contains(slice[j + 1]) { i = j + 2 }
        let tsEnd = i
        let from: [UInt8] = [0x20, 0x46, 0x72, 0x6F, 0x6D, 0x20] // " From "
        guard end - i > from.count + 1, Array(slice[i..<(i + from.count)]) == from, slice[end - 1] == 0x3A else { return nil }
        let textStart = i + from.count
        guard textStart < end - 1 else { return nil }
        let ts = String(decoding: slice[slice.startIndex..<tsEnd], as: UTF8.self)
        let text = String(decoding: slice[textStart..<(end - 1)], as: UTF8.self)
        var rest = text
        var direct = false
        for suffix in [" (direct message)", "(direct message)", " (Direct Message)", "(Direct Message)", " (privately)", "(privately)"] where rest.hasSuffix(suffix) {
            rest = String(rest.dropLast(suffix.count))
            direct = true
            break
        }
        let sender: String
        let recipient: String
        if rest.hasSuffix(" to Everyone") {
            sender = String(rest.dropLast(" to Everyone".count))
            recipient = "Everyone"
        } else if let r = rest.range(of: " to ") {
            sender = String(rest[..<r.lowerBound])
            recipient = String(rest[r.upperBound...])
        } else {
            sender = rest
            recipient = ""
        }
        return Header(timestamp: ts, text: text, sender: sender, recipient: recipient, isDirect: direct)
    }

    static func makeRecord(raw: Data, header: Header?) -> ChatRecord {
        let text = String(decoding: raw, as: UTF8.self)
        var lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        if header != nil { lines.removeFirst() } // header line itself
        var body = lines.map { $0.hasPrefix("\t") ? String($0.dropFirst()) : $0 }
        while let last = body.last, last.trimmingCharacters(in: .whitespaces).isEmpty { body.removeLast() }

        var reactions: [String] = []
        if header != nil {
            while body.count > 1, let last = body.last, isReactionLine(last) {
                reactions.insert(body.removeLast(), at: 0)
            }
        }

        let kind: ChatRecord.Kind = header == nil ? .unparsed : .message
        let sep = "\u{1F}"
        let canonical = ["v1", kind.rawValue, header?.timestamp ?? "", header?.text ?? "", body.joined(separator: "\n")].joined(separator: sep)
        return ChatRecord(
            kind: kind,
            raw: raw,
            timestamp: header?.timestamp,
            headerText: header?.text,
            sender: header?.sender,
            recipient: header?.recipient,
            isDirect: header?.isDirect ?? false,
            messageLines: body,
            reactionLines: reactions,
            fingerprint: Hash.sha256Hex(canonical),
            occurrence: 0,
            headerKey: header.map { Hash.sha256Hex("h1" + sep + $0.timestamp + sep + $0.text) }
        )
    }

    /// Zoom appends reactions as "Name One, Name Two:😂". The part after the last colon must be emoji only.
    static func isReactionLine(_ line: String) -> Bool {
        guard let colon = line.lastIndex(of: ":") else { return false }
        let names = line[..<colon]
        let emoji = line[line.index(after: colon)...]
        guard !names.trimmingCharacters(in: .whitespaces).isEmpty, !emoji.isEmpty, emoji.unicodeScalars.count <= 24 else { return false }
        var sawEmoji = false
        for s in emoji.unicodeScalars {
            switch s.value {
            case 0x200D, 0xFE0F, 0xFE0E, 0x20E3, 0x1F3FB...0x1F3FF, 0xE0020...0xE007F:
                continue // joiners, variation selectors, skin tones, tags
            default:
                if s.value > 0x7F && s.properties.isEmoji { sawEmoji = true } else { return false }
            }
        }
        return sawEmoji
    }
}

/// Binary forms of a record key ("<sha256 hex>#<occurrence>") for the index.
public enum RecordKey {
    public static func split(_ key: String) -> (fingerprint: Data, occurrence: Int) {
        let parts = key.split(separator: "#", maxSplits: 1)
        return (Hash.bytes(fromHex: String(parts[0])) ?? Data(), parts.count > 1 ? Int(parts[1]) ?? 0 : 0)
    }

    public static func join(_ fingerprint: Data, _ occurrence: Int) -> String {
        Hash.hex(fingerprint) + "#" + String(occurrence)
    }

    /// 12 bytes: first 8 bytes of the fingerprint + big-endian UInt32 occurrence.
    public static func packed(_ r: ChatRecord) -> Data {
        var d = (Hash.bytes(fromHex: String(r.fingerprint.prefix(16))) ?? Data())
        var occ = UInt32(clamping: r.occurrence).bigEndian
        withUnsafeBytes(of: &occ) { d.append(contentsOf: $0) }
        return d
    }

    public static func pack(_ records: [ChatRecord]) -> Data {
        var d = Data(capacity: records.count * 12)
        for r in records { d.append(packed(r)) }
        return d
    }
}
