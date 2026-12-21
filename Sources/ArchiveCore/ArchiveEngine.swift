import Darwin
import Foundation

public struct EngineOptions: Sendable {
    /// Set the BSD "uchg" (Finder: Locked) flag on snapshots, sidecars and immutable artifacts.
    public var lockImmutableFiles: Bool

    public init(lockImmutableFiles: Bool = true) {
        self.lockImmutableFiles = lockImmutableFiles
    }
}

public struct SnapshotOutcome: Sendable {
    public var meetingId: String
    public var meetingTitle: String
    public var archiveDir: URL
    public var seq: Int
    public var sha256: String
    public var isFirstSnapshot: Bool
    public var recordCount: Int
    public var newRecords: Int
    public var missing: Int
    public var changed: Int
    public var reappeared: Int
}

public enum IngestResult: Sendable {
    case created(SnapshotOutcome)
    /// Content identical to the latest snapshot (or stat unchanged in quick mode).
    case unchanged
    /// File changed while being read; try again later.
    case unstable
    case missing
}

public struct MeetingSummary: Sendable, Identifiable, Equatable {
    public var id: String
    public var title: String
    public var meetingStart: String?
    public var sourcePath: String
    public var archiveDir: URL
    public var snapshotCount: Int
    public var lastSnapshotAt: String?
    public var lastChanged: String?
    public var missingRecords: Int
    public var changedRecords: Int
    public var stillMissing: Int
}

