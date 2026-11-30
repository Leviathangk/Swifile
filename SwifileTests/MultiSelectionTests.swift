import Foundation
import XCTest
@testable import Swifile

/// 多选快捷键的输入口径：SelectionStore 里有几项，文件操作就应该拿到几项。
@MainActor
final class MultiSelectionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("swifile-multiselect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        directory = nil
    }

    func testSelectedItemsKeepsWholeSelection() throws {
        let first = directory.appendingPathComponent("a.txt")
        let second = directory.appendingPathComponent("b.txt")
        try "a".write(to: first, atomically: true, encoding: .utf8)
        try "b".write(to: second, atomically: true, encoding: .utf8)

        let pane = PaneState(directory: directory)
        pane.selectionStore.set([first, second])

        let items = FileActions.selectedItems(in: pane)
        XCTAssertEqual(
            Set(items.map(\.url)),
            Set([first.standardizedFileURL, second.standardizedFileURL])
        )
    }
}
