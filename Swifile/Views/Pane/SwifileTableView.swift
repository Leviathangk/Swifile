import SwiftUI
import AppKit


// MARK: - 名称 Cell（展开三角 + 图标 + 层级缩进）

/// 名称列单元格：三角、图标、文件名作为一个整体按层级右移，展开的子项与访达一致地整体缩进。
/// 三角由独立按钮承载：点击只展开/折叠，既不改动表格选中，也不用和双击手势抢响应。
final class FileNameCell: NSTableCellView {
    /// 两种用法共用同一套图标/名称布局：
    /// - list：左侧展开三角（可点击），名称列用
    /// - column：右侧箭头（纯装饰，不拦截点击），分栏列用
    enum Style {
        case list
        case column
    }

    /// 每一层的缩进宽度
    private static let indentPerLevel: CGFloat = 14
    /// 三角占位宽度；同层级的文件与目录因此对齐到同一条竖线
    private static let disclosureSlot: CGFloat = 16
    /// 图标尺寸与图标槽宽度
    private static let iconSize: CGFloat = 16
    private static let iconSlot: CGFloat = 20

    private let disclosure = NSButton()
    /// 分栏样式右侧的箭头：纯装饰，NSImageView 不参与点击，点它等于点整行
    private let chevron = NSImageView()
    private var onToggle: (() -> Void)?
    /// 三角左边缘约束，按层级调整
    private var disclosureLeading: NSLayoutConstraint?
    /// 两种样式的互斥约束：列表用「图标跟在三角后面」，分栏用「图标贴左」
    private var iconAfterDisclosure: NSLayoutConstraint?
    private var iconAtLeading: NSLayoutConstraint?
    private var labelTrailingPlain: NSLayoutConstraint?
    private var labelTrailingBeforeChevron: NSLayoutConstraint?

    private(set) var style: Style = .list

    // 图标加载状态（随单元格复用一并重置）
    var currentPath: String = ""
    /// 当前图标对应的目录 generation；外部刷新后即使路径不变也要重新取图
    var loadedGeneration: UInt64 = 0
    /// 当前单元格是否已显示真实图标（false 表示仍在显示占位图）
    var hasLoadedIcon = false
    private(set) var token: UInt64 = 0
    var iconTask: Task<Void, Never>?

