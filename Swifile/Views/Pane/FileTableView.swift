import SwiftUI
import AppKit
import Observation

/// 选中变化的来源：右键只落下选中态，不展开/截断分栏（访达同款）。
enum FileSelectionSource: Equatable {
    case regular
    case contextMenu
}

// MARK: - 高性能 NSTableView 桥接
/// - 行/单元格复用
/// - O(1) fileGeneration 判断是否 reload
/// - 选择写入独立 SelectionStore，不经过 PaneState，避免内容树刷新
/// - 通过 withObservationTracking 监听 store.generation，外部清空时仍能同步
/// - 图标经 IconService 异步加载
@MainActor
struct FileTableView: NSViewRepresentable, Equatable {
    /// 同一套表格的两种用法：完整列表（多列 + 表头）与分栏里的单列（只有名称，无表头）。
    /// 分栏复用列表，是为了让选中色、⌘/⇧ 多选、框选、双击、右键、拖出天然一致。
    enum Mode {
        case list
        case column
    }

    var mode: Mode = .list
    let files: [FileItem]
    let fileGeneration: UInt64
    let activity: PaneActivity
    let selectionStore: SelectionStore
    let onDoubleClick: (FileItem) -> Void
    let paneId: UUID
    let onActivate: () -> Void
    let quickAccess: QuickAccessManager
    let staging: StagingState
    let preview: PreviewState
    let onRefresh: () -> Void
    /// 当前目录：空白区域右键的菜单作用于它
    let directory: URL
    /// 窗格状态：新建、粘贴、重命名等动作需要回写告警框与选中
    let pane: PaneState
    /// 行内改名请求：由窗格发起，本视图负责落到具体那一行
    let renameRequest: PaneState.RenameRequest?
    let sortField: SortField
    let sortOrder: SortOrder
    let onSortChange: (SortField) -> Void
    /// 查询目录是否处于原地展开状态（单元格渲染用）
    let isExpanded: (URL) -> Bool
    /// 查询目录子项是否仍在读取中（单元格渲染用）
    let isExpanding: (URL) -> Bool
    /// 点击展开三角
    let onToggleExpand: (FileItem) -> Void
    /// 选中变化回调（分栏用：展开右列 / 预览）。列表视图传 nil，选中由窗格统一观察
    var onSelectionChanged: (([FileItem], FileSelectionSource) -> Void)? = nil

    /// 父级因工具栏、焦点等无关状态重算时，不触发其它窗格的 AppKit 桥接更新。
    /// 文件内容由 fileGeneration 表示；选择和活动状态各自由 Coordinator 直接观察。
    nonisolated static func == (lhs: FileTableView, rhs: FileTableView) -> Bool {
        lhs.paneId == rhs.paneId &&
            lhs.mode == rhs.mode &&
            lhs.directory == rhs.directory &&
            lhs.fileGeneration == rhs.fileGeneration &&
            lhs.renameRequest?.token == rhs.renameRequest?.token
    }

