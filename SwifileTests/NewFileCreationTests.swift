import Foundation
import XCTest
@testable import Swifile

/// 右键「新建」的文件创建逻辑：命名、序号避让、脚本模板内容。
@MainActor
final class NewFileCreationTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("swifile-newfile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    func testCreatesTextFileAndAvoidsNameCollision() {
        let first = expectation(description: "第一个文本文件")
        FileActions.createFile(.text, in: directory) { url in
            XCTAssertEqual(url.lastPathComponent, "未命名.txt")
            XCTAssertEqual(url.pathExtension, "txt")
            XCTAssertEqual(try? String(contentsOf: url, encoding: .utf8), "")
            first.fulfill()
        }
        wait(for: [first], timeout: 3)

        let second = expectation(description: "重名自动加序号")
        FileActions.createFile(.text, in: directory) { url in
            XCTAssertEqual(url.lastPathComponent, "未命名 2.txt")
            second.fulfill()
        }
        wait(for: [second], timeout: 3)
    }

    func testShellTemplateContainsShebang() {
        let created = expectation(description: "Shell 脚本")
        FileActions.createFile(.shell, in: directory) { url in
            XCTAssertEqual(url.pathExtension, "sh")
            XCTAssertEqual(try? String(contentsOf: url, encoding: .utf8), "#!/bin/zsh\n")
            created.fulfill()
        }
        wait(for: [created], timeout: 3)
    }

    func testOnlyShellTemplateHasInitialContent() {
        for template in NewFileTemplate.allCases where template != .shell {
            XCTAssertEqual(template.initialContent, "", "\(template.title) 应为空文件")
        }
        XCTAssertEqual(NewFileTemplate.shell.initialContent, "#!/bin/zsh\n")
    }
}