    func nextToken() -> UInt64 {
        token &+= 1
        return token
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        disclosure.isBordered = false
        disclosure.imagePosition = .imageOnly
        disclosure.imageScaling = .scaleProportionallyDown
        disclosure.contentTintColor = .secondaryLabelColor
        disclosure.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        disclosure.target = self
        disclosure.action = #selector(handleToggle)
        disclosure.translatesAutoresizingMaskIntoConstraints = false
        addSubview(disclosure)

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.imageAlignment = .alignCenter
        addSubview(icon)
        imageView = icon

        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        addSubview(label)
        textField = label

        chevron.image = NSImage(
            systemSymbolName: "chevron.right",
            accessibilityDescription: nil
        )
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevron.contentTintColor = .secondaryLabelColor
        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.isHidden = true
        addSubview(chevron)

        let leading = disclosure.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        disclosureLeading = leading
        let iconAfter = icon.leadingAnchor.constraint(equalTo: disclosure.trailingAnchor)
        iconAfterDisclosure = iconAfter
        let iconLead = icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4)
        iconAtLeading = iconLead
        let labelPlain = label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4)
        labelTrailingPlain = labelPlain
        let labelBeforeChevron = label.trailingAnchor.constraint(equalTo: chevron.leadingAnchor, constant: -6)
        labelTrailingBeforeChevron = labelBeforeChevron

        NSLayoutConstraint.activate([
            leading,
            disclosure.centerYAnchor.constraint(equalTo: centerYAnchor),
            disclosure.widthAnchor.constraint(equalToConstant: Self.disclosureSlot),
            disclosure.heightAnchor.constraint(equalToConstant: Self.disclosureSlot),

            iconAfter,
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: Self.iconSize),
            icon.heightAnchor.constraint(equalToConstant: Self.iconSize),

            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Self.iconSlot - Self.iconSize),
            labelPlain,
            label.centerYAnchor.constraint(equalTo: centerYAnchor),

            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 9),
            chevron.heightAnchor.constraint(equalToConstant: 12)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func prepareForReuse() {
        iconTask?.cancel()
        iconTask = nil
        currentPath = ""
        loadedGeneration = 0
        hasLoadedIcon = false
        super.prepareForReuse()
    }

    /// 切换样式：单元格复用时同一份实例可能在列表/分栏间流转（当前各自独立的表格，
    /// 仍保留这个能力），约束互斥切换，不重建视图
    func applyStyle(_ style: Style) {
        guard self.style != style else { return }
        self.style = style
        let column = style == .column
        iconAfterDisclosure?.isActive = !column
        iconAtLeading?.isActive = column
        labelTrailingPlain?.isActive = !column
        labelTrailingBeforeChevron?.isActive = column
        needsLayout = true
    }

    func configure(
        style: Style,
        name: String,
        depth: Int,
        isDirectory: Bool,
        isExpanded: Bool,
        isExpanding: Bool,
        onToggle: @escaping () -> Void
    ) {
        applyStyle(style)
        textField?.stringValue = name
        self.onToggle = onToggle

        if style == .column {
            // 分栏：无展开三角，右侧箭头表示「还有下一列」
            disclosure.isHidden = true
            disclosure.image = nil
            chevron.isHidden = !isDirectory
            return
        }

        chevron.isHidden = true
        // 三角、图标、文字整体右移：缩进作用于整个内容块，而不是只推文字
        let indent = CGFloat(max(0, depth)) * Self.indentPerLevel
        disclosureLeading?.constant = 2 + indent

        guard isDirectory else {
            disclosure.isHidden = true
            disclosure.image = nil
            return
        }
        disclosure.isHidden = false
        disclosure.alphaValue = isExpanding ? 0.35 : 1
        disclosure.image = NSImage(
            systemSymbolName: isExpanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: isExpanded ? "折叠" : "展开"
        )
    }

    /// 选中行背景被强调时三角转为白色，与系统列表的对比表现一致
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            disclosure.contentTintColor = backgroundStyle == .emphasized
                ? .alternateSelectedControlTextColor
                : .secondaryLabelColor
        }
    }

    @objc private func handleToggle() {
        onToggle?()
    }
}

// MARK: - 行视图

/// 行选中高亮跟随「窗格活动 + 键盘焦点在内容区」：两者都满足才用强调色。
/// 焦点不在内容区（例如刚点了搜索框）时降到弱化色，避免两块高亮同时出现。
/// 状态在绘制时实时查询，不用推送：漏掉一次变更通知就会把错误的高亮留在屏幕上。
final class PaneRowView: NSTableRowView {
    /// 查询当前是否应当用强调色画选中
    var emphasizedProvider: (() -> Bool)?
    /// 当前选中是否来自右键：是则画蓝框，否则交回系统画选中底色
    var contextMenuStyleProvider: (() -> Bool)?

    /// 选中描边的圆角：访达的选中是四角微圆，不是通栏直角块。
    private static let selectionCornerRadius: CGFloat = 5

    override var isEmphasized: Bool {
        get {
            // 窗口失去焦点时，系统把选中整体降为弱化色。
            // 但右键菜单弹出期间菜单窗口会成为 key window，应用本身仍在前台；
            // 这种情况要继续用强调色，否则描边会变成一根失焦灰/白线。
            guard (window?.isKeyWindow ?? true) || NSApp.isActive else { return false }
            return emphasizedProvider?() ?? true
        }
        set { super.isEmphasized = newValue }
    }

