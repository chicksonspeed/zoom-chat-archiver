import Foundation

/// Context about one snapshot needed for human-readable reports.
public struct SnapshotRef: Sendable {
    public var seq: Int
    public var capturedAt: String
    public var sha256: String
}

public enum ReportWriter {
    static let disclaimer = """
    This report lists chat content that was present in an archived Zoom export and absent
    from a later export of the same chat file. The archive can show THAT the content
    disappeared from Zoom's export; it cannot prove WHY (deleted by a participant or host,
    edited, removed by Zoom, or otherwise). All content below remains preserved in the
    archive's original snapshots and in merged/master_chat.txt.
    """

    /// Concatenation of every record ever observed, in merged order, using original bytes.
    public static func masterChat(_ a: MeetingAnalysis) -> Data {
        var out = Data()
        for e in a.master {
            out.append(e.record.raw)
            if e.record.raw.last != 0x0A { out.append(contentsOf: [0x0D, 0x0A]) }
        }
        return out
    }

    public static func missingFile(meeting: MeetingIdentity, events: [MissingEvent], previous: SnapshotRef, current: SnapshotRef) -> Data {
        let changed = events.filter { $0.kind == .changedInLaterExport }.count
        var s = """
        MISSING FROM LATER EXPORT — Snapshot \(ArchiveLayout.seqLabel(current.seq))
        Meeting:     \(meeting.title)
        Meeting ID:  \(meeting.id) (archive-internal)
        Compared:    Snapshot \(ArchiveLayout.seqLabel(previous.seq)) (captured \(Timestamps.humanFromISO(previous.capturedAt)))
                  →  Snapshot \(ArchiveLayout.seqLabel(current.seq)) (captured \(Timestamps.humanFromISO(current.capturedAt)))
        Earlier snapshot SHA-256: \(previous.sha256)
        Later snapshot SHA-256:   \(current.sha256)
        Records:     \(events.count) (\(changed) with the same time/sender still present — possibly edited)

        The records below were present in the earlier export and absent from the later one.
        Content is reproduced byte-for-byte as it appeared in the earlier export.


        """
        var data = Data(s.utf8)
        for e in events {
            s = "==== [\(e.kind.rawValue)] \(e.record.timestamp ?? "--:--:--") \(e.record.headerText.map { "From " + $0 } ?? "(unparsed block)") ====\n"
            data.append(Data(s.utf8))
            data.append(e.record.raw)
            if e.record.raw.last != 0x0A { data.append(0x0A) }
            data.append(0x0A)
        }
        return data
    }

    public static func deletedReport(meeting: MeetingIdentity, analysis a: MeetingAnalysis, refs: [Int: SnapshotRef], generatedAt: Date) -> Data {
        // One entry per record, first event determines "first missing".
        var byKey: [String: [MissingEvent]] = [:]
        var order: [String] = []
        for e in a.events {
            if byKey[e.recordKey] == nil { order.append(e.recordKey) }
            byKey[e.recordKey, default: []].append(e)
        }
        let latest = a.latestSeq
        let stillMissing = order.filter { !(a.presence[$0]?.contains(latest) ?? false) }
        let missingKind = order.filter { byKey[$0]!.first!.kind == .missingFromLaterExport }
        let changedKind = order.count - missingKind.count

        func snap(_ seq: Int) -> String {
            guard let r = refs[seq] else { return "Snapshot \(ArchiveLayout.seqLabel(seq))" }
            return "Snapshot \(ArchiveLayout.seqLabel(seq)) — \(Timestamps.humanFromISO(r.capturedAt))"
        }

        var out = """
        ZOOM CHAT ARCHIVE — DELETED MESSAGES REPORT
        Meeting:             \(meeting.title)
        Meeting start:       \(meeting.meetingStart ?? "unknown") (from Zoom folder name)
        Zoom source:         \(meeting.sourceAbsPath)
        Archive meeting ID:  \(meeting.id)
        Snapshots analysed:  \(a.snapshots.count) (latest: \(latest > 0 ? snap(latest) : "none"))
        Report generated:    \(Timestamps.human(generatedAt))

        \(disclaimer)

        SUMMARY
          Records missing from a later export:   \(missingKind.count)
          Records changed in a later export:     \(changedKind) (same time/sender/recipient, different text — possible edit)
          Still absent from the latest export:   \(stillMissing.count)
          Reappeared in a later export:          \(order.count - stillMissing.count)


        """
        if order.isEmpty {
            out += "No previously archived content has gone missing from a later export.\n"
            return Data(out.utf8)
        }

        var data = Data(out.utf8)
        for (i, key) in order.enumerated() {
            let evs = byKey[key]!
            let first = evs[0]
            let r = first.record
            let present = a.presence[key] ?? []
            let status = present.contains(latest) ? "reappeared in latest export" : "still missing from latest export"
            let title = first.kind == .missingFromLaterExport ? "DELETED / MISSING FROM LATER EXPORT" : "CHANGED IN LATER EXPORT (possible edit)"
            var s = """
            ================================================================================
            [\(i + 1)] \(title)
            Status: \(status)
            --------------------------------------------------------------------------------

            """
            if r.kind == .message {
                s += "Sender:          \(r.sender ?? "?")\n"
                s += "Recipient:       \(r.recipient ?? "?")\(r.isDirect ? " (direct message)" : "")\n"
                s += "Chat time:       \(r.timestamp ?? "?")\n"
            } else {
                s += "Record type:     unparsed text block (compared as a whole)\n"
            }
            s += """
            First captured:  \(snap(first.firstSeenSeq))
            Last observed:   \(snap(first.lastSeenSeq))
            First missing:   \(snap(first.firstMissingSeq))

            """
            for e in evs.dropFirst() { s += "Missing again:   \(snap(e.firstMissingSeq)) (last observed \(snap(e.lastSeenSeq)))\n" }
            for e in evs where e.reappearedSeq != nil { s += "Observed again:  \(snap(e.reappearedSeq!))\n" }
            s += """
            Source snapshot SHA-256 (last observed):     \(refs[first.lastSeenSeq]?.sha256 ?? "?")
            Comparison snapshot SHA-256 (first missing): \(refs[first.firstMissingSeq]?.sha256 ?? "?")
            Record fingerprint:  \(key)

            History:

            """
            s += historyLines(present: present, from: first.firstSeenSeq, to: latest)
            s += "\nContent (original bytes as last observed):\n"
            data.append(Data(s.utf8))
            data.append(r.raw)
            if r.raw.last != 0x0A { data.append(0x0A) }
            data.append(0x0A)
        }
        return data
    }

