import AppKit
import XCTest
@testable import Restly

/// 状态栏菜单（`StatusBarController`）的回归测试。
///
/// 背景：SwiftUI `MenuBarExtra` 展开期间会因倒计时刷新而 remove+insert 菜单项，
/// 在 macOS 27 上把高亮底板顶偏一行（指着「跳过专注」，高亮和点击却落在「暂停」）。
/// 这里守住修复后的两条不变量：
/// 1. 菜单展开期间不增删条目 —— 每秒的倒计时刷新只写状态栏按钮；
/// 2. 每次打开都从现场状态重建（倒计时、提醒剩余时间、暂停态都不是旧快照）。
///
/// 「真实菜单」一组用例会在屏幕上真的弹出菜单，默认跳过；手动验证：
/// `RESTLY_MENU_TRACKING_TESTS=1 swift test --filter StatusBarControllerTests`
final class StatusBarControllerTests: XCTestCase {
    private let origin = Date(timeIntervalSinceReferenceDate: 2_000)

    private struct Fixture {
        let controller: StatusBarController
        let reminders: ReminderManager
        let pomodoro: PomodoroManager
        let settings: ReminderSettings
    }

    @MainActor
    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "StatusBarControllerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    /// 提醒从真实「现在」起算：打开菜单时没有到点的提醒，不会弹浮窗。
    @MainActor
    private func makeFixture(
        defaults: UserDefaults,
        installStatusItem: Bool = false,
        onQuit: @escaping () -> Void = {}
    ) -> Fixture {
        let settings = ReminderSettings(defaults: defaults)
        let runtime = RuntimeConfiguration(isDevelopmentMode: false, showsEyeRestOnLaunch: false)
        let reminders = ReminderManager(
            settings: settings,
            toastManager: ToastManager(),
            overlayController: EyeRestOverlayController(),
            screenLockManager: ScreenLockManager(),
            runtimeConfiguration: runtime,
            defaults: defaults
        )
        let pomodoro = PomodoroManager(
            settings: settings,
            toastManager: ToastManager(),
            runtimeConfiguration: runtime,
            defaults: defaults,
            now: origin
        )
        let controller = StatusBarController(
            settings: settings,
            reminderManager: reminders,
            pomodoroManager: pomodoro,
            settingsWindowController: SettingsWindowController(
                settings: settings,
                manager: reminders,
                launchAtLoginManager: LaunchAtLoginManager(),
                focusModeBridge: FocusModeBridge()
            ),
            installStatusItem: installStatusItem,
            onQuit: onQuit
        )
        return Fixture(controller: controller, reminders: reminders, pomodoro: pomodoro, settings: settings)
    }

    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.map(\.title)
    }

    /// 模拟 AppKit 打开菜单：tracking 之前同步调一次 `menuNeedsUpdate`。
    @MainActor
    private func open(_ menu: NSMenu, controller: StatusBarController) -> [String] {
        controller.menuNeedsUpdate(menu)
        return titles(menu)
    }

    // MARK: - 菜单结构

    @MainActor
    func testRunningFocusMenuMatchesDesign() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = makeFixture(defaults: defaults)
        let menu = fixture.controller.statusMenu

        fixture.pomodoro.startFocus()
        fixture.controller.menuNeedsUpdate(menu)

        XCTAssertEqual(titles(menu), [
            "提醒计时中", "",
            "专注 · 25:00", "暂停", "跳过专注", "停止番茄钟", "",
            "提醒", "喝水 · 45 分钟", "眼睛休息 · 30 分钟", "站起来 · 50 分钟", "",
            "暂停提醒", "设置…", "",
            "退出 Restly",
        ])
        // 信息行不可点，操作行可点；暂停时长靠 tag 传分钟数。
        XCTAssertEqual(menu.items[2].isEnabled, false)
        XCTAssertEqual(menu.items[3].isEnabled, true)
        XCTAssertEqual(menu.items[12].submenu?.items.map(\.title), [
            "暂停 30 分钟", "暂停 1 小时", "暂停 2 小时", "", "暂停到我手动恢复",
        ])
        XCTAssertEqual(menu.items[12].submenu?.items.map(\.tag), [30, 60, 120, 0, 0])
    }

    @MainActor
    func testPauseSubmenuOffersResumeOnlyWhileRemindersArePaused() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = makeFixture(defaults: defaults)
        let menu = fixture.controller.statusMenu

        fixture.pomodoro.startFocus()
        fixture.reminders.pause(for: 30)
        let paused = open(menu, controller: fixture.controller)
        XCTAssertEqual(paused[0], "提醒已暂停")
        XCTAssertEqual(paused[8...10], ["喝水 · 已暂停", "眼睛休息 · 已暂停", "站起来 · 已暂停"])
        let pauseItem = menu.items.first { $0.hasSubmenu }
        XCTAssertEqual(pauseItem?.title, "已暂停")
        XCTAssertEqual(pauseItem?.submenu?.items.map(\.title), [
            "恢复提醒", "", "暂停 30 分钟", "暂停 1 小时", "暂停 2 小时", "", "暂停到我手动恢复",
        ])
    }

    // MARK: - 每次打开都是现场状态

    @MainActor
    func testEveryOpenRebuildsMenuFromLiveState() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = makeFixture(defaults: defaults)
        let menu = fixture.controller.statusMenu

        XCTAssertEqual(open(menu, controller: fixture.controller)[2...3], ["番茄钟 · 今天还没有完整的专注", "开始专注"])

        fixture.pomodoro.startFocus()
        XCTAssertEqual(open(menu, controller: fixture.controller)[2..<6], ["专注 · 25:00", "暂停", "跳过专注", "停止番茄钟"])

        fixture.pomodoro.pause()
        XCTAssertEqual(open(menu, controller: fixture.controller)[2..<6], ["专注 · 已暂停 · 25:00", "继续", "跳过专注", "停止番茄钟"])

        fixture.pomodoro.skip()
        XCTAssertEqual(open(menu, controller: fixture.controller)[2..<4], ["下一阶段 · 短休息", "开始短休息"])

        fixture.pomodoro.stop()
        XCTAssertEqual(open(menu, controller: fixture.controller)[2...3], ["番茄钟 · 今天还没有完整的专注", "开始专注"])
    }

    @MainActor
    func testSnapshotCountdownAndReminderLinesFollowTheClock() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let runtime = RuntimeConfiguration(isDevelopmentMode: false, showsEyeRestOnLaunch: false)
        let settings = ReminderSettings(defaults: defaults)
        // 提醒从 origin 起算、专注在 origin + 25:00 结束，两个快照之间只差「现在」。
        let reminders = ReminderManager(
            settings: settings,
            toastManager: ToastManager(),
            overlayController: EyeRestOverlayController(),
            screenLockManager: ScreenLockManager(),
            runtimeConfiguration: runtime,
            defaults: defaults,
            now: origin
        )
        defaults.set("focus", forKey: "pomodoroPhase")
        defaults.set("running", forKey: "pomodoroStatus")
        defaults.set(origin.addingTimeInterval(25 * 60), forKey: "pomodoroEndsAt")
        let pomodoro = PomodoroManager(
            settings: settings,
            toastManager: ToastManager(),
            runtimeConfiguration: runtime,
            defaults: defaults,
            now: origin
        )

        let early = MenuBarSnapshot(reminderManager: reminders, pomodoroManager: pomodoro, now: origin.addingTimeInterval(10))
        let late = MenuBarSnapshot(reminderManager: reminders, pomodoroManager: pomodoro, now: origin.addingTimeInterval(100))

        XCTAssertEqual(early.pomodoro, .running(title: "专注", countdown: "24:50", phaseTitle: "专注"))
        XCTAssertEqual(late.pomodoro, .running(title: "专注", countdown: "23:20", phaseTitle: "专注"))
        XCTAssertEqual(early.reminderLines, ["喝水 · 45 分钟", "眼睛休息 · 30 分钟", "站起来 · 50 分钟"])
        XCTAssertEqual(late.reminderLines, ["喝水 · 44 分钟", "眼睛休息 · 29 分钟", "站起来 · 49 分钟"])
        XCTAssertEqual(early.statusLine, "提醒计时中")
    }

    // MARK: - 展开期间不增删条目

    @MainActor
    func testOpenMenuIsUntouchedByLiveChangesUntilReopened() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = makeFixture(defaults: defaults)
        let menu = fixture.controller.statusMenu

        fixture.pomodoro.startFocus()
        fixture.controller.menuNeedsUpdate(menu)
        let itemsAtOpen = menu.items
        var mutationNotifications = 0
        let center = NotificationCenter.default
        let tokens = [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification].map { name in
            center.addObserver(forName: name, object: menu, queue: .main) { _ in
                MainActor.assumeIsolated { mutationNotifications += 1 }
            }
        }
        defer {
            tokens.forEach { center.removeObserver($0) }
        }

        // 展开期间真实运行里会发生的全部变化：秒级倒计时、别处的番茄钟操作、提醒暂停，
        // 以及即使外部再次触发 menuNeedsUpdate，也不得在 tracking 中间重建菜单。
        fixture.controller.menuWillOpen(menu)
        fixture.pomodoro.tickMenuBarDisplay()
        fixture.reminders.pause(for: 30)
        fixture.pomodoro.skip()
        fixture.controller.menuNeedsUpdate(menu)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(menu.items.elementsEqual(itemsAtOpen, by: { $0 === $1 }), "展开期间不得移除或重新插入任何菜单项")
        XCTAssertEqual(mutationNotifications, 0)

        // 关闭再打开：上面的变化这时才上菜单。
        fixture.controller.menuDidClose(menu)
        XCTAssertEqual(open(menu, controller: fixture.controller), [
            "提醒已暂停", "",
            "下一阶段 · 短休息", "开始短休息", "跳过", "",
            "提醒", "喝水 · 已暂停", "眼睛休息 · 已暂停", "站起来 · 已暂停", "",
            "已暂停", "设置…", "",
            "退出 Restly",
        ])
    }

    // MARK: - 状态栏按钮

    func testButtonAppearanceMatrix() {
        let running = PomodoroManager.MenuBarStatus.running("🍅 25:00")
        let paused = PomodoroManager.MenuBarStatus.paused("🍅 12:34")

        var appearance = StatusButtonAppearance.resolve(isRemindersPaused: false, menuBarStatus: nil, showsInMenuBar: true)
        XCTAssertEqual(appearance.symbolName, "heart.fill")
        XCTAssertNil(appearance.title)

        appearance = StatusButtonAppearance.resolve(isRemindersPaused: false, menuBarStatus: running, showsInMenuBar: true)
        XCTAssertEqual(appearance.symbolName, "heart.fill")
        XCTAssertEqual(appearance.title, "🍅 25:00")
        XCTAssertEqual(appearance.isDimmed, false)

        appearance = StatusButtonAppearance.resolve(isRemindersPaused: false, menuBarStatus: paused, showsInMenuBar: true)
        XCTAssertEqual(appearance.title, "🍅 12:34")
        XCTAssertEqual(appearance.isDimmed, true)

        appearance = StatusButtonAppearance.resolve(isRemindersPaused: true, menuBarStatus: running, showsInMenuBar: true)
        XCTAssertEqual(appearance.symbolName, "heart.slash")
        XCTAssertEqual(appearance.title, "🍅 25:00")

        appearance = StatusButtonAppearance.resolve(isRemindersPaused: false, menuBarStatus: running, showsInMenuBar: false)
        XCTAssertEqual(appearance.symbolName, "heart.fill")
        XCTAssertNil(appearance.title)
    }

    @MainActor
    func testButtonFollowsManagersWithoutTouchingTheOpenMenu() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = makeFixture(defaults: defaults)
        let menu = fixture.controller.statusMenu
        fixture.controller.menuNeedsUpdate(menu)
        let itemsAtOpen = menu.items

        func button() -> StatusButtonAppearance? { fixture.controller.lastButtonAppearance }

        XCTAssertEqual(button()?.symbolName, "heart.fill")
        XCTAssertNil(button()?.title)

        fixture.pomodoro.startFocus()
        XCTAssertEqual(button()?.symbolName, "heart.fill")
        XCTAssertEqual(button()?.title, "🍅 25:00")
        XCTAssertEqual(button()?.isDimmed, false)

        fixture.pomodoro.pause()
        XCTAssertEqual(button()?.title, "🍅 25:00")
        XCTAssertEqual(button()?.isDimmed, true)

        fixture.settings.pomodoroShowsInMenuBar = false
        XCTAssertNil(button()?.title)

        fixture.reminders.pauseIndefinitely()
        XCTAssertEqual(button()?.symbolName, "heart.slash")

        fixture.reminders.resume()
        fixture.settings.pomodoroShowsInMenuBar = true
        XCTAssertEqual(button()?.symbolName, "heart.fill")
        XCTAssertEqual(button()?.title, "🍅 25:00")

        // 以上每一步都发生在「菜单打开」之后，菜单本身纹丝不动。
        XCTAssertTrue(menu.items.elementsEqual(itemsAtOpen, by: { $0 === $1 }))
    }

    // MARK: - 菜单动作

    @MainActor
    func testMenuActionsDriveManagersAndQuitIsInjected() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var quitCount = 0
        let fixture = makeFixture(defaults: defaults, onQuit: { quitCount += 1 })
        let menu = fixture.controller.statusMenu
        // 条目动作经 NSApp 派发；测试进程里先把它建出来（真实应用里它一直都在）。
        _ = NSApplication.shared

        /// 走 AppKit 自己的派发路径：打开菜单 → 点指定标题的条目。
        /// `parent` 给出父条目标题时点的是它的子菜单。
        func click(_ title: String, in parent: String? = nil) {
            fixture.controller.menuNeedsUpdate(menu)
            let target = parent.map { parentTitle in
                menu.items.first { $0.title == parentTitle }?.submenu
            } ?? menu
            guard let target else { return XCTFail("菜单里没有「\(parent ?? "")」子菜单") }
            let index = target.items.firstIndex { $0.title == title }
            XCTAssertNotNil(index, "菜单里找不到「\(title)」")
            guard let index else { return }
            target.performActionForItem(at: index)
        }

        XCTAssertTrue(fixture.pomodoro.isIdle)
        click("开始专注")
        XCTAssertEqual(fixture.pomodoro.session.phase, .focus)
        guard case .running = fixture.pomodoro.session.status else { return XCTFail("开始后应在计时") }

        click("暂停")
        guard case .paused = fixture.pomodoro.session.status else { return XCTFail("点「暂停」后应暂停") }
        click("继续")
        guard case .running = fixture.pomodoro.session.status else { return XCTFail("点「继续」后应恢复计时") }

        click("跳过专注")
        XCTAssertEqual(fixture.pomodoro.session.phase, .shortBreak)
        XCTAssertEqual(fixture.pomodoro.session.status, .awaitingStart)
        click("开始短休息")
        XCTAssertEqual(fixture.pomodoro.session.phase, .shortBreak)
        guard case .running = fixture.pomodoro.session.status else { return XCTFail("短休息应在计时") }
        click("停止番茄钟")
        XCTAssertTrue(fixture.pomodoro.isIdle)

        // 暂停时长走 tag；暂停期间子菜单第一项变成「恢复提醒」。
        click("暂停 1 小时", in: "暂停提醒")
        let remaining = fixture.reminders.pauseUntil?.timeIntervalSinceNow ?? 0
        XCTAssertEqual(Int((remaining / 60).rounded()), 60)
        click("恢复提醒", in: "已暂停")
        XCTAssertNil(fixture.reminders.pauseUntil)

        click("退出 Restly")
        XCTAssertEqual(quitCount, 1)
    }

    @MainActor
    func testMainMenuProvidesStandardEditingAndWindowShortcuts() {
        let delegate = AppDelegate()
        let mainMenu = AppDelegate.makeMainMenu(target: delegate)
        let allItems = mainMenu.items.compactMap(\.submenu).flatMap(\.items)

        func item(key: String, modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem? {
            allItems.first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }
        }

        XCTAssertEqual(item(key: ",")?.action, #selector(AppDelegate.openSettings))
        XCTAssertTrue(item(key: ",")?.target === delegate)
        XCTAssertEqual(item(key: "q")?.action, #selector(NSApplication.terminate(_:)))
        XCTAssertEqual(item(key: "z")?.action, Selector(("undo:")))
        XCTAssertEqual(item(key: "Z", modifiers: [.command, .shift])?.action, Selector(("redo:")))
        XCTAssertEqual(item(key: "x")?.action, #selector(NSText.cut(_:)))
        XCTAssertEqual(item(key: "c")?.action, #selector(NSText.copy(_:)))
        XCTAssertEqual(item(key: "v")?.action, #selector(NSText.paste(_:)))
        XCTAssertEqual(item(key: "a")?.action, #selector(NSResponder.selectAll(_:)))
        XCTAssertEqual(item(key: "m")?.action, #selector(NSWindow.performMiniaturize(_:)))
        XCTAssertEqual(item(key: "w")?.action, #selector(NSWindow.performClose(_:)))
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    // MARK: - 真实菜单（手动验证，会真的弹出菜单）

    private func requireTrackingTests() throws {
        guard ProcessInfo.processInfo.environment["RESTLY_MENU_TRACKING_TESTS"] == "1" else {
            throw XCTSkip("会在屏幕上真的弹出菜单；需要时用 RESTLY_MENU_TRACKING_TESTS=1 运行")
        }
    }

    /// 真实的状态栏菜单：悬停「跳过专注」，让秒级倒计时真实跳过两拍以上。
    /// 高亮底板必须一直贴着「跳过专注」这一行，菜单项不能被增删。
    @MainActor
    func testRealMenuHighlightStaysOnHoveredRowWhileCountdownTicks() throws {
        try requireTrackingTests()
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = makeFixture(defaults: defaults, installStatusItem: true)
        defer { fixture.controller.invalidate() }
        fixture.pomodoro.startFocus()

        let probe = HighlightProbe(
            menu: fixture.controller.statusMenu,
            target: "跳过专注",
            buttonTitle: { [weak controller = fixture.controller] in controller?.lastButtonAppearance?.title }
        )
        probe.start()
        XCTAssertTrue(fixture.controller.openMenu())
        probe.stop()

        XCTAssertNil(probe.failure, probe.log.joined(separator: "\n"))
        XCTAssertEqual(probe.mutations, [], "真实 tracking 期间不得增删菜单项")
        XCTAssertGreaterThanOrEqual(Set(probe.buttonTitlesWhileOpen).count, 2, "倒计时应在菜单展开期间真实跳动")
        XCTAssertEqual(probe.selectionOffsets, Array(repeating: 0, count: probe.selectionOffsets.count), probe.log.joined(separator: "\n"))
        XCTAssertGreaterThanOrEqual(probe.selectionOffsets.count, 6)
    }

    /// 真实的「打开 → 关闭 → 改状态 → 再打开」：关闭期间的变化必须出现在第二次打开的菜单里。
    @MainActor
    func testRealMenuReopenReflectsChangesMadeWhileClosed() throws {
        try requireTrackingTests()
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = makeFixture(defaults: defaults, installStatusItem: true)
        defer { fixture.controller.invalidate() }
        let menu = fixture.controller.statusMenu
        fixture.pomodoro.startFocus()

        func sampleOpenMenu() -> [String] {
            var titlesAtOpen: [String] = []
            let runner = StepRunner(steps: [
                { titlesAtOpen = self.titles(menu) },
                { menu.cancelTrackingWithoutAnimation() },
            ])
            runner.start()
            XCTAssertTrue(fixture.controller.openMenu())
            runner.stop()
            return titlesAtOpen
        }

        let first = sampleOpenMenu()
        fixture.pomodoro.pause()
        fixture.reminders.pause(for: 60)
        let second = sampleOpenMenu()

        XCTAssertEqual(first[2..<6], ["专注 · 25:00", "暂停", "跳过专注", "停止番茄钟"])
        XCTAssertEqual(second[0], "提醒已暂停")
        XCTAssertEqual(second[2..<6], ["专注 · 已暂停 · 25:00", "继续", "跳过专注", "停止番茄钟"])
        XCTAssertEqual(second[12], "已暂停")
    }
}

/// 每 0.35 秒走一步的节拍器，挂在 run loop 的 common 模式上 —— 菜单 tracking 期间照常触发。
@MainActor
private final class StepRunner {
    private let steps: [() -> Void]
    private var index = 0
    private var timer: Timer?

    init(steps: [() -> Void]) {
        self.steps = steps
    }

    func start() {
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.advance() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func advance() {
        guard index < steps.count else { return }
        steps[index]()
        index += 1
    }
}

/// 菜单 tracking 期间的观察者：定位目标行 → 悬停 → 采样高亮底板相对该行的偏移。
///
/// 偏移是这次 bug 的直接症状：出问题时高亮底板比鼠标所指的行高一行（-24pt）。
/// 读取底板位置用的是 AppKit 的私有实现（`_menuImpl`），所以这组用例只手动跑、
/// 不进常规测试；将来系统上取不到时它会明确失败，提醒来这里更新。
@MainActor
private final class HighlightProbe {
    private let menu: NSMenu
    private let target: String
    private let buttonTitle: () -> String?

    private(set) var failure: String?
    private(set) var log: [String] = []
    private(set) var mutations: [String] = []
    private(set) var buttonTitlesWhileOpen: [String] = []
    private(set) var selectionOffsets: [CGFloat] = []

    private var itemsAtHover: [NSMenuItem] = []
    private var hoverEvent: NSEvent?
    private var runner: StepRunner?
    private var observers: [NSObjectProtocol] = []

    init(menu: NSMenu, target: String, buttonTitle: @escaping () -> String?) {
        self.menu = menu
        self.target = target
        self.buttonTitle = buttonTitle
    }

    func start() {
        let center = NotificationCenter.default
        observers = [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification].map { name in
            center.addObserver(forName: name, object: menu, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.mutations.append(name.rawValue) }
            }
        }

        let steps: [() -> Void] = [
            { [weak self] in self?.locateAndHover() },                           // 1
            { [weak self] in self?.confirmHover() },                            // 2
        ] + Array(repeating: { [weak self] in self?.sample() }, count: 7) + [   // 3–9：约 2.5 秒
            { [weak self] in self?.menu.cancelTrackingWithoutAnimation() },    // 10：收起菜单
        ]
        runner = StepRunner(steps: steps)
        runner?.start()
    }

    func stop() {
        runner?.stop()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }

    private func abort(_ reason: String) {
        if failure == nil { failure = reason }
        menu.cancelTrackingWithoutAnimation()
    }

    // MARK: 定位与悬停

    private func locateAndHover() {
        guard let window = NSApp.windows.first(where: {
            NSStringFromClass(type(of: $0)) == "NSPopupMenuWindow" && $0.isVisible
        }) else {
            return abort("没找到弹出的菜单窗口")
        }
        func findRow(in view: NSView) -> NSTableRowView? {
            if let field = view as? NSTextField, field.stringValue == target {
                var ancestor = view.superview
                while let current = ancestor, !(current is NSTableRowView) {
                    ancestor = current.superview
                }
                return ancestor as? NSTableRowView
            }
            for subview in view.subviews {
                if let row = findRow(in: subview) { return row }
            }
            return nil
        }
        guard let contentView = window.contentView, let row = findRow(in: contentView) else {
            return abort("没找到弹出菜单里的「\(target)」行")
        }
        let center = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        hoverEvent = NSEvent.mouseEvent(
            with: .mouseMoved,
            location: center,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 0,
            pressure: 0
        )
        hover()
    }

    /// 与 AppKit 处理鼠标移动走同一个入口，同步生效，不受真实鼠标事件插队影响。
    private func hover() {
        guard let implementation = menu.value(forKey: "_menuImpl") as AnyObject?, let hoverEvent else {
            return abort("读取菜单高亮底板失败（私有实现变了？）")
        }
        implementation.setValue(false, forKey: "ignoresMouseEvents")
        _ = implementation.perform(NSSelectorFromString("highlightItemAtEventLocation:"), with: hoverEvent)
    }

    // MARK: 采样

    private func confirmHover() {
        guard sample() else { return }
        // 刚才的 add 通知是打开时的正常构建，从此刻起才不允许再变。
        mutations = []
        itemsAtHover = menu.items
        if highlightedItem != target {
            abort("悬停「\(target)」后高亮的是 \(highlightedItem ?? "nil")")
        }
    }

    /// 返回 false 表示私有实现读不出来，已经中止。
    @discardableResult
    private func sample() -> Bool {
        guard let implementation = menu.value(forKey: "_menuImpl") as AnyObject?,
              let selectionFrame = (implementation.value(forKey: "highlightedFrame") as? NSValue)?.rectValue,
              let rowFrame = (implementation.value(forKey: "highlightedMenuItemView") as? NSView)?.superview?.frame,
              let item = implementation.value(forKey: "highlightedItem") as? NSMenuItem else {
            abort("读取菜单高亮底板失败（私有实现变了？）")
            return false
        }
        if !itemsAtHover.isEmpty, !menu.items.elementsEqual(itemsAtHover, by: { $0 === $1 }) {
            abort("倒计时刷新时菜单项被替换")
            return false
        }
        let offset = selectionFrame.minY - rowFrame.minY
        let title = buttonTitle() ?? "无"
        selectionOffsets.append(offset)
        buttonTitlesWhileOpen.append(title)
        log.append("高亮 \(item.title)@y=\(rowFrame.minY) 底板@y=\(selectionFrame.minY) 按钮=\(title)")
        return true
    }

    private var highlightedItem: String? {
        (menu.value(forKey: "_menuImpl") as AnyObject?).flatMap {
            ($0.value(forKey: "highlightedItem") as? NSMenuItem)?.title
        }
    }
}