    /// 选中行不要系统铺的那层高亮底。
    /// NSTableRowView 默认会先给选中行画一层系统选中背景，再让选中样式画内容；
    /// 系统那层是通栏直角块，会从我们圆角/内缩的边缘漏出来——那一圈「直角大白边」。
    /// 选中行的底色改为与相邻行相同的交替色，选中样式完全由 drawSelection 决定。
    override func drawBackground(in dirtyRect: NSRect) {
        guard isSelected, let tableView = superview as? NSTableView else {
            super.drawBackground(in: dirtyRect)
            return
        }
        // 交替底色由「基色 + 半透明覆盖色」两层叠成（第二层是带 alpha 的白色），
        // 直接铺第二层会显成白色，必须先把基色铺满。
        let colors = NSColor.alternatingContentBackgroundColors
        let row = max(0, tableView.row(for: self))
        let index = colors.isEmpty ? 0 : row % colors.count
        let base = colors.first ?? tableView.backgroundColor
        base.setFill()
        dirtyRect.fill()
        if index > 0, index < colors.count {
            colors[index].setFill()
            dirtyRect.fill()
        }
    }

    /// 选中样式：
    /// - 左键/键盘选中：访达同款蓝色圆角填充块，连续多选合并成一块，只有外圈四角圆角；
    /// - 右键选中：同一块的外轮廓描边，让菜单弹出期间仍能看清选中的是哪些行。
    /// 系统只负责告诉行「被选中了」，底色由 drawBackground 铺。
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none, isSelected else { return }
        guard bounds.width > 4, bounds.height > 2 else { return }

        let radius = Self.selectionCornerRadius
        // 访达选中块与窗格边缘的实测间距约 8pt（4pt 偏挤、16pt 偏空）
        let insetX: CGFloat = 8
        let edgeInset: CGFloat = 1

        guard let tableView = superview as? NSTableView else {
            let visible = visibleRect.isEmpty ? bounds : visibleRect
            let rect = visible.insetBy(dx: insetX, dy: edgeInset)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            paint(path, isOutline: contextMenuStyleProvider?() == true)
            return
        }

        let row = tableView.row(for: self)
        let selected = tableView.selectedRowIndexes
        let hasAbove = row > 0 && selected.contains(row - 1)
        let hasBelow = row + 1 < tableView.numberOfRows && selected.contains(row + 1)

        // 行的 bounds 比可视区宽：style = .inset 的表格会在右侧留出内边距。
        // 按 bounds 画，右边会画进内边距、被裁掉，变成贴边直角；横向必须以可见范围为准。
        let horizontal = visibleRect.isEmpty ? bounds : visibleRect
        let rowRect = NSRect(
            x: horizontal.minX + insetX,
            y: bounds.minY,
            width: max(0, horizontal.width - insetX * 2),
            height: bounds.height
        )

