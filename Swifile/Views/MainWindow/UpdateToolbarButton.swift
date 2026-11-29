import AppKit
import SwiftUI

// MARK: - 侧栏标题条下载按钮

/// 把下载按钮挂进侧栏列标题条右端：发现新版本时出现（大哥指定位置）。
///
/// 为什么必须这样挂：标题条是窗口拖拽区，SwiftUI 控件画在标题条上收不到点击；
/// NSTitlebarAccessoryViewController 是 AppKit 标题条层的真实控件，点击可靠。
/// 按钮横向位置 = 侧栏列表右缘 - 10pt（AppKit 层实测右缘，不用 SwiftUI 宽度，
/// 后者不含侧栏材质外扩），侧栏拖宽/折叠时跟着走。
struct UpdateTitlebarAccessory: NSViewRepresentable {
    let update: UpdateService
    /// 侧栏列宽（SwiftUI GeometryReader 实测）：仅用于在侧栏变化时触发重定位，
    /// 真正的右缘以 AppKit 实测为准
    var sidebarWidth: CGFloat

    func makeNSView(context: Context) -> AccessoryInstallerView {
        let view = AccessoryInstallerView()
        view.update = update
        view.sidebarWidth = sidebarWidth
        return view
    }

    func updateNSView(_ nsView: AccessoryInstallerView, context: Context) {
        nsView.update = update
        nsView.sidebarWidth = sidebarWidth
    }

    /// 零尺寸宿主：只借层级拿到窗口，自己不画、不参与布局与点击
    final class AccessoryInstallerView: NSView {
        var update: UpdateService?
        var sidebarWidth: CGFloat = 210 {
            didSet { container?.sidebarWidth = sidebarWidth }
        }
        private var accessory: NSTitlebarAccessoryViewController?
        private weak var container: TitlebarButtonContainer?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let target = window else {
                // 离开层级（条件不再成立 / 侧栏折叠）：卸掉挂件
                accessory?.removeFromParent()
                accessory = nil
                return
            }
            if accessory?.view.window === target { return }
            accessory?.removeFromParent()
            install(in: target)
        }

        private func install(in window: NSWindow) {
            guard let update else { return }
            let container = TitlebarButtonContainer(update: update)
            container.sidebarWidth = sidebarWidth
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .leading
            accessory.view = container
            window.addTitlebarAccessoryViewController(accessory)
            self.accessory = accessory
            self.container = container
        }
    }
}

/// 标题条按钮容器：容器本身不画任何内容、热区外点击全部穿透（标题条照常拖窗口）。
/// 宽度严格等于「侧栏列宽 - 挂件起点」——挂件宽于侧栏会把内容区工具栏往右推，
/// 中间空出一条空白（大哥实拍红框）。
final class TitlebarButtonContainer: NSView {
    private static let buttonWidth: CGFloat = 30
    /// 按钮右缘距侧栏列右边缘的目标间距
    private static let trailingGap: CGFloat = 6
    /// 挂件起点兜底值：系统把挂件放在红绿灯之后（实测 x=88，macOS 26）
    private static let fallbackLeadingX: CGFloat = 88

    let button: NSButton
    let update: UpdateService
    private var widthConstraint: NSLayoutConstraint!

    /// 侧栏列宽（SwiftUI 侧实测）：侧栏变化时立即重算挂件宽度与按钮位置
    var sidebarWidth: CGFloat = 210 {
        didSet {
            guard sidebarWidth != oldValue else { return }
            positionButton()
        }
    }

    /// 挂件起点 x：容器 origin 恒为 0（被 ClipView 包着），真实位置在父视图 origin
    private var leadingX: CGFloat {
        let x = superview?.frame.origin.x ?? 0
        return x > 0 ? x : Self.fallbackLeadingX
    }

