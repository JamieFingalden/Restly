import AppKit
import Combine
import Foundation

/// 菜单栏菜单某一次打开时的完整快照。原生菜单（`StatusBarController`）与
/// 调试预览窗（`MenuBarView`）共用它，文案与结构只有一处事实来源。
struct MenuBarSnapshot: Equatable {
    enum PomodoroSection: Equatable {
        case idle(summary: String)
        case running(title: String, countdown: String, phaseTitle: String)
        case paused(title: String, countdown: String, phaseTitle: String)
        case awaitingStart(phaseTitle: String)
    }

    let statusLine: String
    let pomodoro: PomodoroSection
    let reminderLines: [String]
    let isRemindersPaused: Bool

    @MainActor
    init(
        reminderManager: ReminderManager,
        pomodoroManager: PomodoroManager,
        now: Date = Date()
    ) {
        let isPaused = reminderManager.isPaused(at: now)
        isRemindersPaused = isPaused

        if isPaused {
            statusLine = "提醒已暂停"
        } else if !reminderManager.isScreenAvailable {
            statusLine = "提醒已停止"
        } else {
            statusLine = "提醒计时中"
        }

        let activeTitle: String = switch pomodoroManager.session.phase {
        case .focus: "专注"
        case .shortBreak: "短休息"
        case .longBreak: "长休息"
        case nil: "番茄钟"
        }
        let phaseTitle = pomodoroManager.session.phase?.title ?? ""

        switch pomodoroManager.session.status {
        case nil:
            pomodoro = .idle(summary: pomodoroManager.focusSummaryText)
        case .running:
            pomodoro = .running(
                title: activeTitle,
                countdown: pomodoroManager.countdownText(at: now) ?? "0:00",
                phaseTitle: phaseTitle
            )
        case .paused:
            pomodoro = .paused(
                title: activeTitle,
                countdown: pomodoroManager.countdownText(at: now) ?? "0:00",
                phaseTitle: phaseTitle
            )
        case .awaitingStart:
            pomodoro = .awaitingStart(phaseTitle: phaseTitle)
        }

        reminderLines = ReminderType.allCases.map { type in
            "\(type.title) · \(reminderManager.remainingDescription(for: type, now: now))"
        }
    }
}

/// 状态栏按钮的纯展示描述：图标、倒计时文案与辅助功能标签由它一次算清。
struct StatusButtonAppearance: Equatable {
    let symbolName: String
    let title: String?
    let isDimmed: Bool
    let accessibilityLabel: String

    static func resolve(
        isRemindersPaused: Bool,
        menuBarStatus: PomodoroManager.MenuBarStatus?,
        showsInMenuBar: Bool
    ) -> StatusButtonAppearance {
        // 无限期暂停要是没有视觉提示，用户忘了恢复就会以为程序坏了。
        let symbolName = isRemindersPaused ? "heart.slash" : "heart.fill"
        let baseLabel = isRemindersPaused ? "Restly，提醒已暂停" : "Restly"

        guard showsInMenuBar, let menuBarStatus else {
            return StatusButtonAppearance(
                symbolName: symbolName,
                title: nil,
                isDimmed: false,
                accessibilityLabel: baseLabel
            )
        }

        switch menuBarStatus {
        case .running(let text):
            return StatusButtonAppearance(
                symbolName: symbolName,
                title: text,
                isDimmed: false,
                accessibilityLabel: "\(baseLabel)，\(text)"
            )
        case .paused(let text):
            return StatusButtonAppearance(
                symbolName: symbolName,
                title: text,
                isDimmed: true,
                accessibilityLabel: "\(baseLabel)，已暂停 \(text)"
            )
        }
    }
}

