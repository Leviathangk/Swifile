import AppKit
import Foundation
import Observation

// MARK: - 更新服务

/// 更新的状态机与调度：检查（静默）、发现新版（工具栏按钮 + 弹窗）、
/// 一键升级（下载→校验→暂存→换包重启）。源按顺序尝试，首达即用，失败静默。
@MainActor
@Observable
final class UpdateService {
    static let shared = UpdateService()

    // MARK: 状态

    enum CheckStatus: Equatable {
        case idle
        case checking
        case upToDate(String)          // 已是最新（远端版本号）
        case available(UpdateInfo)     // 发现新版本
        case failed(String)            // 所有源不可达；自动检查静默，手动检查显示原因
    }

    enum InstallPhase: Equatable {
        case idle
        case downloading
        case verifying
        case staging
        case installing                // 之后的完成由应用重启体现
        case failed(String)
    }

    private(set) var checkStatus: CheckStatus = .idle
    private(set) var installPhase: InstallPhase = .idle
    /// 弹窗显示用：与 checkStatus 里的 available 同步出现
    private(set) var availableUpdate: UpdateInfo?
    var isPopupShown = false

    /// 「自动检查更新」开关：默认开启；关闭后完全不发请求（手动检查不受限）
    var autoCheckEnabled: Bool {
        didSet { UserDefaults.standard.set(autoCheckEnabled, forKey: Self.autoCheckKey) }
    }

    private var skippedVersion: String? {
        get { UserDefaults.standard.string(forKey: Self.skippedKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.skippedKey) }
    }

    private static let autoCheckKey = "update.autoCheckEnabled"
    private static let skippedKey = "update.skippedVersion"

    /// 更新源：CNB 清单第一优先（国内直连），GitHub Releases 兜底。
    let sources: [any UpdateSource] = [
        ManifestSource(manifestURL: UpdateSourceConstants.manifestURL),
        GitHubReleasesSource()
    ]

    private var autoCheckTask: Task<Void, Never>?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private init() {
        autoCheckEnabled = UserDefaults.standard.object(forKey: Self.autoCheckKey) as? Bool ?? true
    }

    // MARK: 调度

    /// 启动后 5 秒静默查一次，之后每 24 小时一次；开关关闭时轮空。
    /// 调用一次即可（SwifileApp 启动时），重复调用自动忽略。
    func startAutoChecking() {
        guard autoCheckTask == nil else { return }
        autoCheckTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                guard let self else { return }
                if self.autoCheckEnabled {
                    await self.check(caller: .automatic)
                }
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            }
        }
    }

    // MARK: 检查

    /// 手动检查（设置页）与自动检查共用；自动检查尊重「跳过此版本」。
    func check(caller: Caller) async {
        guard checkStatus != .checking else { return }
        checkStatus = .checking
        defer {
            if case .checking = checkStatus { checkStatus = .idle }
        }
        for source in sources {
            do {
                let info = try await source.fetchLatest()
                if !SemanticVersion.isOlder(currentVersion, than: info.version) {
                    checkStatus = .upToDate(info.version)
                    return
                }
                if caller == .automatic, info.version == skippedVersion {
                    checkStatus = .upToDate(info.version)
                    return
                }
                availableUpdate = info
                checkStatus = .available(info)
                return
            } catch {
                continue
            }
        }
        checkStatus = .failed("所有更新源均不可达")
    }

    enum Caller { case automatic, manual }

    // MARK: 升级

    /// 「开始更新」：全链路下载→校验→暂存→换包重启。任何一步失败落在
    /// installPhase.failed，弹窗给出重试入口，应用本体不受影响。
    func beginUpdate() async {
        guard case .available(let info) = checkStatus else { return }
        guard installPhase == .idle || isFailedPhase else { return }

        // 临时位置运行 / 无写权限：下载之前就拦住，降级走发布页
        if let blocker = UpdateInstaller.selfUpdateBlocker(for: Bundle.main.bundleURL) {
            installPhase = .failed(blocker.localizedDescription)
            return
        }

        installPhase = .downloading
        do {
            let dmg = try await UpdateInstaller.download(info)
            installPhase = .verifying
            try await UpdateInstaller.verify(dmg: dmg, sha256URL: info.sha256URL)
            installPhase = .staging
            let staged = try await UpdateInstaller.stage(dmgAt: dmg, targetBundle: Bundle.main.bundleURL)
            installPhase = .installing
            try UpdateInstaller.relaunchToUpdate(staged: staged, target: Bundle.main.bundleURL)
            // 换包必须让旧进程立刻消失：NSApp.terminate 会走正常退出流程，
            // 弹窗/窗口收尾会把它拖住（实测冻在「正在换包」，helper 等 10 秒超时放弃）。
            // 暂存已完成、helper 已接管，直接退出进程最可靠。
            exit(0)
        } catch {
            installPhase = .failed(error.localizedDescription)
        }
    }

    private var isFailedPhase: Bool {
        if case .failed = installPhase { return true }
        return false
    }

    /// 「跳过此版本」：自动检查不再提示，手动检查仍可见
    func skipCurrentVersion() {
        guard case .available(let info) = checkStatus else { return }
        skippedVersion = info.version
        checkStatus = .upToDate(info.version)
        availableUpdate = nil
        isPopupShown = false
    }

    // MARK: UI 辅助

    /// 「开始更新」是否可点：发现了新版，且当前空闲或上次失败可重试
    var canBeginUpdate: Bool {
        guard case .available = checkStatus else { return false }
        return installPhase == .idle || isFailedPhase
    }

    /// 链路进行中：禁止跳过/稍后等会打断换包时序的操作
    var isRunningInstall: Bool {
        switch installPhase {
        case .idle, .failed: return false
        default: return true
        }
    }
}
