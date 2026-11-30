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
    /// 刷新令牌：窗格 refresh（右键新建/删除等）后各列重读自己的快照缓存
    @State private var refreshToken: UInt64 = 0
    /// 新增列/预览列时要求滚动到最右端
    @State private var scrollToken: Int = 0

    var body: some View {
        GeometryReader { geo in
            let previewWidth: CGFloat = columnPreviewFile == nil ? 0 : previewColumnWidth(in: geo.size.width)
            let totalWidth = CGFloat(columnDirs.count) * 221 + (columnPreviewFile == nil ? 0 : previewWidth + 1)

            ColumnScrollContainer(contentWidth: totalWidth, scrollToken: scrollToken) {
                HStack(alignment: .top, spacing: 0) {
                    // 以目录 URL 作为身份：列被替换时旧列的选中状态随之销毁，不会串到新列
                    ForEach(columnDirs, id: \.self) { dir in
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
                            refreshToken: refreshToken,
                            renameRequest: pane.renameRequest,
                            onSelectDirectory: { url in
                                // 锚点用目录本身而不是下标：body 被 equatable 跳过后
                                // 闭包会跨帧复用，下标会失效
                                columnPreviewFile = nil
                                // 与列表/图标视图对齐：点目录也记入窗格选中集合。
                                // 否则框选多选后回头点目录，旧的多选高亮会一直挂着。
                                pane.selectionStore.replace(with: url)
                                handleSelect(url: url, from: dir)
                            },
                            onSelectFile: { file in
                                onActivate()
                                pane.selectionStore.replace(with: file.url)
                                columnPreviewFile = file
                                // 访达同款：选中文件后截掉本列右侧的旧目录列，只留预览列
                                truncateColumns(after: dir)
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
                }
                refreshToken &+= 1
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
    let onSelectDirectory: (URL) -> Void
    let onSelectFile: (FileItem) -> Void
    let onDoubleClickFile: (FileItem) -> Void
    let onActivate: () -> Void

    /// 每列的选中是这一列自己的状态：用外部手搓的 Binding 时，List 的读取不算依赖，
    /// 跨列的选中更新会丢失，表现为点第 2、3 列没反应。
    @State private var selectedURL: URL?
    @State private var files: [FileItem] = []
    @State private var isLoading = false
    @State private var loadToken: UInt64 = 0
    /// 各行 frame（SwiftUI .global 坐标）：空白区框选的命中判定用，随滚动/布局更新
    @State private var itemFrames: [URL: CGRect] = [:]

    /// 只有影响本列内容的设置变了才重算这一列。
    /// 点任意一列的目录都会让父视图重跑 body，没有这道守卫时每一列都要重建一次 List、
    /// 各做一遍按条目数的行身份比对，跨列点击就是这么卡起来的。
    /// 闭包、activity、各类 manager 都是稳定引用，不参与比较（与图标视图同一套做法）。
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
        // 试验：改用官方 List，斑马纹与圆角选中由系统提供
        List(selection: $selectedURL) {
            ForEach(files) { file in
                ColumnRow(
                    file: file,
                    refreshToken: refreshToken,
                    activity: activity,
                    isRenaming: renameRequest?.url == file.url,
                    renameName: renameRequest?.initialName ?? file.name,
                    pane: pane,
                    selectionStore: pane.selectionStore,
                    isListSelected: selectedURL == file.url,
                    // 按下即选中：List 的选中由系统在 mouseUp 才提交，等它就慢半拍。
                    // 在行内手势按下那一刻直接选中并分发（目标状态幂等，mouseUp 时系统路径再来一次无害）。
                    onSelect: { select(file) },
                    onDoubleClick: { onDoubleClickFile(file) }
                )
                .tag(file.url)
                // 行 frame 上报：空白区框选的命中判定用
                .background(ColumnRowFrameReporter(url: file.url))
                // 拖到侧边栏快速访问用。这里用 onDrag 而不是 draggable：
                // draggable 会插入拖拽判定，拖慢每次点击，onDrag 走的是原生拖拽路径。
                .onDrag { NSItemProvider(object: file.url as NSURL) }
                .contextMenu {
                    FileContextMenu(
                        pane: pane,
                        files: [file],
                        staging: staging,
                        preview: preview,
                        quickAccess: quickAccess
                    )
                }
            }
        }
        .listStyle(.inset)
        .alternatingRowBackgrounds()
        .environment(\.defaultMinListRowHeight, 24)
        .contentShape(Rectangle())
        .onTapGesture { onActivate() }
        // 列的空白区域：给针对本列目录的操作（行上的菜单优先）
        .contextMenu {
            DirectoryContextMenu(pane: pane, directory: directory)
        }
        // 空白区域框选：AppKit 事件层实现（与图标视图同一套 MarqueeOverlay）。
        // 每列一个覆盖层，命中判定只看本列的行 frame，框选天然不跨列。
        .overlay(
            MarqueeOverlay(
                itemFrames: itemFrames,
                onBegin: {
                    onActivate()
                    // 空白处按下先清掉单选（访达同款）；多选清空由 onSelect([]) 完成
                    selectedURL = nil
                },
                onSelect: { urls in
                    // 框选高亮与窗格选中共用 pane.selectionStore：拖动过程中实时更新，
                    // 行背景单独订阅（见 ColumnMarqueeBackground），不重建整列
                    pane.selectionStore.set(urls)
                },
                onEnd: {}
            )
        )
        .onPreferenceChange(ColumnRowFrameKey.self) { frames in
            itemFrames = frames
        }
        .onChange(of: selectedURL) { _, newValue in
            handleSelectionChange(newValue)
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

    /// 行上按下即选中：目录接上新的一列，文件记入窗格选中。
    /// 手势路径与 onChange 路径分发同一套动作，目标状态幂等，重复到达无害。
    private func select(_ file: FileItem) {
        selectedURL = file.url
        onActivate()
        if file.isDirectory {
            onSelectDirectory(file.url)
        } else {
            onSelectFile(file)
        }
    }

    /// List 的选中由系统驱动（键盘导航等），选中变化后再分发到展开新列或选中文件
    private func handleSelectionChange(_ url: URL?) {
        guard let url, let file = files.first(where: { $0.url == url }) else { return }
        onActivate()
        if file.isDirectory {
            onSelectDirectory(url)
        } else {
            onSelectFile(file)
        }
    }

    @MainActor
    private func loadFiles() async {
        loadToken &+= 1
        let token = loadToken
        isLoading = true
        defer {
            if token == loadToken { isLoading = false }
        }

        let field = sortField
        let order = sortOrder
        let text = query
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
        } catch {
            guard token == loadToken else { return }
            files = []
        }
    }
}

// MARK: - 列行

private struct ColumnRow: View {
    let file: FileItem
    let refreshToken: UInt64
    let activity: PaneActivity
    /// 本行是否处于行内改名
    let isRenaming: Bool
    /// 改名输入框的初始名字
    let renameName: String
    let pane: PaneState
    /// 窗格选择集合：框选多选高亮从这里读（与图标视图同一套做法）
    let selectionStore: SelectionStore
    /// List 单选正落在这一行：本行高亮让位给 List 自带药丸，避免两层叠加
    let isListSelected: Bool
    /// 按下即选中（展开下一列或记入窗格选中）
    let onSelect: () -> Void
    /// 双击：进入目录或打开文件
    let onDoubleClick: () -> Void

    @State private var icon: NSImage?
    /// 自判双击用：上次单击的时刻与落点
    @State private var lastClickTime: TimeInterval = 0
    @State private var lastClickPoint: CGPoint = .zero

    private static let iconSize: CGFloat = 16

    private struct IconReloadKey: Hashable {
        let url: URL
        let version: Date?
        let fileSize: Int64?
        let refreshToken: UInt64
    }

    private var reloadKey: IconReloadKey {
        IconReloadKey(
            url: file.url,
            version: file.modificationDate,
            fileSize: file.size,
            refreshToken: refreshToken
        )
    }

    var body: some View {
        HStack(spacing: 6) {
            iconView
                .frame(width: Self.iconSize, height: Self.iconSize)

            if isRenaming {
                InlineRenameField(
                    initialName: renameName,
                    isDirectory: file.isDirectory,
                    fontSize: 12,
                    height: 18,
                    onCommit: { name in
                        // 先消费请求再改名：失败时行还留在原路径，不消费会一直停在编辑态
                        if let token = pane.renameRequest?.token,
                           pane.renameRequest?.url == file.url {
                            pane.consumeRenameRequest(token: token)
                        }
                        PaneOperations.rename(file.url, to: name, in: pane)
                    },
                    onCancel: {
                        if let token = pane.renameRequest?.token,
                           pane.renameRequest?.url == file.url {
                            pane.consumeRenameRequest(token: token)
                        }
                    }
                )
                .frame(height: 18)
            } else {
                Text(file.name)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if file.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // 框选多选高亮：只在本背景层订阅选择集合，选择变化不重算整行
        .background(
            ColumnMarqueeBackground(
                activity: activity,
                url: file.url,
                selectionStore: selectionStore,
                suppressed: isListSelected
            )
        )
        // 按下即选中 + 松手时自判双击。改名期间不再响应，输入框里要能点选、拖选文字。
        // 双击不再用 TapGesture(count: 2)：它与按下手势同时识别时，双击序列里的回调
        // 会被扣到系统判定结束（约 350 ms）才发出，双击与快速连点明显迟滞。
        // 自判的间隔用系统设置（NSEvent.doubleClickInterval）、落点要求接近，语义与系统一致。
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !isRenaming else { return }
                    // 零距离拖拽的第一次回调一定带 translation == .zero，拿它当按下瞬间的判据
                    guard value.translation == .zero else { return }
                    onSelect()
                }
                .onEnded { value in
                    guard !isRenaming else { return }
                    // 移动超过微小抖动的算拖拽，不参与点击判定
                    guard abs(value.translation.width) < 4, abs(value.translation.height) < 4 else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    let distance = hypot(
                        value.startLocation.x - lastClickPoint.x,
                        value.startLocation.y - lastClickPoint.y
                    )
                    if now - lastClickTime < NSEvent.doubleClickInterval, distance < 4 {
                        lastClickTime = 0
                        onDoubleClick()
                    } else {
                        lastClickTime = now
                        lastClickPoint = value.startLocation
                    }
                }
        )
        .task(id: reloadKey) { await loadIconIfNeeded() }
    }

    @ViewBuilder
    private var iconView: some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
        } else {
            Image(nsImage: IconService.placeholder(isDirectory: file.isDirectory, size: Self.iconSize))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
        }
    }

    /// 行出现或目录刷新时取图标：缓存键带修改时间，外部覆盖文件后会重新生成。
    private func loadIconIfNeeded() async {
        let path = file.url.path(percentEncoded: false)
        if let cached = IconService.shared.cached(
            path: path,
            size: Self.iconSize,
            version: file.modificationDate,
            fileSize: file.size
        ) {
            icon = cached
            return
        }
        let priority: IconService.RequestPriority = activity.isActive ? .foreground : .background
        let loaded = await IconService.shared.icon(
            for: path,
            size: Self.iconSize,
            version: file.modificationDate,
            fileSize: file.size,
            priority: priority
        )
        guard !Task.isCancelled else { return }
        icon = loaded
    }
}

// MARK: - 空白区框选的行 frame 采集

/// 每行把自己的 frame 上报到列面板（SwiftUI .global 坐标），供框选命中判定
private struct ColumnRowFrameKey: PreferenceKey {
    static var defaultValue: [URL: CGRect] = [:]

    static func reduce(value: inout [URL: CGRect], nextValue: () -> [URL: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct ColumnRowFrameReporter: View {
    let url: URL

    var body: some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: ColumnRowFrameKey.self,
                value: [url: geo.frame(in: .global)]
            )
        }
    }
}

/// 框选多选高亮：与图标视图的 IconSelectionBackground 同一套做法——
/// 只在本层订阅选择集合与窗格活动状态，选择/焦点变化仅重绘这一层。
/// 视觉对齐 List 自带的选中药丸（内容框内缩、圆角 5）。
private struct ColumnMarqueeBackground: View {
    let activity: PaneActivity
    let url: URL
    let selectionStore: SelectionStore
    /// List 单选正落在这一行：让位给 List 自带药丸，避免两层高亮叠加
    let suppressed: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(fill)
    }

    private var fill: Color {
        guard !suppressed, selectionStore.contains(url) else { return .clear }
        // 焦点不在内容区（例如点了搜索框）时降到弱化色，与列表/图标视图一致
        return activity.isActive && activity.hasKeyboardFocus
            ? Color.accentColor
            : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    }
}
