import AppKit

/// Watches key presses in the app's windows and reports them as driving controls.
/// Held keys report once when pressed and once when released; key repeats are ignored.
@MainActor
final class KeyboardMonitor {
    enum Hold { case throttle, brake, clutch, starter }
    enum Tap { case ignition, gearUp, gearDown, neutral }

    var onHold: ((Hold, Bool) -> Void)?
    var onTap: ((Tap) -> Void)?
    var onHalfThrottle: ((Bool) -> Void)?

    private enum Action { case hold(Hold), tap(Tap) }
    private var monitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var held: [UInt16: Hold] = [:]

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            let swallow = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return swallow ? nil : event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseAll() }
        }
    }

    /// Returns true when the event was a driving control and should go no further.
    private func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .flagsChanged:
            onHalfThrottle?(event.modifierFlags.contains(.shift))
            return false
        case .keyDown:
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  !(NSApp.keyWindow?.firstResponder is NSTextView),
                  let action = Self.action(for: event) else { return false }
            if event.isARepeat { return true }
            switch action {
            case .hold(let hold):
                held[event.keyCode] = hold
                onHold?(hold, true)
            case .tap(let tap):
                onTap?(tap)
            }
            return true
        case .keyUp:
            guard let hold = held.removeValue(forKey: event.keyCode) else { return Self.action(for: event) != nil }
            if !held.values.contains(hold) { onHold?(hold, false) }
            return true
        default:
            return false
        }
    }

    /// Keys still down when the app loses focus never send their key-up here.
    private func releaseAll() {
        for hold in Set(held.values) { onHold?(hold, false) }
        held.removeAll()
        onHalfThrottle?(false)
    }

    private static func action(for event: NSEvent) -> Action? {
        switch event.keyCode {
        case 126: return .hold(.throttle)   // up arrow
        case 125: return .hold(.brake)      // down arrow
        case 124: return .tap(.gearUp)      // right arrow
        case 123: return .tap(.gearDown)    // left arrow
        case 49: return .hold(.clutch)      // space
        default: break
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "w": return .hold(.throttle)
        case "b": return .hold(.brake)
        case "s": return .hold(.starter)
        case "i": return .tap(.ignition)
        case "e": return .tap(.gearUp)
        case "q": return .tap(.gearDown)
        case "n": return .tap(.neutral)
        default: return nil
        }
    }
}
