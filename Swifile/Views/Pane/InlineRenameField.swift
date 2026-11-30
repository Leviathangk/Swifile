import AppKit
import SwiftUI

// MARK: - 行内改名输入框

/// SwiftUI 视图（图标、分栏）里的行内改名输入框。
///
/// 用 AppKit 的 NSTextField 而不是 SwiftUI TextField：需要「进入即全选主名」
/// 和「回车提交 / Esc 取消」这两条精确行为，SwiftUI 的 TextField 拿不到选区控制。
/// 列表/分栏保留系统输入框的立体边框与焦点环；图标视图则按访达的样子，
/// 用透明输入框叠一个蓝色焦点框，主名以系统选中色显示。
struct InlineRenameField: NSViewRepresentable {
    /// 两种外观：普通输入框（列表/分栏），以及图标视图的蓝标签内编辑。
    enum Style {
        case standard
        case iconLabel
    }

    let initialName: String
    let isDirectory: Bool
    var fontSize: CGFloat = 12
    /// 单行 List 行高较矮，输入框需要比宫格更紧凑
    var height: CGFloat = 20
    var style: Style = .standard
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> InlineRenameEditor {
        InlineRenameEditor(
            name: initialName,
            selectRange: FileNameRange.baseName(of: initialName, isDirectory: isDirectory),
            fontSize: fontSize,
            height: height,
            style: style
        )
    }

    func updateNSView(_ nsView: InlineRenameEditor, context: Context) {
        nsView.onCommit = onCommit
        nsView.onCancel = onCancel
    }

    static func dismantleNSView(_ nsView: InlineRenameEditor, coordinator: ()) {
        nsView.stop()
    }
}

/// 承载改名输入框的容器：第一次进入窗口时抢焦点并选中主名。
@MainActor
final class InlineRenameEditor: NSView, NSTextFieldDelegate {
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let field = NSTextField()
    /// 图标视图的焦点描边框：宽度跟着输入框走，选中底色不会盖住描边
    private let labelBox = NSView()
    private var fieldWidthConstraint: NSLayoutConstraint?
    private let selectRange: NSRange
    private let style: InlineRenameField.Style
    private var hasStarted = false
    /// 改名期间的窗口级点击监听：点别处即提交（访达的行为）
    private var clickMonitor: Any?
    /// 防止 controlTextDidEndEditing 与点击监听重复收尾
    private var isFinishing = false

