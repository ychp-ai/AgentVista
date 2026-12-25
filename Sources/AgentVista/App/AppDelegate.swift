import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store: DashboardStore
    let updateService: AppUpdateService
    lazy var usageReminderController = UsageReminderController(store: store)

    private let isRunningTests: Bool
    private var statusItemController: StatusItemController?
    private var openDashboardAction: (() -> Void)?
    private var openSettingsAction: (() -> Void)?

    override init() {
        isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        if !isRunningTests {
            AppIdentityMigration.migratePreferences()
        }
        updateService = AppUpdateService()
        store = isRunningTests ? DashboardStore.testHost() : DashboardStore.live()
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        AppTooltipConfiguration.apply()
        UNUserNotificationCenter.current().delegate = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !isRunningTests else { return }
        NSApp.setActivationPolicy(.regular)
        statusItemController = StatusItemController(
            store: store,
            updateService: updateService,
            onOpenDashboard: { [weak self] in self?.openDashboard() },
            onOpenSettings: { [weak self] in self?.openSettings() }
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(timeDidChange), name: NSWorkspace.didWakeNotification, object: nil
        )
        for name in [NSNotification.Name.NSSystemTimeZoneDidChange, .NSSystemClockDidChange, .NSCalendarDayChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(timeDidChange), name: name, object: nil)
        }
        usageReminderController.start()
        updateService.start()
    }

    @objc private nonisolated func timeDidChange(_ notification: Notification) {
        Task { @MainActor [weak self] in self?.store.timeDidChange() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        usageReminderController.applicationDidBecomeActive()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func updateSceneActions(
        openDashboard: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) {
        openDashboardAction = openDashboard
        openSettingsAction = openSettings
    }

    private func openDashboard() {
        if let openDashboardAction {
            openDashboardAction()
            return
        }
        NSApp.windows.first { $0.title == "AgentVista" }?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openSettings() {
        if let openSettingsAction {
            openSettingsAction()
            return
        }
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        guard notification.request.content.categoryIdentifier
                == UsageReminderNotification.categoryIdentifier else {
            completionHandler([])
            return
        }
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let request = response.notification.request
        let isUsageReminder = request.content.categoryIdentifier
            == UsageReminderNotification.categoryIdentifier
            || request.identifier.hasPrefix(UsageReminderNotification.identifierPrefix)
        completionHandler()
        guard isUsageReminder else { return }
        Task { @MainActor [weak self] in
            self?.openDashboard()
        }
    }
}
