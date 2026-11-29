import CryptoKit
import Foundation

// MARK: - 更新安装器

/// 更新的落盘与换包：下载校验 → 挂载 DMG 暂存 → helper 进程原子换包。
/// 铁律：主进程绝不直接动自己的 bundle——换包一律由重启出来的 helper 完成，
/// 旧包先改名备份，失败即改回去，成功后备份留给下次启动清理。
enum UpdateInstaller {
    /// helper 模式的参数头：`--swifile-finish-update <暂存路径> <目标路径> <旧进程pid>`
    private static let finishUpdateFlag = "--swifile-finish-update"

    // MARK: 是否允许自更新

    /// 从 DMG 挂载卷等临时位置运行的实例不允许自更新（换掉的是卷不是安装位置）。
    /// 目标目录不可写同理降级；这两个检查在下载之前做，不浪费流量。
    static func selfUpdateBlocker(for targetBundle: URL) -> UpdateError? {
        let bundlePath = targetBundle.path
        if bundlePath.contains("/Volumes/") { return .runningFromTemporaryBundle }
        let parent = (bundlePath as NSString).deletingLastPathComponent
        if !FileManager.default.isWritableFile(atPath: parent) { return .targetNotWritable }
        return nil
    }

    // MARK: 下载与校验

    /// 下载 DMG（连同 .sha256）到独立临时目录，返回 DMG 本地路径。
    static func download(_ info: UpdateInfo) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwifileUpdate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let dmg = try await fetch(info.dmgURL, to: dir.appendingPathComponent(info.dmgURL.lastPathComponent))
            if let shaURL = info.sha256URL {
                try await fetch(shaURL, to: dir.appendingPathComponent(shaURL.lastPathComponent))
            }
            return dmg
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    /// 校验：比对 DMG 实际哈希与 .sha256 文件第一列（实测第二列是构建路径，不做文件名匹配）。
    /// 源未提供校验文件则跳过（发版务必提供）。
    static func verify(dmg: URL, sha256URL: URL?) async throws {
        guard let sha256URL else { return }
        let shaFile = dmg.deletingLastPathComponent().appendingPathComponent(sha256URL.lastPathComponent)
        try await Task.detached(priority: .utility) {
            let data = try Data(contentsOf: shaFile)
            guard let text = String(data: data, encoding: .utf8),
                  let expected = SHA256File.digest(from: text) else {
                throw UpdateError.sha256FileUnreadable
            }
            let actual = try fileDigest(at: dmg)
            guard actual == expected else { throw UpdateError.sha256Mismatch }
        }.value
    }

    private static func fileDigest(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func fetch(_ url: URL, to destination: URL) async throws -> URL {
        let (tempFile, _) = try await URLSession.shared.download(from: url)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempFile, to: destination)
        return destination
    }

    // MARK: 暂存

    /// 挂载 DMG，把卷内 Swifile.app 拷到「目标所在卷」的暂存名（同卷 rename 才是原子的），
    /// 随后卸载并清挂载点。阻塞实现包在 detached Task 里，避免占住主线程。
    static func stage(dmgAt dmgURL: URL, targetBundle: URL) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try stageBlocking(dmgAt: dmgURL, targetBundle: targetBundle)
        }.value
    }

    private static func stageBlocking(dmgAt dmgURL: URL, targetBundle: URL) throws -> URL {
        let fm = FileManager.default
        let mountPoint = fm.temporaryDirectory
            .appendingPathComponent("SwifileMount-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let attach = runProcess("/usr/bin/hdiutil", [
            "attach", dmgURL.path, "-nobrowse", "-readonly", "-mountpoint", mountPoint.path
        ])
        guard attach.code == 0 else {
            try? fm.removeItem(at: mountPoint)
            throw UpdateError.dmgMountFailed(attach.output)
        }
        defer {
            _ = runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force"])
            try? fm.removeItem(at: mountPoint)
        }

        let entries = try fm.contentsOfDirectory(atPath: mountPoint.path)
        guard let appName = entries.first(where: { $0.hasSuffix(".app") }) else {
            throw UpdateError.dmgNotFound
        }

        let parent = (targetBundle.path as NSString).deletingLastPathComponent
        let stagedPath = parent + "/.Swifile.update-\(getpid())"
        try? fm.removeItem(atPath: stagedPath)
        try fm.copyItem(atPath: mountPoint.path + "/" + appName, toPath: stagedPath)
        return URL(fileURLWithPath: stagedPath)
    }

    // MARK: 换包（helper 进程侧）

    /// 拉起自身副本进入 helper 模式；调用方随后退出主程序（NSApp.terminate）。
    static func relaunchToUpdate(staged: URL, target: URL) throws {
        guard let executable = Bundle.main.executableURL else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = [finishUpdateFlag, staged.path, target.path, String(getpid())]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    /// App 入口最早调用：命中 helper 参数就完成换包并 exit（不进 UI）；
    /// 正常启动则顺手清理上次换包的备份残留，返回 false 继续正常启动。
    @discardableResult
    static func handleFinishUpdateIfNeeded() -> Bool {
        let arguments = CommandLine.arguments
        guard let flagIndex = arguments.firstIndex(of: finishUpdateFlag),
              arguments.count >= flagIndex + 4 else {
            cleanupLeftovers()
            return false
        }
        finishUpdate(
            staged: URL(fileURLWithPath: arguments[flagIndex + 1]),
            target: URL(fileURLWithPath: arguments[flagIndex + 2]),
            parentPID: Int32(arguments[flagIndex + 3]) ?? 0
        )
        return true
    }

    /// helper 主体：等旧进程退出 → 旧包改名备份 → 暂存改名上位 → open 新版 → exit。
    /// 任一 rename 失败都把备份改回去，应用保持旧版可用。
    private static func finishUpdate(staged: URL, target: URL, parentPID: Int32) -> Never {
        var waited = 0.0
        while waited < 10, kill(parentPID, 0) == 0 {
            usleep(200_000)
            waited += 0.2
        }
        guard kill(parentPID, 0) != 0 else { exit(1) } // 旧进程迟迟不退：中止，应用未受影响

        let fm = FileManager.default
        let backup = target.deletingLastPathComponent()
            .appendingPathComponent(".Swifile.old-\(parentPID)")
        if fm.fileExists(atPath: target.path) {
            try? fm.removeItem(at: backup)
            guard (try? fm.moveItem(at: target, to: backup)) != nil else { exit(2) }
        }
        do {
            try fm.moveItem(at: staged, to: target)
        } catch {
            // 新包上位失败：回滚备份，保持旧版
            if fm.fileExists(atPath: backup.path) {
                try? fm.moveItem(at: backup, to: target)
            }
            exit(3)
        }
        // 备份不在这里删：open 成功与否无法保证，留给下次正常启动的 cleanupLeftovers
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-n", target.path]
        try? open.run()
        exit(0)
    }

    /// 正常启动清理：只清应用所在目录下 Swifile 专用前缀的备份/暂存残留。
    static func cleanupLeftovers() {
        let bundlePath = Bundle.main.bundlePath
        let parent = (bundlePath as NSString).deletingLastPathComponent
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: parent) else { return }
        for name in entries where name.hasPrefix(".Swifile.old-") || name.hasPrefix(".Swifile.update-") {
            let path = parent + "/" + name
            guard path != bundlePath else { continue }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    // MARK: 进程工具

    /// 阻塞式运行外部命令，合并 stdout/stderr 返回（只在 detached Task 中调用）。
    private static func runProcess(_ launchPath: String, _ arguments: [String]) -> (code: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
