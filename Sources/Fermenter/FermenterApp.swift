import AppKit
import SwiftUI

@main
struct FermenterApp: App {
    @StateObject private var manager = BrewServiceManager()
    @Environment(\.openWindow) private var openWindow

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        Window("Fermenter Dashboard", id: "dashboard") {
            DashboardView(manager: manager)
                .onReceive(
                    NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)
                ) { notification in
                    if let window = notification.object as? NSWindow {
                        if window.title == "Fermenter Dashboard" {
                            NSApplication.shared.setActivationPolicy(.accessory)
                        }
                    }
                }
        }
        .defaultPosition(.center)
        .defaultSize(width: 900, height: 600)

        MenuBarExtra {
            MenuBarView(manager: manager) {
                openWindow(id: "dashboard")

                NSApplication.shared.setActivationPolicy(.regular)
                if #available(macOS 14.0, *) {
                    NSApplication.shared.activate()
                } else {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
            }
        } label: {
            Image(
                systemName: manager.hasErrorService ? "exclamationmark.triangle.fill" : "leaf.fill"
            )
            .symbolRenderingMode(.palette)
            .foregroundStyle(manager.hasErrorService ? .red : .green)
        }
        .menuBarExtraStyle(.window)
    }
}
