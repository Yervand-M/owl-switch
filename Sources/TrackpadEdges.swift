import AppKit
import os

/// The Mac's own media keys, sent as if pressed, so macOS shows its usual volume/brightness bubble.
enum MediaKey: Int {
    case soundUp = 0, soundDown = 1, brightnessUp = 2, brightnessDown = 3, mute = 7
    case playPause = 16, next = 17, previous = 18, lightUp = 21, lightDown = 22

    func press() {
        DispatchQueue.main.async {
            for down in [true, false] {
                let state = down ? 0xA : 0xB
                NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                   modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                   timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                   data1: (self.rawValue << 16) | (state << 8), data2: -1)?
                    .cgEvent?.post(tap: .cghidEventTap)
            }
        }
    }
}

/// What sliding along an edge does (chosen in the menu). Up / right = more or next.
enum EdgeAction: String, CaseIterable {
    case none, volume, brightness, keyboardLight, tracks, spaces

    var title: String {
        switch self {
        case .none: "Nothing"
        case .volume: "Volume"
        case .brightness: "Screen Brightness"
        case .keyboardLight: "Keyboard Light"
        case .tracks: "Previous / Next Track"
        case .spaces: "Switch Desktop (Spaces)"
        }
    }

    /// Stepped actions repeat while the finger slides; the others fire once per swipe.
    var steps: (up: MediaKey, down: MediaKey)? {
        switch self {
        case .volume: (.soundUp, .soundDown)
        case .brightness: (.brightnessUp, .brightnessDown)
        case .keyboardLight: (.lightUp, .lightDown)
        default: nil
        }
    }

    func swipe(forward: Bool) {
        switch self {
        case .tracks: (forward ? MediaKey.next : .previous).press()
        case .spaces: DispatchQueue.main.async { KeyboardTap.post(forward ? 124 : 123, flags: .maskControl) }
        default: break
        }
    }

    static func current(_ prefKey: String) -> EdgeAction {
        EdgeAction(rawValue: UserDefaults.standard.string(forKey: prefKey) ?? "") ?? .none
    }
}

/// What a double tap in a corner of the trackpad does (chosen in the menu).
enum CornerAction: String, CaseIterable {
    case none, dictation, codexDictation, mute, playPause, showDesktop, clipboardHistory, missionControl, lockScreen

    var title: String {
        switch self {
        case .none: "Nothing"
        case .dictation: "Claude Dictation (Return sends)"
        case .codexDictation: "Codex Dictation (Return sends)"
        case .mute: "Mute / Unmute"
        case .playPause: "Play / Pause"
        case .showDesktop: "Show Desktop"
        case .clipboardHistory: "Clipboard History"
        case .missionControl: "Mission Control"
        case .lockScreen: "Lock Screen"
        }
    }
}

/// Trackpad edges and corners: one finger sliding along an edge changes a setting, and a double tap
/// in a top corner runs an action.
///  • each edge's action is picked in the menu (defaults: right ↕ volume, left ↕ brightness,
///    top ↔ keyboard light, bottom ↔ previous / next track)
///  • double tap any corner: the action picked in the menu
/// Touches come from Apple's private MultitouchSupport framework (the one BetterTouchTool uses).
/// While a finger slides along an edge the pointer stays where it was.
final class TrackpadEdges {
    enum Zone: String { case none, left, right, top, bottom, topLeft, topRight, bottomRight, bottomLeft
        var isCorner: Bool { self == .topLeft || self == .topRight || self == .bottomRight || self == .bottomLeft }
    }
    private enum Mode { case pending, sliding, done, ignored }

    static var shared: TrackpadEdges?
    var onCorner: (CornerAction) -> Void = { _ in }

    private static let log = Logger(subsystem: "com.techcreatorslab.owlswitch", category: "trackpad")
    private static let edge = 0.07, corner = 0.12, step = 0.06, skipDistance = 0.15
    private static let tapTime = 0.3, doubleTapGap = 0.45

