import AppKit
import SwiftUI

@main
struct EngineSoundApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Engine Sound", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 1180, idealWidth: 1320, minHeight: 800, idealHeight: 880)
                .preferredColorScheme(.dark)
                .onAppear { model.start() }
        }
        .defaultSize(width: 1320, height: 880)
        .windowResizability(.contentMinSize)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

/// Makes the app a regular foreground app even when it is run as a bare executable, without a bundle.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate()
        DispatchQueue.main.async {
            guard let window = NSApp.windows.first(where: { $0.canBecomeKey }) else { return }
            window.orderFrontRegardless()
            window.makeKey()
        }
        // Started from a shell, the request above is one the system may turn down, leaving the window without the keyboard.
        // Ask again in the older way that it does not turn down.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard !NSApp.isActive else { return }
            NSRunningApplication.current.activate(options: [.activateAllWindows, Self.ignoringOtherApps])
            NSApp.windows.first(where: { $0.canBecomeKey })?.makeKeyAndOrderFront(nil)
        }
    }

    /// `activateIgnoringOtherApps`, written by its value because the name is deprecated.
    private static let ignoringOtherApps = NSApplication.ActivationOptions(rawValue: 1 << 1)

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
