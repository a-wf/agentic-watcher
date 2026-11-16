import AppKit
import SwiftUI

/// Single-process SwiftUI menu-bar app for the bounded M1 feasibility prototype.
/// No window, Dock icon, networking, persistence, IPC, or background polling.
@main
struct M1PrototypeMenuBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = MonitorModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: model)
        } label: {
            Text(model.menuBarTitle)
                .accessibilityLabel("Copilot Agents Monitoring prototype: \(model.menuBarTitle)")
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Run as a menu-bar accessory (no Dock icon, no main window). A SwiftPM
        // executable has no Info.plist, so LSUIElement cannot be used here.
        NSApp.setActivationPolicy(.accessory)
    }
}
