import AppKit
import ArchiveCore
import SwiftUI

enum ArchiveTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case deleted = "Deleted Messages"
    case audit = "Audit Log"
    var id: String { rawValue }
}

/// Owns the few secondary windows. Windows are created lazily and reused.
@MainActor
final class WindowController {
    private let model: AppModel
    private var archiveWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private let selection = ArchiveSelection()

    init(model: AppModel) { self.model = model }

    func showOnboarding(onStart: @escaping () -> Void) {
        if let w = onboardingWindow {
            onboardingWindow = present(w, title: "", view: EmptyView(), size: .zero)
            return
        }
        let view = OnboardingView(settings: model.settings) { [weak self] in
            self?.onboardingWindow?.close()
            self?.onboardingWindow = nil
            onStart()
        }
        onboardingWindow = present(onboardingWindow, title: "Welcome to Zoom Chat Archive", view: view, size: NSSize(width: 560, height: 560))
    }

    func showArchive(meeting: String?, tab: ArchiveTab) {
        if let meeting { selection.meetingId = meeting }
        selection.tab = tab
        model.refresh()
        archiveWindow = present(archiveWindow, title: "Zoom Chat Archive",
                                view: ArchiveView(model: model, selection: selection) { [weak self] in self?.showSettings() }, size: NSSize(width: 980, height: 620))
    }

    func showSettings() {
        settingsWindow = present(settingsWindow, title: "Zoom Chat Archive Settings",
                                 view: SettingsView(model: model), size: NSSize(width: 580, height: 620))
    }

    private func present<V: View>(_ existing: NSWindow?, title: String, view: V, size: NSSize) -> NSWindow {
        let w = existing ?? {
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = title
            w.isReleasedWhenClosed = false
            w.contentViewController = NSHostingController(rootView: view)
            w.setContentSize(size)
            w.center()
            return w
        }()
        NSApp.activate(ignoringOtherApps: true)
        w.level = .floating // accessory apps are easily hidden behind the frontmost app
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { w.level = .normal }
        return w
    }
}

final class ArchiveSelection: ObservableObject {
    @Published var meetingId: String?
    @Published var tab: ArchiveTab = .overview
}

// MARK: - Onboarding

struct OnboardingView: View {
    let settings: AppSettings
    let onStart: () -> Void
    @State private var source: String
    @State private var archive: String
    @State private var importExisting = true
    @State private var launchAtLogin = true
    @State private var existingCount: Int?

    init(settings: AppSettings, onStart: @escaping () -> Void) {
        self.settings = settings
        self.onStart = onStart
        _source = State(initialValue: settings.sourcePath)
        _archive = State(initialValue: settings.archivePath)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Zoom Chat Archive").font(.title.bold())
            Text("Zoom overwrites **meeting_saved_new_chat.txt** each time the chat is saved, so content removed from the chat can disappear from the file. This app keeps a copy of every distinct version it sees, so archived chat content can never be silently lost.")
                .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    PathRow(label: "Monitored Zoom folder", path: $source)
                    PathRow(label: "Archive destination", path: $archive)
                }.padding(4)
            }

            VStack(alignment: .leading, spacing: 6) {
                Label("The archive is stored only on this Mac. Nothing is uploaded; no account is needed.", systemImage: "lock.laptopcomputer")
                Label("Zoom's own files are only read — never modified, moved or deleted.", systemImage: "hand.raised")
                Label("Archived snapshots are read-only and locked; they are never overwritten.", systemImage: "archivebox")
                Label("Only versions seen while the app runs can be kept. A version Zoom overwrote while the app was not running cannot be recovered.", systemImage: "exclamationmark.circle")
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: $importExisting) {
                Text("Also archive the chat exports already in the folder now" + (existingCount.map { " (\($0) found)" } ?? ""))
            }
            Toggle("Start automatically at login", isOn: $launchAtLogin)

            Text("macOS will ask for permission to access your Documents folder. This is needed to read Zoom's exports.")
                .font(.footnote).foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Start Archiving") {
                    settings.sourcePath = source
                    settings.archivePath = archive
                    settings.ignoreUnmodifiedSince = importExisting ? nil : Date()
                    settings.onboardingDone = true
                    _ = LoginItem.set(launchAtLogin)
                    Notifier.requestPermission()
                    onStart()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 560)
        .task(id: source) {
            let url = URL(fileURLWithPath: source)
            existingCount = await Task.detached { SourceScanner.chatFiles(in: url).count }.value
        }
    }
}

