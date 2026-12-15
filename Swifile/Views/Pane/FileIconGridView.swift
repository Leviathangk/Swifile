import SwiftUI
import AppKit

// MARK: - 图标网格视图
/// 内容列表只依赖 files；选中高亮由独立 SelectionBadge 订阅 SelectionStore，
/// 避免选择变化时重建整个 LazyVGrid 的数据源身份。
@MainActor
struct FileIconGridView: View, Equatable {
    let files: [FileItem]
    let fileGeneration: UInt64
    let paneId: UUID
    let activity: PaneActivity
    let selectionStore: SelectionStore
    let onDoubleClick: (FileItem) -> Void
    let onActivate: () -> Void
    let quickAccess: QuickAccessManager
    let staging: StagingState
    let preview: PreviewState
    let directory: URL
    /// 窗格状态：粘贴、制作副本、重命名等动作需要回写告警框与选中
    let pane: PaneState
    /// 行内改名请求：由窗格发起，本视图负责落到具体那一格
    let renameRequest: PaneState.RenameRequest?
    /// 键盘移动选中后的「滚动到可见」请求：变化时把新选中项滚进视野
    let keyboardReveal: PaneState.KeyboardReveal?

    /// 列数按最小宽度自适应，列宽再均匀拉伸铺满整行（访达同款），
    /// 不会在两侧留下成片的居中留白。
    /// 下限 96pt：双窗格常见宽度（~450pt）扣除留白后恰好稳定排出 4 列，与访达小图标档密度一致。
    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 12)]

    /// 框选用的坐标空间名：单元格 frame 与拖拽点都换算到这一空间
    private static let gridSpace = "swifile.iconGrid"

    /// 当前可见单元格的 frame（框选命中判定用，随滚动/布局更新）
    @State private var itemFrames: [URL: CGRect] = [:]

    /// 选择由单元格独立观察；焦点状态不影响网格内容，因此不参与比较。
    /// 改名请求必须参与：它决定哪一格要切成输入框。
    /// 键盘滚动请求必须参与：请求变化时本视图要重算并滚动到新选中项。
    nonisolated static func == (lhs: FileIconGridView, rhs: FileIconGridView) -> Bool {
        lhs.paneId == rhs.paneId &&
            lhs.fileGeneration == rhs.fileGeneration &&
            lhs.renameRequest?.token == rhs.renameRequest?.token &&
            lhs.keyboardReveal == rhs.keyboardReveal
    }

    /// 单元格 + 框选命中用的 frame；单独拆出来，避免 ForEach 里的表达式类型推断超时
    @ViewBuilder
    private func cellView(for file: FileItem) -> some View {
        IconCell(
            file: file,
            allFiles: files,
            fileGeneration: fileGeneration,
            activity: activity,
            selectionStore: selectionStore,
            onActivate: onActivate,
            onDoubleClick: onDoubleClick,
            quickAccess: quickAccess,
            staging: staging,
            preview: preview,
            pane: pane,
            renameRequest: renameRequest
        )
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: IconFramePreferenceKey.self,
                    value: [file.url: geo.frame(in: .global)]
                )
            }
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .topLeading) {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(files) { file in
                            cellView(for: file)
                        }
                    }
                    .padding(12)
                    // 把背后的 NSScrollView 调成浮动滚动条（说明见 OverlayScrollerFixer）
                    .background(OverlayScrollerFixer())
                    .onPreferenceChange(IconFramePreferenceKey.self) { frames in
                        itemFrames = frames
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    onActivate()
                    selectionStore.clear()
                }
                // 网格空白区域：给针对当前目录的操作（单元格上的菜单优先）
                .contextMenu {
                    DirectoryContextMenu(pane: pane, directory: directory)
                }
            }
            .coordinateSpace(name: Self.gridSpace)
            // 空白区域框选：AppKit 事件层实现（不干扰单元格的点选与拖拽）
            .overlay(
                MarqueeOverlay(
                    itemFrames: itemFrames,
                    onBegin: { onActivate() },
                    onSelect: { selectionStore.set($0) },
                    onEnd: {},
                    // 右键按下即选中（访达同款）：点未选中项只选它，点已在多选里的项保持整组
                    onItemRightClick: { url in
                        if !selectionStore.contains(url) {
                            selectionStore.replace(with: url)
                        }
                        onActivate()
                    },
                    isInlineRenaming: renameRequest != nil
                )
            )
            .onChange(of: keyboardReveal) { _, reveal in
                guard let reveal else { return }
                proxy.scrollTo(reveal.url, anchor: .center)
            }
        }
    }
}

// MARK: - 框选命中用的单元格 frame 收集

/// 每个单元格把自己的 frame 上报到网格坐标空间，父视图汇总后供框选命中判定
private struct IconFramePreferenceKey: PreferenceKey {
    static var defaultValue: [URL: CGRect] = [:]

