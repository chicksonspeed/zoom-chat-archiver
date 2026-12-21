import XCTest
@testable import ArchiveCore

/// End-to-end: a simulated Zoom client keeps rewriting the same chat file while the real
/// FSEvents watcher, stabilizer and engine archive it.
final class ZoomSimulationTests: XCTestCase {
    var dirs: TempDirs!
    var service: ArchiveService!
    let events = EventLog()

    override func setUpWithError() throws { dirs = try TempDirs() }

    override func tearDown() {
        service?.stop()
        service = nil
        dirs.cleanup()
    }

    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ServiceEvent] = []
        func add(_ e: ServiceEvent) { lock.lock(); items.append(e); lock.unlock() }
        var errors: [String] { lock.lock(); defer { lock.unlock() }; return items.compactMap { if case .error(let s) = $0 { return s }; return nil } }
    }

    func startService(quiet: TimeInterval = 0.4, tail: TimeInterval = 1.0) async throws {
        let log = events
        service = ArchiveService(config: .init(sourceRoot: dirs.source, archiveRoot: dirs.archive,
                                               stabilizer: .init(quiet: quiet, incompleteTailWait: tail, maxWait: 15),
                                               watcherLatency: 0.1),
                                 onEvent: { log.add($0) })
        try await service.start()
        _ = await service.waitUntilIdle(timeout: 5)
        try await Task.sleep(nanoseconds: 300_000_000) // let the FSEvents stream settle
    }

    func settle() async {
        try? await Task.sleep(nanoseconds: 700_000_000) // > watcher latency, so events reach the stabilizer
        let idle = await service.waitUntilIdle(timeout: 10)
        XCTAssertTrue(idle, "service did not become idle")
    }

    func archivedSnapshots() throws -> [Data] {
        let meetings = try FileManager.default.contentsOfDirectory(at: ArchiveLayout(root: dirs.archive).meetingsDir, includingPropertiesForKeys: nil)
        guard let m = meetings.first else { return [] }
        return try snapshotFiles(m).map { try Data(contentsOf: ArchiveLayout.originals(m).appendingPathComponent($0)) }
    }

    func meetingDir() throws -> URL {
        try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: ArchiveLayout(root: dirs.archive).meetingsDir, includingPropertiesForKeys: nil).first)
    }

    // Different ways Zoom (or the OS) may put a new version on disk.
    enum WriteStyle: CaseIterable { case truncateInPlace, chunkedInPlace, atomicReplace, deleteAndRecreate }

    func save(_ data: Data, to url: URL, style: WriteStyle) throws {
        switch style {
        case .truncateInPlace:
            try write(data, to: url)
        case .chunkedInPlace:
            let h = try FileHandle(forWritingTo: url.creatingIfNeeded())
            try h.truncate(atOffset: 0)
            let mid = data.count / 2
            try h.write(contentsOf: data.prefix(mid))
            try h.synchronize()
            Thread.sleep(forTimeInterval: 0.12)
            try h.write(contentsOf: data.suffix(from: mid))
            try h.close()
        case .atomicReplace:
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".zoom-tmp-\(UUID().uuidString)")
            try data.write(to: tmp)
            _ = rename(tmp.path, url.path)
        case .deleteAndRecreate:
            try? FileManager.default.removeItem(at: url)
            try data.write(to: url)
        }
    }

    func testRepeatedOverwritesArchiveEveryStableVersionAndNeverAPartialOne() async throws {
        try await startService()
        let file = dirs.chatFile()
        let all = (0..<40).map { i in Msg(String(format: "22:%02d:%02d", i / 60, i % 60), "User\(i % 5)", "message number \(i)") }

        var visible = Array(all.prefix(3))
        var settledVersions: [Data] = []
        var everyWrittenVersion = Set<Data>()
        var removedTexts: [String] = []

        for round in 0..<14 {
            // Occasionally a burst of rapid saves: only the final one is guaranteed to be archived.
            let burst = round % 4 == 3 ? 3 : 1
            for _ in 0..<burst {
                visible.append(all[min(3 + visible.count + removedTexts.count, all.count - 1)])
                if round % 5 == 2, visible.count > 4 { removedTexts.append(visible.remove(at: 1).lines[0]) } // someone deletes a message
                let data = zoomExport(visible)
                everyWrittenVersion.insert(data)
                try save(data, to: file, style: WriteStyle.allCases[round % WriteStyle.allCases.count])
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            settledVersions.append(zoomExport(visible))
            await settle()
        }

        let snaps = try archivedSnapshots()
        XCTAssertTrue(events.errors.isEmpty, "\(events.errors)")
        for (i, s) in snaps.enumerated() {
            XCTAssertTrue(everyWrittenVersion.contains(s), "snapshot \(i + 1) is not a complete version Zoom wrote (partial read?)")
        }
        for (i, v) in settledVersions.enumerated() where i == 0 || v != settledVersions[i - 1] {
            XCTAssertTrue(snaps.contains(v), "settled version \(i + 1) was not archived")
        }
        XCTAssertEqual(snaps.last, settledVersions.last, "latest Zoom export must be archived")
        XCTAssertEqual(Set(snaps).count, snaps.count, "no duplicate snapshots")

        let dir = try meetingDir()
        let master = read(ArchiveLayout.master(dir))
        for s in snaps { for r in ChatParser.parse(s) { XCTAssertTrue(master.contains(r.messageText), "master lost \(r.messageText)") } }
        let report = read(ArchiveLayout.deletedReport(dir))
        XCTAssertFalse(removedTexts.isEmpty)
        for t in removedTexts { XCTAssertTrue(report.contains(t), "deleted report is missing \(t)") }

        let report2 = await service.verify()
        let v = try XCTUnwrap(report2)
        XCTAssertTrue(v.ok, v.details)
    }

    func testPauseMidLineIsNotArchivedAsASnapshot() async throws {
        try await startService(quiet: 0.3, tail: 1.5)
        let file = dirs.chatFile()
        let full = zoomExport([A, B, C])
        try write(zoomExport([A]), to: file)
        await settle()

        // Zoom stalls mid-record (no trailing newline) for longer than the quiet window.
        let cut = full.count - 7
        let h = try FileHandle(forWritingTo: file)
        try h.truncate(atOffset: 0)
        try h.write(contentsOf: full.prefix(cut))
        try h.synchronize()
        try await Task.sleep(nanoseconds: 700_000_000)
        try h.write(contentsOf: full.suffix(from: cut))
        try h.close()
        await settle()

        let snaps = try archivedSnapshots()
        XCTAssertEqual(snaps, [zoomExport([A]), full])
    }

    func testNewMeetingFolderAndRestartResume() async throws {
        try await startService()
        let f1 = dirs.chatFile("2026-09-28 22.18.01 First")
        try write(zoomExport([A]), to: f1)
        await settle()
        service.stop()
        service = nil

        // While the app is closed: Zoom updates meeting 1 and creates meeting 2.
        try write(zoomExport([A, B]), to: f1)
        let f2 = dirs.chatFile("2026-09-28 23.00.00 Second")
        try write(zoomExport([C]), to: f2)

        try await startService()
        let sums = await service.summaries()
        XCTAssertEqual(sums.count, 2)
        XCTAssertEqual(sums.first { $0.title == "First" }?.snapshotCount, 2)

        // A meeting created while running.
        let f3 = dirs.chatFile("2026-09-29 01.00.00 Third")
        try write(zoomExport([D]), to: f3)
        await settle()
        let after = await service.summaries()
        XCTAssertEqual(after.count, 3)
        XCTAssertEqual(after.map(\.snapshotCount).reduce(0, +), 4)

        // Restart without changes: no duplicates.
        service.stop()
        service = nil
        try await startService()
        let again = await service.summaries()
        XCTAssertEqual(again.map(\.snapshotCount).reduce(0, +), 4)
    }

    func testPausedChangesAreCaughtOnResume() async throws {
        try await startService()
        let file = dirs.chatFile()
        try write(zoomExport([A]), to: file)
        await settle()
        service.pause()
        try await Task.sleep(nanoseconds: 100_000_000)
        try write(zoomExport([A, B]), to: file)
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertEqual(try archivedSnapshots().count, 1)
        service.resume()
        await settle()
        XCTAssertEqual(try archivedSnapshots().count, 2)
    }
}
