import AppKit
import SwiftUI

// MARK: - 图标视图的多行改名框

/// 图标视图的改名框。与列表/分栏不同，访达这里的名字会按格子宽度换行，
/// 名字超过两行时在框内滚动，并显示竖向滚动条。
@MainActor
struct IconRenameField: NSViewRepresentable {
    let initialName: String
    let isDirectory: Bool
    var fontSize: CGFloat = 12
    /// 输入区最大高度（两行）；超过后框内滚动
    let maxHeight: CGFloat
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> IconRenameEditor {
        IconRenameEditor(
            name: initialName,
            selectRange: FileNameRange.baseName(of: initialName, isDirectory: isDirectory),
            fontSize: fontSize,
            maxHeight: maxHeight
        )
    }

    func updateNSView(_ nsView: IconRenameEditor, context: Context) {
        nsView.onCommit = onCommit
        nsView.onCancel = onCancel
    }

    static func dismantleNSView(_ nsView: IconRenameEditor, coordinator: ()) {
        nsView.stop()
    }

    /// 宽度听 SwiftUI 给的格子宽度，高度跟着描边框的实际内容走
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IconRenameEditor, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: nsView.intrinsicContentSize.height)
    }
}

/// 多行、可滚动的图标改名编辑器。
@MainActor
final class IconRenameEditor: NSView, NSTextViewDelegate {
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let borderView = NSView()
    private let selectRange: NSRange
    private let fontSize: CGFloat
    private let maxHeight: CGFloat
    private var dismissMonitor: RenameDismissMonitor?
    private var hasStarted = false
    private var isFinishing = false
    /// 当前描边框总高度（输入区 + 上下各 2pt 描边）
    private var contentHeight: CGFloat = 23

    init(name: String, selectRange: NSRange, fontSize: CGFloat, maxHeight: CGFloat) {
        self.selectRange = selectRange
        self.fontSize = fontSize
        self.maxHeight = maxHeight
        super.init(frame: .zero)

        // 焦点描边：透明底 + 系统焦点色，与访达图标视图的改名框一致
        borderView.wantsLayer = true
        borderView.layer?.backgroundColor = NSColor.clear.cgColor
        borderView.layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
        borderView.layer?.borderWidth = 2
        borderView.layer?.cornerRadius = 6
        addSubview(borderView)

        // 滚动容器：长名字换行，超出两行出现滚动条
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .legacy
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.contentView.drawsBackground = false
        addSubview(scrollView)

        textView.string = name
        textView.font = .systemFont(ofSize: fontSize)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.drawsBackground = false
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 4, height: 2)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.selectedTextAttributes = [
            .backgroundColor: NSColor.selectedTextBackgroundColor,
            .foregroundColor: NSColor.selectedTextColor
        ]
        textView.delegate = self
        scrollView.documentView = textView

        scrollView.frame = NSRect(x: 0, y: 2, width: 1, height: ceil(fontSize) + 4)
        textView.frame = NSRect(x: 0, y: 0, width: 1, height: ceil(fontSize) + 4)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: contentHeight)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !hasStarted, window != nil else { return }
        hasStarted = true
        dismissMonitor = RenameDismissMonitor(hostView: scrollView) { [weak self] in
            self?.finish(commit: true)
        }
        dismissMonitor?.start()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.textView)
            let length = (self.textView.string as NSString).length
            let clamped = NSRange(
                location: min(self.selectRange.location, length),
                length: min(self.selectRange.length, max(0, length - self.selectRange.location))
            )
            self.textView.setSelectedRange(clamped)
            self.needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        guard !isFinishing, bounds.width > 0 else { return }

        // 宽度：文字宽度 + 内边距，最多到格子内容宽度；超出就换行
        let maxWidth = max(40, bounds.width - 8)
        let measuredWidth = Self.labelWidth(for: textView.string, font: textView.font)
        let fieldWidth = min(measuredWidth, maxWidth)
        let minHeight = ceil(fontSize) + 4

        // 先按最大宽度量一次，放得下就不挂滚动条
        setScroller(needed: false)
        scrollView.frame = NSRect(x: 0, y: 2, width: fieldWidth, height: maxHeight)
        syncTextViewWidth()
        var usedHeight = measuredTextHeight()

        // 超过最大高度才挂滚动条；滚动条会占宽度，换行结果要重新量
        if usedHeight > maxHeight {
            setScroller(needed: true)
            scrollView.frame = NSRect(x: 0, y: 2, width: fieldWidth, height: maxHeight)
            syncTextViewWidth()
            usedHeight = measuredTextHeight()
        }

        let fieldHeight = min(max(usedHeight, minHeight), maxHeight)
        scrollView.frame = NSRect(
            x: (bounds.width - fieldWidth) / 2,
            y: 2,
            width: fieldWidth,
            height: fieldHeight
        )
        borderView.frame = scrollView.frame.insetBy(dx: -2, dy: -2)

        // 文档高度小于可视高度时收短，放得下就不出现滚动条
        syncTextViewWidth()
        textView.frame.size.height = max(usedHeight, fieldHeight)
    }

    /// 只有内容超过最大高度时才显示滚动条，短名字保持单行干净外观
    private func setScroller(needed: Bool) {
        if scrollView.hasVerticalScroller != needed {
            scrollView.hasVerticalScroller = needed
        }
    }

    private func syncTextViewWidth() {
        let width = scrollView.contentSize.width
        guard width > 0 else { return }
        if abs(textView.frame.width - width) > 0.5 {
            textView.frame.size.width = width
            textView.textContainer?.containerSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
    }

    private func measuredTextHeight() -> CGFloat {
        guard let layoutManager = textView.layoutManager,
              let container = textView.textContainer else {
            return ceil(fontSize) + 4
        }
        layoutManager.ensureLayout(for: container)
        return ceil(layoutManager.usedRect(for: container).height)
            + textView.textContainerInset.height * 2
    }

    private static func labelWidth(for text: String, font: NSFont?) -> CGFloat {
        let font = font ?? .systemFont(ofSize: 12)
        let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
        return max(40, ceil(textWidth) + 8)
    }

    func stop() {
        dismissMonitor?.stop()
    }

    // MARK: - 输入回调

    func textDidChange(_ notification: Notification) {
        needsLayout = true
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            finish(commit: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finish(commit: false)
            return true
        }
        return false
    }

    func textDidEndEditing(_ notification: Notification) {
        finish(commit: true)
    }

    // MARK: - 提交 / 取消

    private func finish(commit: Bool) {
        guard !isFinishing else { return }
        isFinishing = true
        let value = textView.string
        dismissMonitor?.stop()
        textView.delegate = nil
        if textView.window?.firstResponder === textView {
            textView.window?.makeFirstResponder(nil)
        }
        if commit {
            onCommit?(value)
        } else {
            onCancel?()
        }
    }
}