    static func reduce(value: inout [URL: CGRect], nextValue: () -> [URL: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

// MARK: - 浮动滚动条
/// 系统偏好「始终显示滚动条」时，SwiftUI ScrollView 背后的 NSScrollView 用旧式
/// 滚动条并占据约 17pt 布局宽度，宫格会因此少排一列。访达的图标视图用的是
/// 浮动滚动条（滚动时浮现、不占宽），这里沿视图层级找到 NSScrollView 调成同款。
/// 列表视图自己持有 NSScrollView，无需此探针。


// MARK: - 单个图标单元格
/// 只在本 cell 内读取 selectionStore，选择变化时仅重绘相关 cell，不重建父级文件列表。
/// 图标使用 SwiftUI 原生 Image：单元格数量多，逐格建立 AppKit 桥接的代价很高。
private struct IconCell: View {
    let file: FileItem
    /// 网格当前展示的全部文件：右键已在多选里的项时，菜单要作用于整组选中项
    let allFiles: [FileItem]
    let fileGeneration: UInt64
    let activity: PaneActivity
    let selectionStore: SelectionStore
    let onActivate: () -> Void
    let onDoubleClick: (FileItem) -> Void
    let quickAccess: QuickAccessManager
    let staging: StagingState
    let preview: PreviewState
    let pane: PaneState
    let renameRequest: PaneState.RenameRequest?

    /// 图标绘制尺寸（对齐访达的大图标档）
    private static let iconSize: CGFloat = 64

    @State private var icon: NSImage?

    /// 本格是否正处于行内改名
    private var isRenaming: Bool {
        renameRequest?.url == file.url
    }

    /// 自判双击用：上次单击的时刻与落点
    @State private var lastClickTime: TimeInterval = 0
    @State private var lastClickPoint: CGPoint = .zero

    private struct IconReloadKey: Hashable {
        let url: URL
        let version: Date?
        let generation: UInt64
    }

    private var reloadKey: IconReloadKey {
        IconReloadKey(url: file.url, version: file.modificationDate, generation: fileGeneration)
    }

    init(
        file: FileItem,
        allFiles: [FileItem],
        fileGeneration: UInt64,
        activity: PaneActivity,
        selectionStore: SelectionStore,
        onActivate: @escaping () -> Void,
        onDoubleClick: @escaping (FileItem) -> Void,
        quickAccess: QuickAccessManager,
        staging: StagingState,
        preview: PreviewState,
        pane: PaneState,
        renameRequest: PaneState.RenameRequest?
    ) {
        self.file = file
        self.allFiles = allFiles
        self.fileGeneration = fileGeneration
        self.activity = activity
        self.selectionStore = selectionStore
        self.onActivate = onActivate
        self.onDoubleClick = onDoubleClick
        self.quickAccess = quickAccess
        self.staging = staging
        self.preview = preview
        self.pane = pane
        self.renameRequest = renameRequest
        // 命中缓存时直接作为初始值，省掉「先占位图、再重绘真实图标」的一轮
        _icon = State(
            initialValue: IconService.shared.cached(
                path: file.url.path(percentEncoded: false),
                size: Self.iconSize,
                version: file.modificationDate,
                fileSize: file.size
            )
        )
    }

    var body: some View {
        let _ = { if PerfHarness.isEnabled { PerfCounters.iconCellEvals &+= 1 } }()
        VStack(spacing: 10) {
            iconView
                .frame(width: 64, height: 64)
                // 访达的选中底板是比图标大一圈的灰色圆角方块：
                // 先给图标留出 88×88 的位置，底板铺满这一块，图标居中留白
                .frame(width: 88, height: 88)
                .background(
                    IconGlyphBackground(
                        activity: activity,
                        url: file.url,
                        selectionStore: selectionStore
                    )
                )

            // 改名与普通名称共用固定高度，切换时输入框不会把整行顶高
            Group {
                if isRenaming, let request = renameRequest {
                    IconRenameField(
                        initialName: request.initialName,
                        isDirectory: file.isDirectory,
                        fontSize: 12,
                        maxHeight: 34,
                        onCommit: { name in
                            pane.consumeRenameRequest(token: request.token)
                            PaneOperations.rename(file.url, to: name, in: pane)
                        },
                        onCancel: {
                            pane.consumeRenameRequest(token: request.token)
                        }
                    )
                } else {
                    // 名称颜色下沉到子视图：选择变化只重算这一个 Text，
                    // 格子的 body 不再依赖选择集合，点击不会连带重算整个可见网格。
                    IconNameLabel(
                        name: file.name,
                        url: file.url,
                        activity: activity,
                        selectionStore: selectionStore
                    )
                }
            }
            // 最多两行名字；改名框两行封顶，超出在框内滚动
            .frame(maxWidth: .infinity, alignment: .center)
            .frame(height: 40, alignment: .top)
        }
        .padding(6)
        // 宽度跟随网格列宽：固定宽度一旦超过列宽，选中背景会贴边被裁掉
        .frame(maxWidth: .infinity)
        .frame(height: 150)
        .contentShape(Rectangle())
        // 按下即选中 + 松手时自判双击。改名期间不再响应，输入框里要能点选、拖选文字。
        // 双 click 不再用 onTapGesture(count: 2)：它与按下手势同时识别时，
        // 双击序列里的回调会被扣到系统判定结束才发出。
        // 自判的间隔用系统设置（NSEvent.doubleClickInterval）、落点要求接近，语义与系统一致。
        // 不能用 @State 标志去重按下：手势被拖拽会话或滚动取消时 onEnded 不保证回调，
        // 标志一旦卡在 true，这个格子就永久点不动了。
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !isRenaming else { return }
                    // 零距离拖拽的第一次回调一定带 translation == .zero，拿它当按下瞬间的判据
                    guard value.translation == .zero else { return }
                    // 先落选中再切焦点：焦点切换会带一轮窗口重绘，排在选中之前反馈会慢半拍
                    if NSEvent.modifierFlags.contains(.command) {
                        selectionStore.toggle(file.url)
                    } else {
                        selectionStore.replace(with: file.url)
                    }
                    onActivate()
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
                        onDoubleClick(file)
                    } else {
                        lastClickTime = now
                        lastClickPoint = value.startLocation
                    }
                }
        )
        // 拖到侧边栏快速访问用；onDrag 走原生拖拽路径，不用 draggable（后者会拖慢点击）。
        // 必须放在手势外层：同一层时拖拽准备会与手势仲裁，快速连续点击的回调被扣住，
        // 等判定窗结束才一起释放（实测 300~540 ms 迟滞）。列视图正是「手势在内、
        // onDrag 在外」的结构，点击平均 4 ms。
        .contentShape(Rectangle())
        .onDrag { NSItemProvider(object: file.url as NSURL) }
        .task(id: reloadKey) {
            await loadIconIfNeeded()
        }
        .contextMenu {
            FileContextMenu(
                pane: pane,
                files: contextFiles,
                staging: staging,
                preview: preview,
                quickAccess: quickAccess
            )
        }
        // 拖到文件夹上 = 移动到该文件夹（剪切粘贴语义）；文件项不接收拖放
        .modifier(FolderDropModifier(enabled: file.isDirectory) { urls in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            return PaneOperations.drop(files, into: file.url, mode: .move, in: pane) { moved in
                staging.removeItems(withIDs: moved)
            }
        })
    }

