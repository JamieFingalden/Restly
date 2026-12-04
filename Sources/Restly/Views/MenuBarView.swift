import AppKit
import SwiftUI

/// `--show-menu-preview` 调试预览窗使用的菜单条目视图。
/// 真实状态栏菜单已迁至原生 AppKit `StatusBarController`（`NSStatusItem` + `NSMenu`），
/// 两边共用 `MenuBarSnapshot` 生成同一份文案与结构。
struct MenuBarView: View {
    @ObservedObject var manager: ReminderManager
    @ObservedObject var pomodoroManager: PomodoroManager
    let settingsWindowController: SettingsWindowController

    var body: some View {
        let snapshot = MenuBarSnapshot(
            reminderManager: manager,
            pomodoroManager: pomodoroManager
        )

        Button(snapshot.statusLine) {}
            .disabled(true)

        Divider()

        pomodoroSection(snapshot.pomodoro)

        Divider()

        Section("提醒") {
            ForEach(Array(snapshot.reminderLines.enumerated()), id: \.offset) { _, line in
                Button(line) {}
                    .disabled(true)
            }
        }

        Divider()

        pauseMenu(isPaused: snapshot.isRemindersPaused)
        Button("设置…") {
            settingsWindowController.show()
        }
        Divider()
        Button("退出 Restly") {
            NSApp.terminate(nil)
        }
    }

    // MARK: - 番茄钟

    @ViewBuilder
    private func pomodoroSection(_ section: MenuBarSnapshot.PomodoroSection) -> some View {
        switch section {
        case .idle(let summary):
            Section("番茄钟 · \(summary)") {
                Button("开始专注") {
                    pomodoroManager.startFocus()
                }
            }
        case .running(let title, let countdown, let phaseTitle):
            Section("\(title) · \(countdown)") {
                Button("暂停") {
                    pomodoroManager.pause()
                }
                Button("跳过\(phaseTitle)") {
                    pomodoroManager.skip()
                }
                Button("停止番茄钟") {
                    pomodoroManager.stop()
                }
            }
        case .paused(let title, let countdown, let phaseTitle):
            Section("\(title) · 已暂停 · \(countdown)") {
                Button("继续") {
                    pomodoroManager.resume()
                }
                Button("跳过\(phaseTitle)") {
                    pomodoroManager.skip()
                }
                Button("停止番茄钟") {
                    pomodoroManager.stop()
                }
            }
        case .awaitingStart(let phaseTitle):
            Section("下一阶段 · \(phaseTitle)") {
                Button("开始\(phaseTitle)") {
                    pomodoroManager.startPendingPhase()
                }
                Button("跳过") {
                    pomodoroManager.skip()
                }
            }
        }
    }

    // MARK: - 暂停提醒

    private func pauseMenu(isPaused: Bool) -> some View {
        Menu(isPaused ? "已暂停" : "暂停提醒") {
            if isPaused {
                Button("恢复提醒") {
                    manager.resume()
                }
                Divider()
            }
            Button("暂停 30 分钟") {
                manager.pause(for: 30)
            }
            Button("暂停 1 小时") {
                manager.pause(for: 60)
            }
            Button("暂停 2 小时") {
                manager.pause(for: 120)
            }
            Divider()
            Button("暂停到我手动恢复") {
                manager.pauseIndefinitely()
            }
        }
    }
}
