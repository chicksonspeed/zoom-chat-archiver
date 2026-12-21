import CoreServices
import Foundation

/// FSEvents stream over the Zoom folder, reporting chat-file paths. Reports paths rather than
/// vnodes, so truncate+rewrite, atomic replace (rename onto) and new meeting folders are all seen.
public final class ChatFileWatcher {
    private let root: URL
    private let latency: CFTimeInterval
    private let queue: DispatchQueue
    private let onFile: (URL) -> Void
    private let onRescanNeeded: (String) -> Void
    private var stream: FSEventStreamRef?

    public init(root: URL, latency: CFTimeInterval = 0.3, queue: DispatchQueue,
                onFile: @escaping (URL) -> Void, onRescanNeeded: @escaping (String) -> Void) {
        self.root = root
        self.latency = latency
        self.queue = queue
        self.onFile = onFile
        self.onRescanNeeded = onRescanNeeded
    }

    deinit { stop() }

    @discardableResult
    public func start() -> Bool {
        guard stream == nil else { return true }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer |
                           kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        let callback: FSEventStreamCallback = { _, info, count, paths, eventFlags, _ in
            guard let info else { return }
            let me = Unmanaged<ChatFileWatcher>.fromOpaque(info).takeUnretainedValue()
            let arr = unsafeBitCast(paths, to: NSArray.self)
            for i in 0..<count {
                guard let p = arr[i] as? String else { continue }
                me.handle(path: p, flags: eventFlags[i])
            }
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [root.path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else { return false }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            return false
        }
        stream = s
        return true
    }

    public func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    private func handle(path: String, flags: FSEventStreamEventFlags) {
        let f = Int(flags)
        if f & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped) != 0 {
            onRescanNeeded("file system events were coalesced or dropped")
            return
        }
        if f & kFSEventStreamEventFlagRootChanged != 0 {
            onRescanNeeded("watched folder was moved, renamed or deleted")
            return
        }
        let url = URL(fileURLWithPath: path)
        if ChatParser.watchedFileNames.contains(url.lastPathComponent) {
            onFile(url)
        } else if f & kFSEventStreamEventFlagItemIsDir != 0 && f & (kFSEventStreamEventFlagItemRenamed) != 0 {
            // A meeting folder moved into the tree: its chat file will not produce its own event.
            onRescanNeeded("folder moved into watched tree")
        }
    }
}

/// Waits until a file has stopped changing before it is archived. One FSEvent is never
/// assumed to equal one completed save.
public final class WriteStabilizer {
    public struct Config: Sendable {
        /// No events and no stat change for this long ⇒ stable.
        public var quiet: TimeInterval
        /// Extra wait if the file does not end with a newline (likely mid-write).
        public var incompleteTailWait: TimeInterval
        /// Hard cap after the first event so continuous writing cannot starve archiving.
        public var maxWait: TimeInterval

        public init(quiet: TimeInterval = 1.5, incompleteTailWait: TimeInterval = 5, maxWait: TimeInterval = 30) {
            self.quiet = quiet
            self.incompleteTailWait = incompleteTailWait
            self.maxWait = maxWait
        }
    }

    private struct Pending {
        var firstEvent: Date
        var lastEvent: Date
        var lastStat: FileStat?
        var stableSince: Date?
        var scheduled = false
    }

    private let config: Config
    private let queue: DispatchQueue
    private let onReady: (URL) -> Void
    private var pending: [String: Pending] = [:]

    public init(config: Config, queue: DispatchQueue, onReady: @escaping (URL) -> Void) {
        self.config = config
        self.queue = queue
        self.onReady = onReady
    }

    public var pendingCount: Int { pending.count }

    /// Must be called on `queue`.
    public func touch(_ url: URL) {
        let key = url.path
        let now = Date()
        var p = pending[key] ?? Pending(firstEvent: now, lastEvent: now)
        p.lastEvent = now
        p.lastStat = FileStat.of(url)
        p.stableSince = nil
        let needsSchedule = !p.scheduled
        p.scheduled = true
        pending[key] = p
        if needsSchedule { schedule(url, after: config.quiet) }
    }

    private func schedule(_ url: URL, after delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.check(url) }
    }

    private func check(_ url: URL) {
        let key = url.path
        guard var p = pending[key] else { return }
        let now = Date()
        let overdue = now.timeIntervalSince(p.firstEvent) >= config.maxWait

        let sinceEvent = now.timeIntervalSince(p.lastEvent)
        if sinceEvent < config.quiet && !overdue {
            pending[key] = p
            schedule(url, after: config.quiet - sinceEvent)
            return
        }
        guard let st = FileStat.of(url) else {
            pending[key] = nil // gone (moved/replaced); a new event will arrive for the replacement
            return
        }
        if let last = p.lastStat, last.sameVersion(as: st) {
            // stable across the quiet window
        } else if !overdue {
            p.lastStat = st
            p.lastEvent = now
            pending[key] = p
            schedule(url, after: config.quiet)
            return
        }
        if !overdue && !endsWithNewline(url, size: st.size) {
            let since = p.stableSince ?? now
            p.stableSince = since
            if now.timeIntervalSince(since) < config.incompleteTailWait {
                pending[key] = p
                schedule(url, after: min(1, config.incompleteTailWait))
                return
            }
        }
        pending[key] = nil
        onReady(url)
    }

    private func endsWithNewline(_ url: URL, size: Int64) -> Bool {
        guard size > 0, let h = try? FileHandle(forReadingFrom: url) else { return true }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(size - 1))
        return h.readData(ofLength: 1).first == 0x0A
    }
}

public enum SourceScanner {
    /// All Zoom chat exports below `root` (meeting folders, and folders nested a few levels deep).
    public static func chatFiles(in root: URL, maxDepth: Int = 5) -> [URL] {
        let fm = FileManager.default
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [URL] = []
        let base = root.pathComponents.count
        for case let url as URL in e {
            if url.pathComponents.count - base > maxDepth { e.skipDescendants(); continue }
            if ChatParser.watchedFileNames.contains(url.lastPathComponent) { out.append(url) }
        }
        return out.sorted { $0.path < $1.path }
    }
}