    /// 右键菜单作用的文件：点的是多选中的一项就带上整组，否则只作用于当前项
    private var contextFiles: [FileItem] {
        let selected = selectionStore.urls
        guard selected.count > 1,
              selected.contains(file.url.standardizedFileURL) else {
            return [file]
        }
        return allFiles.filter { selected.contains($0.url.standardizedFileURL) }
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
                .aspectRatio(contentMode: .fit)
        }
    }

    /// 单元格出现或目录刷新时取图标：缓存键带修改时间，外部覆盖文件后会重新生成。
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

// MARK: - 文件夹拖放目标

/// 图标格里把文件/文件夹拖到某个文件夹上：目标文件夹作为落点，拖动时画一圈强调色描边。
private struct FolderDropModifier: ViewModifier {
    let enabled: Bool
    let onDrop: ([URL]) -> Bool
    @State private var isTargeted = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .dropDestination(for: URL.self) { urls, _ in
                    onDrop(urls)
                } isTargeted: { isTargeted = $0 }
                .overlay {
                    if isTargeted {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
        }
    }
}

/// 图标背后的选中底：访达图标视图选中时是一块灰色圆角方块，而不是整格蓝色。
/// 单独订阅选择集合与窗格活动状态，避免每次点击重算整个可见网格。
private struct IconGlyphBackground: View {
    let activity: PaneActivity
    let url: URL
    let selectionStore: SelectionStore

    var body: some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(fill)
    }

    private var fill: Color {
        guard selectionStore.contains(url) else { return .clear }
        // 焦点不在内容区时整体减淡，和名称标签的弱化色保持一致
        return activity.isActive && activity.hasKeyboardFocus
            ? Color(nsColor: .quaternaryLabelColor)
            : Color(nsColor: .quaternaryLabelColor).opacity(0.6)
    }
}

/// 名称标签的圆角底：选中时是访达那种蓝色胶囊，窗格失焦退成灰色。
private struct IconLabelPill: View {
    let activity: PaneActivity
    let url: URL
    let selectionStore: SelectionStore

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(fill)
    }

    private var fill: Color {
        guard selectionStore.contains(url) else { return .clear }
        return activity.isActive && activity.hasKeyboardFocus
            ? Color.accentColor
            : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    }
}

/// 名称标签：文字颜色与蓝色胶囊底都跟随选中，单独订阅选择集合，把观察范围压到最小
private struct IconNameLabel: View {
    let name: String
    let url: URL
    let activity: PaneActivity
    let selectionStore: SelectionStore

    var body: some View {
        Text(name)
            .font(.system(size: 12))
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .truncationMode(.middle)
            .foregroundStyle(selectionStore.contains(url) ? Color.white : Color.primary)
            // 内边距让胶囊包住文字，而不是铺满整格
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                IconLabelPill(activity: activity, url: url, selectionStore: selectionStore)
            )
            // 与改名框内文字同一基线：进入改名时名字不上下跳
            .padding(.top, 3)
    }
}


// MARK: - 自动点击自检探针（SWIFILE_AUTOCLICK=1 时挂载；验证后删）
