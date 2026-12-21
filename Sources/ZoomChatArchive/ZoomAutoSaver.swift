import AppKit
import ApplicationServices

/// Presses Zoom's own "More → Save chat" through the Accessibility API, so Zoom writes
/// meeting_saved_new_chat.txt on a schedule. The archive's file watcher then snapshots it.
/// Only reads/clicks Zoom's UI; it never touches Zoom's files.
final class ZoomAutoSaver {
    enum Outcome: Equatable {
        case saved
        case noPermission
        case zoomNotRunning
        case noMeeting
        case chatNotOpen
        case userActive
        case saveItemNotFound(String)

        var message: String {
            switch self {
            case .saved: return "Saved Zoom chat"
            case .noPermission: return "Needs Accessibility permission"
            case .zoomNotRunning: return "Zoom is not running"
            case .noMeeting: return "No Zoom meeting in progress"
            case .chatNotOpen: return "Zoom chat panel is not open — open the chat to enable auto-save"
            case .userActive: return "Skipped: you were typing"
            case .saveItemNotFound(let d): return "Could not find Zoom's “Save chat” command (\(d))"
            }
        }
    }

    static let zoomBundleId = "us.zoom.xos"
    private let queue = DispatchQueue(label: "zca.autosave")

    static func isTrusted(prompt: Bool) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    /// Runs off the main thread; `completion` is called on the main queue.
    func saveNow(skipIfUserActive: Bool, completion: @escaping (Outcome) -> Void) {
        queue.async {
            let r = self.perform(skipIfUserActive: skipIfUserActive)
            DispatchQueue.main.async { completion(r) }
        }
    }

