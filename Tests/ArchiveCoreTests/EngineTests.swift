import XCTest
@testable import ArchiveCore

final class EngineTests: XCTestCase {
    var dirs: TempDirs!

    override func setUpWithError() throws { dirs = try TempDirs() }
    override func tearDown() { dirs.cleanup() }

    func makeEngine() throws -> ArchiveEngine {
        try ArchiveEngine(archiveRoot: dirs.archive, sourceRoot: dirs.source)
    }

    func testFirstSnapshotIsByteForByteReadOnlyAndLocked() async throws {
        let engine = try makeEngine()
        let file = dirs.chatFile()
        let data = zoomExport([A, B])
        try write(data, to: file)

        let o = try await created(engine, file)
        XCTAssertTrue(o.isFirstSnapshot)
        let snap = ArchiveLayout.originals(o.archiveDir).appendingPathComponent("snapshot_0001.txt")
        XCTAssertEqual(try Data(contentsOf: snap), data)
        XCTAssertFalse(FileOps.isWritable(snap))
        XCTAssertTrue(FileOps.isLocked(snap))
        XCTAssertThrowsError(try Data("x".utf8).write(to: snap), "snapshot must not be writable")

        let sc = try JSON.decode(SnapshotSidecar.self, from: Data(contentsOf: ArchiveLayout.originals(o.archiveDir).appendingPathComponent("snapshot_0001.json")))
        XCTAssertEqual(sc.sha256, Hash.sha256Hex(data))
        XCTAssertEqual(sc.seq, 1)
        XCTAssertNil(sc.prevSha256)
        XCTAssertEqual(sc.sourcePath, PathUtil.real(file.path))

        XCTAssertTrue(read(ArchiveLayout.auditLog(o.archiveDir)).contains("Snapshot 001 created"))
        XCTAssertEqual(try Data(contentsOf: ArchiveLayout.master(o.archiveDir)), data)
        XCTAssertEqual(o.archiveDir.lastPathComponent.hasPrefix("2026-09-28 22.18.01 $Test's Zoom Meeting ["), true)
    }

    func testIdenticalSaveCreatesNoSnapshot() async throws {
        let engine = try makeEngine()
        let file = dirs.chatFile()
        try write(zoomExport([A, B]), to: file)
        let o = try await created(engine, file)
        try write(zoomExport([A, B]), to: file) // Zoom re-saves identical content
        try await assertUnchanged(engine, file)
        try await assertUnchanged(engine, file, force: false)
        XCTAssertEqual(snapshotFiles(o.archiveDir), ["snapshot_0001.txt"])
    }

    func testDeletionIsPreservedEverywhere() async throws {
        let engine = try makeEngine()
        let file = dirs.chatFile()
        try write(zoomExport([A, B, C]), to: file)
        let o1 = try await created(engine, file)
        try write(zoomExport([A, C]), to: file)
        let o2 = try await created(engine, file)
        XCTAssertEqual(o2.missing, 1)
        XCTAssertEqual(o2.newRecords, 0)
        try write(zoomExport([A, C, D]), to: file)
        let o3 = try await created(engine, file)
        XCTAssertEqual(o3.newRecords, 1)
        XCTAssertEqual(o3.missing, 0)

        let dir = o1.archiveDir
        XCTAssertEqual(snapshotFiles(dir), ["snapshot_0001.txt", "snapshot_0002.txt", "snapshot_0003.txt"])
        XCTAssertEqual(try Data(contentsOf: ArchiveLayout.originals(dir).appendingPathComponent("snapshot_0001.txt")), zoomExport([A, B, C]))
        XCTAssertEqual(try Data(contentsOf: ArchiveLayout.master(dir)), zoomExport([A, B, C, D]))

        let missing = ArchiveLayout.deleted(dir).appendingPathComponent("missing_from_snapshot_0002.txt")
        XCTAssertTrue(read(missing).contains("This will be deleted"))
        XCTAssertTrue(FileOps.isLocked(missing))

        let report = read(ArchiveLayout.deletedReport(dir))
        XCTAssertTrue(report.contains("DELETED / MISSING FROM LATER EXPORT"))
        XCTAssertTrue(report.contains("Sender:          Bob"))
        XCTAssertTrue(report.contains("First missing:   Snapshot 002"))
        XCTAssertTrue(report.contains("still missing from latest export"))

        let audit = read(ArchiveLayout.auditLog(dir))
        XCTAssertTrue(audit.contains("Snapshot 002: 1 previously captured records missing"))
        XCTAssertTrue(audit.contains("Deleted Messages report updated"))

        let sums = try await engine.meetingSummaries()
        XCTAssertEqual(sums.first?.snapshotCount, 3)
        XCTAssertEqual(sums.first?.missingRecords, 1)
        XCTAssertEqual(sums.first?.stillMissing, 1)

        let v = await engine.verify()
        XCTAssertTrue(v.ok, v.details)
        XCTAssertEqual(v.snapshotsVerified, 3)
        XCTAssertEqual(v.summary, "✓ 3 snapshots verified across 1 meeting, no integrity errors detected.")
    }

