import Foundation

public struct SnapshotInput: Sendable {
    public var seq: Int
    public var sha256: String
    public var capturedAt: String
    public var records: [ChatRecord]

    public init(seq: Int, sha256: String, capturedAt: String, records: [ChatRecord]) {
        self.seq = seq
        self.sha256 = sha256
        self.capturedAt = capturedAt
        self.records = records
    }
}

public enum MissingKind: String, Sendable {
    case missingFromLaterExport = "missing_from_later_export"
    /// Same time/sender/recipient still present with different text — probably edited.
    case changedInLaterExport = "changed_in_later_export"
}

public struct MissingEvent: Sendable {
    public var recordKey: String
    public var record: ChatRecord
    public var kind: MissingKind
    public var lastSeenSeq: Int
    public var firstMissingSeq: Int
    public var reappearedSeq: Int?
    public var firstSeenSeq: Int
}

public struct SnapshotStats: Sendable {
    public var seq: Int
    public var recordCount: Int
    public var newRecords: Int
    public var missing: Int
    public var changed: Int
    public var reappeared: Int
}

public struct MasterEntry: Sendable {
    public var key: String
    public var record: ChatRecord
    public var firstSeenSeq: Int
    public var lastSeenSeq: Int
}

/// Pure function of the ordered snapshots of one meeting. Everything derived (master chat,
/// deleted report, index rows) is computed from this, so it can always be regenerated
/// from the immutable originals.
public struct MeetingAnalysis: Sendable {
    public var snapshots: [SnapshotInput]
    public var master: [MasterEntry]
    public var events: [MissingEvent]
    public var stats: [SnapshotStats]
    /// record key → set of snapshot seqs that contained it
    public var presence: [String: Set<Int>]

    public init(snapshots input: [SnapshotInput]) {
        let snaps = input.sorted { $0.seq < $1.seq }
        snapshots = snaps
        var order: [String] = []
        var best: [String: ChatRecord] = [:]
        var firstSeen: [String: Int] = [:]
        var lastSeen: [String: Int] = [:]
        var presence: [String: Set<Int>] = [:]
        var events: [MissingEvent] = []
        var stats: [SnapshotStats] = []
        var openEvents: [String: Int] = [:] // key → index into events awaiting reappearance

        var prevKeys: [String: ChatRecord] = [:]
        for (idx, snap) in snaps.enumerated() {
            var curKeys: [String: ChatRecord] = [:]
            var curOrder: [String] = []
            for r in snap.records where curKeys[r.key] == nil {
                curKeys[r.key] = r
                curOrder.append(r.key)
            }

            var newCount = 0
            var reappeared = 0
            for k in curOrder {
                let r = curKeys[k]!
                presence[k, default: []].insert(snap.seq)
                if firstSeen[k] == nil {
                    firstSeen[k] = snap.seq
                    newCount += 1
                } else if prevKeys[k] == nil {
                    reappeared += 1
                }
                lastSeen[k] = snap.seq
                // Prefer the longest raw variant (typically the one with the most reactions); ties → latest.
                if let b = best[k], b.raw.count > r.raw.count {} else { best[k] = r }
                if let ei = openEvents.removeValue(forKey: k) {
                    events[ei].reappearedSeq = snap.seq
                }
            }

            var missing = 0
            var changed = 0
            if idx > 0 {
                let newHeaderKeys = Set(curOrder.filter { prevKeys[$0] == nil }.compactMap { curKeys[$0]!.headerKey })
                let prevSeq = snaps[idx - 1].seq
                for k in Self.keysInOrder(snaps[idx - 1]) where curKeys[k] == nil {
                    let r = prevKeys[k]!
                    let kind: MissingKind = (r.headerKey.map { newHeaderKeys.contains($0) } ?? false) ? .changedInLaterExport : .missingFromLaterExport
                    if kind == .changedInLaterExport { changed += 1 } else { missing += 1 }
                    events.append(MissingEvent(recordKey: k, record: r, kind: kind, lastSeenSeq: prevSeq,
                                               firstMissingSeq: snap.seq, reappearedSeq: nil, firstSeenSeq: firstSeen[k] ?? prevSeq))
                    openEvents[k] = events.count - 1
                }
            }

            order = Self.orderedUnion(master: order, snapshot: curOrder)
            stats.append(SnapshotStats(seq: snap.seq, recordCount: curOrder.count, newRecords: newCount,
                                       missing: missing, changed: changed, reappeared: reappeared))
            prevKeys = curKeys
        }

        master = order.map { MasterEntry(key: $0, record: best[$0]!, firstSeenSeq: firstSeen[$0]!, lastSeenSeq: lastSeen[$0]!) }
        self.events = events
        self.stats = stats
        self.presence = presence
    }

    /// Keys in the order they appear in a snapshot, first occurrence only.
    private static func keysInOrder(_ s: SnapshotInput) -> [String] {
        var seen = Set<String>()
        return s.records.map(\.key).filter { seen.insert($0).inserted }
    }

    /// Merge `snapshot` into `master` without ever dropping a master key. Records already in the
    /// master keep their relative order; new records are placed after their predecessor in the snapshot.
    public static func orderedUnion(master: [String], snapshot: [String]) -> [String] {
        var pos: [String: Int] = [:]
        for (i, k) in master.enumerated() { pos[k] = i }
        var result: [String] = []
        result.reserveCapacity(master.count + snapshot.count)
        let inSnapshot = Set(snapshot)
        var i = 0
        for k in snapshot {
            if let p = pos[k] {
                if p >= i {
                    result.append(contentsOf: master[i...p])
                    i = p + 1
                } // else: already emitted (snapshot reordered records) — keep master position
            } else {
                // Keep records that vanished right after the predecessor ahead of the new one,
                // so an edited message follows its original.
                while i < master.count, !inSnapshot.contains(master[i]) {
                    result.append(master[i])
                    i += 1
                }
                result.append(k)
            }
        }
        if i < master.count { result.append(contentsOf: master[i...]) }
        return result
    }

    public var latestSeq: Int { snapshots.last?.seq ?? 0 }

    public func stats(for seq: Int) -> SnapshotStats? { stats.first { $0.seq == seq } }

    public func events(firstMissingAt seq: Int) -> [MissingEvent] { events.filter { $0.firstMissingSeq == seq } }
}