    private func perform(skipIfUserActive: Bool) -> Outcome {
        guard Self.isTrusted(prompt: false) else { return .noPermission }
        guard let zoom = NSRunningApplication.runningApplications(withBundleIdentifier: Self.zoomBundleId).first else {
            return .zoomNotRunning
        }
        // The More menu briefly takes focus; don't do it while the user is typing.
        if skipIfUserActive, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 4 {
            return .userActive
        }
        let app = AXUIElementCreateApplication(zoom.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 1.5)

        let windows = AX.elements(app, kAXWindowsAttribute)
        guard windows.contains(where: { AX.title($0).hasPrefix("Zoom Meeting") || AX.title($0).lowercased().contains("chat") }) else {
            return .noMeeting
        }
        let t0 = Date()
        guard let more = findChatMoreButton(app) else { return .chatNotOpen }
        guard AXUIElementPerformAction(more, kAXPressAction as CFString) == .success else {
            cachedMore = nil
            return .saveItemNotFound("More button did not respond")
        }

        // Zoom draws this menu as its own "Menu window" (a table of rows), not an NSMenu.
        // Only the row labelled exactly "Save chat" in a window that appeared after the press is
        // eligible — the same menu holds host settings ("Participant can chat with: …").
        var found: (item: AXUIElement, menu: AXUIElement)?
        for _ in 0..<30 where found == nil {
            Thread.sleep(forTimeInterval: 0.05)
            for w in AX.elements(app, kAXWindowsAttribute) where !windows.contains(where: { CFEqual($0, w) }) || AX.title(w) == "Menu window" {
                if let item = AX.first(in: w, maxDepth: 8, limit: 400, where: Self.isSaveChatItem) {
                    found = (item, w)
                    break
                }
            }
        }
        guard let found else {
            writeDiagnostics(app: app, more: more, windowsBefore: windows)
            dismissMenu(app: app, pid: zoom.processIdentifier)
            return .saveItemNotFound("menu opened but had no Save chat item")
        }
        let started = Date()
        guard let method = activate(found.item, menu: found.menu, app: app, pid: zoom.processIdentifier) else {
            writeDiagnostics(app: app, more: more, windowsBefore: windows)
            dismissMenu(app: app, pid: zoom.processIdentifier)
            return .saveItemNotFound("Save chat could not be clicked")
        }
        lastMethod = method
        UserDefaults.standard.set(method, forKey: "autoSavePreferredMethod")
        // Confirm Zoom actually wrote the export.
        for _ in 0..<40 {
            if newestChatWrite(since: started.addingTimeInterval(-1)) {
                lastDuration = Date().timeIntervalSince(t0)
                return .saved
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return .saveItemNotFound("clicked Save chat (\(method)) but Zoom did not write the chat file")
    }

    /// Where Zoom saves chats; used only to confirm that a save happened.
    var sourceRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Zoom")
    private(set) var lastMethod: String?
    /// Seconds from pressing More to Zoom having written the file, for the last successful save.
    private(set) var lastDuration: TimeInterval?

    private func newestChatWrite(since: Date) -> Bool {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(atPath: sourceRoot.path)) ?? []).sorted(by: >).prefix(15)
        for d in dirs {
            for name in ["meeting_saved_new_chat.txt", "meeting_saved_chat.txt"] {
                let u = sourceRoot.appendingPathComponent(d).appendingPathComponent(name)
                if let m = (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date, m >= since { return true }
            }
        }
        return false
    }

    /// Tries ways to activate the row — the one that worked last time first — and returns the one that worked.
    private func activate(_ item: AXUIElement, menu: AXUIElement, app: AXUIElement, pid: pid_t) -> String? {
        func menuGone() -> Bool {
            for _ in 0..<12 {
                if !AX.elements(app, kAXWindowsAttribute).contains(where: { CFEqual($0, menu) }) { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return false
        }
        var chain: [AXUIElement] = [item]
        var node = AX.parent(item)
        while let n = node, chain.count < 4, AX.role(n) != kAXTableRole {
            chain.append(n)
            node = AX.parent(n)
        }
        let row = chain.first(where: { AX.role($0) == kAXRowRole })

        var strategies: [(String, () -> Bool)] = []
        for e in chain where AX.actions(e).contains(kAXPressAction) {
            strategies.append(("press \(AX.role(e))", { AXUIElementPerformAction(e, kAXPressAction as CFString) == .success && menuGone() }))
        }
        if let row {
            strategies.append(("select row", {
                AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                return menuGone()
            }))
            strategies.append(("select row + Return", {
                AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
                for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down)?.postToPid(pid) }
                return menuGone()
            }))
        }
        if let frame = AX.frame(chain.last ?? item) {
            // A real click in the middle of the row; the pointer is put back afterwards.
            strategies.append(("click", {
                let target = CGPoint(x: frame.midX, y: frame.midY)
                let original = CGEvent(source: nil)?.location
                for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: target, mouseButton: .left)?.post(tap: .cghidEventTap)
                    usleep(15_000)
                }
                if let original { CGWarpMouseCursorPosition(original) }
                return menuGone()
            }))
        }
        if let preferred = UserDefaults.standard.string(forKey: "autoSavePreferredMethod"),
           let i = strategies.firstIndex(where: { $0.0 == preferred }) {
            strategies.insert(strategies.remove(at: i), at: 0)
        }
        for (name, run) in strategies where run() { return name }
        return nil
    }

    private static func isSaveChatItem(_ e: AXUIElement) -> Bool {
        guard AX.role(e) != kAXStaticTextRole else { return false } // prefer the row's container element
        let l = AX.label(e).lowercased()
        return l == "save chat" || l == "save the chat"
    }

    /// The "More" button belonging to the chat: in the pop-out "Meeting chat" window, or in the
    /// chat panel docked inside the meeting window (identified by its "Send" button, so the
    /// meeting toolbar's own "More" is never pressed).
    private var cachedMore: AXUIElement?

    private func findChatMoreButton(_ app: AXUIElement) -> AXUIElement? {
        if let m = cachedMore, AX.role(m) == kAXButtonRole, AX.label(m).lowercased() == "more", AX.value(m, kAXWindowAttribute) != nil {
            return m
        }
        cachedMore = nil
        let m = searchChatMoreButton(app)
        cachedMore = m
        return m
    }

    private func searchChatMoreButton(_ app: AXUIElement) -> AXUIElement? {
        let windows = AX.elements(app, kAXWindowsAttribute)
        let isMore: (AXUIElement) -> Bool = { AX.role($0) == kAXButtonRole && AX.label($0).lowercased() == "more" }

        for w in windows where AX.title(w).lowercased().contains("chat") {
            if let m = AX.first(in: w, maxDepth: 12, limit: 3000, where: isMore) { return m }
        }
        for w in windows where AX.title(w).hasPrefix("Zoom Meeting") {
            let sends = AX.find(in: w, maxDepth: 16, limit: 8000) { AX.role($0) == kAXButtonRole && AX.label($0).lowercased() == "send" }
            for send in sends {
                var node: AXUIElement? = AX.parent(send)
                for _ in 0..<6 {
                    guard let n = node else { break }
                    if let m = AX.first(in: n, maxDepth: 6, limit: 1500, where: isMore) { return m }
                    node = AX.parent(n)
                }
            }
        }
        return nil
    }

    static var diagnosticsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ZoomChatArchive/autosave-diagnostics.txt")
    }

    /// Records what Zoom exposes after "More" was pressed, so the menu structure can be inspected.
    private func writeDiagnostics(app: AXUIElement, more: AXUIElement, windowsBefore: [AXUIElement]) {
        var out = "Zoom auto-save diagnostics \(Date())\n"
        out += "More button: role=\(AX.role(more)) label=\(AX.label(more)) subrole=\((AX.value(more, kAXSubroleAttribute) as? String) ?? "")\n"
        func dump(_ e: AXUIElement, _ depth: Int, _ maxDepth: Int, _ budget: inout Int) {
            guard budget > 0 else { return }
            budget -= 1
            let sub = (AX.value(e, kAXSubroleAttribute) as? String) ?? ""
            let label = AX.label(e)
            out += String(repeating: "  ", count: depth) + "\(AX.role(e)) \(sub) “\(label.prefix(80))” \(AX.actions(e))\n"
            guard depth < maxDepth else { return }
            for c in AX.elements(e, kAXChildrenAttribute) { dump(c, depth + 1, maxDepth, &budget) }
        }
        var budget = 400
        out += "\n-- children of More button --\n"
        dump(more, 0, 6, &budget)
        let after = AX.elements(app, kAXWindowsAttribute)
        out += "\n-- windows before: \(windowsBefore.map { AX.title($0) }) --\n-- windows after: \(after.map { AX.title($0) }) --\n"
        budget = 1500
        out += "\n-- app children --\n"
        for c in AX.elements(app, kAXChildrenAttribute) where AX.role(c) != kAXWindowRole || !windowsBefore.contains(where: { CFEqual($0, c) }) {
            dump(c, 0, 10, &budget)
        }
        // also every menu / menu item / popup-ish element anywhere
        budget = 2000
        out += "\n-- menus & menu items anywhere --\n"
        for m in AX.find(in: app, maxDepth: 14, limit: 12000, where: { [kAXMenuRole, kAXMenuItemRole, "AXPopover", kAXSheetRole].contains(AX.role($0)) }) {
            dump(m, 0, 3, &budget)
        }
        // the chat window itself (menu may be drawn inside it)
        budget = 1500
        out += "\n-- chat windows --\n"
        for w in after where AX.title(w).lowercased().contains("chat") { dump(w, 0, 14, &budget) }
        try? FileManager.default.createDirectory(at: Self.diagnosticsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? out.write(to: Self.diagnosticsURL, atomically: true, encoding: .utf8)
    }

    private func dismissMenu(app: AXUIElement, pid: pid_t) {
        if let menu = AX.first(in: app, maxDepth: 9, limit: 6000, where: { AX.role($0) == kAXMenuRole }),
           AXUIElementPerformAction(menu, kAXCancelAction as CFString) == .success { return }
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)?.postToPid(pid) // Escape
        }
    }
}

