import AppKit
import ArchiveCore
import Foundation
import ServiceManagement
import UserNotifications

/// Persistent user preferences.
final class AppSettings {
    private let d = UserDefaults.standard
    private static let home = FileManager.default.homeDirectoryForCurrentUser

    var sourcePath: String {
        get { d.string(forKey: "sourcePath") ?? Self.home.appendingPathComponent("Documents/Zoom").path }
        set { d.set(newValue, forKey: "sourcePath") }
    }

    var archivePath: String {
        get { d.string(forKey: "archivePath") ?? Self.home.appendingPathComponent("Documents/Zoom Chat Archive").path }
        set { d.set(newValue, forKey: "archivePath") }
    }

    var onboardingDone: Bool {
        get { d.bool(forKey: "onboardingDone") }
        set { d.set(newValue, forKey: "onboardingDone") }
    }

    /// Set when the user chose not to import chats that already existed at first launch.
    var ignoreUnmodifiedSince: Date? {
        get { d.object(forKey: "ignoreUnmodifiedSince") as? Date }
        set { d.set(newValue, forKey: "ignoreUnmodifiedSince") }
    }

    var notifyEverySnapshot: Bool {
        get { d.bool(forKey: "notifyEverySnapshot") }
        set { d.set(newValue, forKey: "notifyEverySnapshot") }
    }

    /// Periodically press Zoom's "Save chat" (requires Accessibility permission).
    var autoSaveEnabled: Bool {
        get { d.bool(forKey: "autoSaveEnabled") }
        set { d.set(newValue, forKey: "autoSaveEnabled") }
    }

    var autoSaveMinutes: Double {
        get { let v = d.double(forKey: "autoSaveMinutes"); return v >= 1 ? v : 5 }
        set { d.set(min(30, max(1, newValue.rounded())), forKey: "autoSaveMinutes") }
    }

    var lockArchivedFiles: Bool {
        get { d.object(forKey: "lockArchivedFiles") as? Bool ?? true }
        set { d.set(newValue, forKey: "lockArchivedFiles") }
    }
}

enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) -> String? {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return "Could not change the login item: \(error.localizedDescription). Move the app to /Applications and try again."
        }
    }
}

enum Notifier {
    static var available: Bool { Bundle.main.bundleIdentifier != nil }

    static func requestPermission() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        guard available else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

/// Main-thread state shared by the menu and the SwiftUI windows.
@MainActor
final class AppModel: ObservableObject {
    let settings = AppSettings()
    @Published private(set) var state: ServiceState = .stopped
    @Published private(set) var meetings: [MeetingSummary] = []
    @Published private(set) var lastError: String?
    @Published private(set) var lastVerification: IntegrityReport?
    @Published private(set) var activity: [String] = []
    @Published var verifying = false
    @Published private(set) var autoSaveStatus: String?

    private let autoSaver = ZoomAutoSaver()
    private var autoSaveTimer: Timer?
    private var autoSaveFailures = 0

    private(set) var service: ArchiveService?
    private var startupPhase = true
    private var startupCreated = 0
    private var startupMissing = 0
    private var refreshPending = false
    var onChange: (() -> Void)?

    var isPaused: Bool { state == .paused }

    var currentMeeting: MeetingSummary? { meetings.first }

    /// True if Zoom changed a chat in the last 10 minutes.
    var chatActive: Bool {
        guard let s = currentMeeting?.lastChanged, let d = Timestamps.parseISO(s) else { return false }
        return Date().timeIntervalSince(d) < 600
    }

    func start() {
        let s = settings
        let config = ArchiveService.Config(
            sourceRoot: URL(fileURLWithPath: s.sourcePath),
            archiveRoot: URL(fileURLWithPath: s.archivePath),
            engineOptions: EngineOptions(lockImmutableFiles: s.lockArchivedFiles),
            ignoreFilesUnmodifiedSince: s.ignoreUnmodifiedSince)
        startupPhase = true
        startupCreated = 0
        startupMissing = 0
        let svc = ArchiveService(config: config) { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
        }
        service = svc
        Task {
            do {
                try await svc.start()
                refresh()
            } catch {
                lastError = "\(error)"
                state = .error("\(error)")
                Notifier.post("Zoom Chat Archive could not start", "\(error)")
                onChange?()
            }
        }
    }

    /// (Re)schedules the Zoom auto-save timer from the current settings.
    func configureAutoSave() {
        autoSaveTimer?.invalidate()
        autoSaveTimer = nil
        guard settings.autoSaveEnabled else {
            autoSaveStatus = nil
            onChange?()
            return
        }
        if !ZoomAutoSaver.isTrusted(prompt: true) {
            autoSaveStatus = ZoomAutoSaver.Outcome.noPermission.message
        }
        let t = Timer.scheduledTimer(withTimeInterval: settings.autoSaveMinutes * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoSaveNow(manual: false) }
        }
        t.tolerance = 10
        autoSaveTimer = t
        onChange?()
    }