        // 相邻选中行把内侧边多画出一个圆角半径，圆角落在本行边界外被裁掉，
        // 整段选中就拼成一块；只有选区首行的上角、末行的下角保持圆角。
        var rect: NSRect
        if isFlipped {
            let top = rowRect.minY + (hasAbove ? -radius : edgeInset)
            let bottom = rowRect.maxY - (hasBelow ? -radius : edgeInset)
            rect = NSRect(x: rowRect.minX, y: top, width: rowRect.width, height: bottom - top)
        } else {
            let top = rowRect.maxY - (hasAbove ? -radius : edgeInset)
            let bottom = rowRect.minY + (hasBelow ? -radius : edgeInset)
            rect = NSRect(x: rowRect.minX, y: bottom, width: rowRect.width, height: top - bottom)
        }

        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        paint(path, isOutline: contextMenuStyleProvider?() == true)
        // 系统只给未选中的行调 drawSeparator；选中块内部的分隔线要自己补，
        // 否则连续多选是一整块纯色，看不出有几行。
        if hasBelow, contextMenuStyleProvider?() != true {
            drawSelectionSeparator(rowRect)
        }
    }

    /// 选中块内部的行分隔线：取填充色提亮一档，不用灰色
    private func drawSelectionSeparator(_ rowRect: NSRect) {
        let lineY = isFlipped ? bounds.maxY - 1 : bounds.minY
        let lineRect = NSRect(x: rowRect.minX, y: lineY, width: rowRect.width, height: 1)
        let fill = isEmphasized
            ? NSColor.selectedContentBackgroundColor
            : NSColor.unemphasizedSelectedContentBackgroundColor
        (fill.blended(withFraction: 0.12, of: .white) ?? .separatorColor).setFill()
        lineRect.fill()
    }

    /// 行底部的横向分割线：访达的列表每行之间都有一条线，选中块内部也保留，
    /// 这样整块蓝色里仍能数清有几行。选中行上的线取选中色提亮一档，不用灰色。
    override func drawSeparator(in dirtyRect: NSRect) {
        guard let tableView = superview as? NSTableView,
              tableView.gridStyleMask.contains(.solidHorizontalGridLineMask),
              !dirtyRect.isEmpty
        else {
            super.drawSeparator(in: dirtyRect)
            return
        }
        let lineY = isFlipped ? bounds.maxY - 1 : bounds.minY
        let lineRect = NSRect(x: 0, y: lineY, width: bounds.width, height: 1)
        let color: NSColor
        if isSelected {
            let fill = isEmphasized
                ? NSColor.selectedContentBackgroundColor
                : NSColor.unemphasizedSelectedContentBackgroundColor
            color = fill.blended(withFraction: 0.12, of: .white) ?? .separatorColor
        } else {
            color = .separatorColor
        }
        color.setFill()
        lineRect.fill()
    }

    /// 填充块与描边共用同一套几何；右键只换绘制方式，不改选中范围
    private func paint(_ path: NSBezierPath, isOutline: Bool) {
        if isOutline {
            path.lineWidth = 2
            (isEmphasized
                ? NSColor.controlAccentColor
                : NSColor.unemphasizedSelectedContentBackgroundColor
            ).setStroke()
            path.stroke()
        } else {
            (isEmphasized
                ? NSColor.selectedContentBackgroundColor
                : NSColor.unemphasizedSelectedContentBackgroundColor
            ).setFill()
            path.fill()
        }
    }
}

// MARK: - 自定义 NSTableView

final class SwifileTableView: NSTableView {
    var onEmptyAreaClick: (() -> Void)?
    var onRowClickActivate: (() -> Void)?
    /// 空白区域使用的菜单（作用于当前目录）
    var emptyAreaMenu: NSMenu?
    /// 键盘焦点进入/离开表格
    var onFocusChange: ((Bool) -> Void)?


    /// 本次 / 上一次 mouseDown 落到的行（-1 表示空白区域）；双击校验用
    private(set) var lastClickRow = -1
    private(set) var previousClickRow = -1

    /// 当前这次选中变化是否由右键触发：分栏据此只选中，不展开下一列
    private(set) var isContextMenuSelection = false
    /// 当前选中是否保持右键样式（蓝框）；左键/键盘选中会退回系统底色
    private(set) var isContextMenuSelectionStyle = false

    func setContextMenuSelectionStyle(_ enabled: Bool) {
        guard isContextMenuSelectionStyle != enabled else { return }
        isContextMenuSelectionStyle = enabled
        enumerateAvailableRowViews { rowView, _ in
            rowView.needsDisplay = true
        }
    }

    /// 双击打开某一行：cc >= 2 的点击由本视图自判后回调，不再走原生 doubleAction
    var onRowDoubleClick: ((Int) -> Void)?

    /// 双击校验：系统的 clickCount 判定不看两次点击是否落在同一行，快速点相邻两行
    /// （点第一行再点第二行）也会累计成双击、把第二行打开。这里要求「触发双击的
    /// 这次点击」与「上一次点击」落在同一行才算双击；校验后重置记录，防止三击再触发一次。
    func consumeDoubleClick(row: Int) -> Bool {
        defer {
            previousClickRow = -1
            lastClickRow = -1
        }
        return previousClickRow == row
    }