/// Small Accessibility helpers.
enum AX {
    static func value(_ e: AXUIElement, _ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success ? v : nil
    }

    static func elements(_ e: AXUIElement, _ attr: String) -> [AXUIElement] {
        (value(e, attr) as? [AXUIElement]) ?? []
    }

    static func parent(_ e: AXUIElement) -> AXUIElement? {
        guard let v = value(e, kAXParentAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(e, &names) == .success ? (names as? [String]) ?? [] : []
    }

    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let p = value(e, kAXPositionAttribute), let s = value(e, kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    static func role(_ e: AXUIElement) -> String { (value(e, kAXRoleAttribute) as? String) ?? "" }
    static func title(_ e: AXUIElement) -> String { (value(e, kAXTitleAttribute) as? String) ?? "" }

    static func label(_ e: AXUIElement) -> String {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute] {
            if let s = value(e, a) as? String, !s.isEmpty { return s.trimmingCharacters(in: .whitespaces) }
        }
        return ""
    }

    /// Like `find`, but stops at the first match (much cheaper on large chat trees).
    static func first(in root: AXUIElement, maxDepth: Int, limit: Int, where match: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        while head < queue.count, head < limit {
            let (e, d) = queue[head]
            head += 1
            if match(e) { return e }
            if d < maxDepth { queue.append(contentsOf: elements(e, kAXChildrenAttribute).map { ($0, d + 1) }) }
        }
        return nil
    }

    /// Breadth-first search with depth and node limits so a huge chat list can't stall us.
    static func find(in root: AXUIElement, maxDepth: Int, limit: Int, where match: (AXUIElement) -> Bool) -> [AXUIElement] {
        var out: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while !queue.isEmpty, visited < limit {
            let (e, d) = queue.removeFirst()
            visited += 1
            if match(e) { out.append(e) }
            if d < maxDepth { queue.append(contentsOf: elements(e, kAXChildrenAttribute).map { ($0, d + 1) }) }
        }
        return out
    }
}