    func autoSaveNow(manual: Bool) {
        guard !isPaused || manual else { return }
        if manual, !ZoomAutoSaver.isTrusted(prompt: true) {
            autoSaveStatus = ZoomAutoSaver.Outcome.noPermission.message
            onChange?()
            return
        }
        autoSaver.sourceRoot = URL(fileURLWithPath: settings.sourcePath)
        autoSaver.saveNow(skipIfUserActive: !manual) { [weak self] outcome in
            MainActor.assumeIsolated { self?.handleAutoSave(outcome, manual: manual) }
        }
    }

    private func handleAutoSave(_ outcome: ZoomAutoSaver.Outcome, manual: Bool) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
        switch outcome {
        case .saved:
            autoSaveFailures = 0
            autoSaveStatus = "Last auto-save: \(time) ✓" + (autoSaver.lastDuration.map { String(format: " (%.1f s)", $0) } ?? "")
            if manual { log("Auto-save method: \(autoSaver.lastMethod ?? "?")") }
        case .userActive:
            // try again shortly instead of waiting a whole interval
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.autoSaveNow(manual: false) }
        case .saveItemNotFound:
            autoSaveFailures += 1
            autoSaveStatus = "\(time): \(outcome.message)"
            if autoSaveFailures == 2 || manual {
                Notifier.post("Zoom chat auto-save is not working", outcome.message + ". Save the chat manually until this is fixed.")
            }
        default:
            autoSaveStatus = "\(time): \(outcome.message)"
        }
        if manual || outcome != .userActive { log("Auto-save: " + outcome.message) }
        onChange?()
    }

    func restart() {
        service?.stop()
        service = nil
        start()
    }

    func togglePause() {
        guard let service else { return }
        if isPaused { service.resume() } else { service.pause() }
    }

    func verify() {
        guard let service, !verifying else { return }
        verifying = true
        onChange?()
        Task {
            let r = await service.verify()
            verifying = false
            lastVerification = r
            if let r, !r.ok {
                Notifier.post("Archive integrity check failed", r.summary)
            }
            onChange?()
            showVerificationAlert(r)
        }
    }

    func clearError() { lastError = nil; onChange?() }

    func refresh() {
        guard let service, !refreshPending else { return }
        refreshPending = true
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000) // coalesce bursts (e.g. initial import)
            meetings = await service.summaries()
            refreshPending = false
            onChange?()
        }
    }

    private func handle(_ e: ServiceEvent) {
        switch e {
        case .state(let s):
            let wasBusy = state == .archiving || state == .starting
            state = s
            if startupPhase, wasBusy, s == .monitoring {
                startupPhase = false
                if startupCreated > 0 {
                    var body = "Archived \(startupCreated) chat version\(startupCreated == 1 ? "" : "s") found on disk."
                    if startupMissing > 0 { body += " \(startupMissing) previously archived message\(startupMissing == 1 ? " is" : "s are") missing from later exports and have been preserved." }
                    Notifier.post("Zoom Chat Archive is monitoring", body)
                }
            }
            if case .error(let m) = s { lastError = m }
        case .snapshot(let o):
            log("\(o.meetingTitle): snapshot \(o.seq) (+\(o.newRecords), \(o.missing) missing)")
            if startupPhase {
                startupCreated += 1
                startupMissing += o.missing
            } else {
                notify(o)
            }
            refresh()
        case .note(let n):
            log(n)
        case .error(let m):
            lastError = m
            log("Error: " + m)
            Notifier.post("Zoom Chat Archive problem", m)
        }
        onChange?()
    }

    private func notify(_ o: SnapshotOutcome) {
        if o.missing > 0 {
            let n = o.missing
            Notifier.post("Messages missing from Zoom export",
                          "\(n) previously archived chat message\(n == 1 ? " is" : "s are") missing from the latest Zoom export of “\(o.meetingTitle)”. \(n == 1 ? "It has" : "They have") been preserved.")
        } else if o.isFirstSnapshot {
            Notifier.post("Archiving Zoom chat", "First snapshot saved for “\(o.meetingTitle)”.")
        } else if settings.notifyEverySnapshot {
            Notifier.post("Snapshot \(o.seq) saved", "“\(o.meetingTitle)”: \(o.newRecords) new messages.")
        }
    }

    private func log(_ s: String) {
        activity.insert("\(Timestamps.human(Date()))  \(s)", at: 0)
        if activity.count > 200 { activity.removeLast() }
    }

    private func showVerificationAlert(_ r: IntegrityReport?) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = r.map { $0.ok ? "Archive verified" : "Integrity problems found" } ?? "Archive not available"
        let details = r?.details ?? "The archive is not open."
        let lines = details.split(separator: "\n")
        alert.informativeText = lines.prefix(25).joined(separator: "\n") + (lines.count > 25 ? "\n… \(lines.count - 25) more" : "")
        alert.alertStyle = (r?.ok ?? false) ? .informational : .warning
        alert.runModal()
    }
}
