import AppKit

/// Smart dictation (built for Claude and Codex, works in most apps):
///  1. Claude: presses its own "Dictate" button. Codex: uses its own Toggle Dictation shortcut (⌘⇧D).
///     Otherwise it focuses the app's message box and starts macOS Dictation from the Edit menu.
///  2. The next Return stops dictation, waits until the words have landed in the box, then presses Return to send.
/// Escape (or switching apps) cancels the Return trick and leaves dictation to macOS.
final class Dictation {
    private let toast: Toast
    private let lock = NSLock()
    private var activePid: pid_t?
    private var appButton: AXUIElement?   // the app's own dictation button, when it has one
    private var messageBox: AXUIElement?
    private var startedAt = 0.0
    private static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]

    init(toast: Toast) { self.toast = toast }

    private static let claude = "com.anthropic.claudefordesktop", codex = "com.openai.codex"
    private var codexShortcut = false   // Codex dictation runs through its own ⌘⇧D shortcut

    /// Main thread. Dictates into Claude or Codex when one is in front; from any other app it brings
    /// Claude forward first (opening it if needed), then starts dictation there.
    func startClaude() { start(bring: Self.claude, unless: [Self.claude, Self.codex]) }

    /// Main thread. Brings Codex forward (from any app, Claude included), then starts Codex's own dictation.
    func startCodex() { start(bring: Self.codex, unless: [Self.codex]) }

    private func start(bring target: String, unless keep: [String]) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        if keep.contains(app.bundleIdentifier ?? "") { return dictate(in: app) }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: target).first {
            running.activate()
            whenFront(running.processIdentifier, tries: 25)
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init()) { [self] opened, _ in
                guard let pid = opened?.processIdentifier else { return }
                DispatchQueue.main.async { self.whenFront(pid, tries: 60) }
            }
        }
    }

    private func remember(_ app: NSRunningApplication, button: AXUIElement?, box: AXUIElement?, shortcut: Bool) {
        lock.lock()
        activePid = app.processIdentifier; startedAt = ProcessInfo.processInfo.systemUptime
        appButton = button; messageBox = box; codexShortcut = shortcut
        lock.unlock()
    }

    private func dictate(in app: NSRunningApplication) {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        // Electron apps (Claude, Codex) only build their accessibility tree when asked.
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if app.bundleIdentifier == Self.codex {
            KeyboardTap.post(Key.d, flags: [.maskCommand, .maskShift])   // Codex: Toggle Dictation
            return remember(app, button: nil, box: lowestTextBox(ax)?.0, shortcut: true)
        }
        if let button = dictationButton(ax) {
            AXUIElementPerformAction(button, "AXPress" as CFString)
            return remember(app, button: button, box: lowestTextBox(ax)?.0, shortcut: false)
        }
        let delay = hasTextFocus(ax) ? 0.0 : (focusMessageBox(ax) ? 0.25 : 0.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            if hasMenuItem(ax, "Stop Dictation", press: false) { return }   // already dictating
            guard hasMenuItem(ax, "Start Dictation", press: true) else {
                toast.show("No dictation in this app")
                return
            }
            remember(app, button: nil, box: nil, shortcut: false)
        }
    }

    /// Waits (up to tries × 0.1 s) for the app to come to the front and settle, then dictates.
    private func whenFront(_ pid: pid_t, tries: Int) {
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier == pid {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { self.dictate(in: app) }
        } else if tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.whenFront(pid, tries: tries - 1) }
        }
    }

    /// Keyboard thread: Return while our dictation runs = stop, wait, send.
    func handle(_ event: CGEvent) -> Bool {
        let code = Key.code(event)
        guard code == 36 || code == 76 || code == 53, Key.modifiers(event).isEmpty, !Key.isRepeat(event) else { return false }
        lock.lock()
        let pid = activePid, button = appButton, box = messageBox, shortcut = codexShortcut
        let fresh = ProcessInfo.processInfo.systemUptime - startedAt < 600
        activePid = nil; appButton = nil; messageBox = nil; codexShortcut = false
        lock.unlock()
        guard let pid, fresh, code != 53,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        if shortcut {
            DispatchQueue.main.async { [self] in
                let last = box.flatMap { attr($0, "AXValue") as? String }
                KeyboardTap.post(Key.d, flags: [.maskCommand, .maskShift])   // stop Codex dictation
                sendWhenSettled(box, last: last)
            }
            return true
        }
        if let button {
            DispatchQueue.main.async { [self] in
                if (attr(button, "AXValue") as? Int ?? 1) != 0 { AXUIElementPerformAction(button, "AXPress" as CFString) }
                sendWhenSettled(box, last: box.flatMap { attr($0, "AXValue") as? String })
            }
            return true
        }
        DispatchQueue.main.async { [self] in
            let ax = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(ax, 0.5)
            let wasOn = hasMenuItem(ax, "Stop Dictation", press: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasOn ? 0.6 : 0)) {
                KeyboardTap.post(36, flags: [])
            }
        }
        return true
    }

    /// The app may transcribe after recording stops: wait until the words land in the message box
    /// (changed, then still for 0.6 s). If the box doesn't change in 2 s the text was already there.
    private func sendWhenSettled(_ box: AXUIElement?, last: String?, changed: Bool = false, still: Double = 0, waited: Double = 0) {
        let now = box.flatMap { attr($0, "AXValue") as? String }
        let changed = changed || now != last
        let still = now == last ? still + 0.2 : 0
        let hasText = !(now ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if box == nil || waited >= 10 || (changed && still >= 0.6 && hasText) || (!changed && waited >= 2 && hasText) {
            KeyboardTap.post(36, flags: [])
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in
            sendWhenSettled(box, last: now, changed: changed, still: still, waited: waited + 0.2)
        }
    }

    /// The app's own dictation button: Claude's "Dictate" checkbox, or a mic / voice-input button.
    private func dictationButton(_ app: AXUIElement) -> AXUIElement? {
        guard let window = attr(app, "AXFocusedWindow") ?? attr(app, "AXMainWindow") else { return nil }
        var queue = [window as! AXUIElement], seen = 0
        while !queue.isEmpty && seen < 4000 {
            let e = queue.removeFirst(); seen += 1
            if ["AXButton", "AXCheckBox"].contains(attr(e, "AXRole") as? String ?? "") {
                let label = ["AXTitle", "AXDescription", "AXHelp"].compactMap { attr(e, $0) as? String }
                    .joined(separator: " ").lowercased()
                if (label.hasPrefix("dictat") || label.contains("start dictation") || label.contains("voice input")
                    || label.contains("microphone") || label.contains("record voice") || label.contains("dictate"))
                    && !label.contains("setting") { return e }
            }
            queue += children(e)
        }
        return nil
    }

    // MARK: Accessibility helpers

    private func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(e, name as CFString, &value) == .success ? value : nil
    }

    private func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, "AXChildren") as? [AXUIElement] ?? [] }

    private func hasTextFocus(_ app: AXUIElement) -> Bool {
        guard let focused = attr(app, "AXFocusedUIElement") else { return false }
        return Self.textRoles.contains(attr(focused as! AXUIElement, "AXRole") as? String ?? "")
    }

    /// Finds a menu item whose title starts with `prefix` in any menu of the app; presses it if asked.
    private func hasMenuItem(_ app: AXUIElement, _ prefix: String, press: Bool) -> Bool {
        guard let bar = attr(app, "AXMenuBar") else { return false }
        for top in children(bar as! AXUIElement) {
            for menu in children(top) {
                for item in children(menu) where (attr(item, "AXTitle") as? String ?? "").hasPrefix(prefix) {
                    if press { AXUIElementPerformAction(item, "AXPress" as CFString) }
                    return true
                }
            }
        }
        return false
    }

    /// Focuses the lowest editable text box in the front window (the chat composer).
    private func focusMessageBox(_ app: AXUIElement) -> Bool {
        guard let (box, frame) = lowestTextBox(app) else { return false }
        AXUIElementSetAttributeValue(box, "AXFocused" as CFString, kCFBooleanTrue)
        if !hasTextFocus(app) {   // some web views ignore AXFocused: click it, then put the pointer back
            let back = CGEvent(source: nil)?.location ?? .zero
            let point = CGPoint(x: frame.midX, y: frame.midY)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let click = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
                click?.setIntegerValueField(.eventSourceUserData, value: KeyboardTap.syntheticMarker)
                click?.post(tap: .cghidEventTap)
            }
            CGWarpMouseCursorPosition(back)
        }
        return true
    }

    /// The lowest wide text box in the front window: the chat composer.
    private func lowestTextBox(_ app: AXUIElement) -> (AXUIElement, CGRect)? {
        guard let window = attr(app, "AXFocusedWindow") ?? attr(app, "AXMainWindow") else { return nil }
        var queue = [window as! AXUIElement], best: (AXUIElement, CGRect)?, seen = 0
        while !queue.isEmpty && seen < 4000 {
            let e = queue.removeFirst(); seen += 1
            if Self.textRoles.contains(attr(e, "AXRole") as? String ?? ""), let frame = frame(of: e),
               frame.width > 100, best == nil || frame.maxY > best!.1.maxY {
                best = (e, frame)
            }
            queue += children(e)
        }
        return best
    }

    private func frame(of e: AXUIElement) -> CGRect? {
        guard let p = attr(e, "AXPosition"), let s = attr(e, "AXSize") else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }
}