    init(update: UpdateService) {
        self.update = update
        let symbol = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: "检查更新")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular))
        self.button = NSButton(image: symbol ?? NSImage(), target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: 120, height: 28))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = .controlAccentColor
        button.setButtonType(.momentaryLight)
        button.target = self
        button.action = #selector(didTapButton)
        button.toolTip = "发现新版本，点击查看"
        addSubview(button)
        translatesAutoresizingMaskIntoConstraints = false
        widthConstraint = widthAnchor.constraint(equalToConstant: 120)
        widthConstraint.isActive = true
        autoresizingMask = [.height]
    }

    required init?(coder: NSCoder) { fatalError("不走 XIB") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 侧栏列表视图随 SwiftUI 首帧才建成：立即排一次，稳定后再排一次
        DispatchQueue.main.async { [weak self] in self?.positionButton() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.positionButton()
        }
    }

    override func layout() {
        super.layout()
        positionButton()
    }

    /// 挂件宽度 = 侧栏列右缘 - 挂件起点；按钮钉在挂件右端内缩固定间距。
    /// 侧栏列右缘取 AppKit 真实列视图（_NSSplitViewItemViewWrapper），
    /// SwiftUI 宽度只做兜底。
    private func positionButton() {
        guard let window else { return }

        var columnRight = 0.0
        if let list = sidebarList(in: window) {
            columnRight = list.convert(list.bounds, to: nil).maxX
        }
        if columnRight <= 0 { columnRight = sidebarWidth + leadingX }
        let width = max(Self.buttonWidth, columnRight - leadingX)

        if widthConstraint.constant != width {
            widthConstraint.constant = width
        }
        let frame = NSRect(
            x: width - Self.trailingGap - Self.buttonWidth, y: 0,
            width: Self.buttonWidth, height: bounds.height
        )
        if button.frame != frame { button.frame = frame }
    }

    private weak var sidebarColumnView: NSView?

    /// 侧栏列的真实视图：从侧栏列表往上找 _NSSplitViewItemViewWrapper（列容器）
    private func sidebarList(in window: NSWindow) -> NSView? {
        if let cached = sidebarColumnView, cached.window === window { return cached }
        guard let contentView = window.contentView else { return nil }
        var list: NSView?
        func scan(_ view: NSView) {
            guard list == nil else { return }
            if NSStringFromClass(type(of: view)).contains("OutlineListView") {
                list = view
                return
            }
            for child in view.subviews { scan(child) }
        }
        scan(contentView)
        guard let list else { return nil }
        var ancestor: NSView? = list
        while let view = ancestor {
            if NSStringFromClass(type(of: view)).contains("_NSSplitViewItemViewWrapper") {
                sidebarColumnView = view
                return view
            }
            ancestor = view.superview
        }
        // 找不到列容器就用列表本身
        sidebarColumnView = list
        return list
    }

    /// 只有按钮矩形可点；其余面积返回 nil，让标题条拖拽区接管
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === button ? hit : nil
    }

    @objc private func didTapButton() {
        update.isPopupShown = true
    }
}

// MARK: - 更新内容展示（设置页与弹窗共用）

/// 规范化清单的「新增 / 修复」纯文本分类展示（不用 markdown）；
/// 无结构化数据时（GitHub 兜底源）退回纯文本说明。
struct UpdateNotesContent: View {
    let info: UpdateInfo

    var body: some View {
        // 显式左对齐的纵向容器：ViewBuilder 隐式 VStack 默认居中，会长成中间一坨
        VStack(alignment: .leading, spacing: 4) {
            if let added = info.added, let fixed = info.fixed {
                if added.isEmpty && fixed.isEmpty {
                    plainLine("本次更新无单独条目。")
                }
                if !added.isEmpty {
                    categoryTitle("新增")
                    ForEach(added, id: \.self) { plainLine("· " + $0) }
                }
                if !fixed.isEmpty {
                    categoryTitle("修复")
                    ForEach(fixed, id: \.self) { plainLine("· " + $0) }
                }
            } else if let notes = info.fallbackDisplayText {
                plainLine(notes)
            } else {
                plainLine("暂无更新说明。")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func categoryTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .padding(.top, 4)
    }

    private func plainLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 更新弹窗

/// 更新弹窗（sheet）：新版本号、更新内容、开始更新（下载→校验→换包→重启全链路）。
struct UpdateSheet: View {
    let update: UpdateService
    let info: UpdateInfo
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("发现新版本 \(info.version)")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("当前 \(update.currentVersion)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Divider()

            // 内容区：条目多时滚动查看
            ScrollView {
                UpdateNotesContent(info: info)
                    .padding(18)
            }

            Divider()

            VStack(spacing: 10) {
                phaseView

                HStack(spacing: 14) {
                    Button("跳过此版本") {
                        update.skipCurrentVersion()
                        dismiss()
                    }
                    .disabled(update.isRunningInstall)

                    if let page = info.pageURL {
                        Link("发布页", destination: page)
                            .font(.system(size: 12))
                    }

                    Spacer()

                    Button("稍后") { dismiss() }
                        .disabled(update.isRunningInstall)

                    Button("开始更新") {
                        Task { await update.beginUpdate() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!update.canBeginUpdate)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 480, height: 380)
    }

    @ViewBuilder
    private var phaseView: some View {
        switch update.installPhase {
        case .idle:
            EmptyView()
        case .downloading:
            phaseLabel("下载安装包…")
        case .verifying:
            phaseLabel("校验安装包…")
        case .staging:
            phaseLabel("准备安装…")
        case .installing:
            phaseLabel("正在换包，应用即将重启…")
        case .failed(let message):
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func phaseLabel(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}