    /// "Observed: Snapshot 001", "Missing: Snapshots 003–004", "Observed again: Snapshot 005".
    static func historyLines(present: Set<Int>, from: Int, to: Int) -> String {
        guard from <= to else { return "" }
        var runs: [(present: Bool, start: Int, end: Int)] = []
        for seq in from...to {
            let p = present.contains(seq)
            if let last = runs.last, last.present == p { runs[runs.count - 1].end = seq } else { runs.append((p, seq, seq)) }
        }
        var wasMissing = false
        var lines: [String] = []
        for run in runs {
            let label = run.present ? (wasMissing ? "Observed again:" : "Observed:") : "Missing:"
            if !run.present { wasMissing = true }
            let range = run.start == run.end
                ? "Snapshot \(ArchiveLayout.seqLabel(run.start))"
                : "Snapshots \(ArchiveLayout.seqLabel(run.start))–\(ArchiveLayout.seqLabel(run.end))"
            lines.append("  " + label.padding(toLength: 16, withPad: " ", startingAt: 0) + range)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public struct MetadataFile: Codable {
        public struct Snap: Codable {
            var seq: Int
            var file: String
            var capturedAt: String
            var sha256: String
            var prevSha256: String?
            var chainHash: String
            var size: Int64
            var records: Int
            var newRecords: Int
            var missingFromPrevious: Int
            var changedFromPrevious: Int
            var reappeared: Int
            var recovered: Bool
        }
        var format = "zca-metadata-v1"
        var note = "Derived summary, regenerated after each snapshot. The originals/ files and their .json sidecars are the primary record."
        var meeting: MeetingIdentity
        var generatedAt: String
        var snapshotCount: Int
        var masterRecordCount: Int
        var missingRecordCount: Int
        var changedRecordCount: Int
        var snapshots: [Snap]
    }

    public static func metadata(meeting: MeetingIdentity, analysis a: MeetingAnalysis, sidecars: [SnapshotSidecar], generatedAt: Date) throws -> Data {
        let missingKeys = Set(a.events.filter { $0.kind == .missingFromLaterExport }.map(\.recordKey))
        let changedKeys = Set(a.events.filter { $0.kind == .changedInLaterExport }.map(\.recordKey)).subtracting(missingKeys)
        let snaps = sidecars.sorted { $0.seq < $1.seq }.map { sc -> MetadataFile.Snap in
            let st = a.stats(for: sc.seq)
            return .init(seq: sc.seq, file: "originals/" + sc.archiveFile, capturedAt: sc.capturedAt, sha256: sc.sha256,
                         prevSha256: sc.prevSha256, chainHash: sc.chainHash, size: sc.size, records: st?.recordCount ?? 0,
                         newRecords: st?.newRecords ?? 0, missingFromPrevious: st?.missing ?? 0,
                         changedFromPrevious: st?.changed ?? 0, reappeared: st?.reappeared ?? 0, recovered: sc.recovered)
        }
        let m = MetadataFile(meeting: meeting, generatedAt: Timestamps.iso(generatedAt), snapshotCount: snaps.count,
                             masterRecordCount: a.master.count, missingRecordCount: missingKeys.count,
                             changedRecordCount: changedKeys.count, snapshots: snaps)
        return try JSON.encode(m)
    }

    public static let readme = """
    ZOOM CHAT ARCHIVE
    =================

    This folder is maintained by the Zoom Chat Archive menu-bar app. It preserves every
    distinct version of Zoom's meeting_saved_new_chat.txt that the app observed.

    meetings/<meeting>/originals/snapshot_NNNN.txt
        Byte-for-byte copies of Zoom's export, one per distinct version, never overwritten.
        Files are read-only and "Locked" (Finder › Get Info). Do not unlock or edit them.
    meetings/<meeting>/originals/snapshot_NNNN.json
        Capture metadata: time, source path, size, SHA-256, previous SHA-256, chain hash.
    meetings/<meeting>/merged/master_chat.txt
        Every chat record ever observed for the meeting. Later exports can add to it but
        never remove from it.
    meetings/<meeting>/deleted/missing_from_snapshot_NNNN.txt
        Records present in the previous snapshot but absent from snapshot NNNN.
    meetings/<meeting>/reports/deleted_messages.txt
        Accumulating report of content missing from later exports.
    meetings/<meeting>/reports/audit_log.txt
        Append-only history of what the app did.
    .index/archive.sqlite
        Search index only. It can be deleted; the app rebuilds it from the files above.

    Verifying a snapshot by hand:
        shasum -a 256 "meetings/<meeting>/originals/snapshot_0001.txt"
    must equal "sha256" in snapshot_0001.json.

    Limitation: the app can only preserve versions it actually saw. If Zoom overwrote the
    chat file while the app was not running, the overwritten version cannot be recovered.
    """
}