    func testRevertToEarlierContentIsRecordedAsNewSnapshot() async throws {
        let engine = try makeEngine()
        let file = dirs.chatFile()
        try write(zoomExport([A]), to: file)
        try await engine.ingest(fileURL: file)
        try write(zoomExport([A, B]), to: file)
        try await engine.ingest(fileURL: file)
        try write(zoomExport([A]), to: file)
        let o = try await created(engine, file)
        XCTAssertEqual(o.seq, 3)
        XCTAssertEqual(o.missing, 1)
        XCTAssertTrue(read(ArchiveLayout.master(o.archiveDir)).contains("This will be deleted"))
    }

    func testSameTitleDifferentFoldersAreDifferentMeetings() async throws {
        let engine = try makeEngine()
        let f1 = dirs.chatFile("2026-09-28 22.18.01 Same Title")
        let f2 = dirs.chatFile("2026-09-29 10.00.00 Same Title")
        let f3 = dirs.chatFile("backups/2026-09-28 22.18.01 Same Title")
        for f in [f1, f2, f3] { try write(zoomExport([A]), to: f) }
        let ids = try await [f1, f2, f3].asyncMap { try await created(engine, $0).meetingId }
        XCTAssertEqual(Set(ids).count, 3)
        let summaries = try await engine.meetingSummaries()
        XCTAssertEqual(summaries.count, 3)
    }

    func testImmutableCreateNeverOverwrites() throws {
        let url = dirs.base.appendingPathComponent("x/snapshot_0001.txt")
        try FileOps.createImmutableFile(Data("one".utf8), at: url, lock: false)
        XCTAssertThrowsError(try FileOps.createImmutableFile(Data("two".utf8), at: url, lock: false)) { e in
            XCTAssertEqual(e as? ArchiveError, .alreadyExists(url.path))
        }
        XCTAssertEqual(read(url), "one")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).filter { $0.hasPrefix(".tmp") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testAuditLogOnlyGrows() async throws {
        let engine = try makeEngine()
        let file = dirs.chatFile()
        var previous = Data()
        for n in 1...5 {
            try write(zoomExport(Array([A, B, C, D, E].prefix(n))), to: file)
            let o = try await created(engine, file)
            let now = try Data(contentsOf: ArchiveLayout.auditLog(o.archiveDir))
            XCTAssertTrue(now.starts(with: previous))
            XCTAssertGreaterThan(now.count, previous.count)
            previous = now
        }
    }

    // MARK: recovery

    func testIndexRebuildFromFilesAfterDatabaseLoss() async throws {
        var engine: ArchiveEngine? = try makeEngine()
        let file = dirs.chatFile()
        try write(zoomExport([A, B, C]), to: file)
        let o = try await created(engine!, file)
        try write(zoomExport([A, C]), to: file)
        try await engine!.ingest(fileURL: file)
        let masterBefore = try Data(contentsOf: ArchiveLayout.master(o.archiveDir))
        engine = nil

        for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: ArchiveLayout(root: dirs.archive).databaseURL.path + s) }