struct PathRow: View {
    let label: String
    @Binding var path: String

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text((path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Change…") {
                let p = NSOpenPanel()
                p.canChooseDirectories = true
                p.canChooseFiles = false
                p.canCreateDirectories = true
                p.directoryURL = URL(fileURLWithPath: path)
                if p.runModal() == .OK, let u = p.url { path = u.path }
            }
        }
    }
}

// MARK: - Archive window

struct ArchiveView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var selection: ArchiveSelection
    var openSettings: () -> Void = {}
    @State private var filter = ""
    @State private var onlyWithMissing = false

    var filtered: [MeetingSummary] {
        model.meetings.filter {
            (filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) || ($0.meetingStart ?? "").contains(filter))
                && (!onlyWithMissing || $0.missingRecords + $0.changedRecords > 0)
        }
    }

    var selected: MeetingSummary? {
        model.meetings.first { $0.id == selection.meetingId } ?? model.meetings.first
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                TextField("Filter meetings", text: $filter).textFieldStyle(.roundedBorder).padding(8)
                Toggle("Only with deleted/missing", isOn: $onlyWithMissing).font(.caption).padding(.horizontal, 8).padding(.bottom, 6)
                List(filtered, selection: Binding(get: { selected?.id }, set: { selection.meetingId = $0 })) { m in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.title).lineLimit(1)
                        HStack(spacing: 8) {
                            Text(m.meetingStart ?? "—")
                            Text("\(m.snapshotCount) snap")
                            if m.missingRecords > 0 { Text("\(m.missingRecords) missing").foregroundStyle(.red) }
                            if m.changedRecords > 0 { Text("\(m.changedRecords) changed").foregroundStyle(.orange) }
                        }.font(.caption).foregroundStyle(.secondary)
                    }.tag(m.id)
                }
                Text("\(model.meetings.count) meetings · \(model.meetings.reduce(0) { $0 + $1.snapshotCount }) snapshots")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                HStack {
                    Circle().fill(model.isPaused ? Color.orange : (model.lastError == nil ? Color.green : Color.red)).frame(width: 8, height: 8)
                    Text(model.isPaused ? "Paused" : (model.lastError == nil ? "Monitoring" : "Attention needed")).font(.caption)
                    Spacer()
                    Button(model.isPaused ? "Resume" : "Pause") { model.togglePause() }
                    Button("Settings…") { openSettings() }
                }
                .padding(8)
            }
            .frame(minWidth: 260, idealWidth: 320, maxWidth: 420)

            VStack(alignment: .leading, spacing: 0) {
                if let m = selected {
                    HStack {
                        Text(m.title).font(.headline).lineLimit(1)
                        Spacer()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([m.archiveDir]) }
                        Button(model.verifying ? "Verifying…" : "Verify Archive") { model.verify() }.disabled(model.verifying)
                    }.padding(10)
                    Picker("", selection: $selection.tab) {
                        ForEach(ArchiveTab.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 10)
                    Divider().padding(.top, 8)
                    switch selection.tab {
                    case .overview: OverviewPane(model: model, meeting: m)
                    case .deleted: ReadOnlyText(url: ArchiveLayout.deletedReport(m.archiveDir), refreshKey: m.lastSnapshotAt)
                    case .audit: ReadOnlyText(url: ArchiveLayout.auditLog(m.archiveDir), refreshKey: m.lastSnapshotAt)
                    }
                } else {
                    Text("No meetings archived yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 480)
        }
    }
}

struct OverviewPane: View {
    @ObservedObject var model: AppModel
    let meeting: MeetingSummary

