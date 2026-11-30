import AppKit

// MARK: - 行内改名的「点别处」监听

/// 改名期间监听「点别处」：同窗口其它位置、本应用其它窗口、切到其它应用都收口。
///
/// 本地事件监听只覆盖同窗口点击；窗口失焦、应用失活要靠通知补上，
/// 否则点其它应用时改名框会一直挂在原地。
@MainActor
final class RenameDismissMonitor {
    private weak var hostView: NSView?
    private let onDismiss: () -> Void
    private var clickMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var deactivateObserver: NSObjectProtocol?
    private var menuObserver: NSObjectProtocol?

    /// - Parameter hostView: 改名输入区域；落在它内部（且同窗口）的点击不算「点别处」
    init(hostView: NSView, onDismiss: @escaping () -> Void) {
        self.hostView = hostView
        self.onDismiss = onDismiss
    }

    func start() {
        guard clickMonitor == nil, let window = hostView?.window else { return }

        clickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleClick(event)
            }
            return event
        }

        let center = NotificationCenter.default
        resignObserver = center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        deactivateObserver = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        // 菜单栏、下拉菜单开始跟踪时不会再进本地鼠标监听，单独收口
        menuObserver = center.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
    }

    func stop() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        if let deactivateObserver {
            NotificationCenter.default.removeObserver(deactivateObserver)
            self.deactivateObserver = nil
        }
        if let menuObserver {
            NotificationCenter.default.removeObserver(menuObserver)
            self.menuObserver = nil
        }
    }

    private func handleClick(_ event: NSEvent) {
        guard let window = hostView?.window else { return }
        if event.window === window, let hostView {
            let point = hostView.convert(event.locationInWindow, from: nil)
            guard !hostView.bounds.contains(point) else { return }
        }
        dismiss()
    }

    private func dismiss() {
        // 先摘监听，避免窗口失焦与应用失活连续触发两次
        stop()
        onDismiss()
    }
}
