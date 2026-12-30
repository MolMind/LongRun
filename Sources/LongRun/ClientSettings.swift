import AppKit
import ServiceManagement
import UserNotifications

extension UNAuthorizationStatus {
    var allowsNotifications: Bool { self == .authorized || self == .provisional }
}

@MainActor protocol SettingsAccess: AnyObject {
    var loginStatus: SMAppService.Status { get }
    func setLogin(_ enabled: Bool) async throws
    func openLoginSettings()
    var notificationsMuted: Bool { get set }
    func authorization() async -> UNAuthorizationStatus
    func requestNotifications() async throws -> Bool
    func openNotificationSettings()
}

final class MacSettings: SettingsAccess {
    // Previously authorized installations keep receiving notifications until explicitly muted.
    private nonisolated static let muteKey = "LongRun.notificationsMuted"
    nonisolated static var muted: Bool { UserDefaults.standard.bool(forKey: muteKey) }

    var loginStatus: SMAppService.Status { SMAppService.mainApp.status }

    func setLogin(_ enabled: Bool) async throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try await SMAppService.mainApp.unregister()
        }
    }

    func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    var notificationsMuted: Bool {
        get { Self.muted }
        set { UserDefaults.standard.set(newValue, forKey: Self.muteKey) }
    }

    func authorization() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func requestNotifications() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
    }

    func openNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.molmind.LongRun") {
            NSWorkspace.shared.open(url)
        }
    }
}

extension PanelModel {
    func refreshSettings() {
        guard let systemSettings else { return }
        if !changingSettings.contains(.launchAtLogin) { launchAtLogin = systemSettings.loginStatus == .enabled }
        guard !changingSettings.contains(.notify) else { return }
        notificationRead?.cancel()
        notificationRead = Task { [weak self] in
            let status = await systemSettings.authorization()
            guard !Task.isCancelled else { return }
            self?.notificationsEnabled = status.allowsNotifications && !systemSettings.notificationsMuted
        }
    }

    @discardableResult func setSetting(_ action: OperationTip, enabled: Bool) -> Task<Void, Never>? {
        guard operationMenu == .more, current == .home, busy == nil,
            action.isSwitch, !changingSettings.contains(action)
        else { return nil }
        guard let systemSettings else {
            guard demo else { flash("请在安装的 LongRun 应用中更改设置。"); return nil }
            if action == .launchAtLogin { launchAtLogin = enabled } else { notificationsEnabled = enabled }
            return nil
        }
        changingSettings.insert(action)
        if action == .notify { notificationRead?.cancel() }
        return Task {
            defer { changingSettings.remove(action) }
            if action == .launchAtLogin {
                await setLogin(enabled, using: systemSettings)
            } else {
                await setNotifications(enabled, using: systemSettings)
            }
        }
    }

    private func setLogin(_ enabled: Bool, using system: any SettingsAccess) async {
        let initial = system.loginStatus
        if (initial == .enabled) != enabled && initial != .requiresApproval {
            // Registration can report an error while waiting for system approval.
            // Always use the resulting system state to decide what the user sees.
            try? await system.setLogin(enabled)
        }
        let status = system.loginStatus
        launchAtLogin = status == .enabled
        if enabled && status == .requiresApproval {
            flash("请在系统设置的登录项中允许 LongRun 自启。")
            system.openLoginSettings()
        } else if launchAtLogin != enabled {
            flash("无法更改开机自启，请检查系统设置中的登录项。")
        }
    }

    private func setNotifications(_ enabled: Bool, using system: any SettingsAccess) async {
        guard enabled else {
            system.notificationsMuted = true
            notificationsEnabled = false
            return
        }
        let status = await system.authorization()
        if status == .notDetermined {
            do {
                guard try await system.requestNotifications() else {
                    flash("通知已关闭，可在系统设置中允许 LongRun 发送通知。")
                    return
                }
            } catch {
                flash("无法开启通知，请检查系统设置。")
                return
            }
        }
        system.notificationsMuted = false
        notificationsEnabled = await system.authorization().allowsNotifications
        if !notificationsEnabled {
            flash("请在系统设置的通知中允许 LongRun 发送通知。")
            system.openNotificationSettings()
        }
    }
}