        engine = try makeEngine()
        let notes = try await engine!.reconcile()
        XCTAssertTrue(notes.contains { $0.contains("Re-indexed") }, "\(notes)")
        try await assertUnchanged(engine!, file)
        XCTAssertEqual(snapshotFiles(o.archiveDir).count, 2)
        XCTAssertEqual(try Data(contentsOf: ArchiveLayout.master(o.archiveDir)), masterBefore)
        let s = try await engine!.meetingSummaries()
        XCTAssertEqual(s.first?.missingRecords, 1)
        let v = await engine!.verify()
        XCTAssertTrue(v.ok, v.details)
        XCTAssertEqual(v.snapshotsVerified, 2)
    }

    func testCorruptDatabaseIsMovedAsideAndRebuilt() async throws {
        var engine: ArchiveEngine? = try makeEngine()
        let file = dirs.chatFile()
        try write(zoomExport([A]), to: file)
        try await engine!.ingest(fileURL: file)
        engine = nil
        let db = ArchiveLayout(root: dirs.archive).databaseURL
        for s in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: db.path + s) }
        try Data(repeating: 0x42, count: 8192).write(to: db)

        engine = try makeEngine()
        let notes = try await engine!.reconcile()
        XCTAssertTrue(notes.contains { $0.contains("moved aside") }, "\(notes)")
        let v = await engine!.verify()
        XCTAssertTrue(v.ok, v.details)
        XCTAssertEqual(v.snapshotsVerified, 1)
    }

    func testCrashAfterRenameBeforeSidecarAndIndexIsRecovered() async throws {
        var engine: ArchiveEngine? = try makeEngine()
        let file = dirs.chatFile()
        try write(zoomExport([A, B]), to: file)
        let o = try await created(engine!, file)
        engine = nil

        // Simulate: snapshot_0002 was verified and renamed into place, then the app died.
        let originals = ArchiveLayout.originals(o.archiveDir)
        try FileOps.createImmutableFile(zoomExport([A]), at: originals.appendingPathComponent("snapshot_0002.txt"), lock: true)
        try Data("partial".utf8).write(to: originals.appendingPathComponent(".tmp-ORPHAN"))

        engine = try makeEngine()
        let notes = try await engine!.reconcile()
        XCTAssertTrue(notes.contains { $0.contains("Recovered snapshot 2") }, "\(notes)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: originals.appendingPathComponent(".tmp-ORPHAN").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: originals.appendingPathComponent("snapshot_0002.json").path))
        XCTAssertTrue(read(ArchiveLayout.deletedReport(o.archiveDir)).contains("This will be deleted"))

        // Next real save continues with 3, never reusing 2.
        try write(zoomExport([A, C]), to: file)
        let o3 = try await created(engine!, file)
        XCTAssertEqual(o3.seq, 3)
        let v = await engine!.verify()
        XCTAssertTrue(v.ok, v.details)
        XCTAssertEqual(v.snapshotsVerified, 3)
    }

    func testMasterSurvivesLossOfAnOriginal() async throws {
        let engine = try makeEngine()
        let file = dirs.chatFile()
        try write(zoomExport([A, B]), to: file)
        let o = try await created(engine, file)
        let s1 = ArchiveLayout.originals(o.archiveDir).appendingPathComponent("snapshot_0001.txt")
        FileOps.setLocked(s1, false)
        try FileManager.default.removeItem(at: s1)
        try write(zoomExport([A, C]), to: file)
        try await engine.ingest(fileURL: file)
        let master = read(ArchiveLayout.master(o.archiveDir))
        XCTAssertTrue(master.contains("This will be deleted"), "record reconstructed from the index")
        let v = await engine.verify()
        XCTAssertFalse(v.ok)
        XCTAssertTrue(v.errors.contains { $0.contains("missing from disk") }, v.details)
    }

    func testSecondInstanceIsRefused() throws {
        let engine = try makeEngine()
        XCTAssertThrowsError(try makeEngine())
        _ = engine
    }

    // MARK: tamper detection

    func tamperSetup() async throws -> (ArchiveEngine, URL) {
        let engine = try makeEngine()
        let file = dirs.chatFile()
        try write(zoomExport([A, B]), to: file)
        let o = try await created(engine, file)
        try write(zoomExport([A, B, C]), to: file)
        try await engine.ingest(fileURL: file)
        let v = await engine.verify()
        XCTAssertTrue(v.ok, v.details)
        return (engine, o.archiveDir)
    }

    func testDetectsModifiedSnapshot() async throws {
        let (engine, dir) = try await tamperSetup()
        let s = ArchiveLayout.originals(dir).appendingPathComponent("snapshot_0001.txt")
        FileOps.setLocked(s, false)
        chmod(s.path, 0o644)
        try zoomExport([A]).write(to: s)
        let v = await engine.verify()
        XCTAssertFalse(v.ok)
        XCTAssertTrue(v.errors.contains { $0.contains("content SHA-256") }, v.details)
        XCTAssertTrue(v.summary.hasPrefix("✗"))
    }

    func testDetectsEditedSidecar() async throws {
        let (engine, dir) = try await tamperSetup()
        let url = ArchiveLayout.originals(dir).appendingPathComponent("snapshot_0002.json")
        var sc = try JSON.decode(SnapshotSidecar.self, from: Data(contentsOf: url))
        sc.capturedAt = "2020-01-01T00:00:00.000Z"
        FileOps.setLocked(url, false)
        chmod(url.path, 0o644)
        try JSON.encode(sc).write(to: url)
        let v = await engine.verify()
        XCTAssertTrue(v.errors.contains { $0.contains("chain hash does not match") }, v.details)
        XCTAssertTrue(v.errors.contains { $0.contains("sidecar changed") }, v.details)
    }

    func testDetectsTruncatedAuditLog() async throws {
        let (engine, dir) = try await tamperSetup()
        let url = ArchiveLayout.auditLog(dir)
        let d = try Data(contentsOf: url)
        try d.prefix(d.count / 2).write(to: url)
        let v = await engine.verify()
        XCTAssertTrue(v.errors.contains { $0.contains("truncated") }, v.details)
    }

    func testDetectsDeletedSnapshotAndBrokenSequence() async throws {
        let (engine, dir) = try await tamperSetup()
        let s = ArchiveLayout.originals(dir).appendingPathComponent("snapshot_0001.txt")
        FileOps.setLocked(s, false)
        try FileManager.default.removeItem(at: s)
        let v = await engine.verify()
        XCTAssertTrue(v.errors.contains { $0.contains("sequence gap") }, v.details)
        XCTAssertTrue(v.errors.contains { $0.contains("missing from disk") }, v.details)
    }
}

extension Array {
    func asyncMap<T>(_ f: (Element) async throws -> T) async rethrows -> [T] {
        var out: [T] = []
        for e in self { out.append(try await f(e)) }
        return out
    }
}
