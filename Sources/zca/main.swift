import ArchiveCore
import Foundation

let usage = """
zca — Zoom Chat Archive command-line tool

  zca import  [--source DIR] [--archive DIR]   archive every chat export currently on disk
  zca watch   [--source DIR] [--archive DIR]   archive continuously (Ctrl-C to stop)
  zca verify  [--archive DIR]                  verify archive integrity
  zca status  [--archive DIR]                  list archived meetings

Defaults: --source ~/Documents/Zoom  --archive "~/Documents/Zoom Chat Archive"
The app must not be running against the same archive at the same time.
"""

let home = FileManager.default.homeDirectoryForCurrentUser
var source = home.appendingPathComponent("Documents/Zoom")
var archive = home.appendingPathComponent("Documents/Zoom Chat Archive")
var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { print(usage); exit(2) }
args.removeFirst()
while !args.isEmpty {
    let flag = args.removeFirst()
    guard let value = args.first else { print(usage); exit(2) }
    args.removeFirst()
    let url = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
    switch flag {
    case "--source": source = url
    case "--archive": archive = url
    default: print(usage); exit(2)
    }
}

func describe(_ o: SnapshotOutcome) -> String {
    var s = "snapshot \(o.seq) · \(o.recordCount) records · +\(o.newRecords) new"
    if o.missing > 0 { s += " · \(o.missing) MISSING" }
    if o.changed > 0 { s += " · \(o.changed) changed" }
    if o.reappeared > 0 { s += " · \(o.reappeared) reappeared" }
    return "\(o.meetingTitle): \(s)"
}

func run() async -> Int32 {
    do {
        switch command {
        case "import":
            let engine = try ArchiveEngine(archiveRoot: archive, sourceRoot: source)
            for n in try await engine.reconcile() { print("note:", n) }
            let files = SourceScanner.chatFiles(in: source)
            print("Found \(files.count) chat exports in \(source.path)")
            var created = 0, unchanged = 0, failed = 0
            let start = Date()
            for f in files {
                do {
                    switch try await engine.ingest(fileURL: f) {
                    case .created(let o):
                        created += 1
                        if o.missing + o.changed > 0 || !o.isFirstSnapshot { print(describe(o)) }
                    case .unchanged: unchanged += 1
                    case .unstable: print("busy (being written), skipped for now:", f.path)
                    case .missing: break
                    }
                } catch {
                    failed += 1
                    print("ERROR \(f.path): \(error)")
                }
            }
            print(String(format: "Done in %.1fs: %d snapshots created, %d unchanged, %d failed.", Date().timeIntervalSince(start), created, unchanged, failed))
            return failed == 0 ? 0 : 1
        case "watch":
            let service = ArchiveService(config: .init(sourceRoot: source, archiveRoot: archive)) { e in
                switch e {
                case .state(let s): print("[state]", s)
                case .snapshot(let o): print("[snapshot]", describe(o))
                case .note(let n): print("[note]", n)
                case .error(let m): print("[error]", m)
                }
            }
            try await service.start()
            print("Watching \(source.path) → \(archive.path). Ctrl-C to stop.")
            while true { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
        case "verify":
            let engine = try ArchiveEngine(archiveRoot: archive, sourceRoot: source)
            try await engine.reconcile()
            let r = await engine.verify()
            print(r.details)
            return r.ok ? 0 : 1
        case "status":
            let engine = try ArchiveEngine(archiveRoot: archive, sourceRoot: source)
            for m in try await engine.meetingSummaries() {
                print("\(m.meetingStart ?? "          ?        ")  \(m.snapshotCount) snap  \(m.missingRecords) missing  \(m.changedRecords) changed  \(m.title)")
            }
            return 0
        default:
            print(usage)
            return 2
        }
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        return 1
    }
}

let sem = DispatchSemaphore(value: 0)
var code: Int32 = 0
Task {
    code = await run()
    sem.signal()
}
sem.wait()
exit(code)