/// Serialises every mutation of the archive. All filesystem writes of snapshots go through here.
public actor ArchiveEngine {
    public nonisolated let layout: ArchiveLayout
    public nonisolated let sourceRoot: URL
    public nonisolated let options: EngineOptions
    private let db: Database
    private let lock: ProcessLock
    private var parseCache: [String: [ChatRecord]] = [:]
    private var parseCacheOrder: [String] = []
    /// Notes produced while opening (e.g. corrupt index moved aside).
    public private(set) var startupNotes: [String] = []

    public init(archiveRoot: URL, sourceRoot: URL, options: EngineOptions = EngineOptions()) throws {
        layout = ArchiveLayout(root: archiveRoot)
        self.sourceRoot = URL(fileURLWithPath: PathUtil.real(sourceRoot.path))
        self.options = options
        let fm = FileManager.default
        try fm.createDirectory(at: layout.meetingsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: layout.indexDir, withIntermediateDirectories: true)
        lock = try ProcessLock(url: layout.lockURL)
        if !fm.fileExists(atPath: layout.readmeURL.path) {
            try? FileOps.atomicReplace(Data(ReportWriter.readme.utf8), at: layout.readmeURL)
        }

        var notes: [String] = []
        var opened: Database? = try? Database(url: layout.databaseURL)
        if let d = opened, !d.quickCheck() { d.close(); opened = nil }
        if opened == nil {
            let stamp = Timestamps.iso(Date()).replacingOccurrences(of: ":", with: "-")
            for suffix in ["", "-wal", "-shm"] {
                let u = URL(fileURLWithPath: layout.databaseURL.path + suffix)
                if fm.fileExists(atPath: u.path) {
                    try? fm.moveItem(at: u, to: URL(fileURLWithPath: layout.databaseURL.path + ".corrupt-\(stamp)" + suffix))
                }
            }
            notes.append("Archive index was unreadable; it was moved aside and will be rebuilt from the archive files.")
            opened = try Database(url: layout.databaseURL)
        }
        db = opened!
        try Schema.migrate(db)
        startupNotes = notes
    }

    // MARK: - Ingest

    /// Archive the current contents of a Zoom chat file if they differ from the latest snapshot.
    /// `force == false` allows skipping the hash when size/mtime/inode match what was last seen.
    public func ingest(fileURL rawURL: URL, force: Bool = true) throws -> IngestResult {
        let fileURL = URL(fileURLWithPath: PathUtil.real(rawURL.path))
        let rel = relativeSourcePath(fileURL)
        var meeting = try meetingRow(sourceRel: rel)

        if !force, let m = meeting, let st = FileStat.of(fileURL),
           m.int("last_source_size").map(Int64.init) == st.size,
           m.int("last_source_mtime").map(Int64.init) == st.mtimeNanos,
           m.int("last_source_inode").map(UInt64.init) == st.inode {
            return .unchanged
        }

        let data: Data
        let st: FileStat
        switch FileOps.readStable(fileURL) {
        case .ok(let d, let s): (data, st) = (d, s)
        case .unstable: return .unstable
        case .missing: return .missing
        case .failed(let msg): throw ArchiveError.io(msg)
        }
        let sha = Hash.sha256Hex(data)
        let now = Date()

        if meeting == nil {
            meeting = try createMeeting(fileURL: fileURL, rel: rel, now: now)
        }
        let meetingId = meeting!.string("id")!
        let meetingDir = layout.meetingDir(meeting!.string("archive_dir")!)
        let identity = try loadIdentity(meetingDir)

        // Make sure the index knows about every snapshot already on disk before choosing a number.
        try reconcileMeeting(dir: meetingDir, identity: identity, rebuildMode: false)

        let latest = try db.query("SELECT seq, sha256, chain_hash FROM snapshots WHERE meeting_id=? ORDER BY seq DESC LIMIT 1", meetingId).first
        if latest?.string("sha256") == sha {
            try db.run("UPDATE meetings SET last_observed=?, last_source_size=?, last_source_mtime=?, last_source_inode=? WHERE id=?",
                       Timestamps.iso(now), st.size, st.mtimeNanos, st.inode, meetingId)
            return .unchanged
        }

        let seq = (latest?.int("seq") ?? 0) + 1
        let records = ChatParser.parse(data)
        let capturedAt = Timestamps.iso(now)
        let originals = ArchiveLayout.originals(meetingDir)
        let snapURL = originals.appendingPathComponent(ArchiveLayout.snapshotName(seq))

        // 4–7: temp copy, verify hash, exclusive rename, read-only + locked.
        try FileOps.createImmutableFile(data, at: snapURL, expectedSHA256: sha, lock: options.lockImmutableFiles)

        let sidecar = makeSidecar(meetingId: meetingId, seq: seq, capturedAt: capturedAt, sourcePath: fileURL.path,
                                  sourceMtime: Timestamps.iso(st.mtime), size: st.size, sha256: sha,
                                  prevSha: latest?.string("sha256"), prevChain: latest?.string("chain_hash"), recovered: false)
        let sidecarSha = try writeSidecar(sidecar, originals: originals)

        // 8: register. Only after the copied bytes were verified.
        try db.transaction {
            try insertSnapshotRow(sidecar, sidecarSha: sidecarSha, records: records)
            try db.run("""
                UPDATE meetings SET last_observed=?, last_changed=?, last_source_size=?, last_source_mtime=?, last_source_inode=? WHERE id=?
                """, capturedAt, capturedAt, st.size, st.mtimeNanos, st.inode, meetingId)
        }
        cacheParse(sha, records)

        let human = Timestamps.human(now)
        try appendAudit(meetingId: meetingId, dir: meetingDir, lines: [
            seq == 1 ? "\(human)  Initial Zoom chat captured" : "\(human)  Source chat changed",
            "\(human)  Snapshot \(ArchiveLayout.seqLabel(seq)) created (\(st.size) bytes, \(records.count) chat records)",
            "\(human)  SHA-256: \(sha)",
            "\(human)  Chain hash: \(sidecar.chainHash)",
        ])

        // 9–10: compare, master, reports.
        let outcome = try analyze(meetingId: meetingId, rebuildMode: false)
        return .created(outcome ?? SnapshotOutcome(meetingId: meetingId, meetingTitle: identity.title, archiveDir: meetingDir, seq: seq,
                                                   sha256: sha, isFirstSnapshot: seq == 1, recordCount: records.count,
                                                   newRecords: 0, missing: 0, changed: 0, reappeared: 0))
    }

    // MARK: - Analysis / derived files

    /// Recompute master chat, missing files, reports and index rows for a meeting.
    /// Returns the outcome for the latest snapshot.
    @discardableResult
    func analyze(meetingId: String, rebuildMode: Bool) throws -> SnapshotOutcome? {
        guard let m = try db.query("SELECT * FROM meetings WHERE id=?", meetingId).first else { return nil }
        let meetingDir = layout.meetingDir(m.string("archive_dir")!)
        let identity = try loadIdentity(meetingDir)
        let snaps = try db.query("SELECT * FROM snapshots WHERE meeting_id=? ORDER BY seq", meetingId)
        guard !snaps.isEmpty else { return nil }

        var inputs: [SnapshotInput] = []
        var refs: [Int: SnapshotRef] = [:]
        for s in snaps {
            let seq = s.int("seq")!
            let sha = s.string("sha256")!
            refs[seq] = SnapshotRef(seq: seq, capturedAt: s.string("captured_at")!, sha256: sha)
            inputs.append(SnapshotInput(seq: seq, sha256: sha, capturedAt: s.string("captured_at")!,
                                        records: try loadRecords(snapshotRow: s, meetingDir: meetingDir)))
        }
        let analysis = MeetingAnalysis(snapshots: inputs)
        let analyzedThrough = m.int("analyzed_through_seq") ?? 0
        let latest = analysis.latestSeq
        let now = Date()

        // Invariant: the master must contain every record the index has ever known for this meeting.
        let masterKeys = Set(analysis.master.map(\.key))
        let meetingNum = m.int("num")!
        let known = try db.query("SELECT fingerprint, occurrence FROM records WHERE meeting_num=?", meetingNum)
            .map { RecordKey.join($0.data("fingerprint") ?? Data(), $0.int("occurrence") ?? 0) }
        let knownSet = Set(known)
        let lost = known.filter { !masterKeys.contains($0) }
        guard lost.isEmpty else {
            try appendAudit(meetingId: meetingId, dir: meetingDir, lines: [
                "\(Timestamps.human(now))  ERROR: refusing to rewrite master_chat.txt — \(lost.count) previously archived records could not be reconstructed",
            ])
            throw ArchiveError.invariantViolated("\(lost.count) archived records would be dropped from the master chat of \(identity.title)")
        }

        // Immutable per-snapshot missing files + audit lines for snapshots not yet analysed.
        var auditLines: [String] = []
        let human = Timestamps.human(now)
        for seq in analysis.snapshots.map(\.seq) where seq > analyzedThrough {
            let events = analysis.events(firstMissingAt: seq)
            if !events.isEmpty, let prev = refs[seq - 1] ?? refs.filter({ $0.key < seq }).max(by: { $0.key < $1.key })?.value {
                let rel = "\(m.string("archive_dir")!)/deleted/\(ArchiveLayout.missingName(seq))"
                let url = layout.meetingDir(rel)
                if !FileManager.default.fileExists(atPath: url.path) {
                    let data = ReportWriter.missingFile(meeting: identity, events: events, previous: prev, current: refs[seq]!)
                    let sha = try FileOps.createImmutableFile(data, at: url, lock: options.lockImmutableFiles)
                    try db.run("INSERT OR IGNORE INTO artifacts(rel_path, meeting_id, sha256, created_at) VALUES(?,?,?,?)",
                               rel, meetingId, sha, Timestamps.iso(now))
                }
            }
            guard !rebuildMode, let st = analysis.stats(for: seq) else { continue }
            let label = ArchiveLayout.seqLabel(seq)
            auditLines.append("\(human)  Snapshot \(label): \(st.newRecords) new chat records detected")
            if seq > 1 {
                auditLines.append("\(human)  Snapshot \(label): \(st.missing) previously captured records missing")
                if st.changed > 0 { auditLines.append("\(human)  Snapshot \(label): \(st.changed) records changed (same time/sender, different text)") }
                if st.reappeared > 0 { auditLines.append("\(human)  Snapshot \(label): \(st.reappeared) previously missing records reappeared") }
                if st.missing + st.changed > 0 {
                    auditLines.append("\(human)  Missing content preserved in deleted/\(ArchiveLayout.missingName(seq))")
                    auditLines.append("\(human)  Deleted Messages report updated")
                }
            }
        }

        // Derived, atomically replaced files.
        try FileOps.atomicReplace(ReportWriter.masterChat(analysis), at: ArchiveLayout.master(meetingDir))
        try FileOps.atomicReplace(ReportWriter.deletedReport(meeting: identity, analysis: analysis, refs: refs, generatedAt: now),
                                  at: ArchiveLayout.deletedReport(meetingDir))
        let sidecars = try loadSidecars(ArchiveLayout.originals(meetingDir))
        try FileOps.atomicReplace(try ReportWriter.metadata(meeting: identity, analysis: analysis, sidecars: sidecars, generatedAt: now),
                                  at: ArchiveLayout.metadata(meetingDir))

        // Index rows (insert-or-ignore; nothing is deleted).
        let missingKeys = Set(analysis.events.filter { $0.kind == .missingFromLaterExport }.map(\.recordKey))
        let changedKeys = Set(analysis.events.filter { $0.kind == .changedInLaterExport }.map(\.recordKey)).subtracting(missingKeys)
        let stillMissing = Set(analysis.events.map(\.recordKey)).filter { !(analysis.presence[$0]?.contains(latest) ?? false) }
        try db.transaction {
            for e in analysis.master where !knownSet.contains(e.key) {
                let r = e.record
                let (fp, occ) = RecordKey.split(e.key)
                try db.run("""
                    INSERT OR IGNORE INTO records(meeting_num, fingerprint, occurrence, kind, timestamp, sender, recipient, is_direct, first_seen_seq)
                    VALUES(?,?,?,?,?,?,?,?,?)
                    """, meetingNum, fp, occ, r.kind.rawValue, r.timestamp, r.sender, r.recipient, r.isDirect, e.firstSeenSeq)
            }
            for e in analysis.events {
                let (fp, occ) = RecordKey.split(e.recordKey)
                try db.run("""
                    INSERT OR IGNORE INTO missing_events(meeting_num, fingerprint, occurrence, kind, last_seen_seq, first_missing_seq, reappeared_seq, detected_at)
                    VALUES(?,?,?,?,?,?,?,?)
                    """, meetingNum, fp, occ, e.kind.rawValue, e.lastSeenSeq, e.firstMissingSeq, e.reappearedSeq,
                           refs[e.firstMissingSeq]?.capturedAt ?? Timestamps.iso(now))
                if let re = e.reappearedSeq {
                    try db.run("""
                        UPDATE missing_events SET reappeared_seq=?
                        WHERE meeting_num=? AND fingerprint=? AND occurrence=? AND first_missing_seq=? AND reappeared_seq IS NULL
                        """, re, meetingNum, fp, occ, e.firstMissingSeq)
                }
                try db.run("UPDATE records SET raw=? WHERE meeting_num=? AND fingerprint=? AND occurrence=? AND raw IS NULL",
                           e.record.raw, meetingNum, fp, occ)
            }
            try db.run("""
                UPDATE meetings SET analyzed_through_seq=?, master_record_count=?, missing_count=?, changed_count=?, still_missing_count=?
                WHERE id=?
                """, latest, analysis.master.count, missingKeys.count, changedKeys.count, stillMissing.count, meetingId)
        }
        if !auditLines.isEmpty { try appendAudit(meetingId: meetingId, dir: meetingDir, lines: auditLines) }

        let st = analysis.stats(for: latest)!
        return SnapshotOutcome(meetingId: meetingId, meetingTitle: identity.title, archiveDir: meetingDir, seq: latest,
                               sha256: refs[latest]!.sha256, isFirstSnapshot: latest == 1, recordCount: st.recordCount,
                               newRecords: st.newRecords, missing: st.missing, changed: st.changed, reappeared: st.reappeared)
    }

    /// Records of a snapshot: parsed from the original; if the original is gone or altered,
    /// reconstructed from the index + master chat so nothing already captured drops out.
    private func loadRecords(snapshotRow s: Row, meetingDir: URL) throws -> [ChatRecord] {
        let sha = s.string("sha256")!
        if let cached = parseCache[sha] { return cached }
        let url = layout.meetingDir(s.string("archive_path")!)
        if let data = try? Data(contentsOf: url), Hash.sha256Hex(data) == sha {
            let r = ChatParser.parse(data)
            cacheParse(sha, r)
            return r
        }
        // Original missing or altered: rebuild its record list from the stored membership and the
        // master chat (which contains every record ever observed, with original bytes).
        if let members = s.data("members"), !members.isEmpty,
           let master = try? Data(contentsOf: ArchiveLayout.master(meetingDir)) {
            var byPacked: [Data: ChatRecord] = [:]
            for r in ChatParser.parse(master) { byPacked[RecordKey.packed(r)] = r }
            var out: [ChatRecord] = []
            var i = members.startIndex
            while i + 12 <= members.endIndex {
                if let r = byPacked[members.subdata(in: i..<(i + 12))] { out.append(r) }
                i += 12
            }
            if !out.isEmpty { return out }
        }
        if let data = try? Data(contentsOf: url) { return ChatParser.parse(data) } // altered but present: still use it
        throw ArchiveError.verificationFailed("snapshot \(s.string("archive_path")!) is missing and cannot be reconstructed from the index")
    }

    private func cacheParse(_ sha: String, _ records: [ChatRecord]) {
        if parseCache[sha] == nil { parseCacheOrder.append(sha) }
        parseCache[sha] = records
        while parseCacheOrder.count > 64 { parseCache.removeValue(forKey: parseCacheOrder.removeFirst()) }
    }

    // MARK: - Recovery

    /// Crash recovery and index rebuild. Safe to run at every launch.
    @discardableResult
    public func reconcile() throws -> [String] {
        var notes = startupNotes
        startupNotes = []
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: layout.meetingsDir, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs.sorted(by: { $0.path < $1.path }) where !dir.lastPathComponent.hasPrefix(".") {
            removeOrphanTemps(in: dir)
            guard let identity = try? loadIdentity(dir) else {
                if hasContent(dir) { notes.append("Folder \(dir.lastPathComponent) has no readable meeting.json; left untouched.") }
                continue
            }
            do {
                let isNew = try ensureMeetingRow(identity: identity, dir: dir)
                let recovered = try reconcileMeeting(dir: dir, identity: identity, rebuildMode: isNew)
                notes.append(contentsOf: recovered)
                if isNew { notes.append("Re-indexed meeting \(identity.title).") }
                let m = try db.query("SELECT analyzed_through_seq FROM meetings WHERE id=?", identity.id).first
                let maxSeq = try db.query("SELECT MAX(seq) AS s FROM snapshots WHERE meeting_id=?", identity.id).first?.int("s") ?? 0
                if maxSeq > (m?.int("analyzed_through_seq") ?? 0) {
                    try analyze(meetingId: identity.id, rebuildMode: isNew)
                }
            } catch {
                notes.append("Recovery of \(dir.lastPathComponent) failed: \(error)")
            }
        }
        return notes
    }

    /// Registers snapshot files that exist on disk but are unknown to the index; recreates
    /// missing sidecars for files that were renamed into place before a crash.
    @discardableResult
    private func reconcileMeeting(dir: URL, identity: MeetingIdentity, rebuildMode: Bool) throws -> [String] {
        let originals = ArchiveLayout.originals(dir)
        let files = snapshotFiles(originals)
        guard !files.isEmpty else { return [] }
        let known = Set(try db.query("SELECT seq FROM snapshots WHERE meeting_id=?", identity.id).compactMap { $0.int("seq") })
        if files.allSatisfy({ known.contains($0.seq) }) &&
            files.allSatisfy({ FileManager.default.fileExists(atPath: originals.appendingPathComponent(ArchiveLayout.sidecarName($0.seq)).path) }) {
            return []
        }
        var notes: [String] = []
        var prev: SnapshotSidecar?
        for (seq, url) in files {
            let scURL = originals.appendingPathComponent(ArchiveLayout.sidecarName(seq))
            var sidecar: SnapshotSidecar
            if let d = try? Data(contentsOf: scURL), let sc = try? JSON.decode(SnapshotSidecar.self, from: d) {
                sidecar = sc
            } else {
                guard let data = try? Data(contentsOf: url), let st = FileStat.of(url) else { continue }
                sidecar = makeSidecar(meetingId: identity.id, seq: seq, capturedAt: Timestamps.iso(st.birthtime),
                                      sourcePath: identity.sourceAbsPath, sourceMtime: nil, size: Int64(data.count),
                                      sha256: Hash.sha256Hex(data), prevSha: prev?.sha256, prevChain: prev?.chainHash, recovered: true)
                _ = try writeSidecar(sidecar, originals: originals)
                try? appendAudit(meetingId: identity.id, dir: dir, lines: [
                    "\(Timestamps.human(Date()))  Snapshot \(ArchiveLayout.seqLabel(seq)) recovered after interruption (metadata recreated from file; capture time = file creation time)",
                ])
                notes.append("Recovered snapshot \(seq) of \(identity.title).")
            }
            if !known.contains(seq) {
                let data = (try? Data(contentsOf: url)) ?? Data()
                let scData = try Data(contentsOf: scURL)
                try insertSnapshotRow(sidecar, sidecarSha: Hash.sha256Hex(scData), records: ChatParser.parse(data))
                if !rebuildMode {
                    try? appendAudit(meetingId: identity.id, dir: dir, lines: [
                        "\(Timestamps.human(Date()))  Snapshot \(ArchiveLayout.seqLabel(seq)) registered in index after interruption",
                    ])
                }
            }
            prev = sidecar
        }
        return notes
    }

    /// Inserts a meeting row from meeting.json if missing. Returns true if it was inserted (index rebuild).
    private func ensureMeetingRow(identity: MeetingIdentity, dir: URL) throws -> Bool {
        if try db.query("SELECT id FROM meetings WHERE id=?", identity.id).first != nil { return false }
        let auditURL = ArchiveLayout.auditLog(dir)
        let audit = (try? Data(contentsOf: auditURL)) ?? Data()
        let rel = relativeArchivePath(dir)
        try db.run("""
            INSERT INTO meetings(id, num, zoom_meeting_id, title, meeting_start, source_rel_path, source_abs_path, archive_dir,
                                 first_observed, last_observed, audit_log_len, audit_log_sha256)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
            """, identity.id, try nextMeetingNum(), identity.zoomMeetingId, identity.title, identity.meetingStart, identity.sourceRelPath,
                   identity.sourceAbsPath, rel, identity.createdAt, identity.createdAt, audit.count, Hash.sha256Hex(audit))
        if let d = try? Data(contentsOf: ArchiveLayout.identity(dir)) {
            try db.run("INSERT OR IGNORE INTO artifacts(rel_path, meeting_id, sha256, created_at) VALUES(?,?,?,?)",
                       rel + "/meeting.json", identity.id, Hash.sha256Hex(d), identity.createdAt)
        }
        for n in (try? FileManager.default.contentsOfDirectory(atPath: ArchiveLayout.deleted(dir).path)) ?? [] where n.hasPrefix("missing_from_snapshot_") {
            if let d = try? Data(contentsOf: ArchiveLayout.deleted(dir).appendingPathComponent(n)) {
                try db.run("INSERT OR IGNORE INTO artifacts(rel_path, meeting_id, sha256, created_at) VALUES(?,?,?,?)",
                           rel + "/deleted/" + n, identity.id, Hash.sha256Hex(d), Timestamps.iso(Date()))
            }
        }
        try appendAudit(meetingId: identity.id, dir: dir, lines: ["\(Timestamps.human(Date()))  Archive index rebuilt from archive files"])
        return true
    }

    // MARK: - Queries for UI

    public func meetingSummaries() throws -> [MeetingSummary] {
        let rows = try db.query("""
            SELECT m.*, (SELECT COUNT(*) FROM snapshots s WHERE s.meeting_id=m.id) AS snap_count,
                   (SELECT MAX(captured_at) FROM snapshots s WHERE s.meeting_id=m.id) AS last_snap
            FROM meetings m ORDER BY COALESCE(m.last_changed, m.first_observed) DESC
            """)
        return rows.map { r in
            MeetingSummary(id: r.string("id")!, title: r.string("title")!, meetingStart: r.string("meeting_start"),
                           sourcePath: r.string("source_abs_path")!, archiveDir: layout.meetingDir(r.string("archive_dir")!),
                           snapshotCount: r.int("snap_count") ?? 0, lastSnapshotAt: r.string("last_snap"),
                           lastChanged: r.string("last_changed"), missingRecords: r.int("missing_count") ?? 0,
                           changedRecords: r.int("changed_count") ?? 0, stillMissing: r.int("still_missing_count") ?? 0)
        }
    }

    public func totalSnapshotCount() throws -> Int {
        try db.query("SELECT COUNT(*) AS n FROM snapshots").first?.int("n") ?? 0
    }

    // MARK: - Integrity

    public func verify() -> IntegrityReport {
        IntegrityVerifier(layout: layout, db: db).run()
    }

    // MARK: - helpers

    private func createMeeting(fileURL: URL, rel: String, now: Date) throws -> Row {
        let id = UUID().uuidString.lowercased()
        let folder = fileURL.deletingLastPathComponent().lastPathComponent
        let info = MeetingFolderInfo.parse(folderName: folder)
        let dirRel = "meetings/" + ArchiveLayout.meetingFolderName(sourceFolder: folder, meetingId: id)
        let dir = layout.meetingDir(dirRel)
        let legacy = fileURL.lastPathComponent == "meeting_saved_chat.txt"
        let identity = MeetingIdentity(
            id: id, title: info.title + (legacy ? " (legacy chat file)" : ""), meetingStart: info.start,
            sourceFolderName: folder, sourceRelPath: rel, sourceAbsPath: fileURL.path, zoomMeetingId: nil,
            identityNote: "Identity is bound to the Zoom export path. Zoom does not write a meeting ID next to the chat export, so none is inferred.",
            createdAt: Timestamps.iso(now))
        try FileManager.default.createDirectory(at: ArchiveLayout.originals(dir), withIntermediateDirectories: true)
        let identitySha = try FileOps.createImmutableFile(try JSON.encode(identity), at: ArchiveLayout.identity(dir), lock: options.lockImmutableFiles)
        try db.run("""
            INSERT INTO meetings(id, num, zoom_meeting_id, title, meeting_start, source_rel_path, source_abs_path, archive_dir, first_observed, last_observed)
            VALUES(?,?,?,?,?,?,?,?,?,?)
            """, id, try nextMeetingNum(), nil as String?, identity.title, info.start, rel, fileURL.path, dirRel, identity.createdAt, identity.createdAt)
        try db.run("INSERT OR IGNORE INTO artifacts(rel_path, meeting_id, sha256, created_at) VALUES(?,?,?,?)",
                   dirRel + "/meeting.json", id, identitySha, identity.createdAt)
        try appendAudit(meetingId: id, dir: dir, lines: [
            "\(Timestamps.human(now))  Meeting first observed: \(identity.title)",
            "\(Timestamps.human(now))  Source: \(fileURL.path)",
            "\(Timestamps.human(now))  Archive meeting ID: \(id)",
        ])
        return try meetingRow(sourceRel: rel)!
    }

    private func makeSidecar(meetingId: String, seq: Int, capturedAt: String, sourcePath: String, sourceMtime: String?, size: Int64,
                             sha256: String, prevSha: String?, prevChain: String?, recovered: Bool) -> SnapshotSidecar {
        let chain = SnapshotSidecar.computeChainHash(meetingId: meetingId, seq: seq, sha256: sha256, prevSha256: prevSha,
                                                     prevChainHash: prevChain, capturedAt: capturedAt, size: size,
                                                     sourceMtime: sourceMtime, sourcePath: sourcePath)
        return SnapshotSidecar(snapshotId: UUID().uuidString.lowercased(), meetingId: meetingId, seq: seq, capturedAt: capturedAt,
                               sourcePath: sourcePath, sourceMtime: sourceMtime, size: size, sha256: sha256, prevSha256: prevSha,
                               prevChainHash: prevChain, chainHash: chain, archiveFile: ArchiveLayout.snapshotName(seq), recovered: recovered)
    }

    private func writeSidecar(_ sc: SnapshotSidecar, originals: URL) throws -> String {
        try FileOps.createImmutableFile(try JSON.encode(sc), at: originals.appendingPathComponent(ArchiveLayout.sidecarName(sc.seq)),
                                        lock: options.lockImmutableFiles)
    }

    private func insertSnapshotRow(_ sc: SnapshotSidecar, sidecarSha: String, records: [ChatRecord]) throws {
        guard let m = try db.query("SELECT archive_dir FROM meetings WHERE id=?", sc.meetingId).first else {
            throw ArchiveError.invariantViolated("snapshot for unknown meeting \(sc.meetingId)")
        }
        try db.run("""
            INSERT INTO snapshots(id, meeting_id, seq, captured_at, source_path, source_mtime, size, sha256, prev_sha256,
                                  prev_chain_hash, chain_hash, archive_path, sidecar_sha256, record_count, members, recovered)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, sc.snapshotId, sc.meetingId, sc.seq, sc.capturedAt, sc.sourcePath, sc.sourceMtime, sc.size, sc.sha256,
                   sc.prevSha256, sc.prevChainHash, sc.chainHash, "\(m.string("archive_dir")!)/originals/\(sc.archiveFile)",
                   sidecarSha, records.count, RecordKey.pack(records), sc.recovered)
    }

    private func nextMeetingNum() throws -> Int {
        (try db.query("SELECT COALESCE(MAX(num), 0) + 1 AS n FROM meetings").first?.int("n")) ?? 1
    }

    private func appendAudit(meetingId: String, dir: URL, lines: [String]) throws {
        let url = ArchiveLayout.auditLog(dir)
        try FileOps.append(Data((lines.joined(separator: "\n") + "\n").utf8), to: url)
        let all = try Data(contentsOf: url)
        try db.run("UPDATE meetings SET audit_log_len=?, audit_log_sha256=? WHERE id=?", all.count, Hash.sha256Hex(all), meetingId)
    }

    private func meetingRow(sourceRel: String) throws -> Row? {
        try db.query("SELECT * FROM meetings WHERE source_rel_path=?", sourceRel).first
    }

    private func loadIdentity(_ dir: URL) throws -> MeetingIdentity {
        try JSON.decode(MeetingIdentity.self, from: Data(contentsOf: ArchiveLayout.identity(dir)))
    }

    private func loadSidecars(_ originals: URL) throws -> [SnapshotSidecar] {
        snapshotFiles(originals).compactMap { seq, _ in
            (try? Data(contentsOf: originals.appendingPathComponent(ArchiveLayout.sidecarName(seq))))
                .flatMap { try? JSON.decode(SnapshotSidecar.self, from: $0) }
        }
    }

    nonisolated func snapshotFiles(_ originals: URL) -> [(seq: Int, url: URL)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: originals.path)) ?? []
        return names.compactMap { n -> (Int, URL)? in
            guard n.hasPrefix("snapshot_"), n.hasSuffix(".txt"), let seq = Int(n.dropFirst(9).dropLast(4)) else { return nil }
            return (seq, originals.appendingPathComponent(n))
        }.sorted { $0.0 < $1.0 }
    }

    private func removeOrphanTemps(in dir: URL) {
        let fm = FileManager.default
        for sub in [dir, ArchiveLayout.originals(dir), ArchiveLayout.deleted(dir), ArchiveLayout.merged(dir), ArchiveLayout.reports(dir)] {
            for n in (try? fm.contentsOfDirectory(atPath: sub.path)) ?? [] where n.hasPrefix(".tmp-") {
                try? fm.removeItem(at: sub.appendingPathComponent(n)) // never registered, never a snapshot
            }
        }
    }

    private func hasContent(_ dir: URL) -> Bool {
        !((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.isEmpty
    }

    nonisolated func relativeSourcePath(_ url: URL) -> String {
        let root = sourceRoot.path.hasSuffix("/") ? sourceRoot.path : sourceRoot.path + "/"
        return url.path.hasPrefix(root) ? String(url.path.dropFirst(root.count)) : url.path
    }

    nonisolated func relativeArchivePath(_ url: URL) -> String {
        let root = PathUtil.real(layout.root.path) + "/"
        let p = PathUtil.real(url.path)
        return p.hasPrefix(root) ? String(p.dropFirst(root.count)) : p
    }
}

public enum PathUtil {
    /// realpath(3), falling back to the standardized path for files that do not exist yet.
    public static func real(_ path: String) -> String {
        if let r = realpath(path, nil) {
            defer { free(r) }
            return String(cString: r)
        }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        if parent != path, let r = realpath(parent, nil) {
            defer { free(r) }
            return String(cString: r) + "/" + url.lastPathComponent
        }
        return url.standardizedFileURL.path
    }
}
