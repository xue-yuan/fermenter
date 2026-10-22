import AppKit
import SwiftUI

@main
struct FermenterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var manager: BrewServiceManager
    @State private var editor: ConfigEditorModel

    init() {
        let manager = BrewServiceManager()
        _manager = State(initialValue: manager)
        let editor = ConfigEditorModel()
        _editor = State(initialValue: editor)
        AppRouter.shared.configEditor = editor

        let showDashboard = UserDefaults.standard.object(forKey: SettingsKey.showDashboardOnLaunch) as? Bool ?? true
        NSApplication.shared.setActivationPolicy(showDashboard ? .regular : .accessory)

        let notifier = ServiceNotifier.shared
        notifier.activate()
        notifier.onOpenService = { name in AppRouter.shared.showDashboard(selecting: name) }
        manager.notifier = notifier
        if UserDefaults.standard.bool(forKey: SettingsKey.notificationsEnabled) {
            Task { await notifier.requestAuthorization() }
        }

        manager.startMonitoring()
    }

    var body: some Scene {
        Window("Fermenter", id: "dashboard") {
            DashboardView(manager: manager, editor: editor)
        }
        .defaultPosition(.center)
        .defaultSize(width: 1000, height: 640)
        .commands {
            ServiceCommands(manager: manager)
        }

        MenuBarExtra {
            MenuBarView(manager: manager)
        } label: {
            MenuBarLabel(manager: manager)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(manager: manager)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { AppRouter.shared.showDashboard() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let editor = AppRouter.shared.configEditor, editor.isDirty else { return .terminateNow }

        let fileName = (editor.selectedPath as NSString?)?.lastPathComponent ?? "the configuration"
        let alert = NSAlert()
        alert.messageText = "Save changes to \(fileName) before quitting?"
        alert.informativeText = "Your edits to the \(editor.serviceName ?? "service") configuration will be lost if you don't save them."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don't Save")
        NSApp.activate()

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task { @MainActor in
                let saved = await editor.save()
                if !saved {
                    AppRouter.shared.showDashboard(selecting: editor.serviceName)
                }
                NSApp.reply(toApplicationShouldTerminate: saved)
            }
            return .terminateLater
        case .alertThirdButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}

struct MenuBarLabel: View {
    let manager: BrewServiceManager
    @AppStorage(SettingsKey.showRunningCount) private var showRunningCount = true
    @Environment(\.openWindow) private var openWindow

    private static let failureIcon: NSImage = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
        let image =
            NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "A service failed")?
            .withSymbolConfiguration(configuration) ?? NSImage()
        image.isTemplate = false
        return image
    }()

    var body: some View {
        HStack(spacing: 3) {
            if manager.hasErrorService {
                Image(nsImage: Self.failureIcon)
            } else {
                Image(systemName: "leaf.fill")
            }
            if showRunningCount, manager.runningCount > 0 {
                Text("\(manager.runningCount)")
                    .monospacedDigit()
            }
        }
        .onAppear { AppRouter.shared.register(openWindow: openWindow) }
        .accessibilityLabel(
            manager.hasErrorService
                ? "Fermenter: a service has failed"
                : "Fermenter: \(manager.runningCount) services running")
    }
}

struct ServiceCommands: Commands {
    let manager: BrewServiceManager

    var body: some Commands {
        CommandMenu("Services") {
            Button("Refresh") {
                Task { await manager.refreshServices() }
            }
            .keyboardShortcut("r", modifiers: .command)

            Divider()

            Button("Start All") {
                Task { await manager.startAll() }
            }
            Button("Stop All") {
                Task { await manager.stopAll() }
            }
        }
    }
}
