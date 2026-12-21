import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = AppModel()
    private var windows: WindowController!
    private var menu: StatusMenuController!
    private var iconTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        windows = WindowController(model: model)
        menu = StatusMenuController(model: model, windows: windows) { [weak self] in self?.showSetup() }
        model.onChange = { [weak self] in self?.menu.updateIcon() }
        // chatActive decays over time without any event, so refresh the icon periodically.
        iconTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.menu.updateIcon() }
        }
        if model.settings.onboardingDone {
            model.start()
            model.configureAutoSave()
        } else {
            showSetup()
        }
    }

    func showSetup() {
        windows.showOnboarding { [weak self] in self?.model.start() }
    }

    /// Opening the app again (Finder, Dock, `open`) brings up setup or the archive window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if model.settings.onboardingDone { windows.showArchive(meeting: nil, tab: .overview) } else { showSetup() }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.service?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
