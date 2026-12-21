import Foundation
import XCTest
@testable import ArchiveCore

struct Msg {
    var time: String
    var from: String
    var to: String = "Everyone"
    var lines: [String]
    var dm = false

    init(_ time: String, _ from: String, _ text: String, to: String = "Everyone", dm: Bool = false, extra: [String] = []) {
        self.time = time
        self.from = from
        self.to = to
        self.lines = [text] + extra
        self.dm = dm
    }
}

/// Renders messages exactly the way current Zoom clients write meeting_saved_new_chat.txt.
func zoomExport(_ msgs: [Msg]) -> Data {
    var s = ""
    for m in msgs {
        s += "\(m.time) From \(m.from) to \(m.to)\(m.dm ? " (direct message)" : ""):\r\n"
        for l in m.lines { s += "\t\(l)\r\n" }
        s += "\t\n"
    }
    return Data(s.utf8)
}

let A = Msg("22:01:00", "Alice", "Hello everyone")
let B = Msg("22:02:00", "Bob", "This will be deleted")
let C = Msg("22:03:00", "Carol", "Hi all")
let D = Msg("22:04:00", "Dave", "Late arrival")
let E = Msg("22:05:00", "Eve", "Another one")

final class TempDirs {
    let base: URL
    let source: URL
    let archive: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("zca-test-\(UUID().uuidString)")
        source = base.appendingPathComponent("Zoom")
        archive = base.appendingPathComponent("Zoom Chat Archive")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    }

    func chatFile(_ folder: String = "2026-09-28 22.18.01 $Test's Zoom Meeting", name: String = "meeting_saved_new_chat.txt") -> URL {
        let dir = source.appendingPathComponent(folder)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    func cleanup() {
        FileOps.unlockTree(base)
        try? FileManager.default.removeItem(at: base)
    }
}

func write(_ data: Data, to url: URL) throws {
    // Zoom overwrites in place (truncate + write), keeping the inode.
    let h = try FileHandle(forWritingTo: url.creatingIfNeeded())
    try h.truncate(atOffset: 0)
    try h.write(contentsOf: data)
    try h.close()
}

extension URL {
    func creatingIfNeeded() -> URL {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        return self
    }
}

func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

@discardableResult
func expectCreated(_ r: IngestResult, file: StaticString = #filePath, line: UInt = #line) -> SnapshotOutcome? {
    if case .created(let o) = r { return o }
    XCTFail("expected snapshot to be created, got \(r)", file: file, line: line)
    return nil
}

func isUnchanged(_ r: IngestResult) -> Bool { if case .unchanged = r { return true }; return false }

func snapshotFiles(_ meetingDir: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: ArchiveLayout.originals(meetingDir).path)) ?? [])
        .filter { $0.hasSuffix(".txt") }.sorted()
}

struct NotCreated: Error { let result: IngestResult }

func created(_ e: ArchiveEngine, _ f: URL) async throws -> SnapshotOutcome {
    let r = try await e.ingest(fileURL: f)
    guard case .created(let o) = r else { throw NotCreated(result: r) }
    return o
}

func assertUnchanged(_ e: ArchiveEngine, _ f: URL, force: Bool = true, file: StaticString = #filePath, line: UInt = #line) async throws {
    let r = try await e.ingest(fileURL: f, force: force)
    XCTAssertTrue(isUnchanged(r), "expected unchanged, got \(r)", file: file, line: line)
}
