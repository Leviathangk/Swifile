import AppKit
import SwiftUI

// MARK: - 空白区域框选（AppKit 事件层实现）

/// 框选覆盖层：透明、不参与命中（hitTest 恒为 nil），只在窗口事件层拦截
/// 「落在空白区域的左键拖动」，把矩形覆盖到的条目集合回报给 SwiftUI。
///
/// 为什么不写 SwiftUI 手势：图标网格/分栏 List 的滚动容器收不到内容层的拖动
/// （真实拖动与合成事件实测都不触发 onChanged）。本项目已有的事件监听模式
///（FileEditHotkeys / 预览快捷键）稳定可用，这里沿用。
///
/// 坐标约定：itemFrames 统一用 SwiftUI `.global`（左上原点、y 向下）；
/// 事件点按「窗口高度 − y」换算到同一坐标系，绘制时再换回本视图局部坐标。
///
/// 右键也在这里处理：SwiftUI 的 contextMenu 不会改变选中，而访达的规则是
/// 「右键按下即选中目标」，菜单出现时目标项已经带高亮。事件照常放行，
/// 菜单仍由 SwiftUI 弹出，这里只负责在菜单出现前把选中状态落下去。
struct MarqueeOverlay: NSViewRepresentable {
    /// 条目 frame（SwiftUI .global 坐标）
    let itemFrames: [URL: CGRect]
    /// 框选开始（激活窗格）
    let onBegin: () -> Void
    /// 框选过程中命中的条目集合（实时）
    let onSelect: (Set<URL>) -> Void
    /// 框选结束
    let onEnd: () -> Void
    /// 右键落在某条目上（菜单弹出前调用）
    var onItemRightClick: ((URL) -> Void)? = nil
    /// 行内改名进行中：空白处的按下不能吞掉，要让改名收口监听收到（见 handle）
    var isInlineRenaming: Bool = false

    func makeNSView(context: Context) -> MarqueeHostView {
        let view = MarqueeHostView()
        view.apply(
            itemFrames: itemFrames,
            onBegin: onBegin,
            onSelect: onSelect,
            onEnd: onEnd,
            onItemRightClick: onItemRightClick,
            isInlineRenaming: isInlineRenaming
        )
        return view
    }

    func updateNSView(_ nsView: MarqueeHostView, context: Context) {
        nsView.apply(
            itemFrames: itemFrames,
            onBegin: onBegin,
            onSelect: onSelect,
            onEnd: onEnd,
            onItemRightClick: onItemRightClick,
            isInlineRenaming: isInlineRenaming
        )
    }
}

@MainActor
final class MarqueeHostView: NSView {
    private var itemFrames: [URL: CGRect] = [:]
    private var onBegin: (() -> Void)?
    private var onSelect: ((Set<URL>) -> Void)?
    private var onEnd: (() -> Void)?
    private var onItemRightClick: ((URL) -> Void)?
    private var isInlineRenaming = false

    private var monitor: Any?
    /// 框选起点（SwiftUI .global 坐标）
    private var marqueeOriginGlobal: CGPoint?
    /// 框选矩形（本视图局部坐标，仅用于绘制）
    private var marqueeRect: CGRect = .zero

    override var isFlipped: Bool { true }
    /// 永远不参与命中：点击/拖动照常交给下面的 SwiftUI 视图
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(
        itemFrames: [URL: CGRect],
        onBegin: @escaping () -> Void,
        onSelect: @escaping (Set<URL>) -> Void,
        onEnd: @escaping () -> Void,
        onItemRightClick: ((URL) -> Void)?,
        isInlineRenaming: Bool
    ) {
        self.itemFrames = itemFrames
        self.onBegin = onBegin
        self.onSelect = onSelect
        self.onEnd = onEnd
        self.onItemRightClick = onItemRightClick
        self.isInlineRenaming = isInlineRenaming
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitor()
        } else {
            removeMonitor()
        }
    }

    private func installMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                self.handle(event)
            }
        }
    }

    private func removeMonitor() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
    }

    /// 返回 nil 表示吞掉事件
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window else { return event }
        let global = CGPoint(
            x: event.locationInWindow.x,
            y: window.frame.height - event.locationInWindow.y
        )

        switch event.type {
        case .rightMouseDown:
            // 只有落在条目上的右键才由这里处理；空白区域交给 SwiftUI 的目录菜单。
            // 不吞事件：选中先落下去，菜单随后由 SwiftUI 正常弹出。
            guard globalFrame.contains(global) else { return event }
            if let url = itemFrames.first(where: { $0.value.contains(global) })?.key {
                onItemRightClick?(url)
            }
            return event
        case .leftMouseDown:
            // 改名进行中：本地事件监听是按注册顺序调用的，本覆盖层比改名收口监听
            // 注册得早，这里若吞掉事件，改名的「点别处即提交」就永远收不到，
            // 表现为宫格改名点空白处不退出。放行事件，交给改名监听收口。
            if isInlineRenaming { return event }
            // 起点必须在本覆盖层范围内、且不落在任何条目上（落在条目上交给条目自己）
            guard globalFrame.contains(global) else { return event }
            let onItem = itemFrames.values.contains { $0.contains(global) }
            guard !onItem else { return event }
            marqueeOriginGlobal = global
            marqueeRect = .zero
            needsDisplay = true
            onBegin?()
            // 空白处按下先清空选中（访达同款），后续拖动实时覆盖
            onSelect?([])
            return nil
        case .leftMouseDragged:
            guard let origin = marqueeOriginGlobal else { return event }
            let globalRect = CGRect(
                x: min(origin.x, global.x),
                y: min(origin.y, global.y),
                width: abs(global.x - origin.x),
                height: abs(global.y - origin.y)
            )
            let frame = globalFrame
            marqueeRect = CGRect(
                x: globalRect.minX - frame.minX,
                y: globalRect.minY - frame.minY,
                width: globalRect.width,
                height: globalRect.height
            )
            let hit = itemFrames.filter { $0.value.intersects(globalRect) }.map(\.key)
            onSelect?(Set(hit))
            needsDisplay = true
            return nil
        case .leftMouseUp:
            guard marqueeOriginGlobal != nil else { return event }
            marqueeOriginGlobal = nil
            marqueeRect = .zero
            needsDisplay = true
            onEnd?()
            return nil
        default:
            return event
        }
    }

    /// 本视图在 SwiftUI .global 坐标系里的矩形
    private var globalFrame: CGRect {
        guard let window else { return .zero }
        let windowRect = convert(bounds, to: nil)
        return CGRect(
            x: windowRect.minX,
            y: window.frame.height - windowRect.maxY,
            width: windowRect.width,
            height: windowRect.height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard marqueeOriginGlobal != nil, marqueeRect.width > 0 || marqueeRect.height > 0 else { return }
        let path = NSBezierPath(rect: marqueeRect)
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        path.fill()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}
