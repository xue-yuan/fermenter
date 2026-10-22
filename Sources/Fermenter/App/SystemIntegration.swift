import AppKit
import Observation
import ServiceManagement
import SwiftUI
import UserNotifications

enum AppBundle {
    static var isPackaged: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }
}

@MainActor
final class ServiceNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ServiceNotifier()

    var onOpenService: ((String) -> Void)?

    func activate() {
        guard AppBundle.isPackaged else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    @discardableResult
    func requestAuthorization() async -> Bool {
        guard AppBundle.isPackaged else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]))
            ?? false
    }

    func post(title: String, body: String, serviceName: String) {
        guard AppBundle.isPackaged else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["service": serviceName]
        let request = UNNotificationRequest(
            identifier: "service-\(serviceName)-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let name = response.notification.request.content.userInfo["service"] as? String
        await MainActor.run {
            if let name { self.onOpenService?(name) }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

enum LoginItem {
    static var isSupported: Bool { AppBundle.isPackaged }

    static var status: SMAppService.Status { SMAppService.mainApp.status }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

struct WindowEditedMarker: NSViewRepresentable {
    let isEdited: Bool

    final class MarkerView: NSView {
        var isEdited = false {
            didSet { window?.isDocumentEdited = isEdited }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isDocumentEdited = isEdited
        }
    }

    func makeNSView(context: Context) -> MarkerView { MarkerView() }

    func updateNSView(_ nsView: MarkerView, context: Context) {
        nsView.isEdited = isEdited
    }
}

@MainActor
@Observable
final class AppRouter {
    static let shared = AppRouter()

    var requestedServiceName: String?

    @ObservationIgnored var openDashboardWindow: (() -> Void)?
    @ObservationIgnored var configEditor: ConfigEditorModel?
    @ObservationIgnored var didHandleLaunch = false
    @ObservationIgnored private var openWindows: Set<String> = []

    func register(openWindow: OpenWindowAction) {
        guard openDashboardWindow == nil else { return }
        openDashboardWindow = { openWindow(id: "dashboard") }
    }

    func showDashboard(selecting name: String? = nil) {
        didHandleLaunch = true
        if let name { requestedServiceName = name }
        NSApp.setActivationPolicy(.regular)
        openDashboardWindow?()
        NSApp.activate()
    }

    func windowDidAppear(_ id: String) {
        openWindows.insert(id)
        NSApp.setActivationPolicy(.regular)
    }

    func windowDidDisappear(_ id: String) {
        openWindows.remove(id)
        if openWindows.isEmpty {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
