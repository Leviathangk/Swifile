import XCTest

@testable import Swifile

// MARK: - 更新模块单元测试（纯逻辑，无网络）

final class UpdateTests: XCTestCase {

    // MARK: 版本比较

    func testVersionParse() {
        XCTAssertEqual(SemanticVersion.parse("1.3.1"), [1, 3, 1])
        XCTAssertEqual(SemanticVersion.parse("v1.3.1"), [1, 3, 1])
        XCTAssertEqual(SemanticVersion.parse("V2.0"), [2, 0, 0])
        XCTAssertEqual(SemanticVersion.parse("10.1.2"), [10, 1, 2])
        XCTAssertNil(SemanticVersion.parse(""))
        XCTAssertNil(SemanticVersion.parse("abc"))
        XCTAssertNil(SemanticVersion.parse("1.x.2"))
    }

    func testVersionCompare() {
        XCTAssertTrue(SemanticVersion.isOlder("1.3.0", than: "1.3.1"))
        XCTAssertTrue(SemanticVersion.isOlder("1.2.9", than: "1.3.0"))
        XCTAssertTrue(SemanticVersion.isOlder("v1.3.0", than: "1.3.1"))
        // 主版本跨越
        XCTAssertTrue(SemanticVersion.isOlder("1.9.9", than: "2.0.0"))
        // 相同与回退不提示
        XCTAssertFalse(SemanticVersion.isOlder("1.3.1", than: "1.3.1"))
        XCTAssertFalse(SemanticVersion.isOlder("1.3.2", than: "1.3.1"))
        // 解析失败一律不提示
        XCTAssertFalse(SemanticVersion.isOlder("dev", than: "9.9.9"))
        XCTAssertFalse(SemanticVersion.isOlder("1.3.1", than: "bad"))
    }

    // MARK: sha256 文件解析（实测格式：哈希 + 两空格 + 构建路径）

    func testSHA256FileDigest() {
        let line = "05600719bb8d8aed62377f77442bf567259d58d47501733584d2c06e7d0c6e17  build/Swifile-1.3.1.dmg\n"
        XCTAssertEqual(
            SHA256File.digest(from: line),
            "05600719bb8d8aed62377f77442bf567259d58d47501733584d2c06e7d0c6e17"
        )
        // 大写哈希归一化为小写
        XCTAssertEqual(
            SHA256File.digest(from: "ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789  x.dmg"),
            "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        )
        XCTAssertNil(SHA256File.digest(from: ""))
        XCTAssertNil(SHA256File.digest(from: "not-hex  x.dmg"))
        XCTAssertNil(SHA256File.digest(from: "0560  x.dmg")) // 长度不足 64
    }

    // MARK: 清单解码

    func testManifestDecode() throws {
        let json = """
        {
          "version": "1.3.2",
          "added": ["侧栏顶部下载按钮"],
          "fixed": ["状态栏容量跟随卷切换"],
          "dmg": "https://cnb.cool/Leviathangk/Swifile/-/releases/download/v1.3.2/Swifile-1.3.2.dmg",
          "sha256": "https://cnb.cool/Leviathangk/Swifile/-/releases/download/v1.3.2/Swifile-1.3.2.dmg.sha256",
          "page": "https://github.com/Leviathangk/Swifile/releases/latest"
        }
        """.data(using: .utf8)!
        let info = try ManifestSource.makeInfo(from: json, sourceID: "manifest")
        XCTAssertEqual(info.version, "1.3.2")
        XCTAssertEqual(info.added, ["侧栏顶部下载按钮"])
        XCTAssertEqual(info.fixed, ["状态栏容量跟随卷切换"])
        XCTAssertNil(info.notes)
        XCTAssertEqual(info.sourceID, "manifest")
        XCTAssertEqual(info.sha256URL?.lastPathComponent, "Swifile-1.3.2.dmg.sha256")
    }

    func testManifestDecodeOptionalFields() throws {
        // notes/sha256/page 缺省不炸；dmg 非法要报错
        let minimal = """
        { "version": "1.4.0", "dmg": "https://example.com/a.dmg" }
        """.data(using: .utf8)!
        let info = try ManifestSource.makeInfo(from: minimal, sourceID: "manifest")
        XCTAssertNil(info.notes)
        XCTAssertNil(info.sha256URL)
        XCTAssertNil(info.pageURL)

        let badDmg = """
        { "version": "1.4.0", "dmg": "ftp://not-https/a.dmg" }
        """.data(using: .utf8)!
        XCTAssertThrowsError(try ManifestSource.makeInfo(from: badDmg, sourceID: "manifest"))
    }

    // MARK: 展示用说明（掐掉「## 下载」段落）

    func testDisplayNotes() throws {
        let info = try ManifestSource.makeInfo(from: """
        { "version": "1.3.2", "dmg": "https://example.com/a.dmg", "notes": "修复容量显示。\\n\\n- 细节一\\n- 细节二\\n\\n## 下载\\n\\n- `a.dmg`\\n> 提示" }
        """.data(using: .utf8)!, sourceID: "manifest")
        XCTAssertEqual(info.displayNotes, "修复容量显示。\n\n- 细节一\n- 细节二")
        // 行内 markdown 可解析
        XCTAssertNotNil(info.displayNotesAttributed)
        // 空说明
        let empty = try ManifestSource.makeInfo(from: """
        { "version": "1.3.2", "dmg": "https://example.com/a.dmg", "notes": "## 下载" }
        """.data(using: .utf8)!, sourceID: "manifest")
        XCTAssertNil(empty.displayNotes)
    }
}
