import Foundation

public struct IntegrityReport: Sendable {
    public var meetingsChecked = 0
    public var snapshotsVerified = 0
    public var errors: [String] = []
    public var warnings: [String] = []

    public var ok: Bool { errors.isEmpty }

    public var summary: String {
        let s = snapshotsVerified == 1 ? "snapshot" : "snapshots"
        let m = meetingsChecked == 1 ? "meeting" : "meetings"
        if ok {
            var text = "✓ \(snapshotsVerified) \(s) verified across \(meetingsChecked) \(m), no integrity errors detected."
            if !warnings.isEmpty { text += " \(warnings.count) warning\(warnings.count == 1 ? "" : "s")." }
            return text
        }
        return "✗ \(errors.count) integrity error\(errors.count == 1 ? "" : "s") found (\(snapshotsVerified) \(s) checked across \(meetingsChecked) \(m))."
    }

    public var details: String {
        ([summary] + errors.map { "ERROR: \($0)" } + warnings.map { "Warning: \($0)" }).joined(separator: "\n")
    }
}

/// Checks the archive against itself: snapshot bytes vs sidecar hashes, sequence, hash chain,
/// sidecars vs index, immutable artifacts, and the append-only audit log prefix.
struct IntegrityVerifier {
    let layout: ArchiveLayout
    let db: Database