    func makeCoordinator() -> FileTableCoordinator {
        FileTableCoordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        // 浮动滚动条（访达同款）：滚动时浮现、不占布局宽度。
        // 「始终显示滚动条」偏好下的旧式滚动条会把可用宽度压掉一条。
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false

        let tableView = SwifileTableView()
        let coordinator = context.coordinator
        tableView.onEmptyAreaClick = { [weak coordinator] in
            // 仅空白区域：激活 + 清空选择
            coordinator?.handleEmptyClick()
        }
        tableView.onRowClickActivate = { [weak coordinator] in
            coordinator?.parent.onActivate()
        }
        tableView.onFocusChange = { [weak coordinator] in
            coordinator?.handleFocusChange($0)
        }
        // 与访达同款外观：内缩圆角选中 + 交替行背景（斑马纹）。
        // 这两项本来就是 AppKit 的原生能力，先前被关掉后改为自行绘制，反而与系统不一致。
        tableView.style = .inset
        // 选中样式由 PaneRowView 自绘（访达同款圆角描边）。保留 .regular 让行视图
        // 拿到 isSelected，但选中底由 drawBackground 自己铺、描边由 drawSelection 自己画。
        tableView.usesAlternatingRowBackgroundColors = true
        // 访达列表的默认行高即 24pt
        tableView.rowHeight = 24
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.headerView = mode == .list ? FileTableHeaderView() : nil
        // 内容背景色：交替行背景（斑马纹）以它为基准绘制，透明背景会让斑马纹不可见
        tableView.backgroundColor = .controlBackgroundColor
        // 行之间的横向分割线交给 PaneRowView 自绘（选中块内部也保留），
        // 这里打开网格开关，具体颜色按选中状态适配
        tableView.gridStyleMask = .solidHorizontalGridLineMask
        tableView.gridColor = .separatorColor
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.allowsColumnReordering = false
        // 拖拽搬运：应用内拖动=移动（剪切粘贴），拖到其它应用时移动/复制都允许。
        // 应用内的另外两种视图（图标格、暂存区）走 SwiftUI 拖拽，跨窗口同属应用内。
        // 表格同时作为拖放目标：NSTableView 是独立 AppKit 视图，会挡住外层
        // SwiftUI dropDestination 的命中，所以列表/分栏必须自己注册并实现拖放。
        tableView.registerForDraggedTypes([.fileURL])
        // 表格自己的拖放反馈（整表蓝框/插入线）关掉：目标提示统一由窗格级固定边框负责，
        // 否则拖进窗格会出现「表格一个框 + 窗格一个框」两层蓝线
        tableView.draggingDestinationFeedbackStyle = .none
        tableView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        tableView.setDraggingSourceOperationMask([.move, .copy], forLocal: false)

        // 图标与名称合并在同一列：展开子项时三角、图标、名称整体右移，与访达一致
        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = "名称"
        nameCol.width = 200
        nameCol.minWidth = 120
        // 行内重命名由 FileNameCell 自己接管编辑态（见 beginRenaming），
        // 名称列保持不可编辑：否则单击文字就会进编辑态，抢掉选中与双击。
        nameCol.isEditable = false
        nameCol.sortDescriptorPrototype = NSSortDescriptor(key: "name", ascending: true)
        // 名称列吃掉表格的剩余宽度（访达同款）。不用系统的 autoresizingMask：
        // 它只在窗口拖动这类活 resize 里生效，切换视图/布局的一次性 frame 变化
        // 不触发重算，名称列会保持初始宽把右侧列挤出可视区。改为表格自己在
        // layout() 里吸收宽度差值（见 SwifileTableView.syncNameColumnWidth）。
        nameCol.resizingMask = .userResizingMask
        tableView.addTableColumn(nameCol)

        // 分栏只有名称一列，其余列只在完整列表里出现
        if mode == .list {
            let dateCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("date"))
            dateCol.title = "修改日期"
            dateCol.width = 140
            dateCol.minWidth = 100
            dateCol.isEditable = false
            dateCol.sortDescriptorPrototype = NSSortDescriptor(key: "date", ascending: true)
            dateCol.resizingMask = .userResizingMask
            dateCol.headerCell.alignment = .left
            tableView.addTableColumn(dateCol)

            let sizeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("size"))
            sizeCol.title = "大小"
            sizeCol.width = 60
            sizeCol.minWidth = 50
            sizeCol.maxWidth = 80
            sizeCol.isEditable = false
            sizeCol.sortDescriptorPrototype = NSSortDescriptor(key: "size", ascending: true)
            sizeCol.resizingMask = .userResizingMask
            sizeCol.headerCell.alignment = .left
            tableView.addTableColumn(sizeCol)

