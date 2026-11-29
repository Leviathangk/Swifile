import Foundation

// MARK: - GitHub Releases 兜底源

/// GitHub Releases API 兜底源：CNB 清单不可达时使用（api.github.com 直连通常可用）。
struct GitHubReleasesSource: UpdateSource {
    let id = "github"
    let displayName = "GitHub"
    let repo: String

    init(repo: String = "Leviathangk/Swifile") {
        self.repo = repo
    }

    private struct Release: Decodable {
        let tag_name: String
        let body: String?
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
        }
    }

    func fetchLatest() async throws -> UpdateInfo {
        let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let (data, _) = try await URLSession.shared.data(for: request)
        let release = try JSONDecoder().decode(Release.self, from: data)

        // 资产按名字匹配：DMG 与同名 .sha256（资产名与构建产物一致）
        guard let dmg = release.assets.first(where: { $0.name.hasSuffix(".dmg") }) else {
            throw UpdateError.invalidManifest("Release 缺少 DMG 资产")
        }
        let shaName = dmg.name + ".sha256"
        let shaURL = release.assets.first { $0.name == shaName }
            .map { URL(string: $0.browser_download_url)! }

        return UpdateInfo(
            version: release.tag_name,
            added: nil,
            fixed: nil,
            // GitHub 正文是 markdown，无结构化分类，作为兜底纯文本展示
            notes: release.body,
            dmgURL: URL(string: dmg.browser_download_url)!,
            sha256URL: shaURL,
            // 发布页固定指向最新版（大哥要求）：跳过的旧版本链接也不会过时
            pageURL: URL(string: "https://github.com/\(repo)/releases/latest"),
            sourceID: id
        )
    }
}
