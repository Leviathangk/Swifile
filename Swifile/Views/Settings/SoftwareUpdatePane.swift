import SwiftUI

// MARK: - 软件更新设置

/// 设置页「软件更新」：自动检查开关、当前版本、手动检查（单独一行右侧）；
/// 发现新版时不显示状态行，直接在下方分节展示版本号、操作行与更新内容。
struct SoftwareUpdatePane: View {
    let update: UpdateService

    var body: some View {
        Form {
            Section {
                Toggle("自动检查更新", isOn: Binding(
                    get: { update.autoCheckEnabled },
                    set: { update.autoCheckEnabled = $0 }
                ))
                LabeledRow(title: "当前版本", value: update.currentVersion)
                statusRow

                // 检查更新单独一行，靠右
                HStack {
                    Spacer()
                    Button("检查更新") {
                        Task { await update.check(caller: .manual) }
                    }
                    .disabled(update.checkStatus == .checking)
                }
            } header: {
                Text("软件更新")
            }

            // 发现新版本：操作一行 + 内容一行，新版本号在分节标题里展示
            if case .available(let info) = update.checkStatus {
                Section {
                    HStack(spacing: 12) {
                        Button("立即升级") {
                            Task { await update.beginUpdate() }
                        }
                        .disabled(!update.canBeginUpdate)
                        Button("跳过此版本") {
                            update.skipCurrentVersion()
                        }
                        .disabled(update.isRunningInstall)
                        Spacer()
                        if let page = info.pageURL {
                            Link("查看发布页", destination: page)
                                .font(.system(size: 11.5))
                        }
                    }

                    phaseStatus
                    UpdateNotesContent(info: info)
                } header: {
                    Text("版本 \(info.version)")
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 检查状态行；发现新版本时不再显示（内容由下方分节承担）
    @ViewBuilder
    private var statusRow: some View {
        switch update.checkStatus {
        case .idle:
            LabeledRow(title: "最新版本", value: "未检查")
        case .checking:
            HStack {
                Text("检查中…").font(.system(size: 12.5)).foregroundStyle(.secondary)
                ProgressView().controlSize(.small)
            }
        case .upToDate:
            LabeledRow(title: "最新版本", value: "已是最新")
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 4) {
                Text("检查失败").font(.system(size: 12.5))
                Text(reason).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        case .available:
            EmptyView()
        }
    }

    /// 升级进度行（下载/校验/暂存/换包/失败）
    @ViewBuilder
    private var phaseStatus: some View {
        switch update.installPhase {
        case .idle:
            EmptyView()
        case .downloading:
            PhaseLabel("下载安装包…")
        case .verifying:
            PhaseLabel("校验安装包…")
        case .staging:
            PhaseLabel("准备安装…")
        case .installing:
            PhaseLabel("正在换包，应用即将重启…")
        case .failed(let message):
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.red)
        }
    }
}

/// 状态行公共样式
private struct PhaseLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text).font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
    }
}

/// 键值行（当前版本等）
private struct LabeledRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(title).font(.system(size: 12.5))
            Spacer()
            Text(value).font(.system(size: 12.5)).foregroundStyle(.secondary)
        }
    }
}
