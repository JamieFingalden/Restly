import AppKit
import Foundation

@MainActor
final class AppEnvironment: ObservableObject {
    let settings: ReminderSettings
    let reminderManager: ReminderManager
    let pomodoroManager: PomodoroManager
    let launchAtLoginManager: LaunchAtLoginManager
    let settingsWindowController: SettingsWindowController
    let statusBarController: StatusBarController
    private var menuPreviewWindowController: MenuPreviewWindowController?

    init() {
        // 黑匣子分隔行：日志跨启动追加，靠它分段，并记下这次跑的是
        // 哪个构建（「哪个实例」的悬案靠它终结）。
        DebugEventLog.shared.logLaunchSeparator()
        let arguments = ProcessInfo.processInfo.arguments
        let settings = ReminderSettings()
        let screenStateMonitor = ScreenStateMonitor()
        let toastManager = ToastManager()
        let overlayController = EyeRestOverlayController()
        let screenLockManager = ScreenLockManager()

        let reminderManager = ReminderManager(
            settings: settings,
            toastManager: toastManager,
            overlayController: overlayController,
            screenLockManager: screenLockManager
        )
        // 联动快捷指令的名字跟着设置走：用户指认自己已有的指令，
        // bridge 每次 run / 检测都现取，改完即生效。
        let focusModeBridge = FocusModeBridge(namesProvider: { [weak settings] in
            guard let settings else {
                return .init(on: FocusModeBridge.defaultOnShortcutName, off: FocusModeBridge.defaultOffShortcutName)
            }
            return .init(
                on: settings.resolvedFocusLinkOnName,
                off: settings.resolvedFocusLinkOffName
            )
        })
        let pomodoroManager = PomodoroManager(
            settings: settings,
            toastManager: toastManager,
            focusModeBridge: focusModeBridge
        )
        // 熔断在安装成功/重检就绪时复位：正在计时的这段专注要补上
        // 开启指令，别等下一次流转。
        focusModeBridge.onMissingCleared = { [weak pomodoroManager] in
            pomodoroManager?.syncFocusLinkage()
        }
        // 生效名字对变化（改指认后检测就绪）：旧对关、新对开的转场。
        focusModeBridge.onAppliedNamesChanged = { [weak pomodoroManager] oldNames in
            pomodoroManager?.handleAppliedNamesTransition(from: oldNames)
        }

        // ScreenStateMonitor 的回调是一次性闭包属性，订阅者不止一个之后
        // 在组合根统一接线、fan-out 给两个 manager。
        screenStateMonitor.onUnavailable = { [weak reminderManager, weak pomodoroManager] in
            reminderManager?.handleScreenUnavailable()
            pomodoroManager?.screenDidBecomeUnavailable()
        }
        screenStateMonitor.onAvailable = { [weak reminderManager, weak pomodoroManager] lockedDuration in
            reminderManager?.handleScreenAvailable(after: lockedDuration)
            pomodoroManager?.screenDidBecomeAvailable(after: lockedDuration)
        }
        screenStateMonitor.start()

        let launchAtLoginManager = LaunchAtLoginManager()
        let settingsWindowController = SettingsWindowController(
            settings: settings,
            manager: reminderManager,
            launchAtLoginManager: launchAtLoginManager,
            focusModeBridge: focusModeBridge
        )
        // 联动失效 Toast 的「重新创建」把设置窗口带上来。
        pomodoroManager.onRequestOpenSettings = { [weak settingsWindowController] in
            settingsWindowController?.show()
        }

        let statusBarController = StatusBarController(
            settings: settings,
            reminderManager: reminderManager,
            pomodoroManager: pomodoroManager,
            settingsWindowController: settingsWindowController
        )

        self.settings = settings
        self.reminderManager = reminderManager
        self.pomodoroManager = pomodoroManager
        self.launchAtLoginManager = launchAtLoginManager
        self.settingsWindowController = settingsWindowController
        self.statusBarController = statusBarController

        if arguments.contains("--show-settings") {
            settingsWindowController.perform(#selector(SettingsWindowController.show), with: nil, afterDelay: 1)
        }
        if arguments.contains("--show-menu-preview") {
            let preview = MenuPreviewWindowController(
                manager: reminderManager,
                pomodoroManager: pomodoroManager,
                settingsWindowController: settingsWindowController
            )
            menuPreviewWindowController = preview
            preview.perform(#selector(MenuPreviewWindowController.show), with: nil, afterDelay: 1)
        }
        if arguments.contains("--show-water-preview") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                toastManager.show(
                    .water,
                    intervalMinutes: settings.waterIntervalMinutes,
                    autoDismiss: settings.autoDismissHealthToasts
                )
            }
        }
        if arguments.contains("--show-stand-preview") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                toastManager.show(
                    .stand,
                    intervalMinutes: settings.standIntervalMinutes,
                    autoDismiss: settings.autoDismissHealthToasts
                )
            }
        }
        if arguments.contains("--show-pomodoro-preview") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                toastManager.showPomodoroToast(PomodoroToastRequest(
                    title: "专注完成",
                    subtitle: "休息一下，短休息 5 分钟",
                    systemImage: PomodoroSession.Phase.shortBreak.systemImage,
                    primaryTitle: "开始短休息",
                    primaryAction: {},
                    secondaryTitle: "跳过休息",
                    secondaryAction: {}
                ))
            }
        }
        if arguments.contains("--open-menu") {
            // 打开真实的菜单栏菜单用于调试/截图 —— 给窗口服务留一小拍完成布局。
            Task { @MainActor [weak statusBarController] in
                try? await Task.sleep(for: .seconds(0.5))
                _ = statusBarController?.openMenu()
            }
        }
    }
}
