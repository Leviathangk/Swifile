import SwiftUI

// MARK: - 应用入口
@main
struct SwifileApp: App {
    @State private var appState = AppStateManager()
    /// 外观设置：启动时从 UserDefaults 读取并应用（影响所有窗口，含 AppKit 视图）
    @State private var appearance = AppearanceSettings()
    /// 默认应用设置：启动时校验一次，失效的终端配置自动回退
    private let defaultApps = DefaultAppsSettings.shared
    /// 设置窗口持有者：复用同一个窗口，重新打开时重新定位
    @State private var settingsPresenter = SettingsWindowPresenter()

    init() {
        // 换包 helper：命中 --swifile-finish-update 参数就完成换包并 exit（不进 UI）；
        // 正常启动顺手清理上次换包的备份残留
        if UpdateInstaller.handleFinishUpdateIfNeeded() { exit(0) }
        // 更新检查：启动 5 秒后静默查一次，之后每 24 小时一次（开关关闭时轮空）
        UpdateService.shared.startAutoChecking()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                appState: appState,
                onOpenSettings: {
                    settingsPresenter.show(
                        appearance: appearance,
                        defaultApps: defaultApps,
                        favorites: appState.favorites,
                        update: UpdateService.shared
                    )
                }
            )
            .background(WindowMinimumSize(size: NSSize(width: 1000, height: 600)))
        }
        .defaultSize(width: 1200, height: 760)
        .commands {
            // 独立设置窗口：⌘, 与工具栏齿轮共用同一个 presenter
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    settingsPresenter.show(
                        appearance: appearance,
                        defaultApps: defaultApps,
                        favorites: appState.favorites,
                        update: UpdateService.shared
                    )
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            // 地址栏快捷入口：⌘L 让活动窗格进入路径编辑
            CommandMenu("前往") {
                Button("输入路径…") {
                    appState.paneFocus.activePane.requestPathEditing()
                }
                .keyboardShortcut("l", modifiers: .command)
            }
        }
    }
}