    init(
        name: String,
        selectRange: NSRange,
        fontSize: CGFloat,
        height: CGFloat,
        style: InlineRenameField.Style
    ) {
        self.selectRange = selectRange
        self.style = style
        super.init(frame: .zero)

        field.stringValue = name
        field.font = .systemFont(ofSize: fontSize)
        switch style {
        case .standard:
            field.isBordered = true
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.drawsBackground = true
            field.backgroundColor = .textBackgroundColor
            field.textColor = .labelColor
            field.focusRingType = .default
        case .iconLabel:
            // 访达图标视图的改名态：无边框输入框叠在一个透明、蓝色描边的圆角框里，
            // 文字左对齐，选中的主名用系统选中色，扩展名保持未选中
            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = false
            field.backgroundColor = .clear
            field.textColor = .labelColor
            field.focusRingType = .none
            field.alignment = .left
        }
        field.lineBreakMode = .byTruncatingTail
        field.delegate = self
        field.target = self
        field.action = #selector(commitAction)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)

        switch style {
        case .standard:
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: leadingAnchor),
                field.trailingAnchor.constraint(equalTo: trailingAnchor),
                field.centerYAnchor.constraint(equalTo: centerYAnchor),
                field.heightAnchor.constraint(equalToConstant: height)
            ])
        case .iconLabel:
            // 透明底 + 蓝色描边：访达改名时的焦点框，框宽只包住文字，
            // 超过格子宽度时由两侧的间距约束压回来，输入框内部横向滚动。
            labelBox.wantsLayer = true
            labelBox.layer?.backgroundColor = NSColor.clear.cgColor
            labelBox.layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
            labelBox.layer?.borderWidth = 2
            labelBox.layer?.cornerRadius = 6
            labelBox.translatesAutoresizingMaskIntoConstraints = false
            addSubview(labelBox, positioned: .below, relativeTo: field)

            let width = Self.labelWidth(for: name, font: field.font)
            let widthConstraint = field.widthAnchor.constraint(equalToConstant: width)
            widthConstraint.priority = .defaultHigh
            fieldWidthConstraint = widthConstraint
            NSLayoutConstraint.activate([
                field.centerXAnchor.constraint(equalTo: centerXAnchor),
                field.centerYAnchor.constraint(equalTo: centerYAnchor),
                field.heightAnchor.constraint(equalToConstant: height),
                field.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 4),
                field.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
                widthConstraint,
                // 描边框比输入框大 2pt，选中底色不会盖住焦点描边
                labelBox.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: -2),
                labelBox.trailingAnchor.constraint(equalTo: field.trailingAnchor, constant: 2),
                labelBox.centerYAnchor.constraint(equalTo: field.centerYAnchor),
                labelBox.heightAnchor.constraint(equalTo: field.heightAnchor, constant: 4)
            ])
        }
    }

    required init?(coder: NSCoder) { nil }

    /// 标签宽度：文字宽度加左右内边距，保证光标和选中范围不贴边
    private static func labelWidth(for text: String, font: NSFont?) -> CGFloat {
        let font = font ?? .systemFont(ofSize: 12)
        let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
        return max(40, ceil(textWidth) + 8)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: field.intrinsicContentSize.height)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !hasStarted, window != nil else { return }
        hasStarted = true
        installClickMonitor()
        // 焦点要等这一帧布局结束、视图真正挂在窗口上才抢得到
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self.field)
            guard let editor = self.field.currentEditor() as? NSTextView else { return }
            let length = (self.field.stringValue as NSString).length
            let clamped = NSRange(
                location: min(self.selectRange.location, length),
                length: min(self.selectRange.length, max(0, length - self.selectRange.location))
            )
            editor.selectedRange = clamped
            if style == .iconLabel {
                // 描边框由 labelBox 画，字段编辑器保持透明；
                // 选中主名用系统选中色（白字蓝底），扩展名未选中显示在透明底上。
                // 单行字段编辑器不会自动带选中底色，这里显式给系统选中属性。
                editor.drawsBackground = false
                editor.selectedTextAttributes = [
                    .backgroundColor: NSColor.selectedTextBackgroundColor,
                    .foregroundColor: NSColor.selectedTextColor
                ]
            }
        }
    }

    /// 视图被移除时收尾，避免监听泄漏
    func stop() {
        removeClickMonitor()
    }

    // MARK: - 点别处提交

    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleClickOutside(event)
            }
            return event
        }
    }

    private func removeClickMonitor() {
        guard let clickMonitor else { return }
        NSEvent.removeMonitor(clickMonitor)
        self.clickMonitor = nil
    }

    private func handleClickOutside(_ event: NSEvent) {
        guard !isFinishing, let window = field.window, event.window === window else { return }
        let point = field.convert(event.locationInWindow, from: nil)
        guard !field.bounds.contains(point) else { return }
        finish(commit: true)
    }

    // MARK: - 提交 / 取消

    @objc private func commitAction() {
        finish(commit: true)
    }

    private func finish(commit: Bool) {
        guard !isFinishing else { return }
        isFinishing = true
        let value = field.stringValue
        removeClickMonitor()
        field.delegate = nil
        field.target = nil
        field.action = nil
        // 先交还焦点，外部视图随后可能整个被移除
        if field.currentEditor() != nil {
            field.window?.makeFirstResponder(nil)
        }
        if commit {
            onCommit?(value)
        } else {
            onCancel?()
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        // 图标视图的蓝标签随输入变宽变窄，始终只包住文字
        guard style == .iconLabel else { return }
        let text = field.currentEditor()?.string ?? field.stringValue
        fieldWidthConstraint?.constant = Self.labelWidth(for: text, font: field.font)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        // Esc 取消；回车、点别处、切窗口都按提交处理，与访达一致
        let movement = (notification.userInfo?["NSTextMovement"] as? Int)
            .flatMap(NSTextMovement.init(rawValue:))
        finish(commit: movement != .cancel)
    }
}
