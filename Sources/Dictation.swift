import AppKit

/// Smart dictation (built for Claude and Codex, works in most apps):
///  1. If no text box has focus, it finds the app's message box (the lowest text box in the window) and focuses it.
///  2. It starts macOS Dictation from the app's own Edit menu ("Start Dictation").
///  3. The next Return stops dictation, waits for the last words to land, then presses Return to send.
/// Escape (or switching apps) cancels the Return trick and leaves dictation to macOS.
final class Dictation {
    private let toast: Toast
    private let lock = NSLock()
    private var activePid: pid_t?
    private var startedAt = 0.0
    private static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"]

    init(toast: Toast) { self.toast = toast }

    /// Main thread.
    func start() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        // Electron apps (Claude, Codex) only build their accessibility tree when asked.
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let delay = hasTextFocus(ax) ? 0.0 : (focusMessageBox(ax) ? 0.25 : 0.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            if hasMenuItem(ax, "Stop Dictation", press: false) { return }   // already dictating
            guard hasMenuItem(ax, "Start Dictation", press: true) else {
                toast.show("No dictation in this app")
                return
            }
            lock.lock(); activePid = app.processIdentifier; startedAt = ProcessInfo.processInfo.systemUptime; lock.unlock()
        }
    }

    /// Keyboard thread: Return while our dictation runs = stop, wait, send.
    func handle(_ event: CGEvent) -> Bool {
        let code = Key.code(event)
        guard code == 36 || code == 76 || code == 53, Key.modifiers(event).isEmpty, !Key.isRepeat(event) else { return false }
        lock.lock()
        let pid = activePid
        let fresh = ProcessInfo.processInfo.systemUptime - startedAt < 600
        activePid = nil
        lock.unlock()
        guard let pid, fresh, code != 53,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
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
        guard let window = attr(app, "AXFocusedWindow") ?? attr(app, "AXMainWindow") else { return false }
        var queue = [window as! AXUIElement], best: (AXUIElement, CGRect)?, seen = 0
        while !queue.isEmpty && seen < 4000 {
            let e = queue.removeFirst(); seen += 1
            if Self.textRoles.contains(attr(e, "AXRole") as? String ?? ""), let frame = frame(of: e),
               frame.width > 100, best == nil || frame.maxY > best!.1.maxY {
                best = (e, frame)
            }
            queue += children(e)
        }
        guard let (box, frame) = best else { return false }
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

    private func frame(of e: AXUIElement) -> CGRect? {
        guard let p = attr(e, "AXPosition"), let s = attr(e, "AXSize") else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }
}
