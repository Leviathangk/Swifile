import AppKit
import Foundation
import Observation

/// 单个窗格的活动状态，与文件列表内容独立观察。
@MainActor
@Observable
final class PaneActivity {
    private(set) var isActive: Bool

    /// 内容区是否持有键盘焦点。
    /// 失去键盘焦点时选中要画成灰色：否则点搜索框后「列表选中」与「搜索框焦点环」
    /// 会同时是高亮，看不出到底谁在响应。由表格的第一响应者变化和搜索框的聚焦
    /// 显式驱动，不靠响应者反推——列视图与图标视图是纯 SwiftUI，不接管第一响应者。
    private(set) var hasKeyboardFocus: Bool

    init(isActive: Bool = false, hasKeyboardFocus: Bool = true) {
        self.isActive = isActive
        self.hasKeyboardFocus = hasKeyboardFocus
    }

    func setActive(_ value: Bool) {
        guard value != isActive else { return }
        isActive = value
    }

    func setKeyboardFocus(_ value: Bool) {
        guard value != hasKeyboardFocus else { return }
        hasKeyboardFocus = value
    }
}

/// 拖放悬停状态：独立观察，避免拖动经过窗格时连带刷新文件内容。
/// 只做「亮/不亮」两态：窗格边框画在固定位置上，不随滚动内容移动。
/// 全局同一时间只允许一个窗格亮：新目标亮起时自动熄灭上一个，
/// 拖动经过多个窗格不会留下好几个蓝框。
@MainActor
@Observable
final class PaneDropTarget {
    /// 当前亮着的窗格（全局唯一，跨窗口也成立）
    private static weak var current: PaneDropTarget?
    fileprivate static var hasCurrent: Bool { current != nil }

    private(set) var isTargeted = false
    /// 鼠标松开兜底检查：拖放被取消/异常中断时 draggingExited 可能不来，蓝框会永远挂着
    private var releaseWatch: Timer?

    func set(_ value: Bool) {
        if value {
            if let current = Self.current, current !== self {
                current.clear()
            }
            Self.current = self
            if !isTargeted { isTargeted = true }
            startReleaseWatch()
        } else {
            clear()
        }
        PaneDragActivity.shared.refresh()
    }

    private func clear() {
        stopReleaseWatch()
        if isTargeted { isTargeted = false }
        if Self.current === self { Self.current = nil }
        PaneDragActivity.shared.refresh()
    }

    private func startReleaseWatch() {
        guard releaseWatch == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 鼠标已经全部松开说明拖放已结束（无论成功、取消还是异常中断）
                if NSEvent.pressedMouseButtons == 0 {
                    self.clear()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        releaseWatch = timer
    }

    private func stopReleaseWatch() {
        releaseWatch?.invalidate()
        releaseWatch = nil
    }
}

/// 是否正有窗格处于拖放悬停：用于拖动期间暂时隐藏其它窗格的活动边框，
/// 屏幕上始终只有一个蓝框（拖放目标）。
@MainActor
@Observable
final class PaneDragActivity {
    static let shared = PaneDragActivity()

    private(set) var isDraggingOverPane = false

    func refresh() {
        let dragging = PaneDropTarget.hasCurrent
        if dragging != isDraggingOverPane {
            isDraggingOverPane = dragging
        }
    }
}