    private let lock = NSLock()
    private var devices: [AnyObject] = []
    private var zone = Zone.none, mode = Mode.ignored
    private var origin = CGPoint.zero, lastStep = CGPoint.zero, startTime = 0.0
    private var pointer = CGPoint.zero
    private var touching = false
    private var lastTap: (zone: Zone, time: Double)?
    private var cornerTouchTime = -10.0, cornerTouchMoved = false

    private typealias Callback = @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private static let framework = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)

    private static func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        guard let framework, let sym = dlsym(framework, name) else { return nil }
        return unsafeBitCast(sym, to: type)
    }

    /// Starts listening to the built-in and any external trackpad. Returns false if the framework is missing.
    func start() -> Bool {
        typealias CreateList = @convention(c) () -> Unmanaged<CFArray>
        typealias Register = @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
        typealias Start = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
        guard let createList = Self.symbol("MTDeviceCreateList", CreateList.self),
              let register = Self.symbol("MTRegisterContactFrameCallback", Register.self),
              let startDevice = Self.symbol("MTDeviceStart", Start.self) else { return false }
        stop()
        devices = createList().takeRetainedValue() as [AnyObject]
        for device in devices {
            let ref = Unmanaged.passUnretained(device).toOpaque()
            register(ref, { _, fingers, count, time, _ in
                TrackpadEdges.shared?.frame(fingers, Int(count), time)
                return 0
            })
            startDevice(ref, 0)
        }
        return !devices.isEmpty
    }

    /// After sleep the trackpad may stop reporting touches until it is started again.
    func stop() {
        typealias Stop = @convention(c) (UnsafeMutableRawPointer) -> Void
        guard let stopDevice = Self.symbol("MTDeviceStop", Stop.self) else { return }
        for device in devices { stopDevice(Unmanaged.passUnretained(device).toOpaque()) }
        devices.removeAll()
    }

    /// Tap-to-click turns a corner tap into a click; that click is swallowed so double-tapping a corner
    /// doesn't also double-click whatever is under the pointer. Called on the keyboard thread.
    func shouldSwallowClick() -> Bool {
        guard UserDefaults.standard.bool(forKey: Pref.trackpadEdges) else { return false }
        lock.lock(); defer { lock.unlock() }
        return !cornerTouchMoved && ProcessInfo.processInfo.systemUptime - cornerTouchTime < 0.6
    }

    // MARK: Touches (called on the multitouch thread, ~100 times a second while touched)

    private func frame(_ data: UnsafeMutableRawPointer?, _ count: Int, _ time: Double) {
        guard UserDefaults.standard.bool(forKey: Pref.trackpadEdges) else { return }
        // Finger records are 96 bytes: state at 20, normalized x/y (0–1, origin bottom-left) at 32/36.
        var fingers: [CGPoint] = []
        if let data {
            for i in 0..<count {
                let f = data + i * 96
                let state = f.load(fromByteOffset: 20, as: Int32.self)
                if state == 4 || state == 5 {
                    fingers.append(CGPoint(x: Double(f.load(fromByteOffset: 32, as: Float.self)),
                                           y: Double(f.load(fromByteOffset: 36, as: Float.self))))
                }
            }
        }
        lock.lock(); defer { lock.unlock() }
        if fingers.count == 1 {
            touching ? moved(fingers[0], time) : began(fingers[0], time)
        } else if touching {
            fingers.isEmpty ? ended(time) : cancel()   // a second finger means a normal gesture
        }
    }

    private func began(_ p: CGPoint, _ time: Double) {
        touching = true
        origin = p; lastStep = p; startTime = time
        zone = Self.zone(of: p)
        mode = zone == .none || (!zone.isCorner && edgeAction == .none) ? .ignored : .pending
        pointer = CGEvent(source: nil)?.location ?? .zero
        if zone.isCorner {
            cornerTouchTime = ProcessInfo.processInfo.systemUptime
            cornerTouchMoved = false
        }
    }

    private func moved(_ p: CGPoint, _ time: Double) {
        let dx = p.x - origin.x, dy = p.y - origin.y
        switch (mode, zone) {
        case (.pending, .left), (.pending, .right):
            if abs(dy) > 0.02 && abs(dy) > 1.5 * abs(dx) { slide() } else if abs(dx) > 0.04 { mode = .ignored }
        case (.pending, .top), (.pending, .bottom):
            if abs(dx) > 0.02 && abs(dx) > 1.5 * abs(dy) { slide() } else if abs(dy) > 0.04 { mode = .ignored }
        case (.pending, .topLeft), (.pending, .topRight), (.pending, .bottomRight), (.pending, .bottomLeft):
            if hypot(dx, dy) > 0.03 { mode = .ignored; cornerTouchMoved = true }
        default:
            break
        }
        guard mode == .sliding || mode == .done else { return }
        CGWarpMouseCursorPosition(pointer)   // the pointer stays put while the finger slides
        guard mode == .sliding else { return }

        let action = edgeAction
        let vertical = zone == .left || zone == .right
        if let keys = action.steps {
            steps(vertical ? p.y - lastStep.y : p.x - lastStep.x, vertical ? \.y : \.x, up: keys.up, down: keys.down)
        } else if abs(vertical ? dy : dx) > Self.skipDistance {
            let forward = (vertical ? dy : dx) > 0
            action.swipe(forward: forward)
            Self.log.notice("\(self.zone.rawValue, privacy: .public) edge swipe → \(action.rawValue, privacy: .public) \(forward ? "forward" : "back", privacy: .public)")
            mode = .done
        }
    }

    private var edgeAction: EdgeAction {
        switch zone {
        case .left: .current(Pref.edgeLeft)
        case .right: .current(Pref.edgeRight)
        case .top: .current(Pref.edgeTop)
        case .bottom: .current(Pref.edgeBottom)
        default: .none
        }
    }

    private func slide() {
        mode = .sliding
        Self.log.notice("slide on \(self.zone.rawValue, privacy: .public) edge")
    }

    /// One media key press per `step` of finger travel along the edge.
    private func steps(_ delta: Double, _ axis: WritableKeyPath<CGPoint, CGFloat>, up: MediaKey, down: MediaKey) {
        var delta = delta
        while abs(delta) >= Self.step {
            (delta > 0 ? up : down).press()
            let move = delta > 0 ? Self.step : -Self.step
            lastStep[keyPath: axis] += move
            delta -= move
        }
    }

    private func ended(_ time: Double) {
        if zone.isCorner && mode == .pending && time - startTime < Self.tapTime {
            if let last = lastTap, last.zone == zone, time - last.time < Self.doubleTapGap {
                lastTap = nil
                let key = zone == .topLeft ? Pref.cornerTopLeft
                    : zone == .topRight ? Pref.cornerTopRight
                    : zone == .bottomRight ? Pref.cornerBottomRight : Pref.cornerBottomLeft
                let action = CornerAction(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .none
                Self.log.notice("double tap \(self.zone.rawValue, privacy: .public) → \(action.rawValue, privacy: .public)")
                DispatchQueue.main.async { self.onCorner(action) }
            } else {
                lastTap = (zone, time)
            }
        }
        cancel()
    }

    private func cancel() {
        touching = false
        mode = .ignored
        zone = .none
    }

    private static func zone(of p: CGPoint) -> Zone {
        if p.y > 1 - corner && p.x < corner { return .topLeft }
        if p.y > 1 - corner && p.x > 1 - corner { return .topRight }
        if p.y < corner && p.x > 1 - corner { return .bottomRight }
        if p.y < corner && p.x < corner { return .bottomLeft }
        if p.x < edge { return .left }
        if p.x > 1 - edge { return .right }
        if p.y > 1 - edge { return .top }
        if p.y < edge { return .bottom }
        return .none
    }
}
