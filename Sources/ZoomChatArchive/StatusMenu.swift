import AppKit
import ArchiveCore

/// The menu-bar icon and its menu. The menu is rebuilt each time it opens.
@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let model: AppModel
    private let windows: WindowController

    private let showSetup: () -> Void

    init(model: AppModel, windows: WindowController, showSetup: @escaping () -> Void) {
        self.model = model
        self.windows = windows
        self.showSetup = showSetup
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        updateIcon()
    }

    func updateIcon() {
        let (symbol, tip): (String, String) = {
            if model.lastError != nil { return ("exclamationmark.triangle", "Zoom Chat Archive — attention needed") }
            switch model.state {
            case .paused: return ("pause.circle", "Zoom Chat Archive — paused")
            case .error, .waitingForSource: return ("exclamationmark.triangle", "Zoom Chat Archive — not monitoring")
            case .archiving, .starting: return ("arrow.down.doc", "Zoom Chat Archive — archiving")
            default: return model.chatActive ? ("archivebox.fill", "Zoom Chat Archive — Zoom chat active") : ("archivebox", "Zoom Chat Archive — monitoring")
            }
        }()
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        img?.isTemplate = true
        item.button?.image = img
        item.button?.toolTip = tip
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(header("Zoom Chat Archive"))
        if !model.settings.onboardingDone {
            menu.addItem(info("Not set up yet — nothing is being archived"))
            menu.addItem(action("Finish Setup…", #selector(finishSetup)))
            menu.addItem(.separator())
            menu.addItem(action("Quit", #selector(quit), key: "q"))
            return
        }
        menu.addItem(info(statusLine))
        if let err = model.lastError {
            menu.addItem(info("⚠︎ " + String(err.prefix(90))))
            menu.addItem(action("Dismiss Warning", #selector(dismissWarning)))
        }
        if case .waitingForSource(let why) = model.state, why.contains("permission") {
            menu.addItem(action("Grant Access to Documents…", #selector(openPrivacySettings)))
        }
        menu.addItem(.separator())

        if let m = model.currentMeeting {
            menu.addItem(header(model.chatActive ? "Current Meeting" : "Latest Meeting"))
            menu.addItem(info(m.title))
            if let t = m.lastSnapshotAt.flatMap(Timestamps.parseISO) {
                menu.addItem(info("Last snapshot: " + shortTime(t)))
            }
            menu.addItem(info("Snapshots: \(m.snapshotCount)"))
            menu.addItem(info("Deleted/missing records: \(m.missingRecords)" + (m.changedRecords > 0 ? " · changed: \(m.changedRecords)" : "")))
        } else {
            menu.addItem(info("No Zoom chats archived yet"))
        }
        menu.addItem(.separator())

        menu.addItem(action("Open Archive", #selector(openArchive), key: "o"))
        let hasMeeting = model.currentMeeting != nil
        menu.addItem(action("Open Current Meeting", #selector(openCurrentMeeting), enabled: hasMeeting))
        menu.addItem(action("View Audit Log", #selector(viewAudit), enabled: hasMeeting))
        menu.addItem(action("View Deleted Messages", #selector(viewDeleted), enabled: hasMeeting))
        menu.addItem(action(model.verifying ? "Verifying…" : "Verify Archive Integrity", #selector(verify), enabled: !model.verifying && model.service != nil))
        menu.addItem(action("Save Zoom Chat Now", #selector(saveNow), key: "s"))
        if model.settings.autoSaveEnabled {
            menu.addItem(info("Auto-save every \(Int(model.settings.autoSaveMinutes)) min" + (model.autoSaveStatus.map { " · " + $0 } ?? "")))
        } else if let st = model.autoSaveStatus {
            menu.addItem(info(st))
        }
        if let v = model.lastVerification { menu.addItem(info(v.ok ? "Last check: ✓ \(v.snapshotsVerified) snapshots OK" : "Last check: ✗ \(v.errors.count) errors")) }
        menu.addItem(.separator())

        menu.addItem(action(model.isPaused ? "Resume Monitoring" : "Pause Monitoring", #selector(togglePause), enabled: model.service != nil))
        menu.addItem(action("Archive Window…", #selector(openWindow)))
        menu.addItem(action("Settings…", #selector(openSettings), key: ","))
        menu.addItem(action("Quit", #selector(quit), key: "q"))
    }

    private var statusLine: String {
        let src = (model.settings.sourcePath as NSString).abbreviatingWithTildeInPath
        switch model.state {
        case .monitoring: return "● Monitoring \(src)"
        case .archiving: return "● Archiving…"
        case .starting: return "○ Starting…"
        case .paused: return "❙❙ Paused — changes are caught up on resume"
        case .waitingForSource(let why): return "○ " + why
        case .error(let e): return "✗ " + String(e.prefix(80))
        case .stopped: return "○ Not running"
        }
    }

    private func shortTime(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }

    private func header(_ t: String) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: t, attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
        i.isEnabled = false
        return i
    }

    private func info(_ t: String) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    private func action(_ t: String, _ sel: Selector, key: String = "", enabled: Bool = true) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: enabled ? sel : nil, keyEquivalent: key)
        i.target = self
        i.isEnabled = enabled
        return i
    }

    @objc private func openArchive() {
        let url = URL(fileURLWithPath: model.settings.archivePath)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    @objc private func openCurrentMeeting() {
        guard let m = model.currentMeeting else { return }
        NSWorkspace.shared.open(m.archiveDir)
    }

    @objc private func viewAudit() { windows.showArchive(meeting: model.currentMeeting?.id, tab: .audit) }
    @objc private func viewDeleted() { windows.showArchive(meeting: model.currentMeeting?.id, tab: .deleted) }
    @objc private func openWindow() { windows.showArchive(meeting: nil, tab: .overview) }
    @objc private func openSettings() { windows.showSettings() }
    @objc private func verify() { model.verify() }
    @objc private func togglePause() { model.togglePause() }
    @objc private func dismissWarning() { model.clearError() }
    @objc private func saveNow() { model.autoSaveNow(manual: true) }
    @objc private func finishSetup() { showSetup() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func openPrivacySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
    }
}
