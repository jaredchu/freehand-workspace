import AppKit
import FreehandCore
import SwiftUI
import UserNotifications

/// A tab enters this queue on a transition to UNREAD, not on receipt of terminal output.
/// The ordering survives title changes, unrelated status changes and sidebar filtering.
struct UnreadOrder {
    private(set) var ids: [String] = []

    private(set) var since: [String: Date] = [:]

    mutating func update(_ unread: [String], now: Date = Date()) -> [String] {
        let remaining = Set(unread)
        ids.removeAll { !remaining.contains($0) }
        let known = Set(ids)
        let added = unread.filter { !known.contains($0) }
        since = since.filter { remaining.contains($0.key) }
        for id in added { since[id] = now }
        ids.append(contentsOf: added)
        return added
    }
}

/// The controller owns the order. Only the app's instance touches the Dock, preferences or
/// Notification Center. Tests provide local sinks and never prompt for system permission.
@MainActor
final class UnreadAlerts: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    private static let preference = "FreehandWorkspace.NotifyOnUnread"
    @Published private(set) var enabled: Bool
    @Published private(set) var requesting = false
    @Published private(set) var notice: String?
    private let badge: (String?) -> Void
    private let request: (() async throws -> Bool)?
    private let remember: (Bool) -> Void
    private let deliver: (UNNotificationRequest) async throws -> Void
    private var generation = 0

    init(enabled: Bool = false, badge: @escaping (String?) -> Void = { _ in },
         request: (() async throws -> Bool)? = nil, remember: @escaping (Bool) -> Void = { _ in },
         deliver: @escaping (UNNotificationRequest) async throws -> Void = { _ in }) {
        self.enabled = enabled && request != nil
        self.badge = badge
        self.request = request
        self.remember = remember
        self.deliver = deliver
    }

    static func system() -> UnreadAlerts {
        let badge: (String?) -> Void = { NSApp?.dockTile.badgeLabel = $0 }
        // UNUserNotificationCenter.current() can raise an exception in a bare SwiftPM executable.
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.bundleIdentifier == "com.jaredchu.FreehandWorkspace",
              !CommandLine.arguments.contains("--demo") else { return UnreadAlerts(badge: badge) }
        let center = UNUserNotificationCenter.current()
        let alerts = UnreadAlerts(enabled: UserDefaults.standard.bool(forKey: preference), badge: badge,
                                  request: { try await center.requestAuthorization(options: [.alert]) },
                                  remember: { UserDefaults.standard.set($0, forKey: preference) },
                                  deliver: { try await center.add($0) })
        center.delegate = alerts
        return alerts
    }

    var available: Bool { request != nil }

    /// Called only by the menu toggle. A refusal does not affect the badge or navigation.
    func setEnabled(_ value: Bool) {
        guard let request, !requesting, value != enabled else { return }
        generation &+= 1
        notice = nil
        guard value else {
            enabled = false
            remember(false)
            return
        }
        requesting = true
        Task {
            defer { requesting = false }
            do {
                enabled = try await request()
                if !enabled { notice = "Allow alerts in System Settings → Notifications, then try again." }
                remember(enabled)
            } catch {
                notice = "Couldn’t request notifications. Try again later."
            }
        }
    }

    func showCount(_ count: Int) { badge(count == 0 ? nil : String(count)) }

    func finished(project: String, title: String) {
        guard enabled else { return }
        let content = UNMutableNotificationContent()
        content.title = "Turn finished"
        content.body = String(TextSafety.singleLine(project).prefix(60)) + " · " + String(TextSafety.singleLine(title).prefix(120))
        let notification = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        let current = generation
        Task {
            guard current == generation, enabled else { return }
            do { try await deliver(notification) }
            catch {
                guard current == generation else { return }
                setEnabled(false)
                notice = "Couldn’t send alerts. Check System Settings → Notifications."
            }
        }
    }

    /// Allow an alert about a different tab even when Workspace itself is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                             withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(.banner)
    }
}

/// Observe the tab controller directly: keyboard focus may be in a terminal or outside the sidebar.
struct UnreadCommands: Commands {
    @AppStorage(FocusMode.preference) private var focusMode = false
    @ObservedObject var controller: ResumeController
    @ObservedObject var alerts: UnreadAlerts

    var body: some Commands {
        CommandMenu("Workspace") {
            // Register here rather than beside Search (⌘F): the two SwiftUI buttons can
            // otherwise claim one another's shortcuts when the terminal has focus.
            Toggle("Focus Mode", isOn: $focusMode)
                .keyboardShortcut(FocusMode.shortcut)
            Button("Toggle Project Terminal") { controller.toggleProjectTerminal.send() }
                .keyboardShortcut("`", modifiers: .control)
                .disabled(!controller.canSwitch || controller.selected == nil)
            Button("Jump to Oldest Unread") { controller.jumpToUnread.send() }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(!controller.canSwitch || controller.activitySummary.unread == 0)
            // The same entries as the toolbar Activity control, for keyboard navigation from the menu bar.
            Menu("Activity") {
                if controller.activitySummary.isEmpty {
                    Text("Nothing is running")
                } else {
                    ActivityMenuContent(controller: controller, choose: { controller.activate.send($0) }, jump: false)
                }
            }
            .disabled(!controller.canSwitch)
            Divider()
            Toggle("Notify When Turns Finish", isOn: Binding(get: { alerts.enabled }, set: alerts.setEnabled))
                .disabled(!alerts.available || alerts.requesting)
            if !alerts.available {
                Text("Notifications require the macOS app bundle.")
            } else if let notice = alerts.notice {
                Text(notice)
            }
        }
    }
}