/// 原生 AppKit 状态栏与菜单（`NSStatusItem` + `NSMenu`）。
///
/// 为什么不用 SwiftUI `MenuBarExtra`：菜单展开期间它会在后台悄悄增删菜单项。
/// 番茄钟计时中，每秒一次的倒计时刷新会让 SwiftUI 把标题变化的条目先
/// `removeItem` 再 `insertItem`；AppKit 的菜单实现随后把高亮底板上移一行且
/// 不再移回 —— 鼠标指着「跳过专注」，高亮和点击却落在上一行「暂停」。
/// 把标题做成不变也躲不开：提醒剩余分钟数要等下一次状态变化才刷新。
///
/// 这里的两条纪律：
/// 1. 菜单只在 `menuNeedsUpdate(_:)` 里、展开之前同步构建一次快照，
///    展开期间不增删任何条目；
/// 2. 每秒变化的倒计时只写进状态栏按钮本身，不经过菜单。
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    let statusMenu: NSMenu

    private let reminderManager: ReminderManager
    private let pomodoroManager: PomodoroManager
    private let settingsWindowController: SettingsWindowController
    private let onQuit: () -> Void
    private let statusItem: NSStatusItem?

    private var isMenuOpen = false
    private(set) var lastButtonAppearance: StatusButtonAppearance?
    private var cancellables: Set<AnyCancellable> = []

    init(
        settings: ReminderSettings,
        reminderManager: ReminderManager,
        pomodoroManager: PomodoroManager,
        settingsWindowController: SettingsWindowController,
        installStatusItem: Bool = true,
        onQuit: @escaping () -> Void = { NSApp.terminate(nil) }
    ) {
        self.reminderManager = reminderManager
        self.pomodoroManager = pomodoroManager
        self.settingsWindowController = settingsWindowController
        self.onQuit = onQuit

        let menu = NSMenu()
        menu.autoenablesItems = false
        statusMenu = menu

        if installStatusItem {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        } else {
            statusItem = nil
        }

        super.init()
        menu.delegate = self
        statusItem?.menu = menu

        // 直接消费 @Published 发出的新值：发布发生在 willSet 期间，
        // 这时回读对象属性拿到的还是旧值。
        Publishers.CombineLatest3(
            reminderManager.$pauseUntil,
            pomodoroManager.$menuBarStatus,
            settings.$pomodoroShowsInMenuBar
        )
        .sink { [weak self] pauseUntil, menuBarStatus, showsInMenuBar in
            self?.applyStatusButton(StatusButtonAppearance.resolve(
                isRemindersPaused: pauseUntil.map { $0 > Date() } ?? false,
                menuBarStatus: menuBarStatus,
                showsInMenuBar: showsInMenuBar
            ))
        }
        .store(in: &cancellables)
    }

    /// 调试参数 `--open-menu` 用：点开自家菜单。
    @discardableResult
    func openMenu() -> Bool {
        guard let button = statusItem?.button else { return false }
        button.performClick(nil)
        return true
    }

    /// 测试收尾用：从系统状态栏卸载状态项，避免测试进程残留多余图标。
    func invalidate() {
        cancellables.removeAll()
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        // 展开期间绝不重建条目：防任何重入或外部调用在 tracking 中触发 remove/insert。
        guard menu === statusMenu, !isMenuOpen else { return }
        // 先把该到点的提醒和番茄钟转段补上，菜单展示的就是补完之后的状态。
        reminderManager.refresh()
        pomodoroManager.refresh()
        populateMenu(menu, snapshot: MenuBarSnapshot(
            reminderManager: reminderManager,
            pomodoroManager: pomodoroManager
        ))
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        isMenuOpen = false
    }

    // MARK: - 菜单构建

    func populateMenu(_ menu: NSMenu, snapshot: MenuBarSnapshot) {
        menu.removeAllItems()

        menu.addItem(Self.makeInfoItem(snapshot.statusLine))
        menu.addItem(.separator())

        switch snapshot.pomodoro {
        case .idle(let summary):
            menu.addItem(Self.makeSectionHeader("番茄钟 · \(summary)"))
            menu.addItem(makeActionItem("开始专注", action: #selector(startFocus)))
        case .running(let title, let countdown, let phaseTitle):
            menu.addItem(Self.makeSectionHeader("\(title) · \(countdown)"))
            menu.addItem(makeActionItem("暂停", action: #selector(pausePomodoro)))
            menu.addItem(makeActionItem("跳过\(phaseTitle)", action: #selector(skipPomodoro)))
            menu.addItem(makeActionItem("停止番茄钟", action: #selector(stopPomodoro)))
        case .paused(let title, let countdown, let phaseTitle):
            menu.addItem(Self.makeSectionHeader("\(title) · 已暂停 · \(countdown)"))
            menu.addItem(makeActionItem("继续", action: #selector(resumePomodoro)))
            menu.addItem(makeActionItem("跳过\(phaseTitle)", action: #selector(skipPomodoro)))
            menu.addItem(makeActionItem("停止番茄钟", action: #selector(stopPomodoro)))
        case .awaitingStart(let phaseTitle):
            menu.addItem(Self.makeSectionHeader("下一阶段 · \(phaseTitle)"))
            menu.addItem(makeActionItem("开始\(phaseTitle)", action: #selector(startPendingPhase)))
            menu.addItem(makeActionItem("跳过", action: #selector(skipPomodoro)))
        }

        menu.addItem(.separator())

        menu.addItem(Self.makeSectionHeader("提醒"))
        for line in snapshot.reminderLines {
            menu.addItem(Self.makeInfoItem(line))
        }

        menu.addItem(.separator())

        let pauseItem = NSMenuItem(
            title: snapshot.isRemindersPaused ? "已暂停" : "暂停提醒",
            action: nil,
            keyEquivalent: ""
        )
        pauseItem.submenu = makePauseSubmenu(isRemindersPaused: snapshot.isRemindersPaused)
        menu.addItem(pauseItem)

        menu.addItem(makeActionItem("设置…", action: #selector(showSettingsPanel)))
        menu.addItem(.separator())
        menu.addItem(makeActionItem("退出 Restly", action: #selector(quitApp)))
    }

    private func makePauseSubmenu(isRemindersPaused: Bool) -> NSMenu {
        let submenu = NSMenu(title: isRemindersPaused ? "已暂停" : "暂停提醒")
        submenu.autoenablesItems = false

        if isRemindersPaused {
            submenu.addItem(makeActionItem("恢复提醒", action: #selector(resumeReminders)))
            submenu.addItem(.separator())
        }

        submenu.addItem(makeActionItem("暂停 30 分钟", action: #selector(pauseReminders(_:)), tag: 30))
        submenu.addItem(makeActionItem("暂停 1 小时", action: #selector(pauseReminders(_:)), tag: 60))
        submenu.addItem(makeActionItem("暂停 2 小时", action: #selector(pauseReminders(_:)), tag: 120))
        submenu.addItem(.separator())
        submenu.addItem(makeActionItem("暂停到我手动恢复", action: #selector(pauseRemindersIndefinitely)))

        return submenu
    }

    private func makeActionItem(_ title: String, action: Selector, tag: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.tag = tag
        item.isEnabled = true
        return item
    }

    private static func makeInfoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private static func makeSectionHeader(_ title: String) -> NSMenuItem {
        let item: NSMenuItem
        if #available(macOS 14.0, *) {
            item = NSMenuItem.sectionHeader(title: title)
        } else {
            item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        }
        item.isEnabled = false
        return item
    }

    // MARK: - 状态栏按钮

    private func applyStatusButton(_ appearance: StatusButtonAppearance) {
        guard appearance != lastButtonAppearance else { return }
        lastButtonAppearance = appearance

        guard let button = statusItem?.button else { return }
        let image = NSImage(
            systemSymbolName: appearance.symbolName,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        image?.isTemplate = true
        button.image = image
        button.setAccessibilityLabel(appearance.accessibilityLabel)

        guard let title = appearance.title else {
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString(string: "")
            return
        }

        var attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        ]
        if appearance.isDimmed {
            attributes[.foregroundColor] = Self.pausedTitleColor
        }
        button.imagePosition = .imageLeading
        button.attributedTitle = NSAttributedString(string: " " + title, attributes: attributes)
    }

    /// 菜单栏的深浅随壁纸而不是系统外观变化：`secondaryLabelColor` 在深蓝壁纸上
    /// 会被按浅色模式解成灰黑、几乎看不清；动态按按钮自身的 `effectiveAppearance`
    /// 取半透明白/黑，深浅壁纸下都既柔和又清晰。
    private static let pausedTitleColor = NSColor(name: nil) { appearance in
        let match = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        let isDark = match == .darkAqua || match == .vibrantDark
        return (isDark ? NSColor.white : NSColor.black).withAlphaComponent(0.65)
    }

    // MARK: - 菜单动作

    @objc private func startFocus() {
        pomodoroManager.startFocus()
    }

    @objc private func pausePomodoro() {
        pomodoroManager.pause()
    }

    @objc private func resumePomodoro() {
        pomodoroManager.resume()
    }

    @objc private func skipPomodoro() {
        pomodoroManager.skip()
    }

    @objc private func stopPomodoro() {
        pomodoroManager.stop()
    }

    @objc private func startPendingPhase() {
        pomodoroManager.startPendingPhase()
    }

    @objc private func resumeReminders() {
        reminderManager.resume()
    }

    @objc private func pauseReminders(_ sender: NSMenuItem) {
        guard sender.tag > 0 else { return }
        reminderManager.pause(for: sender.tag)
    }

    @objc private func pauseRemindersIndefinitely() {
        reminderManager.pauseIndefinitely()
    }

    /// 不叫 `openSettings`：macOS 27 会按 selector 名给该项自动塞一只孤立的齿轮图标，
    /// 把「设置…」向右顶偏一截，破坏整列左对齐。
    @objc private func showSettingsPanel() {
        settingsWindowController.show()
    }

    @objc private func quitApp() {
        onQuit()
    }
}
