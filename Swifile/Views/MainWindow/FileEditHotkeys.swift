import AppKit
import SwiftUI

// MARK: - 文件操作快捷键

/// 文件区的键盘快捷键：⌘C / ⌘X / ⌘V / ⌘D / ⌘⌫ / ⌘A / ⌘O / Return。
///
/// 不用 SwiftUI 的 CommandMenu 绑定这些键：`⌘C`、`⌘V` 一旦进主菜单，
/// 搜索框和地址栏里的文本编辑也会被抢走，复制粘贴就全废了。
/// 这里用本地事件监听，只在「第一响应者不是文本输入」时接管，
/// 文本框里仍然走系统默认行为。
struct FileEditHotkeys: NSViewRepresentable {
    let appState: AppStateManager

    func makeNSView(context: Context) -> FileEditHotkeyView {
        let view = FileEditHotkeyView()
        view.configure(appState: appState)
        return view
    }

    func updateNSView(_ nsView: FileEditHotkeyView, context: Context) {
        nsView.configure(appState: appState)
    }
}

@MainActor
final class FileEditHotkeyView: NSView {
    private var appState: AppStateManager?
    private var keyMonitor: Any?

    func configure(appState: AppStateManager) {
        self.appState = appState
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installKeyMonitor()
        } else {
            removeKeyMonitor()
        }
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated {
                self.handleKeyDown(event)
            }
        }
    }

    private func removeKeyMonitor() {
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let appState,
              event.window != nil,
              event.window?.attachedSheet == nil else { return event }
        let paneFocus = appState.paneFocus
        let preview = appState.preview

        // 文本编辑中的按键照常输入（搜索框、路径栏、行内改名框）
        if window?.firstResponder is NSTextView { return event }

        let pane = paneFocus.activePane
        // 方向键自带 .function + .numericPad（插桩实测 flags=10485760），
        // 不剥掉的话「无修饰键」判断永远不成立，方向键会被响应链（侧栏 List）抢走
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.function, .numericPad])
        let commandOnly = flags == .command
        let previewOpen = preview.item != nil
        // 图标视图的方向键移动选中允许长按连发，其余键一律不响应自动重复
        let isIconArrowKey = flags.isEmpty
            && !previewOpen
            && pane.viewMode == .icon
            && (event.keyCode == 125 || event.keyCode == 126)
        guard isIconArrowKey || !event.isARepeat else { return event }

        let selected = selectedItems(in: pane)

        // 无修饰键方向键：图标视图移动选中。
        // 列表视图交给 NSTableView 原生处理（选中会同步回 SelectionStore）；
        // 分栏视图的列内选中在列内部，本轮不做；预览打开时方向键归预览翻页。
        if flags.isEmpty, !previewOpen, pane.viewMode == .icon {
            switch event.keyCode {
            case 125: // ↓
                pane.moveSelection(1)
                return nil
            case 126: // ↑
                pane.moveSelection(-1)
                return nil
            default:
                break
            }
        }

        if commandOnly {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c":
                guard !selected.isEmpty else { return event }
                FileActions.copy(selected)
                return nil
            case "x":
                guard !selected.isEmpty else { return event }
                FileActions.cut(selected)
                return nil
            case "v":
                // 剪贴板里没有文件时不吞按键，让 ⌘V 保持系统语义
                guard FileClipboard.hasFiles else { return event }
                paste(into: pane, selected: selected)
                return nil
            case "d":
                guard !selected.isEmpty else { return event }
                PaneOperations.duplicate(selected, in: pane)
                return nil
            case "a":
                // 分栏时全选作用于最近交互的那一列，而不是窗格根目录
                let source: [FileItem] = (pane.viewMode == .column && !pane.columnContextFiles.isEmpty)
                    ? pane.columnContextFiles
                    : pane.filteredFiles
                let all = Set(source.map(\.url))
                guard !all.isEmpty else { return event }
                pane.selectionStore.set(all)
                pane.columnContextApplySelection?(all)
                return nil
            case "o":
                // 无选中时也吞掉：访达 ⌘O 无选中就是无动作，放行会被侧栏接走
                guard let first = selected.first else { return nil }
                FileActions.open([first]) { pane.navigate(to: $0.url) }
                return nil
            case "[": // 后退（访达同款）
                if pane.canGoBack { pane.goBack() }
                return nil
            case "]": // 前进
                if pane.canGoForward { pane.goForward() }
                return nil
            case "1": pane.viewMode = .icon; return nil
            case "2": pane.viewMode = .list; return nil
            case "3": pane.viewMode = .column; return nil
            case "e": // 推出活动窗格所在卷
                ejectActiveVolume(of: pane)
                return nil
            default:
                break
            }

            if event.keyCode == 126 { // ⌘↑ 回到上层目录
                pane.goUp()
                return nil
            }
            if event.keyCode == 125 { // ⌘↓ 打开选中（访达同款）；无选中时也吞掉，防止漏给侧栏变成导航
                if let first = selected.first {
                    FileActions.open([first]) { pane.navigate(to: $0.url) }
                }
                return nil
            }

            if event.keyCode == 51 || event.keyCode == 117 {
                guard !selected.isEmpty else { return event }
                FileActions.moveToTrash(selected) { pane.refresh() }
                return nil
            }
        }

        // ⌘⇧N 新建文件夹（访达同款）
        if flags == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "n" {
            PaneOperations.createFolder(in: pane, directory: pane.currentDirectory)
            return nil
        }

        // ⌘⇧. 显示/隐藏隐藏文件（keyCode 47 = "."，Shift 会把字符变成 ">"，不能按字符判）。
        // 对齐访达：全局切换，所有窗格（含暂存窗格）一起变。
        if flags == [.command, .shift], event.keyCode == 47 {
            appState.toggleShowHidden()
            return nil
        }

        // Return：对单个选中项进入改名（访达同款），无选中时不拦截
        if event.keyCode == 36, flags.isEmpty, selected.count == 1, let file = selected.first {
            pane.requestRename(url: file.url, initialName: file.name)
            return nil
        }

        return event
    }

    /// ⌘E：推出活动窗格所在卷。不可推出的卷（内置盘/根卷）静默忽略。
    private func ejectActiveVolume(of pane: PaneState) {
        let values = try? pane.currentDirectory.resourceValues(
            forKeys: [.volumeURLKey, .volumeIsEjectableKey]
        )
        let volume = values?.allValues[.volumeURLKey] as? URL
        guard let volume, values?.volumeIsEjectable == true else { return }
        if let error = FileActions.ejectVolume(at: volume) {
            presentEjectFailure(error)
        }
    }

    /// 推出失败提示：优先挂到当前窗口上，模态兜底
    private func presentEjectFailure(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "无法推出磁盘"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "好")
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    /// 粘贴目标：选中单个文件夹就粘进去，否则粘到当前目录。
    private func paste(into pane: PaneState, selected: [FileItem]) {
        let target: URL
        if selected.count == 1, let folder = selected.first, folder.isDirectory {
            target = folder.url
        } else {
            target = pane.currentDirectory
        }
        PaneOperations.paste(into: pane, directory: target)
    }

    /// 按显示顺序取选中项；分栏视图的选择可能不在 filteredFiles 里，用 URL 现场构造。
    private func selectedItems(in pane: PaneState) -> [FileItem] {
        let urls = pane.selectionStore.urls
        guard !urls.isEmpty else { return [] }
        let displayed = pane.filteredFiles.filter { urls.contains($0.url) }
        let shown = Set(displayed.map(\.url))
        let missing = urls.subtracting(shown).sorted { $0.path < $1.path }
        return displayed + missing.map { FileItem.make(url: $0) }
    }
}
