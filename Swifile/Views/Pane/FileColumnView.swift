import SwiftUI
import AppKit

// MARK: - 分栏浏览视图
/// Finder 风格的列视图：点击目录在右侧展开新列，对应视图模式 .column
struct FileColumnView: View {
    @Bindable var pane: PaneState
    let activity: PaneActivity
    let onActivate: () -> Void
    let quickAccess: QuickAccessManager
    let staging: StagingState
    let preview: PreviewState

    @State private var columnDirs: [URL] = []
    /// 分栏视图右侧预览列的目标文件；选中目录时清空（预览列随之收起）
    @State private var columnPreviewFile: FileItem?
    /// 每列各自的刷新令牌：只重读受影响的列（窗格 refresh 时全部递增，
    /// 外部文件变化时只递增该列自己的目录）
    @State private var refreshTokens: [URL: UInt64] = [:]
    /// 新增列/预览列时要求滚动到最右端
    @State private var scrollToken: Int = 0

    var body: some View {
        GeometryReader { geo in
            let previewWidth: CGFloat = columnPreviewFile == nil ? 0 : previewColumnWidth(in: geo.size.width)
            let totalWidth = CGFloat(columnDirs.count) * 221 + (columnPreviewFile == nil ? 0 : previewWidth + 1)

            ColumnScrollContainer(contentWidth: totalWidth, scrollToken: scrollToken) {
                HStack(alignment: .top, spacing: 0) {
                    // 以列位置作为身份：换目录时复用同一列（同一个 NSTableView），
                    // 只替换内容。用目录 URL 当身份会在每次换目录时重建整列，
                    // 表格背景重新绘制，看起来像背景闪了一下。
                    ForEach(Array(columnDirs.enumerated()), id: \.offset) { _, dir in
                        ColumnPanel(
                            directory: dir,
                            showHidden: pane.showHidden,
                            sortField: pane.sortField,
                            sortOrder: pane.sortOrder,
                            query: pane.searchQuery,
                            activity: activity,
                            quickAccess: quickAccess,
                            staging: staging,
                            preview: preview,
                            pane: pane,
                            refreshToken: refreshTokens[dir] ?? 0,
                            renameRequest: pane.renameRequest,
                            onSelectionChange: { items, allFiles, source, applySelection in
                                // 本列选中变化统一从这里分发：点选、键盘、框选同一条路。
                                // 记录「最近交互列」的条目与写回句柄，供预览方向键、
                                // ⌘A 等键盘操作留在当前列内。
                                pane.columnContextFiles = allFiles
                                pane.columnContextDirectory = dir
                                pane.columnContextApplySelection = applySelection
                                onActivate()
                                pane.selectionStore.set(Set(items.map(\.url)))
                                // 右键只落下选中态：不展开下一列、不截断右侧列、
                                // 不动预览列（访达同款）
                                if source == .contextMenu { return }
                                if items.count == 1, items[0].isDirectory {
                                    // 选中目录：右侧接上新列
                                    columnPreviewFile = nil
                                    handleSelect(url: items[0].url, from: dir)
                                } else {
                                    // 选中文件 / 多选 / 清空：右侧旧列截掉，只留预览列
                                    columnPreviewFile = items.count == 1 ? items[0] : nil
                                    truncateColumns(after: dir)
                                }
                            },
                            onDoubleClickFile: { file in
                                if file.isDirectory {
                                    pane.navigate(to: file.url)
                                } else {
                                    FileActions.openFile(at: file.url)
                                }
                            },
                            onActivate: onActivate
                        )
                        // 没变化的列整块跳过：否则点任意一列，所有列都要重建一次 List
                        .equatable()
                        .frame(width: 220)

                        Rectangle()
                            .fill(Color(nsColor: .separatorColor))
                            .frame(width: 1)
                    }

                    // 选中文件时右侧出现预览列（访达分栏同款），与空格悬浮预览共用一套组件
                    if let file = columnPreviewFile {
                        Rectangle()
                            .fill(Color(nsColor: .separatorColor))
                            .frame(width: 1)

                        FilePreviewPanel(file: file)
                            .frame(width: previewWidth)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            // 新增列 / 预览列出现：通知容器滚到最右端
            .onChange(of: columnDirs) { _, _ in scrollToken &+= 1 }
            .onChange(of: columnPreviewFile) { _, file in
                if file != nil { scrollToken &+= 1 }
            }
        }
        .onAppear { resetColumns() }
        .onChange(of: pane.currentDirectory) { _, _ in resetColumns() }
        .onChange(of: pane.fileGeneration) { _, _ in
            // 列面板各自读快照缓存：新建/删除这类操作走的是窗格 refresh，
            // 把各列目录的缓存一并失效再发重载令牌，列内容才能看出变化
            Task {
                for dir in columnDirs {
                    await FileSystemHelper.invalidateCache(for: dir)
                    refreshTokens[dir, default: 0] &+= 1
                }
            }
        }
        // 外部文件变化：只刷新「自己的目录就是变化点或其父目录」的列。
        // FSEvents 是递归的，~/Library 下系统日志持续变化；以前任何深层变化
        // 都会让整个分栏全量重读，实测每 400ms 一次，分栏因此一直发卡。
        .onReceive(NotificationCenter.default.publisher(for: .swifileExternalPathsChanged)) { note in
            guard let info = note.userInfo,
                  let paneId = info["paneId"] as? UUID, paneId == pane.id,
                  let paths = info["paths"] as? Set<String> else { return }
            let keys = paths.map { DirectoryMonitor.canonicalPath(URL(fileURLWithPath: $0)) }
            let affected = columnDirs.filter { dir in
                let dirKey = DirectoryMonitor.canonicalPath(dir)
                return keys.contains { $0 == dirKey || PaneState.parentPath($0) == dirKey }
            }
            guard !affected.isEmpty else { return }
            Task {
                for dir in affected {
                    await FileSystemHelper.invalidateCache(for: dir)
                    refreshTokens[dir, default: 0] &+= 1
                }
            }
        }
    }

    /// 预览列宽 = 滚动区剩余宽度（访达同款）：预览不是普通列，不吃 220 的列宽，
    /// 也不该在右边留出「像还有一栏」的空白。列开太多时保底 240，超出横向滚动。
    private func previewColumnWidth(in containerWidth: CGFloat) -> CGFloat {
        let columnsWidth = CGFloat(columnDirs.count) * 221 // 每列 220 + 1 分隔线
        return max(240, containerWidth - columnsWidth - 1)
    }

    private func resetColumns() {
        columnDirs = [pane.currentDirectory]
        columnPreviewFile = nil
        clearColumnContextIfNeeded()
    }

    /// 最近交互的列被移除后，键盘操作不能再写回那一列
    private func clearColumnContextIfNeeded() {
        guard let dir = pane.columnContextDirectory else { return }
        if !columnDirs.contains(dir) {
            pane.columnContextFiles = []
            pane.columnContextDirectory = nil
            pane.columnContextApplySelection = nil
        }
    }

    /// 选中某一列里的目录：截断它右侧的旧列，再把新目录作为新的一列接上
    private func handleSelect(url: URL, from columnDirectory: URL) {
        onActivate()
        guard let column = columnDirs.firstIndex(of: columnDirectory) else { return }
        var updated = Array(columnDirs.prefix(column + 1))
        if updated.last != url {
            updated.append(url)
        }
        columnDirs = updated
    }

    /// 选中某一列里的文件：截掉该列右侧的旧目录列。
    /// 否则先点过目录展开了几列，再回头点同列的文件时，右侧会残留不再相关的空列。
    /// 锚点用目录 URL 而不是下标：闭包会被跨帧复用，下标会失效（与 handleSelect 同理）。
    private func truncateColumns(after columnDirectory: URL) {
        guard let column = columnDirs.firstIndex(of: columnDirectory) else { return }
        let updated = Array(columnDirs.prefix(column + 1))
        if updated != columnDirs {
            columnDirs = updated
            clearColumnContextIfNeeded()
        }
    }
}


// MARK: - 单列面板

/// 单列的加载标识：只要影响列表内容的设置变了就重新读取
private struct ColumnLoadKey: Equatable {
    let directory: URL
    let showHidden: Bool
    let sortField: SortField
    let sortOrder: SortOrder
    let query: String
    let refreshToken: UInt64
}

/// 分栏里的一列：数据加载 + 一张与列表视图同款的 NSTableView（单列、无表头）。
/// 用同一个表格组件而不是 SwiftUI List：选中色、⌘/⇧ 多选、框选、双击、右键、拖出
/// 全部与列表视图走同一份代码，不再出现 List 未聚焦灰底、⌘ 多选不生效这类差异。
private struct ColumnPanel: View, Equatable {
    let directory: URL
    let showHidden: Bool
    let sortField: SortField
    let sortOrder: SortOrder
    let query: String
    let activity: PaneActivity
    let quickAccess: QuickAccessManager
    let staging: StagingState
    let preview: PreviewState
    /// 窗格状态：右键菜单里的粘贴、制作副本、重命名要回写告警框与选中
    let pane: PaneState
    /// 变化即触发本列重读（窗格刷新后的联动信号）
    let refreshToken: UInt64
    /// 窗格级改名请求：落到本列的具体行
    let renameRequest: PaneState.RenameRequest?
    /// 本列选中变化（按显示顺序，点选/键盘/框选统一走这里）。
    /// 参数：选中项、本列全部条目（显示顺序）、变化来源、本列选中的写回句柄；
    /// 后两者供窗格键盘操作（预览方向键、⌘A）限定在当前列内。
    let onSelectionChange: ([FileItem], [FileItem], FileSelectionSource, @escaping (Set<URL>) -> Void) -> Void
    let onDoubleClickFile: (FileItem) -> Void
    let onActivate: () -> Void

    @State private var files: [FileItem] = []
    /// 加载取消令牌（加载开始时就递增）
    @State private var loadToken: UInt64 = 0
    /// 数据版本：只在 files 真正变化时递增，作为表格的内容代号。
    /// 不能用 loadToken 代替：它在加载前就变了，文件到达那一帧的表格更新会被
    /// 「generation 没变」的相等判断跳过，表现为列里一直空白。
    @State private var dataVersion: UInt64 = 0
    /// 上一次读取是否失败：授权恢复后回到前台要自动重试（面板有同样兜底，列面板也要有）
    @State private var lastLoadFailed = false
    /// 每列自己的选中集合：父列的高亮不会被下一列的操作清掉（访达同款）
    @State private var selectionStore = SelectionStore()

    /// 只有影响本列内容的设置变了才重算这一列。
    /// 点任意一列的目录都会让父视图重跑 body，没有这道守卫时每一列都要重建一次表格、
    /// 各做一遍按条目数的行身份比对，跨列点击就是这么卡起来的。
    /// refreshToken 必须参与比较：它是窗格刷新后的重载令牌，被 == 跳过的话
    /// 右键新建/删除后列内容永远不更新（NSLog 探针实测：令牌变了、task(id:) 不重启）。
    static func == (lhs: ColumnPanel, rhs: ColumnPanel) -> Bool {
        lhs.directory == rhs.directory &&
            lhs.showHidden == rhs.showHidden &&
            lhs.sortField == rhs.sortField &&
            lhs.sortOrder == rhs.sortOrder &&
            lhs.query == rhs.query &&
            lhs.refreshToken == rhs.refreshToken &&
            // 改名请求要参与比较，否则请求变了这一列被整块跳过、表格永远进不了编辑态
            lhs.renameRequest?.token == rhs.renameRequest?.token
    }

    var body: some View {
        FileTableView(
            mode: .column,
            files: files,
            fileGeneration: dataVersion,
            activity: activity,
            selectionStore: selectionStore,
            onDoubleClick: onDoubleClickFile,
            paneId: pane.id,
            onActivate: onActivate,
            quickAccess: quickAccess,
            staging: staging,
            preview: preview,
            onRefresh: { pane.refresh() },
            directory: directory,
            pane: pane,
            renameRequest: renameRequest,
            sortField: sortField,
            sortOrder: sortOrder,
            // 分栏没有表头，排序不会从表格发起；真实排序由窗格的 sortField/sortOrder 决定
            onSortChange: { _ in },
            // 分栏没有原地展开，三角回调不会触发
            isExpanded: { _ in false },
            isExpanding: { _ in false },
            onToggleExpand: { _ in },
            onSelectionChanged: { items, source in
                onSelectionChange(items, files, source) { selectionStore.set($0) }
            }
        )
        .equatable()
        // 授权弹窗期间读取会失败；用户允许后回到前台自动重试一次，避免整列一直空着
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if lastLoadFailed {
                Task { await loadFiles() }
            }
        }
        .task(id: ColumnLoadKey(
            directory: directory,
            showHidden: showHidden,
            sortField: sortField,
            sortOrder: sortOrder,
            query: query,
            refreshToken: refreshToken
        )) { await loadFiles() }
    }

    @MainActor
    private func loadFiles() async {
        loadToken &+= 1
        let token = loadToken

        let field = sortField
        let order = sortOrder
        let text = query
        let t0 = Date()
        do {
            // 统一走 DirectoryCache / FileSystemHelper，后台完成全部 I/O 与预格式化
            let priority: DirectoryLoadPriority = activity.isActive ? .foreground : .background
            let snapshot = try await FileSystemHelper.loadSnapshot(
                at: directory,
                showHidden: showHidden,
                useCache: true,
                priority: priority
            )
            guard token == loadToken else { return }
            let t1 = Date()
            // 过滤与排序与其他视图走同一条管线，避免列视图的顺序和搜索结果自成一套
            let processed = await Task.detached(priority: .userInitiated) {
                FileContentPipeline.process(
                    items: snapshot.items,
                    query: text,
                    sortField: field,
                    sortOrder: order
                ).files
            }.value
            guard token == loadToken else { return }
            files = processed
            dataVersion &+= 1
            lastLoadFailed = false
        } catch {
            guard token == loadToken else { return }
            files = []
            dataVersion &+= 1
            lastLoadFailed = true
        }
    }
}