    /// 空白区域给目录级操作，行上仍用文件菜单。
    /// 空白区域右键先清掉高亮：菜单作用于目录，残留的选中行会让人误以为作用于那个文件。
    /// 行上右键则相反：访达是「右键按下即选中」，未选中项变成唯一选中，
    /// 已在多选里的项保持整组；并让表格拿焦点、激活窗格，高亮才是蓝色而不是失焦灰。
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: point)
        if clickedRow < 0 {
            setContextMenuSelectionStyle(false)
            if let emptyAreaMenu {
                isContextMenuSelection = true
                deselectAll(nil)
                isContextMenuSelection = false
                return emptyAreaMenu
            }
            return super.menu(for: event)
        }
        // 默认菜单路径保留给键盘等场景；鼠标右键走下面的 rightMouseDown
        window?.makeFirstResponder(self)
        setContextMenuSelectionStyle(true)
        if !selectedRowIndexes.contains(clickedRow) {
            isContextMenuSelection = true
            selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
            isContextMenuSelection = false
        }
        onRowClickActivate?()
        return super.menu(for: event)
    }

    /// 右键：选中目标后自己从滚动视图弹出菜单。
    /// 不能交给 NSView 默认的右键路径：默认会把表格当成菜单宿主，
    /// macOS 26 会在选中行外再套一圈白色「菜单焦点框」，和自绘圆角描边叠成大白边。
    override func rightMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: point)
        if clickedRow < 0 {
            // 空白区域：菜单作用于目录，先清掉行高亮（保持原有行为）
            setContextMenuSelectionStyle(false)
            isContextMenuSelection = true
            deselectAll(nil)
            isContextMenuSelection = false
            if let emptyAreaMenu {
                popUp(menu: emptyAreaMenu, at: point)
            }
            return
        }
        window?.makeFirstResponder(self)
        // 右键选中保持蓝框，直到下一次左键/键盘选中
        setContextMenuSelectionStyle(true)
        if !selectedRowIndexes.contains(clickedRow) {
            isContextMenuSelection = true
            selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
            isContextMenuSelection = false
        }
        onRowClickActivate?()
        if let menu {
            popUp(menu: menu, at: point)
        }
    }

    /// 菜单宿主换成滚动视图：表格不再是菜单所有者，系统就不会再给选中行画白色焦点框。
    private func popUp(menu: NSMenu, at point: NSPoint) {
        guard let scrollView = enclosingScrollView else { return }
        menu.popUp(
            positioning: nil,
            at: convert(point, to: scrollView),
            in: scrollView
        )
    }

    override func mouseDown(with event: NSEvent) {
        // 控制键点按与右键同一个菜单语义（访达同款）
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        // 左键选中恢复系统背景色，不再保留右键的蓝框
        setContextMenuSelectionStyle(false)
        let localPoint = convert(event.locationInWindow, from: nil)
        let clickedRow = row(at: localPoint)
        // 点击行序：双击校验要知道「本次」与「上一次」分别落在哪一行
        previousClickRow = lastClickRow
        lastClickRow = clickedRow
        if clickedRow < 0 {
            // 空白区按下也要让表格拿到键盘焦点：否则框选出来的选中会一直是
            // 未聚焦的灰色（分栏里尤其明显，用户看到的就是「选不中、发灰」）
            window?.makeFirstResponder(self)
            onEmptyAreaClick?()
            deselectAll(nil)
            // 空白区域按下开始框选：拖动时按矩形覆盖的行实时更新选中（访达同款）。
            // 不交给 super：默认实现不会再跟踪空白区的拖动。
            marqueeOrigin = localPoint
            marqueeRect = .zero
            needsDisplay = true
        } else {
            // 先完成选中，再切换窗格焦点。焦点切换会带动一轮窗口重绘，
            // 排在选中之前会让点击那一行的反馈慢半拍。
            // 修饰键必须读事件自己的 flags：NSEvent.modifierFlags 是「当前键盘状态」，
            // 与正在处理的这次点击不一定一致，会把 ⌘ 点选当成普通点击先替换、
            // 再被系统按 ⌘ 切换掉，表现为「⌘ 点选把选中清空」。
            if !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.shift) {
                selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
            }
            onRowClickActivate?()
            // 双击起手的点击（clickCount >= 2）不交给 NSTableView 的默认处理：
            // 1. 它会把「第一击的行 + 当前行」一起选中，快速点相邻两行会出现两行同时高亮；
            // 2. 它的内部跟踪循环（等 mouseUp）会占住事件派发，快速连点时后续点击延迟几百毫秒；
            // 3. 不交给它也就不会再有 doubleAction，双击打开改由这里判定并回调。
            // 双击成立条件：与上一次点击落在同一行（系统的 clickCount 不区分落在哪一行）。
            if event.clickCount >= 2,
               !event.modifierFlags.contains(.command),
               !event.modifierFlags.contains(.shift) {
                let sameRow = previousClickRow == clickedRow
                // 重置行序，防止三击再打开一次
                previousClickRow = -1
                lastClickRow = -1
                if sameRow {
                    onRowDoubleClick?(clickedRow)
                }
                return
            }
            super.mouseDown(with: event)
        }
    }

    // MARK: 空白区域框选

    /// 框选起点（nil = 未在框选）；rect 是当前框选矩形（表格坐标）
    private var marqueeOrigin: NSPoint?
    private var marqueeRect: NSRect = .zero

    override func mouseDragged(with event: NSEvent) {
        guard let origin = marqueeOrigin else {
            super.mouseDragged(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        marqueeRect = NSRect(
            x: min(origin.x, point.x),
            y: min(origin.y, point.y),
            width: abs(origin.x - point.x),
            height: abs(origin.y - point.y)
        )
        applyMarqueeSelection()
        // 拖到可见区外时自动滚动，和系统列表行为一致
        autoscroll(with: event)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard marqueeOrigin != nil else {
            super.mouseUp(with: event)
            return
        }
        marqueeOrigin = nil
        marqueeRect = .zero
        needsDisplay = true
    }

    /// 框选矩形覆盖到的行整体选中（列表视图按行判定，不按像素）
    private func applyMarqueeSelection() {
        guard marqueeRect.width >= 1 || marqueeRect.height >= 1 else { return }
        // 纯竖直拖动时矩形宽度为 0，rows(in:) 会判成不相交、一行都选不中；
        // 撑到 1pt，让命中的是「扫过的行」而不是「有面积的矩形」
        var rect = marqueeRect
        rect.size.width = max(rect.width, 1)
        rect.size.height = max(rect.height, 1)
        let range = rows(in: rect)
        guard range.length > 0 else {
            if !selectedRowIndexes.isEmpty { deselectAll(nil) }
            return
        }
        let indexes = IndexSet(integersIn: range.location..<(range.location + range.length))
        if indexes != selectedRowIndexes {
            selectRowIndexes(indexes, byExtendingSelection: false)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard marqueeOrigin != nil, marqueeRect.width > 0 || marqueeRect.height > 0 else { return }
        let path = NSBezierPath(rect: marqueeRect)
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        path.fill()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    /// 改名框跟随布局：行位置随列宽与滚动变化，由外部在 layout/滚动时回调
    var renameFieldLayoutHandler: (() -> Void)?

    /// 键盘焦点进入/离开表格：选中色要跟着焦点变强调或弱化
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChange?(false) }
        return resigned
    }

    override func layout() {
        super.layout()
        syncColumnsForVisibleWidth()
        clampHorizontalOffset()
        // 改名框是表格子视图，行位置随列宽/滚动变化，每帧重新贴一次
        renameFieldLayoutHandler?()
    }

    /// 列表/分栏表格只允许纵向滚动。
    /// 拖拽经过其它窗格时 AppKit 的拖拽自动滚动会把源表格往横向带（表格比 clip 宽一点），
    /// 表现为整块内容偏左、像多出了横向滚动条；这里统一把横向原点钉回 0。
    override func autoscroll(with event: NSEvent) -> Bool {
        let handled = super.autoscroll(with: event)
        clampHorizontalOffset()
        return handled
    }

    private func clampHorizontalOffset() {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        guard clip.bounds.origin.x != 0 else { return }
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y))
        scrollView.reflectScrolledClipView(clip)
    }

    /// 侧栏展开动画期间，右侧内容区只逐帧右移、宽度到动画结束才提交，
    /// 表格的 clip 宽度全程不变；因此监听滚动视图的原点/尺寸变化，
    /// 用「窗口右边缘 − 表格起点」算出真正可见宽度，提前收缩名称列。
    private var frameObservers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installFrameObserversIfNeeded()
    }

    private func installFrameObserversIfNeeded() {
        guard frameObservers.isEmpty, let scrollView = enclosingScrollView else { return }
        scrollView.postsFrameChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        let handler: (Notification) -> Void = { [weak self] _ in
            self?.syncColumnsForVisibleWidth()
            // 任何横向偏移都立刻归零（含拖拽自动滚动产生的偏移）
            self?.clampHorizontalOffset()
            // 滚动或窗口尺寸变化时，改名框要跟着那一行走
            self?.renameFieldLayoutHandler?()
        }
        for (name, object) in [
            (NSView.frameDidChangeNotification, scrollView),
            (NSView.frameDidChangeNotification, scrollView.contentView),
            (NSView.boundsDidChangeNotification, scrollView.contentView)
        ] {
            frameObservers.append(
                center.addObserver(forName: name, object: object, queue: .main, using: handler)
            )
        }
    }

    deinit {
        for observer in frameObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 名称列吸收剩余宽度（访达同款）。
    /// 宽度基准取「真正可见的宽度」而不是 clip 宽度：侧栏展开动画期间
    /// clip 宽度不变、只有起点右移，用 clip 宽度算会让右侧列被推出窗口。
    /// 名称列按绝对值计算（不做差值累加），避免动画中间帧把列宽推歪；
    /// 名称压到 minWidth 后仍溢出时，右侧列依次压到 minWidth 兜底。
    func syncColumnsForVisibleWidth() {
        guard let scrollView = enclosingScrollView, let window else { return }
        let clipWidth = scrollView.contentView.bounds.width
        guard clipWidth > 1 else { return }
        let originX = scrollView.convert(.zero, to: window.contentView).x
        let windowWidth = window.contentView?.bounds.width ?? window.frame.width
        let visibleWidth = min(clipWidth, max(0, windowWidth - originX))
        guard visibleWidth > 1 else { return }

        guard let nameCol = tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("name")) else { return }
        let fixedColumns = tableColumns.filter { $0 !== nameCol }

        let othersWidth = fixedColumns.reduce(0) { $0 + $1.width }
        let target = max(visibleWidth - othersWidth, nameCol.minWidth)
        if abs(nameCol.width - target) > 0.5 {
            nameCol.width = target
        }

        // 名称列压到 minWidth 还放不下时，右侧列依次压到 minWidth 兜底
        var overflow = tableColumns.reduce(0) { $0 + $1.width } - visibleWidth
        if overflow > 0 {
            for col in fixedColumns {
                let shrinkable = col.width - col.minWidth
                guard shrinkable > 0 else { continue }
                let shrink = min(shrinkable, overflow)
                col.width -= shrink
                overflow -= shrink
                if overflow <= 0 { break }
            }
        }
    }
}

// MARK: - 表头

final class FileTableHeaderView: NSTableHeaderView {
    override func draw(_ dirtyRect: NSRect) {
        // 跟随系统外观取色，避免硬编码浅色在深色模式下错色
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
        super.draw(dirtyRect)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 24)
    }
}

extension NSColor {
    convenience init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var rgb: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&rgb)
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}
