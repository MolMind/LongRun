import ServiceManagement
import UserNotifications

extension PanelReview {
    @MainActor private final class TestSettings: SettingsAccess {
        var loginStatus = SMAppService.Status.notRegistered
        var notificationsMuted = false
        var permission = UNAuthorizationStatus.notDetermined
        var requests = 0
        var loginSettingsOpened = false
        var notificationSettingsOpened = false

        func setLogin(_ enabled: Bool) async throws {
            loginStatus = enabled ? .enabled : .notRegistered
        }
        func openLoginSettings() { loginSettingsOpened = true }
        func authorization() async -> UNAuthorizationStatus { permission }
        func requestNotifications() async throws -> Bool {
            requests += 1
            permission = .denied
            return false
        }
        func openNotificationSettings() { notificationSettingsOpened = true }
    }

    static func checkSettings() async throws {
        let panel = try PanelModel(demo: true)
        let settings = TestSettings()
        panel.systemSettings = settings
        panel.operationMenu = .more
        await panel.notificationRead?.value
        guard !panel.notificationsEnabled, !panel.launchAtLogin, settings.requests == 0 else {
            throw Failure("opening settings should not request access")
        }
        await panel.setSetting(.launchAtLogin, enabled: true)?.value
        guard panel.launchAtLogin, settings.loginStatus == .enabled else { throw Failure("register at login") }
        await panel.setSetting(.launchAtLogin, enabled: false)?.value
        guard !panel.launchAtLogin, settings.loginStatus == .notRegistered else { throw Failure("unregister at login") }
        settings.loginStatus = .requiresApproval
        await panel.setSetting(.launchAtLogin, enabled: true)?.value
        guard !panel.launchAtLogin, settings.loginSettingsOpened else { throw Failure("pending login approval") }
        let request = panel.setSetting(.notify, enabled: true)
        guard panel.setSetting(.notify, enabled: true) == nil else { throw Failure("duplicate notification request") }
        await request?.value
        guard !panel.notificationsEnabled, settings.requests == 1, !settings.notificationSettingsOpened else {
            throw Failure("notification consent rejection")
        }
        await panel.setSetting(.notify, enabled: true)?.value
        guard !panel.notificationsEnabled, settings.requests == 1, settings.notificationSettingsOpened else {
            throw Failure("notification permission denied in System Settings")
        }
        settings.loginStatus = .enabled
        settings.permission = .authorized
        panel.refreshSettings()
        await panel.notificationRead?.value
        guard panel.notificationsEnabled && panel.launchAtLogin else { throw Failure("refresh after system approval") }
        panel.refreshSettings()
        await panel.setSetting(.notify, enabled: false)?.value
        await panel.notificationRead?.value
        panel.operationMenu = nil
        panel.operationMenu = .more
        await panel.notificationRead?.value
        guard settings.notificationsMuted, !panel.notificationsEnabled else { throw Failure("notification mute") }
        await panel.setSetting(.notify, enabled: true)?.value
        guard panel.notificationsEnabled, !settings.notificationsMuted, settings.requests == 1 else {
            throw Failure("restore notifications without a second prompt")
        }

        typealias Phase = ClientUpdate.Phase
        guard !Phase.idle.showsCard(required: false), !Phase.checking.showsCard(required: false),
              Phase.checking.showsCard(required: true),
              [Phase.downloading(0), .verifying, .ready, .installing, .failed("download")].allSatisfy({
                  $0.showsCard(required: false)
              }) else { throw Failure("update card visibility") }
        print("PASS settings consent, external changes, mute, login approval and quiet update checks")
    }
}