            let typeCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("type"))
            typeCol.title = "类型"
            typeCol.width = 80
            typeCol.minWidth = 60
            typeCol.isEditable = false
            typeCol.sortDescriptorPrototype = NSSortDescriptor(key: "type", ascending: true)
            typeCol.resizingMask = .userResizingMask
            tableView.addTableColumn(typeCol)
        }

        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator
        tableView.doubleAction = #selector(FileTableCoordinator.handleDoubleClick(_:))
        tableView.target = context.coordinator
        // 双击打开的自判路径：cc >= 2 的点击不交给原生处理（见 mouseDown），判定成立后由这里打开
        tableView.onRowDoubleClick = { [weak coordinator] row in
            coordinator?.openRow(row)
        }
        tableView.menu = createContextMenu(coordinator: context.coordinator)
        // 空白区域返回目录级菜单，行上仍是文件菜单
        tableView.emptyAreaMenu = context.coordinator.makeDirectoryMenu()

        context.coordinator.tableView = tableView
        context.coordinator.currentFiles = files
        context.coordinator.lastPaneId = paneId
        context.coordinator.lastFileGeneration = fileGeneration
        context.coordinator.rebuildIndex()
        context.coordinator.lastIsActive = activity.isActive
        context.coordinator.activity = activity
        context.coordinator.selectionStore = selectionStore
        context.coordinator.lastSelectionGeneration = selectionStore.generation
        context.coordinator.applySelectionToTable(selectionStore.urls, tableView: tableView)
        context.coordinator.startObservingSelection()
        context.coordinator.startObservingActivity()
        tableView.renameFieldLayoutHandler = { [weak coordinator] in
            coordinator?.layoutRenamingField()
        }

        scrollView.documentView = tableView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let tableView = scrollView.documentView as? NSTableView else { return }
        let coordinator = context.coordinator

        coordinator.parent = self
        if coordinator.lastDirectory != directory {
            coordinator.lastDirectory = directory
            // 换了目录，之前没落地的改名请求作废，避免在别的目录里突然进入改名
            coordinator.clearPendingRename()
            // 新目录从顶部开始显示（复用同一个表格时滚动位置要归零）
            coordinator.resetScrollOnNextReload = true
        }
        if coordinator.activity !== activity {
            coordinator.activity = activity
            coordinator.lastIsActive = activity.isActive
            coordinator.startObservingActivity()
        }
        if coordinator.selectionStore !== selectionStore {
            coordinator.selectionStore = selectionStore
            coordinator.lastSelectionGeneration = selectionStore.generation
            coordinator.startObservingSelection()
        }

        // 0) 行内改名请求：先记为待办，等对应行出现在数据源里再落地
        if coordinator.lastRenameToken != renameRequest?.token {
            coordinator.lastRenameToken = renameRequest?.token
            if let request = renameRequest {
                coordinator.enqueueRename(request)
            }
        }

        // 1) 文件数据：O(1) generation。切换布局后若窗格位置变化，也必须刷新数据源。
        // 数据源和行号索引必须与表格重载同时生效：提前替换会让「点击行号 → 文件」的换算
        // 在表格仍显示旧内容的这段时间里指向错误的文件。
        if coordinator.lastPaneId != paneId || coordinator.lastFileGeneration != fileGeneration {
            coordinator.lastPaneId = paneId
            coordinator.lastFileGeneration = fileGeneration
            coordinator.scheduleReload(
                files: files,
                scrollView: scrollView,
                selectionStore: selectionStore
            )
            return
        }

        // 2) 活动状态由 Coordinator 直接监听，不参与内容树更新
        // 3) 选择（父视图因其他原因刷新时顺带对齐）
        if coordinator.lastSelectionGeneration != selectionStore.generation {
            coordinator.lastSelectionGeneration = selectionStore.generation
            coordinator.applySelectionToTable(selectionStore.urls, tableView: tableView)
        }

        // 4) 排序指示：同步给表格，系统才会在表头绘制升降序箭头。
        // 分栏没有表头，跳过这里（否则会触发没有意义的排序指示回写）
        if mode == .list {
            let desiredKey = sortField.rawValue
            let desiredAscending = sortOrder == .ascending
            let currentDescriptor = tableView.sortDescriptors.first
            if currentDescriptor?.key != desiredKey || currentDescriptor?.ascending != desiredAscending {
                coordinator.isSyncingSort = true
                tableView.sortDescriptors = [NSSortDescriptor(key: desiredKey, ascending: desiredAscending)]
                tableView.highlightedTableColumn = tableView.tableColumns.first {
                    $0.identifier.rawValue == desiredKey
                }
                coordinator.isSyncingSort = false
            }
        }
    }

    /// 列表视图的行右键菜单。顺序、分组、标题、图标、快捷键都取自 FileMenuLayout 与
    /// FileMenuCommand，与列视图、图标视图的 SwiftUI 菜单共用同一份定义。
    private func createContextMenu(coordinator: FileTableCoordinator) -> NSMenu {
        let menu = NSMenu()
        menu.delegate = coordinator

        for slot in FileMenuLayout.fileSlots {
            switch slot {
            case .separator:
                menu.addItem(.separator())
            case .command(let command):
                menu.addItem(coordinator.makeRowMenuItem(command))
            }
        }
        return menu
    }

}
