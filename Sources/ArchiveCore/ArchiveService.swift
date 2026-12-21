import Foundation

public enum ServiceState: Equatable, Sendable {
    case stopped
    case starting
    case monitoring
    case archiving
    case paused
    /// Source folder does not exist (yet) or is unreadable.
    case waitingForSource(String)
    case error(String)
}

public enum ServiceEvent: Sendable {
    case state(ServiceState)
    case snapshot(SnapshotOutcome)
    case note(String)
    case error(String)
}

/// Wires watcher → stabilizer → engine, plus launch-time and periodic safety scans.
public final class ArchiveService: @unchecked Sendable {
    public struct Config: Sendable {
        public var sourceRoot: URL
        public var archiveRoot: URL
        public var engineOptions: EngineOptions
        public var stabilizer: WriteStabilizer.Config
        public var watcherLatency: TimeInterval
        public var periodicScanInterval: TimeInterval
        public var sourcePollInterval: TimeInterval
        /// When set, files not modified since this date are not imported (user chose "only new activity").
        public var ignoreFilesUnmodifiedSince: Date?

        public init(sourceRoot: URL, archiveRoot: URL, engineOptions: EngineOptions = EngineOptions(),
                    stabilizer: WriteStabilizer.Config = .init(), watcherLatency: TimeInterval = 0.3,
                    periodicScanInterval: TimeInterval = 300, sourcePollInterval: TimeInterval = 30,
                    ignoreFilesUnmodifiedSince: Date? = nil) {
            self.sourceRoot = sourceRoot
            self.archiveRoot = archiveRoot
            self.engineOptions = engineOptions
            self.stabilizer = stabilizer
            self.watcherLatency = watcherLatency
            self.periodicScanInterval = periodicScanInterval
            self.sourcePollInterval = sourcePollInterval
            self.ignoreFilesUnmodifiedSince = ignoreFilesUnmodifiedSince
        }
    }

    public let config: Config
    public private(set) var engine: ArchiveEngine?
    private let queue = DispatchQueue(label: "zca.service")
    private let emit: @Sendable (ServiceEvent) -> Void
    private var watcher: ChatFileWatcher?
    private var stabilizer: WriteStabilizer!
    private var timer: DispatchSourceTimer?
    private var paused = false
    private var inFlight = 0
    private var state: ServiceState = .stopped
    private var lastPeriodicScan = Date.distantPast

    /// `onEvent` is invoked on the main queue.
    public init(config: Config, onEvent: @escaping @Sendable (ServiceEvent) -> Void) {
        self.config = config
        self.emit = { e in DispatchQueue.main.async { onEvent(e) } }
        self.stabilizer = WriteStabilizer(config: config.stabilizer, queue: queue) { [weak self] url in
            self?.submit(url, force: true)
        }
    }

    /// Opens the archive, recovers from any interruption, archives what is on disk now, then watches.
    public func start() async throws {
        queue.async { self.setState(.starting) }
        let engine: ArchiveEngine
        do {
            engine = try ArchiveEngine(archiveRoot: config.archiveRoot, sourceRoot: config.sourceRoot, options: config.engineOptions)
        } catch {
            queue.async { self.setState(.error("\(error)")) }
            throw error
        }
        self.engine = engine
        for note in try await engine.reconcile() { emit(.note(note)) }
        queue.async { self.activateSource(initial: true) }
        startTimer()
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            watcher?.stop()
            watcher = nil
            setState(.stopped)
        }
        engine = nil
    }

    public func pause() {
        queue.async {
            self.paused = true
            self.setState(.paused)
        }
    }

    public func resume() {
        queue.async {
            self.paused = false
            self.updateIdleState()
            self.scanAll(force: false) // catch anything saved while paused
        }
    }

    public var isPaused: Bool { queue.sync { paused } }

    public func rescan(force: Bool) {
        queue.async { self.scanAll(force: force) }
    }

    public func verify() async -> IntegrityReport? {
        await engine?.verify()
    }

    public func summaries() async -> [MeetingSummary] {
        (try? await engine?.meetingSummaries()) ?? []
    }

    /// Resolves once nothing is queued in the stabilizer and no ingest is running (tests, CLI).
    public func waitUntilIdle(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let idle = queue.sync { inFlight == 0 && stabilizer.pendingCount == 0 }
            if idle { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    // MARK: - internals (on `queue`)

    private func activateSource(initial: Bool) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: config.sourceRoot.path, isDirectory: &isDir), isDir.boolValue else {
            watcher?.stop()
            watcher = nil
            setState(.waitingForSource("Waiting for \(config.sourceRoot.path) to exist"))
            return
        }
        guard (try? FileManager.default.contentsOfDirectory(atPath: config.sourceRoot.path)) != nil else {
            setState(.waitingForSource("No permission to read \(config.sourceRoot.path)"))
            return
        }
        if watcher == nil {
            let w = ChatFileWatcher(root: config.sourceRoot, latency: config.watcherLatency, queue: queue,
                                    onFile: { [weak self] url in
                                        guard let self, !self.paused else { return }
                                        self.stabilizer.touch(url)
                                    },
                                    onRescanNeeded: { [weak self] reason in
                                        guard let self else { return }
                                        self.emit(.note("Rescanning: \(reason)"))
                                        self.watcher?.stop()
                                        self.watcher = nil
                                        self.activateSource(initial: false)
                                    })
            guard w.start() else {
                setState(.error("Could not start watching \(config.sourceRoot.path)"))
                return
            }
            watcher = w
        }
        updateIdleState()
        scanAll(force: initial)
    }

    private func scanAll(force: Bool) {
        guard !paused else { return }
        if watcher == nil { activateSource(initial: force); return }
        lastPeriodicScan = Date()
        for url in SourceScanner.chatFiles(in: config.sourceRoot) {
            if let cutoff = config.ignoreFilesUnmodifiedSince, let st = FileStat.of(url), st.mtime < cutoff { continue }
            submit(url, force: force)
        }
    }

    private func submit(_ url: URL, force: Bool) {
        guard !paused, let engine else { return }
        inFlight += 1
        setState(.archiving)
        Task {
            var retry = false
            do {
                switch try await engine.ingest(fileURL: url, force: force) {
                case .created(let o): emit(.snapshot(o))
                case .unstable: retry = true
                case .unchanged, .missing: break
                }
            } catch {
                emit(.error("Could not archive \(url.lastPathComponent) in \(url.deletingLastPathComponent().lastPathComponent): \(error)"))
            }
            queue.async {
                self.inFlight -= 1
                if retry { self.stabilizer.touch(url) }
                self.updateIdleState()
            }
        }
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        let interval = min(config.sourcePollInterval, config.periodicScanInterval)
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [weak self] in
            guard let self, !self.paused else { return }
            if self.watcher == nil {
                self.activateSource(initial: true)
            } else if Date().timeIntervalSince(self.lastPeriodicScan) >= self.config.periodicScanInterval {
                self.scanAll(force: false)
            }
        }
        t.resume()
        timer = t
    }

    private func updateIdleState() {
        if paused { setState(.paused); return }
        if case .waitingForSource = state, watcher == nil { return }
        if case .error = state, watcher == nil { return }
        setState(inFlight > 0 ? .archiving : .monitoring)
    }

    private func setState(_ s: ServiceState) {
        guard s != state else { return }
        state = s
        emit(.state(s))
    }
}
