import Foundation

// MARK: - JSON 清单更新源

/// 读一个静态 `update.json` 清单。第一优先源挂在 CNB 仓库 raw 直连上（国内可达）；
/// 以后任何 CDN / 自托管放一份同格式清单就是一个新源，只换 URL。
struct ManifestSource: UpdateSource {
    let id = "manifest"
    let displayName = "镜像源"
    let manifestURL: URL

    /// 清单文件格式（与 docs/plans/auto-update.md 的发版手册一致）：新增/修复结构化，纯文本
    private struct Manifest: Decodable {
        let version: String
        let added: [String]?
        let fixed: [String]?
        let notes: String?
        let dmg: String
        let sha256: String?
        let page: String?
    }

    func fetchLatest() async throws -> UpdateInfo {
        var request = URLRequest(url: manifestURL)
        request.timeoutInterval = 10
        let (data, _) = try await URLSession.shared.data(for: request)
        return try Self.makeInfo(from: data, sourceID: id)
    }

    /// 清单字节 → UpdateInfo；单独成函数便于测试直接喂 JSON。
    static func makeInfo(from data: Data, sourceID: String) throws -> UpdateInfo {
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard let dmg = URL(string: manifest.dmg), manifest.dmg.hasPrefix("https://") else {
            throw UpdateError.invalidManifest("dmg 地址非法: \(manifest.dmg)")
        }
        return UpdateInfo(
            version: manifest.version,
            added: manifest.added,
            fixed: manifest.fixed,
            notes: manifest.notes,
            dmgURL: dmg,
            sha256URL: manifest.sha256.flatMap(URL.init(string:)),
            pageURL: manifest.page.flatMap(URL.init(string:)),
            sourceID: sourceID
        )
    }
}

// MARK: - 更新错误

enum UpdateError: LocalizedError {
    case invalidManifest(String)
    case sha256Mismatch
    case sha256FileUnreadable
    case dmgMountFailed(String)
    case dmgNotFound
    case runningFromTemporaryBundle
    case targetNotWritable

    var errorDescription: String? {
        switch self {
        case .invalidManifest(let detail): return "更新清单无法解析：\(detail)"
        case .sha256Mismatch: return "安装包校验失败，已取消更新（下载不完整或源被篡改）"
        case .sha256FileUnreadable: return "校验文件无法读取"
        case .dmgMountFailed(let detail): return "镜像挂载失败：\(detail)"
        case .dmgNotFound: return "镜像卷内未找到 Swifile.app"
        case .runningFromTemporaryBundle: return "当前从临时位置运行，无法自动更新，请到发布页手动安装"
        case .targetNotWritable: return "应用目录没有写权限，无法自动更新"
        }
    }
}