    var body: some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                row("Meeting start", meeting.meetingStart ?? "unknown (not in folder name)")
                row("Zoom export", meeting.sourcePath)
                row("Archive folder", meeting.archiveDir.path)
                row("Snapshots", "\(meeting.snapshotCount)")
                row("Last snapshot", meeting.lastSnapshotAt.map(Timestamps.humanFromISO) ?? "—")
                row("Deleted / missing records", "\(meeting.missingRecords) (\(meeting.stillMissing) still absent from latest export)")
                row("Changed records (possible edits)", "\(meeting.changedRecords)")
                row("Archive meeting ID", meeting.id)
            }
            .textSelection(.enabled)
            .padding(12)

            VStack(alignment: .leading, spacing: 6) {
                Text("Recent activity").font(.headline)
                if model.activity.isEmpty { Text("Nothing yet this session.").foregroundStyle(.secondary) }
                ForEach(Array(model.activity.prefix(30).enumerated()), id: \.offset) { Text($0.element).font(.system(.caption, design: .monospaced)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    @ViewBuilder private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v)
        }
    }
}

/// Shows a report file without giving any way to edit it.
struct ReadOnlyText: View {
    let url: URL
    let refreshKey: String?
    @State private var text = ""

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Text(text.isEmpty ? "(empty)" : text)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(12)
        }
        .task(id: url.path + (refreshKey ?? "")) {
            let u = url
            text = await Task.detached {
                guard let d = try? Data(contentsOf: u) else { return "Not created yet." }
                let limit = 2_000_000
                let s = String(decoding: d.prefix(limit), as: UTF8.self)
                return d.count > limit ? s + "\n\n… (truncated; open the file in the archive folder to see everything)" : s
            }.value
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var source = ""
    @State private var archive = ""
    @State private var notifyAll = false
    @State private var lockFiles = true
    @State private var login = LoginItem.isEnabled
    @State private var autoSave = false
    @State private var autoSaveMinutes = 5.0
    @State private var message: String?

    var body: some View {
        Form {
            Section("Folders") {
                PathRow(label: "Monitored Zoom folder", path: $source)
                PathRow(label: "Archive destination", path: $archive)
                Text("Changing the archive destination starts a new archive there; the existing archive is left untouched where it is.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Behaviour") {
                Toggle("Start at login", isOn: $login)
                Toggle("Notify on every snapshot (not just first snapshot and missing content)", isOn: $notifyAll)
                Toggle("Lock archived snapshots (Finder “Locked”)", isOn: $lockFiles)
            }
            Section("Zoom chat auto-save") {
                Toggle("Automatically press Zoom’s “Save chat” during meetings", isOn: $autoSave)
                HStack {
                    Slider(value: $autoSaveMinutes, in: 1...30, step: 1) { Text("Interval") }
                        .disabled(!autoSave)
                    Text("every \(Int(autoSaveMinutes)) min").monospacedDigit().frame(width: 90, alignment: .trailing)
                }
                Text("Uses Accessibility to click More → Save chat in Zoom’s chat panel, which must be open. Skips a round while you are typing. Zoom may flash its menu for a moment.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    if let st = model.autoSaveStatus { Text(st).font(.caption) }
                    Spacer()
                    Button("Accessibility Settings…") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                    }
                    Button("Save Now") { model.autoSaveNow(manual: true) }
                }
            }
            if let message { Text(message).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Apply") { apply() }.keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .padding(8)
        .onAppear {
            let s = model.settings
            source = s.sourcePath
            archive = s.archivePath
            notifyAll = s.notifyEverySnapshot
            lockFiles = s.lockArchivedFiles
            login = LoginItem.isEnabled
            autoSave = s.autoSaveEnabled
            autoSaveMinutes = s.autoSaveMinutes
        }
    }

    private func apply() {
        let s = model.settings
        let needsRestart = s.sourcePath != source || s.archivePath != archive || s.lockArchivedFiles != lockFiles
        s.sourcePath = source
        s.archivePath = archive
        s.notifyEverySnapshot = notifyAll
        s.lockArchivedFiles = lockFiles
        let autoSaveChanged = s.autoSaveEnabled != autoSave || s.autoSaveMinutes != autoSaveMinutes
        s.autoSaveEnabled = autoSave
        s.autoSaveMinutes = autoSaveMinutes
        if autoSaveChanged { model.configureAutoSave() }
        message = login != LoginItem.isEnabled ? LoginItem.set(login) : nil
        if needsRestart { model.restart() }
        if message == nil { message = needsRestart ? "Saved. Monitoring restarted." : "Saved." }
    }
}