    func run() -> IntegrityReport {
        var report = IntegrityReport()
        let fm = FileManager.default
        let meetingRows = (try? db.query("SELECT * FROM meetings")) ?? []
        var seenDirs = Set<String>()

        for m in meetingRows {
            let id = m.string("id")!
            let rel = m.string("archive_dir")!
            seenDirs.insert(rel)
            let dir = layout.meetingDir(rel)
            let name = dir.lastPathComponent
            report.meetingsChecked += 1

            guard fm.fileExists(atPath: dir.path) else {
                report.errors.append("\(name): meeting folder is missing from the archive")
                continue
            }
            // identity
            if let d = try? Data(contentsOf: ArchiveLayout.identity(dir)), let ident = try? JSON.decode(MeetingIdentity.self, from: d) {
                if ident.id != id { report.errors.append("\(name): meeting.json id \(ident.id) does not match index \(id)") }
                if ident.sourceRelPath != m.string("source_rel_path") { report.errors.append("\(name): meeting.json source path differs from index") }
            } else {
                report.errors.append("\(name): meeting.json missing or unreadable")
            }

            // snapshots on disk
            let originals = ArchiveLayout.originals(dir)
            let files = snapshotFiles(originals)
            let rows = (try? db.query("SELECT * FROM snapshots WHERE meeting_id=? ORDER BY seq", id)) ?? []
            let rowBySeq = Dictionary(uniqueKeysWithValues: rows.map { ($0.int("seq")!, $0) })
            let fileSeqs = Set(files.map(\.seq))

            for (i, f) in files.enumerated() where f.seq != i + 1 {
                report.errors.append("\(name): snapshot sequence gap or duplicate — expected \(ArchiveLayout.snapshotName(i + 1)), found \(f.url.lastPathComponent)")
                break
            }
            for seq in rowBySeq.keys.sorted() where !fileSeqs.contains(seq) {
                report.errors.append("\(name): \(ArchiveLayout.snapshotName(seq)) is recorded in the index but missing from disk")
            }

            var prev: SnapshotSidecar?
            for f in files {
                let label = "\(name)/\(f.url.lastPathComponent)"
                let scURL = originals.appendingPathComponent(ArchiveLayout.sidecarName(f.seq))
                guard let scData = try? Data(contentsOf: scURL), let sc = try? JSON.decode(SnapshotSidecar.self, from: scData) else {
                    report.errors.append("\(label): metadata sidecar missing or unreadable")
                    prev = nil
                    continue
                }
                guard let data = try? Data(contentsOf: f.url) else {
                    report.errors.append("\(label): cannot be read")
                    continue
                }
                var ok = true
                let sha = Hash.sha256Hex(data)
                if sha != sc.sha256 { report.errors.append("\(label): content SHA-256 \(sha.prefix(12))… does not match recorded \(sc.sha256.prefix(12))…"); ok = false }
                if Int64(data.count) != sc.size { report.errors.append("\(label): size \(data.count) does not match recorded \(sc.size)"); ok = false }
                if sc.seq != f.seq || sc.meetingId != id { report.errors.append("\(label): sidecar seq/meeting mismatch"); ok = false }
                if sc.recomputedChainHash != sc.chainHash { report.errors.append("\(label): chain hash does not match its metadata (metadata altered)"); ok = false }
                if f.seq == 1 {
                    if sc.prevSha256 != nil || sc.prevChainHash != nil { report.errors.append("\(label): first snapshot must not reference a predecessor"); ok = false }
                } else if let p = prev {
                    if sc.prevSha256 != p.sha256 { report.errors.append("\(label): previous-snapshot SHA-256 does not link to snapshot \(p.seq)"); ok = false }
                    if sc.prevChainHash != p.chainHash { report.errors.append("\(label): hash chain broken (previous chain hash mismatch)"); ok = false }
                }
                if let row = rowBySeq[f.seq] {
                    if row.string("sidecar_sha256") != Hash.sha256Hex(scData) { report.errors.append("\(label): metadata sidecar changed since capture"); ok = false }
                    if row.string("sha256") != sc.sha256 || row.string("chain_hash") != sc.chainHash {
                        report.errors.append("\(label): index and sidecar disagree"); ok = false
                    }
                } else {
                    report.warnings.append("\(label): not yet registered in the index (will be recovered on next launch)")
                }
                if FileOps.isWritable(f.url) { report.warnings.append("\(label): is no longer read-only") }
                if ok { report.snapshotsVerified += 1 }
                prev = sc
            }

            // immutable artifacts
            for a in (try? db.query("SELECT * FROM artifacts WHERE meeting_id=?", id)) ?? [] {
                let url = layout.meetingDir(a.string("rel_path")!)
                if let d = try? Data(contentsOf: url) {
                    if Hash.sha256Hex(d) != a.string("sha256") { report.errors.append("\(name)/\(url.lastPathComponent): altered since it was written") }
                } else {
                    report.errors.append("\(name)/\(url.lastPathComponent): missing")
                }
            }

            // append-only audit log: the recorded prefix must be unchanged
            let expectedLen = m.int("audit_log_len") ?? 0
            if expectedLen > 0 {
                let audit = (try? Data(contentsOf: ArchiveLayout.auditLog(dir))) ?? Data()
                if audit.count < expectedLen {
                    report.errors.append("\(name)/audit_log.txt: shorter than recorded (\(audit.count) < \(expectedLen) bytes) — truncated")
                } else if Hash.sha256Hex(audit.prefix(expectedLen)) != m.string("audit_log_sha256") {
                    report.errors.append("\(name)/audit_log.txt: previously written entries were modified")
                }
            }
        }

        // folders on disk that the index does not know about
        let dirs = (try? fm.contentsOfDirectory(atPath: layout.meetingsDir.path)) ?? []
        for d in dirs where !d.hasPrefix(".") && !seenDirs.contains("meetings/" + d) {
            report.warnings.append("meetings/\(d): not in the index (will be re-indexed on next launch)")
        }
        return report
    }

    private func snapshotFiles(_ originals: URL) -> [(seq: Int, url: URL)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: originals.path)) ?? []
        return names.compactMap { n -> (Int, URL)? in
            guard n.hasPrefix("snapshot_"), n.hasSuffix(".txt"), let seq = Int(n.dropFirst(9).dropLast(4)) else { return nil }
            return (seq, originals.appendingPathComponent(n))
        }.sorted { $0.0 < $1.0 }
    }
}
