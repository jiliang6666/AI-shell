import AppKit
import UserNotifications

@MainActor
protocol CompletionNotificationAuthorizationProviding {
    func currentAuthorization() async -> Bool?
    func requestAuthorization() async -> Bool
}

@MainActor
struct SystemCompletionNotificationAuthorization: CompletionNotificationAuthorizationProviding {
    func currentAuthorization() async -> Bool? {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            return nil
        @unknown default:
            return false
        }
    }

    func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        } catch {
            return false
        }
    }
}

@MainActor
final class CompletionNotificationAuthorization {
    private let provider: any CompletionNotificationAuthorizationProviding
    private var requestTask: Task<Bool, Never>?

    init(provider: any CompletionNotificationAuthorizationProviding) {
        self.provider = provider
    }

    func isAuthorized() async -> Bool {
        if let current = await provider.currentAuthorization() {
            return current
        }
        if let requestTask {
            return await requestTask.value
        }
        let task = Task { await provider.requestAuthorization() }
        requestTask = task
        let granted = await task.value
        requestTask = nil
        return granted
    }
}

@MainActor
final class CompletionNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = CompletionNotifier()

    private let authorization: CompletionNotificationAuthorization

    override convenience init() {
        self.init(authorization: CompletionNotificationAuthorization(provider: SystemCompletionNotificationAuthorization()))
    }

    init(authorization: CompletionNotificationAuthorization) {
        self.authorization = authorization
        super.init()
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func notify(title: String, body: String, identifier: String = UUID().uuidString) {
        guard AppPreferences.load().completionNotificationsEnabled else { return }
        guard !NSApp.isActive else { return }

        NSApp.requestUserAttention(.informationalRequest)

        guard Bundle.main.bundleIdentifier != nil else { return }
        Task { @MainActor in
            guard await authorization.isAuthorized() else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: nil
            )
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                NSLog("SwiftTerminal: could not deliver completion notification: %@", String(describing: error))
            }
        }
    }

    func requestAuthorizationIfNeeded() {
        guard AppPreferences.load().completionNotificationsEnabled else { return }
        Task { @MainActor in
            _ = await authorization.isAuthorized()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        completionHandler()
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
