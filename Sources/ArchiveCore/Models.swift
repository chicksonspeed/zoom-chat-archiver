import Foundation

public enum Timestamps {
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    private static let human: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    public static func iso(_ d: Date) -> String { iso.string(from: d) }
    public static func parseISO(_ s: String) -> Date? { iso.date(from: s) }
    public static func human(_ d: Date) -> String { human.string(from: d) }
    public static func humanFromISO(_ s: String) -> String { parseISO(s).map(human) ?? s }
}

/// Information derived from a Zoom meeting folder name: "2026-09-28 22.18.01 Title".
public struct MeetingFolderInfo: Equatable, Sendable {
    public var title: String
    /// "2026-09-28 22:18:01" (local time as written by Zoom), nil if the folder name has no date.
    public var start: String?

    public static func parse(folderName: String) -> MeetingFolderInfo {
        let pattern = #"^(\d{4}-\d{2}-\d{2}) (\d{2})\.(\d{2})\.(\d{2}) ?(.*)$"#
        let re = try! NSRegularExpression(pattern: pattern)
        let ns = folderName as NSString
        guard let m = re.firstMatch(in: folderName, range: NSRange(location: 0, length: ns.length)) else {
            return MeetingFolderInfo(title: folderName, start: nil)
        }
        let date = ns.substring(with: m.range(at: 1))
        let time = "\(ns.substring(with: m.range(at: 2))):\(ns.substring(with: m.range(at: 3))):\(ns.substring(with: m.range(at: 4)))"
        let title = ns.substring(with: m.range(at: 5)).trimmingCharacters(in: .whitespaces)
        return MeetingFolderInfo(title: title.isEmpty ? folderName : title, start: "\(date) \(time)")
    }
}

/// Written once per meeting as meeting.json and locked. The archive's own record of identity.
public struct MeetingIdentity: Codable, Equatable, Sendable {
    public var format = "zca-meeting-v1"
    public var id: String
    public var title: String
    public var meetingStart: String?
    public var sourceFolderName: String
    public var sourceRelPath: String
    public var sourceAbsPath: String
    public var zoomMeetingId: String?
    public var identityNote: String
    public var createdAt: String
}

/// Written once per snapshot as snapshot_NNNN.json and locked.
public struct SnapshotSidecar: Codable, Equatable, Sendable {
    public var format = "zca-snapshot-v1"
    public var snapshotId: String
    public var meetingId: String
    public var seq: Int
    public var capturedAt: String
    public var sourcePath: String
    public var sourceMtime: String?
    public var size: Int64
    public var sha256: String
    public var prevSha256: String?
    public var prevChainHash: String?
    public var chainHash: String
    public var archiveFile: String
    public var recovered: Bool

    public static func computeChainHash(meetingId: String, seq: Int, sha256: String, prevSha256: String?, prevChainHash: String?,
                                        capturedAt: String, size: Int64, sourceMtime: String?, sourcePath: String) -> String {
        let parts = ["ZCA-CHAIN-v1", meetingId, String(seq), sha256, prevSha256 ?? "", prevChainHash ?? "",
                     capturedAt, String(size), sourceMtime ?? "", sourcePath]
        return Hash.sha256Hex(parts.joined(separator: "\n"))
    }

    public var recomputedChainHash: String {
        Self.computeChainHash(meetingId: meetingId, seq: seq, sha256: sha256, prevSha256: prevSha256, prevChainHash: prevChainHash,
                              capturedAt: capturedAt, size: size, sourceMtime: sourceMtime, sourcePath: sourcePath)
    }
}

public enum JSON {
    public static func encode<T: Encodable>(_ v: T) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var d = try e.encode(v)
        d.append(0x0A)
        return d
    }

    public static func decode<T: Decodable>(_ t: T.Type, from d: Data) throws -> T {
        try JSONDecoder().decode(t, from: d)
    }
}

public struct ArchiveLayout: Sendable {
    public let root: URL

    public init(root: URL) { self.root = URL(fileURLWithPath: PathUtil.real(root.path), isDirectory: true) }

    public var indexDir: URL { root.appendingPathComponent(".index", isDirectory: true) }
    public var databaseURL: URL { indexDir.appendingPathComponent("archive.sqlite") }
    public var lockURL: URL { indexDir.appendingPathComponent("lock") }
    public var meetingsDir: URL { root.appendingPathComponent("meetings", isDirectory: true) }
    public var readmeURL: URL { root.appendingPathComponent("README.txt") }

    public func meetingDir(_ rel: String) -> URL { root.appendingPathComponent(rel, isDirectory: true) }

    public static func originals(_ m: URL) -> URL { m.appendingPathComponent("originals", isDirectory: true) }
    public static func deleted(_ m: URL) -> URL { m.appendingPathComponent("deleted", isDirectory: true) }
    public static func merged(_ m: URL) -> URL { m.appendingPathComponent("merged", isDirectory: true) }
    public static func reports(_ m: URL) -> URL { m.appendingPathComponent("reports", isDirectory: true) }
    public static func identity(_ m: URL) -> URL { m.appendingPathComponent("meeting.json") }
    public static func metadata(_ m: URL) -> URL { m.appendingPathComponent("metadata.json") }
    public static func master(_ m: URL) -> URL { merged(m).appendingPathComponent("master_chat.txt") }
    public static func deletedReport(_ m: URL) -> URL { reports(m).appendingPathComponent("deleted_messages.txt") }
    public static func auditLog(_ m: URL) -> URL { reports(m).appendingPathComponent("audit_log.txt") }

    public static func snapshotName(_ seq: Int) -> String { String(format: "snapshot_%04d.txt", seq) }
    public static func sidecarName(_ seq: Int) -> String { String(format: "snapshot_%04d.json", seq) }
    public static func missingName(_ seq: Int) -> String { String(format: "missing_from_snapshot_%04d.txt", seq) }
    public static func seqLabel(_ seq: Int) -> String { String(format: "%03d", seq) }

    /// "2026-09-28 22.18.01 Title [3f2a91c0]" — filesystem-safe, bounded, unique via UUID prefix.
    public static func meetingFolderName(sourceFolder: String, meetingId: String) -> String {
        var name = sourceFolder.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        if name.isEmpty { name = "Meeting" }
        if name.utf8.count > 150 {
            while name.utf8.count > 150 { name.removeLast() }
        }
        let short = String(meetingId.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        return "\(name) [\(short)]"
    }
}
