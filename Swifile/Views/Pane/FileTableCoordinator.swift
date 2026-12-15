import SwiftUI
import AppKit
import Observation

// MARK: - 列表视图 Coordinator
/// 从 FileTableView.swift 拆出（纯代码搬移）：表格委托/数据源、行内改名、
/// 右键菜单与「打开方式」子菜单、单元格图标加载都集中在这里。
    // MARK: - Coordinator

    @MainActor
    final class FileTableCoordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource, NSMenuDelegate, NSTextFieldDelegate {
        var parent: FileTableView
        var currentFiles: [FileItem] = []
        var rowIndexByURL: [URL: Int] = [:]
        weak var tableView: NSTableView?

        var isSyncing = false
        var lastSyncedSelection: Set<URL> = []
        var lastIsActive: Bool = false
        var lastPaneId: UUID
        var lastFileGeneration: UInt64 = 0
        var lastSelectionGeneration: UInt64 = 0
        var activity: PaneActivity?
        var selectionStore: SelectionStore?
        private var observingSelection = false
        private var observingActivity = false
        private var reloadScheduled = false
        /// 等待与表格重载同时生效的数据源
        private var pendingFiles: [FileItem]?
        /// 回写排序指示时的防重入标志
        var isSyncingSort = false
        /// 「打开方式」子菜单控制器。NSMenu.delegate 是弱引用，必须在这里持有
        private var openWithMenuControllers: [OpenWithMenuController] = []
        /// 已消费的改名请求 token，避免同一条请求反复触发
        var lastRenameToken: UInt64?
        /// 待落地的改名请求：目标行还没出现在数据源里时先记着
        private var pendingRename: PaneState.RenameRequest?
        /// 上一次的目录：换目录时作废未落地的改名
        var lastDirectory: URL?
        /// 下一次重载是否把滚动位置归零（换目录时置位）
        var resetScrollOnNextReload = false
        /// 上一次真正显示过的目录：重载时目录变了就强制归零
        private var lastReloadedDirectory: URL?

        deinit {
            if let monitor = renameClickMonitor {
                NSEvent.removeMonitor(monitor)
            }
        }
        /// 正在改名的输入框。作为表格子视图浮在行上方，不属于单元格，
        /// 因此目录刷新重建单元格时不会被打断（新建后紧接着的那次刷新就是例子）。
        private var renameField: NSTextField?
        /// 改名框对应的文件，提交与跟随滚动时用
        private var renamingURL: URL?
        /// 改名期间的窗口级点击监听（点别处即提交）
        private var renameClickMonitor: Any?

        init(parent: FileTableView) {
            self.parent = parent
            self.currentFiles = parent.files
            self.lastIsActive = parent.activity.isActive
            self.lastPaneId = parent.paneId
            self.lastFileGeneration = parent.fileGeneration
            self.activity = parent.activity
            self.selectionStore = parent.selectionStore
            super.init()
            rebuildIndex()
        }

        func rebuildIndex() {
            var map: [URL: Int] = [:]
            map.reserveCapacity(currentFiles.count)
            for (i, file) in currentFiles.enumerated() {
                map[file.url] = i
            }
            rowIndexByURL = map
        }

        // MARK: - 行内改名

        /// 改名链路的诊断输出。SWIFILE_RENAME_DEBUG=1 时打开。
        /// 编辑态这类「看得见但摸不着」的问题，只靠读代码推不出来，必须有实测日志。
        private func renameLog(_ message: @autoclosure () -> String) {
            guard ProcessInfo.processInfo.environment["SWIFILE_RENAME_DEBUG"] == "1" else { return }
            NSLog("[rename] %@", message())
        }

        /// 记下改名请求，等目标行进入数据源后再进入编辑态。
        /// 新建文件夹会先刷新目录，请求到达时行可能还没出现。
        func enqueueRename(_ request: PaneState.RenameRequest) {
            pendingRename = request
            renameLog("enqueue token=\(request.token) url=\(request.url.lastPathComponent) rows=\(currentFiles.count)")
            // 这里通常发生在 updateNSView 期间：等这一帧结束再落地，
            // 否则会一边更新视图一边修改窗格状态
            DispatchQueue.main.async { [weak self] in
                self?.applyPendingRename()
            }
        }

        func clearPendingRename() {
            if pendingRename != nil { renameLog("clearPendingRename（换目录丢弃）") }
            pendingRename = nil
        }

        private func applyPendingRename() {
            guard let request = pendingRename else { return }
            guard tableView != nil else {
                renameLog("apply 跳过：tableView 为 nil")
                return
            }
            guard let row = rowIndexByURL[request.url.standardizedFileURL] else {
                renameLog("apply 暂缓：行还没出现（rows=\(currentFiles.count)）")
                return
            }
            pendingRename = nil
            renameLog("apply 命中 row=\(row)")
            // 先消费请求：改名过程中目录会刷新，不能让同一条请求再触发一次
            parent.pane.consumeRenameRequest(token: request.token)
            beginRenaming(row: row)
        }

        /// 让某一行的名称进入行内编辑。
        ///
        /// 改名框是浮在表格上方的独立输入框，不属于单元格：
        /// 访达同样是这个结构。把输入框做进单元格里会有两个后果——
        /// 目录刷新一重建单元格编辑态就被销毁（新建文件夹后紧接着就刷新一次），
        /// 而且受单元格裁剪影响，边框和焦点环都画不完整。
        private func beginRenaming(row: Int) {
            guard let tableView, row >= 0, row < currentFiles.count else {
                renameLog("begin 跳过：row=\(row) 越界或表格为空")
                return
            }
            endRenaming(commit: false)

            let file = currentFiles[row]
            tableView.scrollRowToVisible(row)
            // 挂到 clipView 而不是 tableView：tableView.reloadData() 会重建自己的
            // 全部子视图，直接把输入框挂上去会被那次刷新清掉（新建文件夹后紧接着
            // 就会刷新一次，表现为「闪一下就没了」）。clipView 是表格的滚动容器，
            // reloadData 不碰它；它的子视图还随滚动一起移动，正好是访达的行为。
            guard let clipView = tableView.enclosingScrollView?.contentView else {
                renameLog("begin 跳过：拿不到 clipView")
                return
            }
            guard let frame = nameFieldFrame(row: row, in: clipView) else {
                renameLog("begin 跳过：量不到名称文字位置 row=\(row)")
                return
            }
            renameLog("begin row=\(row) name=\(file.name) frame=\(frame)")

            let field = NSTextField(frame: frame)
            field.stringValue = file.name
            field.font = .systemFont(ofSize: 13)
            field.isBordered = true
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.drawsBackground = true
            field.backgroundColor = .textBackgroundColor
            field.textColor = .labelColor
            // 明确的焦点环：深色模式下只靠 1px 描边根本看不出输入范围
            field.focusRingType = .default
            field.lineBreakMode = .byTruncatingTail
            field.delegate = self
            field.target = self
            field.action = #selector(renameFieldAction(_:))
            clipView.addSubview(field)

            renameField = field
            renamingURL = file.url
            // 右键菜单发起的改名：退出整行描边态；行选中强弱改由改名态决定
            (tableView as? SwifileTableView)?.setContextMenuSelectionStyle(false)
            // 强调色在改名期间降为弱化色，可见行立刻重绘才不会有一下蓝一下灰的过渡
            refreshVisibleRows(tableView)
            installRenameClickMonitor()

            tableView.window?.makeFirstResponder(field)
            if let editor = field.currentEditor() as? NSTextView {
                editor.selectedRange = FileNameRange.baseName(
                    of: file.name,
                    isDirectory: file.isDirectory
                )
            }
        }

        /// 名称文字在改名框宿主视图坐标系里的位置。
        ///
        /// 必须先把布局跑完再量：单元格可能是刚创建的（新建文件夹的下一帧就是），
        /// 此时 Auto Layout 还没执行，label 的 bounds 是 4×0（实测值），
        /// 照着量会得到一个贴在三角上的小方块。强制布局后才是真实的 162×16。
        private func nameFieldFrame(row: Int, in host: NSView) -> NSRect? {
            guard let tableView else { return nil }
            tableView.layoutSubtreeIfNeeded()
            guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: true),
                  let label = (cell as? FileNameCell)?.textField else { return nil }

            // 先在表格坐标系里算好，再整体换算到宿主，避免两套坐标混用
            let labelRect = label.convert(label.bounds, to: tableView)
            let font = label.font ?? .systemFont(ofSize: 13)
            let textWidth = ceil((label.stringValue as NSString)
                .size(withAttributes: [.font: font]).width)
            // 右边界取名称列右侧：长名字铺到列尾，不压到「修改日期」列
            let columnRight = tableView.rect(ofColumn: 0).maxX
            let maxWidth = max(72, columnRight - labelRect.minX - 6)
            // 只比文字宽一点点：框贴着名字，读起来是「这个名字在编辑」
            let width = min(max(96, textWidth + 16), maxWidth)

            // 输入框只比文字高一点：占满整行会像是「另盖了一层东西」而不是名字本身在编辑。
            // 垂直居中于文字，焦点环仍画得下。
            let height: CGFloat = 20
            // 左侧让出圆角边框的文字内缩（实测 NSTextFieldCell 的 drawingRect
            // 把文字往里推 4pt）：输入框左边缘取 -4，框内文字才正好落在原位置，
            // 进入编辑时那一瞬间文字不会横向跳一下。
            let rect = NSRect(
                x: labelRect.minX - 4,
                y: labelRect.midY - height / 2,
                width: width,
                height: height
            )
            return host.convert(rect, from: tableView)
        }

        /// 跟随滚动与窗口尺寸变化，让改名框始终贴着那一行。
        /// 行被滚出可视区域时不结束编辑：框随内容一起滚走又滚回，
        /// 只有那一行真的没了（文件被删）才收尾。
        func layoutRenamingField() {
            guard let field = renameField, let host = field.superview,
                  let url = renamingURL else { return }
            guard let row = rowIndexByURL[url] else {
                endRenaming(commit: true, reason: "目标行已不在列表")
                return
            }
            guard let frame = nameFieldFrame(row: row, in: host) else { return }
            field.frame = frame
        }

        // MARK: 点别处结束

        /// 改名期间装一个窗口级点击监听：点列表、工具栏、侧栏、其它窗格都算
        /// 「确认并退出」。只靠字段失焦不够——工具栏按钮这类控件不抢第一响应者，
        /// 点上去编辑态会一直留着（访达是点哪都退出）。
        private func installRenameClickMonitor() {
            guard renameClickMonitor == nil else { return }
            renameClickMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.handleClickOutsideRenameField(event)
                }
                return event
            }
        }

        private func removeRenameClickMonitor() {
            guard let monitor = renameClickMonitor else { return }
            NSEvent.removeMonitor(monitor)
            renameClickMonitor = nil
        }

        private func handleClickOutsideRenameField(_ event: NSEvent) {
            guard let field = renameField, let window = field.window else { return }
            // 其它窗口的点击不归这里管
            guard event.window === window else { return }
            let point = field.convert(event.locationInWindow, from: nil)
            guard !field.bounds.contains(point) else { return }
            endRenaming(commit: true, reason: "点别处")
        }

        /// 结束改名。commit 为 true 时按当前文字提交，否则丢弃。
        private func endRenaming(commit: Bool, reason: String = "") {
            guard let field = renameField else { return }
            let name = field.stringValue
            let url = renamingURL
            renameLog("end commit=\(commit) reason=\(reason.isEmpty ? "-" : reason) name=\(name)")
            // 点别处的收尾不能抢走那次点击的焦点：先看这一击是不是落在本窗格表格上，
            // 是的话把焦点还给表格，否则交给原本要接收点击的控件。
            let parentWindow = field.window
            let wasInTable = parentWindow?.firstResponder is NSTextView
            // 先清状态再动焦点：清空 delegate 与状态后，
            // makeFirstResponder 触发的 controlTextDidEndEditing 会被 guard 挡住，不会二次进入
            renameField = nil
            renamingURL = nil
            removeRenameClickMonitor()

            field.delegate = nil
            field.target = nil
            field.action = nil
            if wasInTable, let tableView = self.tableView, let parentWindow {
                parentWindow.makeFirstResponder(tableView)
            }
            field.removeFromSuperview()
            // 改名结束，行选中恢复强调色
            if let tableView = self.tableView { refreshVisibleRows(tableView) }

            guard commit, let url else { return }
            // 名字没变就什么都不做，免得多刷一次目录
            let original = currentFiles.first(where: { $0.url == url })?.name
                ?? url.lastPathComponent
            guard name != original else { return }
            PaneOperations.rename(url, to: name, in: parent.pane)
        }

        /// 回车：立即提交并把焦点还给表格
        @objc private func renameFieldAction(_ sender: NSTextField) {
            endRenaming(commit: true, reason: "回车")
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard renameField != nil else { return }
            // Esc 取消；回车、点别处、切窗口都按提交处理，与访达一致
            let movement = (notification.userInfo?["NSTextMovement"] as? Int)
                .flatMap(NSTextMovement.init(rawValue:))
            endRenaming(commit: movement != .cancel, reason: "失去焦点")
        }

        func startObservingSelection() {
            guard !observingSelection else { return }
            observingSelection = true
            trackSelection()
        }

        func startObservingActivity() {
            guard !observingActivity else { return }
            observingActivity = true
            trackActivity()
        }

        private func trackActivity() {
            guard observingActivity, let activity, self.tableView != nil else { return }
            withObservationTracking {
                _ = activity.isActive
                _ = activity.hasKeyboardFocus
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, let activity = self.activity, let tableView = self.tableView else { return }
                    let becameActive = activity.isActive && !self.lastIsActive
                    self.lastIsActive = activity.isActive
                    // 选中高亮的强调/弱化由「窗格是否活动」加「是否持有键盘焦点」共同决定：
                    // 列视图与图标视图是纯 SwiftUI，不接管第一响应者，只能显式告知。
                    self.refreshVisibleRows(tableView)
                    // 只有窗格刚被激活时才把第一响应者收过来（方向键选行等键盘行为依赖它）。
                    // 键盘焦点变化绝不能走这一步，否则点搜索框会被立刻抢回焦点。
                    if becameActive,
                       let window = tableView.window,
                       window.firstResponder !== tableView {
                        window.makeFirstResponder(tableView)
                    }
                    // 非活动窗格只显示占位图标；获得焦点时只升级当前可见单元格的图标。
                    // 整表 reloadData 会丢弃复用池并重新测量全部行，实测单次约 57ms，因此不再使用。
                    if becameActive {
                        self.upgradeVisibleIcons(in: tableView)
                    }
                    self.trackActivity()
                }
            }
        }

        /// 让可见行重绘一次；绘制时会重新查询窗格活动状态，因此不需要传值进来。
        private func refreshVisibleRows(_ tableView: NSTableView) {
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            for row in visible.location..<(visible.location + visible.length) {
                tableView.rowView(atRow: row, makeIfNecessary: false)?.needsDisplay = true
            }
        }

        /// 获得焦点时只补齐当前可见单元格的图标，不做整表 reload。
        /// 不可见的行会在滚动进入可视区时由 makeIconCell 正常发起加载。
        private func upgradeVisibleIcons(in tableView: NSTableView) {
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            for row in visible.location..<(visible.location + visible.length) {
                guard row < currentFiles.count,
                      let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? FileNameCell,
                      !cell.hasLoadedIcon,
                      cell.iconTask == nil else { continue }
                applyIcon(for: currentFiles[row], to: cell, priority: .foreground)
            }
        }

        private func trackSelection() {
            guard observingSelection, let store = selectionStore else { return }
            withObservationTracking {
                _ = store.generation
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, let store = self.selectionStore, let tableView = self.tableView else { return }
                    if self.lastSelectionGeneration != store.generation {
                        self.lastSelectionGeneration = store.generation
                        self.applySelectionToTable(store.urls, tableView: tableView)
                    }
                    // Observation 一次性回调，需重新注册
                    self.trackSelection()
                }
            }
        }

        /// 记录待生效的数据源，并在下一轮主线程与表格重载一起生效。
        /// 重复调度时只覆盖待生效数据，保证最终生效的是最新一帧。
        func scheduleReload(files: [FileItem], scrollView: NSScrollView, selectionStore: SelectionStore) {
            pendingFiles = files
            guard !reloadScheduled else { return }
            reloadScheduled = true

            DispatchQueue.main.async { [weak self, weak scrollView, weak selectionStore] in
                guard let self, let scrollView, let selectionStore else { return }
                self.reloadTableView(in: scrollView, selectionStore: selectionStore)
            }
        }

        /// 原地更新行数和可见单元格，保留滚动容器、表头和复用池。
        /// 切换目录时不替换 NSTableView，避免 AppKit 重新建立整棵布局树。
        private func reloadTableView(in scrollView: NSScrollView, selectionStore: SelectionStore) {
            guard let table = scrollView.documentView as? SwifileTableView else {
                reloadScheduled = false
                return
            }

            let oldOrigin = scrollView.contentView.bounds.origin
            let directoryChanged = lastReloadedDirectory != parent.directory
            if directoryChanged {
                lastReloadedDirectory = parent.directory
            }
            let resetToTop = resetScrollOnNextReload || directoryChanged
            resetScrollOnNextReload = false
            tableView = table
            reloadScheduled = false

            // 数据源与行号索引先落到新的一帧，再重载表格，两者对 AppKit 是同一时刻。
            if let files = pendingFiles {
                pendingFiles = nil
                currentFiles = files
                rebuildIndex()
            }

            table.beginUpdates()
            table.noteNumberOfRowsChanged()
            table.endUpdates()
            table.reloadData()
            applySelectionToTable(selectionStore.urls, tableView: table)
            // 改名框是浮层：重载后单元格是新的，必须按新的一行重新贴上去，
            // 否则新建文件夹后的那次刷新会把框留在旧位置
            layoutRenamingField()
            // 新建、粘贴之后目标行出现在这一帧，改名请求此时才落得到具体的行
            applyPendingRename()

            if resetToTop {
                // 不写死 0：滚动区把表头叠在内容上，AppKit 知道表头下沿在哪，
                // 让第 0 行滚进可视区（写死 0 会把首行顶到表头底下）
                if table.numberOfRows > 0 {
                    table.scrollRowToVisible(0)
                }
            } else {
                let maxY = max(0, table.bounds.height - scrollView.contentView.bounds.height)
                scrollView.contentView.scroll(to: NSPoint(x: oldOrigin.x, y: min(oldOrigin.y, maxY)))
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        func applySelectionToTable(_ selection: Set<URL>, tableView: NSTableView) {
            lastSyncedSelection = selection
            let selectedIndices = NSMutableIndexSet()
            for url in selection {
                if let row = rowIndexByURL[url] {
                    selectedIndices.add(row)
                }
            }
            let asIndexSet = selectedIndices as IndexSet
            if tableView.selectedRowIndexes != asIndexSet {
                // 键盘/程序化换选中时退回系统底色；右键自己的同步不会走到这里
                (tableView as? SwifileTableView)?.setContextMenuSelectionStyle(false)
                isSyncing = true
                tableView.selectRowIndexes(asIndexSet, byExtendingSelection: false)
                isSyncing = false
                // 键盘在列内移动（预览方向键）时，让选中行保持在视野里
                if let first = asIndexSet.first {
                    tableView.scrollRowToVisible(first)
                }
            }
        }

        func handleEmptyClick() {
            parent.onActivate()
            selectionStore?.clear()
            // 分栏：空白点击清空选中，右列/预览列随之收起
            parent.onSelectionChanged?([], .regular)
        }

        /// 表格的键盘焦点进出：写入 activity，可见行的选中色随之在强调/弱化间切换
        func handleFocusChange(_ focused: Bool) {
            // 改名时输入框接管了第一响应者，表格本身会报告「失去焦点」。
            // 但用户视角里窗格并没有失焦：此时把选中降成灰色，看起来就像
            // 「先选中整行、再跳到别处」的两段式。改名期间保持强调色。
            if !focused, renameField != nil { return }
            activity?.setKeyboardFocus(focused)
        }

        // MARK: - DataSource

        func numberOfRows(in tableView: NSTableView) -> Int { currentFiles.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard row < currentFiles.count, let column = tableColumn else { return nil }
            let file = currentFiles[row]
            switch column.identifier.rawValue {
            case "name":
                return makeNameCell(for: file, tableView: tableView)
            case "size":
                return makeTextCell(text: file.formattedSize, identifier: column.identifier, tableView: tableView, color: .secondaryLabelColor)
            case "date":
                return makeTextCell(text: file.formattedDate, identifier: column.identifier, tableView: tableView, color: .secondaryLabelColor)
            case "type":
                return makeTextCell(text: file.fileType, identifier: column.identifier, tableView: tableView, color: .secondaryLabelColor)
            default:
                return nil
            }
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 24 }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("PaneRowView")
            let rowView: PaneRowView
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? PaneRowView {
                rowView = reused
            } else {
                rowView = PaneRowView()
                rowView.identifier = identifier
            }
            let activity = self.activity
            let isColumn = parent.mode == .column
            rowView.contextMenuStyleProvider = { [weak tableView] in
                (tableView as? SwifileTableView)?.isContextMenuSelectionStyle ?? false
            }
            rowView.emphasizedProvider = { [weak self, weak activity, weak tableView] in
                guard let activity else { return false }
                if isColumn {
                    // 分栏：只有第一响应者所在的表格用强调色（蓝），父列保持弱化（灰），
                    // 与访达一致；框选/键盘都在同一张表内，选中样式与列表完全相同
                    guard let tableView else { return false }
                    return tableView.window?.firstResponder === tableView || tableView.currentEditor() != nil
                }
                // 改名框出现时选中弱化：这时焦点环在输入框上，行选中不再画强调色，
                // 否则整行选中块和输入框焦点环叠成两层。与分栏改名时的表现一致。
                if self?.renameField != nil { return false }
                return activity.isActive && activity.hasKeyboardFocus
            }
            return rowView
        }

        // MARK: - Selection → Store（不经过 PaneState）

        /// 表格就是选中的权威来源：变化时立即同步到 SelectionStore。
        /// 原先经一轮主线程调度再提交，会让「表格已经高亮」与「其它视图看到的选中」
        /// 短暂不一致，跨窗格点击时表现为高亮先落到别处再修正。
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncing else { return }
            guard let tableView = notification.object as? NSTableView else { return }
            if let swifile = tableView as? SwifileTableView {
                swifile.setContextMenuSelectionStyle(swifile.isContextMenuSelection)
            }

            var newSelection = Set<URL>()
            newSelection.reserveCapacity(tableView.selectedRowIndexes.count)
            for index in tableView.selectedRowIndexes where index < currentFiles.count {
                newSelection.insert(currentFiles[index].url)
            }

            lastSyncedSelection = newSelection
            guard let store = selectionStore, store.urls != newSelection else { return }
            store.set(newSelection)
            lastSelectionGeneration = store.generation
            // 分栏：把选中按显示顺序回报给列面板（展开右列 / 预览列都由它分发）
            if let callback = parent.onSelectionChanged {
                let ordered = tableView.selectedRowIndexes.compactMap { index in
                    index < currentFiles.count ? currentFiles[index] : nil
                }
                // 右键只选中，不展开下一列；来源交给列面板判断
                let source: FileSelectionSource =
                    (tableView as? SwifileTableView)?.isContextMenuSelection == true
                    ? .contextMenu : .regular
                callback(ordered, source)
            }
        }

        // MARK: - Sort / Double click

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            // 由 updateNSView 回写排序指示时不再反向触发排序，避免自激
            guard !isSyncingSort else { return }
            guard let sortDesc = tableView.sortDescriptors.first, let key = sortDesc.key else { return }
            let fieldMap: [String: SortField] = [
                "name": .name, "size": .size, "date": .date, "type": .type
            ]
            if let field = fieldMap[key] {
                parent.onSortChange(field)
            }
        }

        @objc func handleDoubleClick(_ sender: NSTableView) {
            let row = sender.clickedRow
            // 兜底路径（带修饰键的双击等仍走原生 doubleAction）：系统 clickCount
            // 不区分落在哪一行，这里仍补一道「同一行」校验
            if let table = sender as? SwifileTableView, !table.consumeDoubleClick(row: row) {
                return
            }
            openRow(row)
        }

        /// 打开一行：自判双击（cc >= 2 的无修饰键点击）与原生 doubleAction 共用
        func openRow(_ row: Int) {
            guard row >= 0, row < currentFiles.count else { return }
            parent.onDoubleClick(currentFiles[row])
        }

        // MARK: - Context menu

        /// 空白区域菜单：作用于当前目录本身。
        /// 顺序与分组同样来自 FileMenuLayout，和行菜单、SwiftUI 菜单保持一致。
        func makeDirectoryMenu() -> NSMenu {
            let menu = NSMenu()
            menu.delegate = self

            for slot in FileMenuLayout.directorySlots {
                switch slot {
                case .separator:
                    menu.addItem(.separator())
                case .command(let command):
                    menu.addItem(makeDirectoryMenuItem(command))
                }
            }
            return menu
        }

        // MARK: 菜单项构造

        /// 行菜单的一条命令。命令 → 动作的映射集中在这里，
        /// 排版变了只需要改 FileMenuLayout，不会漏掉某个视图。
        func makeRowMenuItem(_ command: FileMenuCommand) -> NSMenuItem {
            if command == .openWith {
                return makeRowOpenWithItem()
            }
            if command == .newFile {
                return makeNewFileItem()
            }
            let item = NSMenuItem(
                title: command.title,
                action: rowSelector(for: command),
                keyEquivalent: command.keyEquivalent
            )
            item.target = self
            item.image = command.menuImage
            // 记录命令身份：菜单展开时按它统一刷新可用性
            item.representedObject = command.rawValue
            return item
        }

        private func rowSelector(for command: FileMenuCommand) -> Selector? {
            switch command {
            case .open: return #selector(menuOpen(_:))
            case .quickLook: return #selector(menuQuickLook(_:))
            case .rename: return #selector(menuRename(_:))
            case .duplicate: return #selector(menuDuplicate(_:))
            case .copy: return #selector(menuCopy(_:))
            case .cut: return #selector(menuCut(_:))
            case .paste: return #selector(menuPaste(_:))
            case .copyPath: return #selector(menuCopyPath(_:))
            case .copyOriginalPath: return #selector(menuCopyOriginalPath(_:))
            case .goToOriginal: return #selector(menuGoToOriginal(_:))
            case .revealInFinder: return #selector(menuRevealInFinder(_:))
            case .openInTerminal: return #selector(menuOpenInTerminal(_:))
            case .addToQuickAccess: return #selector(menuAddToQuickAccess(_:))
            case .addToStaging: return #selector(menuAddToStaging(_:))
            case .moveToTrash: return #selector(menuMoveToTrash(_:))
            default: return nil
            }
        }

        /// 空白区域菜单的一条命令
        private func makeDirectoryMenuItem(_ command: FileMenuCommand) -> NSMenuItem {
            if command == .openWith {
                return makeDirectoryOpenWithItem()
            }
            if command == .newFile {
                return makeNewFileItem()
            }
            let selector: Selector?
            switch command {
            case .newFolder: selector = #selector(menuCreateFolder(_:))
            case .paste: selector = #selector(menuPasteIntoDirectory(_:))
            case .openInTerminal: selector = #selector(menuOpenDirectoryInTerminal(_:))
            case .revealInFinder: selector = #selector(menuRevealDirectory(_:))
            case .copyPath, .copyDirectoryPath: selector = #selector(menuCopyDirectoryPath(_:))
            case .refresh: selector = #selector(menuRefresh(_:))
            default: selector = nil
            }
            // 目录菜单里的「拷贝路径」用目录版本，标题也不同
            let title = command == .copyPath
                ? FileMenuCommand.copyDirectoryPath.title
                : command.title
            let item = NSMenuItem(
                title: title,
                action: selector,
                keyEquivalent: command.keyEquivalent
            )
            item.target = self
            item.image = command.menuImage
            item.representedObject = command.rawValue
            return item
        }

        // MARK: 新建文件子菜单

        /// 「新建」子菜单：行菜单与空白区域菜单共用，目标都是当前目录。
        private func makeNewFileItem() -> NSMenuItem {
            let item = NSMenuItem(
                title: FileMenuCommand.newFile.title,
                action: nil,
                keyEquivalent: ""
            )
            item.image = FileMenuCommand.newFile.menuImage
            item.representedObject = FileMenuCommand.newFile.rawValue

            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for template in NewFileTemplate.allCases {
                let child = NSMenuItem(
                    title: template.title,
                    action: #selector(menuCreateNewFile(_:)),
                    keyEquivalent: ""
                )
                child.target = self
                child.representedObject = template.rawValue
                child.image = template.menuImage
                submenu.addItem(child)
            }
            item.submenu = submenu
            return item
        }

        @objc func menuCreateNewFile(_ sender: NSMenuItem) {
            guard let raw = sender.representedObject as? String,
                  let template = NewFileTemplate(rawValue: raw)
            else { return }
            PaneOperations.createFile(template, in: parent.pane, directory: parent.directory)
        }

        // MARK: 打开方式子菜单

        /// 行菜单的「打开方式」：目标取当前选中的文件（多选时作用于全部）
        func makeRowOpenWithItem() -> NSMenuItem {
            makeOpenWithItem { [weak self] in
                self?.contextFiles.map(\.url) ?? []
            }
        }

        /// 空白区域菜单的「打开方式」：目标就是当前目录
        func makeDirectoryOpenWithItem() -> NSMenuItem {
            makeOpenWithItem { [weak self] in
                guard let directory = self?.parent.directory else { return [] }
                return [directory]
            }
        }

        private func makeOpenWithItem(urlsProvider: @escaping () -> [URL]) -> NSMenuItem {
            let item = NSMenuItem(
                title: FileMenuCommand.openWith.title,
                action: nil,
                keyEquivalent: ""
            )
            item.image = FileMenuCommand.openWith.menuImage
            let controller = OpenWithMenuController(urlsProvider: urlsProvider)
            openWithMenuControllers.append(controller)
            item.submenu = controller.menu
            return item
        }

        @objc func menuCreateFolder(_ sender: NSMenuItem) {
            PaneOperations.createFolder(in: parent.pane, directory: parent.directory)
        }

        @objc func menuPasteIntoDirectory(_ sender: NSMenuItem) {
            PaneOperations.paste(into: parent.pane, directory: parent.directory)
        }

        @objc func menuRevealDirectory(_ sender: NSMenuItem) {
            FileActions.reveal(parent.directory)
        }

        @objc func menuOpenDirectoryInTerminal(_ sender: NSMenuItem) {
            FileActions.openInTerminal(at: parent.directory)
        }

        @objc func menuCopyDirectoryPath(_ sender: NSMenuItem) {
            FileActions.copyPath(parent.directory)
        }

        @objc func menuRefresh(_ sender: NSMenuItem) {
            parent.onRefresh()
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let tableView = tableView else { return }
            let clickedRow = tableView.clickedRow
            if clickedRow >= 0 && !tableView.selectedRowIndexes.contains(clickedRow) {
                tableView.selectRowIndexes(IndexSet(integer: clickedRow), byExtendingSelection: false)
            }
            // 行菜单与空白区域菜单共用这个 delegate，各按自己的上下文刷新可用性
            if menu === tableView.menu {
                updateRowMenuItems(menu)
            } else {
                updateDirectoryMenuItems(menu)
            }
        }

        /// 行菜单的可用性。
        /// 粘贴只有在「右击单个文件夹」时才出现（粘进那个文件夹），
        /// 右击文件时没有合理的粘贴目标——与 SwiftUI 版菜单的规则保持一致。
        /// 「拷贝原路径」「跳转到原路径」只在右击单个软链接/别名时出现。
        private func updateRowMenuItems(_ menu: NSMenu) {
            let canPaste = FileClipboard.hasFiles
            let selected = contextFiles
            let single = selected.count == 1
            let pasteTargetIsFolder = single && (selected.first?.isDirectory ?? false)
            let singleIsLink = single && (selected.first?.isLink ?? false)
            for item in menu.items {
                switch FileMenuCommand(rawValue: item.representedObject as? String ?? "") {
                case .paste:
                    item.isHidden = !pasteTargetIsFolder
                    item.isEnabled = canPaste
                case .copyOriginalPath, .goToOriginal:
                    item.isHidden = !singleIsLink
                case .rename:
                    item.isHidden = false
                    item.isEnabled = single
                default:
                    break
                }
            }
        }

        /// 空白区域菜单的可用性：只取决于剪贴板里有没有文件。
        private func updateDirectoryMenuItems(_ menu: NSMenu) {
            let canPaste = FileClipboard.hasFiles
            for item in menu.items
            where FileMenuCommand(rawValue: item.representedObject as? String ?? "") == .paste {
                item.isEnabled = canPaste
            }
        }

        private var contextFiles: [FileItem] {
            guard let tableView = tableView else { return [] }
            return tableView.selectedRowIndexes.compactMap { index in
                index < currentFiles.count ? currentFiles[index] : nil
            }
        }

        // 菜单动作统一走 FileActions，与列视图、图标视图的右键菜单共用同一套实现
        @objc func menuOpen(_ sender: NSMenuItem) {
            FileActions.open(contextFiles) { file in
                parent.onDoubleClick(file)
            }
        }

        @objc func menuRevealInFinder(_ sender: NSMenuItem) {
            FileActions.revealInFinder(contextFiles)
        }

        @objc func menuOpenInTerminal(_ sender: NSMenuItem) {
            guard let file = contextFiles.first else { return }
            FileActions.openInTerminal(file)
        }

        @objc func menuQuickLook(_ sender: NSMenuItem) {
            if let first = contextFiles.first {
                parent.preview.item = first
            }
        }

        @objc func menuCopy(_ sender: NSMenuItem) {
            FileActions.copy(contextFiles)
        }

        @objc func menuCut(_ sender: NSMenuItem) {
            FileActions.cut(contextFiles)
        }

        /// 行菜单的粘贴：右击的是单个文件夹就粘进去，否则粘到当前目录
        @objc func menuPaste(_ sender: NSMenuItem) {
            let target: URL
            if contextFiles.count == 1, let folder = contextFiles.first, folder.isDirectory {
                target = folder.url
            } else {
                target = parent.directory
            }
            PaneOperations.paste(into: parent.pane, directory: target)
        }

        @objc func menuRename(_ sender: NSMenuItem) {
            guard contextFiles.count == 1, let file = contextFiles.first else { return }
            parent.pane.requestRename(url: file.url, initialName: file.name)
        }

        @objc func menuDuplicate(_ sender: NSMenuItem) {
            PaneOperations.duplicate(contextFiles, in: parent.pane)
        }

        @objc func menuCopyPath(_ sender: NSMenuItem) {
            FileActions.copyPaths(contextFiles)
        }

        @objc func menuCopyOriginalPath(_ sender: NSMenuItem) {
            guard let file = contextFiles.first else { return }
            FileActions.copyOriginalPath(of: file)
        }

        @objc func menuGoToOriginal(_ sender: NSMenuItem) {
            guard let file = contextFiles.first else { return }
            FileActions.goToOriginal(of: file, in: parent.pane)
        }

        @objc func menuAddToStaging(_ sender: NSMenuItem) {
            FileActions.addToStaging(contextFiles, staging: parent.staging)
        }

        @objc func menuAddToQuickAccess(_ sender: NSMenuItem) {
            FileActions.addToQuickAccess(contextFiles, manager: parent.quickAccess)
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard row < currentFiles.count else { return nil }
            return currentFiles[row].url as NSURL
        }

        // MARK: - 拖放目标（移动到文件夹 / 当前目录）

        private func draggedFileURLs(from info: NSDraggingInfo) -> [URL] {
            let urls = (info.draggingPasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]) ?? []
            return urls.filter(\.isFileURL)
        }

        /// 落点目录：拖到文件夹行上就进那个文件夹，否则进当前窗格目录。
        private func dropTarget(
            row: Int,
            dropOperation: NSTableView.DropOperation
        ) -> (directory: URL, isFolderRow: Bool) {
            if dropOperation == .on, row >= 0, row < currentFiles.count, currentFiles[row].isDirectory {
                return (currentFiles[row].url, true)
            }
            return (parent.directory, false)
        }

        /// 与 PaneOperations.drop 相同的过滤：已经在目标目录里、或把文件夹拖进自己内部的不算。
        private func hasDroppableItems(_ urls: [URL], into directory: URL) -> Bool {
            let targetPath = directory.standardizedFileURL.path(percentEncoded: false)
            return urls.contains { url in
                let source = url.standardizedFileURL
                let sourcePath = source.path(percentEncoded: false)
                if source.deletingLastPathComponent().path(percentEncoded: false) == targetPath { return false }
                if sourcePath == targetPath || targetPath.hasPrefix(sourcePath.hasSuffix("/") ? sourcePath : sourcePath + "/") {
                    return false
                }
                return true
            }
        }

        func tableView(
            _ tableView: NSTableView,
            validateDrop info: NSDraggingInfo,
            proposedRow row: Int,
            proposedDropOperation dropOperation: NSTableView.DropOperation
        ) -> NSDragOperation {
            let urls = draggedFileURLs(from: info)
            guard !urls.isEmpty else { return [] }
            let target = dropTarget(row: row, dropOperation: dropOperation)
            guard hasDroppableItems(urls, into: target.directory) else {
                (tableView as? SwifileTableView)?.isDropHighlighted = false
                return []
            }
            if target.isFolderRow {
                tableView.setDropRow(row, dropOperation: .on)
            } else {
                // 落在空白/行间：目标是当前目录，清掉系统行指示，整块表格画窗格描边
                tableView.setDropRow(-1, dropOperation: .on)
            }
            (tableView as? SwifileTableView)?.isDropHighlighted = !target.isFolderRow
            // 应用内拖动 = 移动（剪切粘贴）；其它应用拖入仍按复制处理
            let isInternal = info.draggingSource != nil
            if isInternal, info.draggingSourceOperationMask.contains(.move) { return .move }
            return .copy
        }

        func tableView(
            _ tableView: NSTableView,
            acceptDrop info: NSDraggingInfo,
            row: Int,
            dropOperation: NSTableView.DropOperation
        ) -> Bool {
            (tableView as? SwifileTableView)?.isDropHighlighted = false
            let urls = draggedFileURLs(from: info)
            guard !urls.isEmpty else { return false }
            let target = dropTarget(row: row, dropOperation: dropOperation)
            let isInternal = info.draggingSource != nil
            return PaneOperations.drop(
                urls,
                into: target.directory,
                mode: isInternal ? .move : .copy,
                in: parent.pane
            ) { [weak self] moved in
                self?.parent.staging.removeItems(withIDs: moved)
            }
        }

        func tableView(_ tableView: NSTableView, draggingExited info: NSDraggingInfo?) {
            (tableView as? SwifileTableView)?.isDropHighlighted = false
        }

        @objc func menuMoveToTrash(_ sender: NSMenuItem) {
            FileActions.moveToTrash(contextFiles) {
                self.parent.onRefresh()
            }
        }

        // MARK: - Cells

        /// 图标加载的唯一入口：非活动窗格只保留占位图，活动窗格才发起真实请求。
        private func applyIcon(
            for file: FileItem,
            to cell: FileNameCell,
            priority: IconService.RequestPriority
        ) {
            let urlPath = file.url.path(percentEncoded: false)
            let generation = parent.fileGeneration
            // 路径和版本未变且已拿到真实图标时不重来，避免滚动往返闪占位图；
            // 文件内容变化时 FileItem 的修改时间或整表 generation 会变化，必须重新取图。
            if cell.currentPath == urlPath,
               cell.loadedGeneration == generation,
               cell.hasLoadedIcon {
                return
            }

            let token = cell.nextToken()
            cell.iconTask?.cancel()
            cell.iconTask = nil
            cell.currentPath = urlPath
            cell.loadedGeneration = generation
            cell.hasLoadedIcon = false
            cell.imageView?.image = IconService.placeholder(isDirectory: file.isDirectory, size: 16)

            guard activity?.isActive ?? false else { return }

            cell.iconTask = Task(priority: priority.taskPriority) { [weak cell] in
                if let cached = IconService.shared.cached(
                    path: urlPath,
                    size: 16,
                    version: file.modificationDate,
                    fileSize: file.size
                ) {
                    await MainActor.run {
                        guard let cell, cell.currentPath == urlPath, cell.token == token else { return }
                        cell.imageView?.image = cached
                        cell.hasLoadedIcon = true
                        cell.iconTask = nil
                    }
                    return
                }
                let icon = await IconService.shared.icon(
                    for: urlPath,
                    size: 16,
                    version: file.modificationDate,
                    fileSize: file.size,
                    priority: priority
                )
                await MainActor.run {
                    guard let cell, cell.currentPath == urlPath, cell.token == token else { return }
                    cell.imageView?.image = icon
                    cell.hasLoadedIcon = true
                    cell.iconTask = nil
                }
            }
        }

        /// 名称列：三角 + 图标 + 文件名，整体按层级右移。
        /// 三角是独立按钮，点击只触发展开/折叠，不改变表格选中。
        private func makeNameCell(for file: FileItem, tableView: NSTableView) -> NSView {
            let identifier = NSUserInterfaceItemIdentifier("name")
            let cell: FileNameCell
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? FileNameCell {
                cell = reused
            } else {
                cell = FileNameCell()
                cell.identifier = identifier
            }
            cell.configure(
                style: parent.mode == .column ? .column : .list,
                name: file.name,
                depth: file.depth,
                isDirectory: file.isDirectory,
                isExpanded: file.isDirectory && parent.isExpanded(file.url),
                isExpanding: file.isDirectory && parent.isExpanding(file.url)
            ) { [weak self] in
                self?.parent.onToggleExpand(file)
            }
            applyIcon(for: file, to: cell, priority: .foreground)
            return cell
        }

        private func makeTextCell(
            text: String,
            identifier: NSUserInterfaceItemIdentifier,
            tableView: NSTableView,
            color: NSColor
        ) -> NSView {
            let cell: NSTableCellView
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView {
                cell = reused
            } else {
                cell = NSTableCellView()
                cell.identifier = identifier
                let textField = NSTextField(labelWithString: "")
                textField.translatesAutoresizingMaskIntoConstraints = false
                textField.lineBreakMode = .byTruncatingTail
                textField.cell?.truncatesLastVisibleLine = true
                textField.font = .systemFont(ofSize: 13)
                cell.addSubview(textField)
                cell.textField = textField
                NSLayoutConstraint.activate([
                    textField.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    textField.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                    textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
            cell.textField?.stringValue = text
            cell.textField?.textColor = color
            return cell
        }
    }
