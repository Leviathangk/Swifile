import Foundation

// MARK: - 更新信息

/// 任何更新源（CNB 清单 / GitHub Releases）都归一化到这一份「最新版本信息」。
/// 更新弹窗、下载安装只认它，不关心数据来自哪个源。
struct UpdateInfo: Equatable {
    /// 版本号，不带 v 前缀，如 "1.3.2"
    let version: String
    /// 新增条目（规范化清单源提供）；nil 表示该源无结构化数据
    let added: [String]?
    /// 修复条目（规范化清单源提供）；nil 表示该源无结构化数据
    let fixed: [String]?
    /// 兜底纯文本说明（GitHub Releases 的正文等无结构数据时使用）
    let notes: String?
    /// DMG 下载地址
    let dmgURL: URL
    /// sha256 校验文件地址；nil 时跳过校验（不推荐，发版务必提供）
    let sha256URL: URL?
    /// 网页兜底（GitHub Release 页等）；nil 时弹窗不显示「查看发布页」
    let pageURL: URL?
    /// 来源标识，用于日志
    let sourceID: String

    /// 弹窗展示用更新说明：掐掉「## 下载」及之后的内容（那是给网页访客的，应用内无意义），清理首尾空白
    var displayNotes: String? {
        guard let notes, !notes.isEmpty else { return nil }
        var text = notes
        if let range = text.range(of: "## 下载") { text = String(text[..<range.lowerBound]) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// 更新说明的行内 markdown 渲染（`code`、**粗体**等）；解析失败退回纯文本
    var displayNotesAttributed: AttributedString? {
        guard let displayNotes else { return nil }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attr = try? AttributedString(markdown: displayNotes, options: options) {
            return attr
        }
        return AttributedString(displayNotes)
    }

    /// 无结构化数据时的兜底展示文本：掐掉「## 下载」等网页专属段落，
    /// 去掉 markdown 标记（#、`、行首 -、引用 >），输出纯文本；无内容返回 nil
    var fallbackDisplayText: String? {
        guard let notes, !notes.isEmpty else { return nil }
        var text = notes
        if let range = text.range(of: "## 下载") { text = String(text[..<range.lowerBound]) }
        var lines: [String] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(raw)
                .trimmingCharacters(in: .whitespaces)
            line = line.replacingOccurrences(of: "`", with: "")
            if line.hasPrefix("##") || line.hasPrefix(">") { continue }
            if line.hasPrefix("- ") { line.removeFirst(2) }
            lines.append(line)
        }
        let joined = lines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }
}

// MARK: - 更新源协议

/// 更新源：按顺序尝试，首达即用；失败由调用方静默处理（记日志，不影响本地功能）。
/// 接入新源 = 实现这个协议 + 加进 UpdateService.sources。
protocol UpdateSource {
    var id: String { get }
    var displayName: String { get }
    func fetchLatest() async throws -> UpdateInfo
}

// MARK: - 更新源地址常量

/// 更新源地址集中在一处；换仓库/换镜像只改这里。
enum UpdateSourceConstants {
    /// CNB 镜像仓库的更新清单（国内直连，第一优先源）
    static let manifestURL = URL(string: "https://cnb.cool/Leviathangk/Swifile/-/git/raw/main/update.json")!
}

// MARK: - 语义版本比较

/// 版本比较：major.minor.patch 数值比较，只前进不回退。
enum SemanticVersion {
    /// 解析 "v1.3.2" / "1.3.2" → [1, 3, 2]；解析失败返回 nil。
    /// 多段（如 1.2.3.4）按前几段取值，缺失段补 0。
    static func parse(_ raw: String) -> [Int]? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        guard !text.isEmpty else { return nil }
        let parts = text.split(separator: ".").prefix(3)
        guard !parts.isEmpty else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard let n = Int(part), n >= 0 else { return nil }
            numbers.append(n)
        }
        while numbers.count < 3 { numbers.append(0) }
        return numbers
    }

    /// 本地版本是否比远端旧（远端更新才提示）；任一侧解析失败一律视为「不更新」。
    static func isOlder(_ local: String, than remote: String) -> Bool {
        guard let a = parse(local), let b = parse(remote) else { return false }
        for i in 0..<3 where a[i] != b[i] { return a[i] < b[i] }
        return false
    }
}

// MARK: - sha256 校验文件解析

/// `.sha256` 文件解析：实测格式为「哈希 + 两个空格 + 构建路径」，
/// 第二列不是资产名，**只能比对第一列哈希**。
enum SHA256File {
    /// 取文件第一列哈希（小写化）；解析失败返回 nil。
    static func digest(from text: String) -> String? {
        let first = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n").first?
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).first
        guard let token = first else { return nil }
        let hex = token.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return hex
    }
}
