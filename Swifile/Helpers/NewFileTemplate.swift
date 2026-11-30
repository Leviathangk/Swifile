import AppKit
import Foundation

// MARK: - 新建文件的常见类型

/// 右键「新建」子菜单里的文件类型。标题带扩展名，菜单里一眼能选对；
/// 新建后统一用「未命名.ext」命名，重名自动加序号。
enum NewFileTemplate: String, CaseIterable, Identifiable {
    case text
    case markdown
    case rtf
    case csv
    case json
    case html
    case shell
    case python

    var id: String { rawValue }

    /// 菜单标题
    var title: String {
        switch self {
        case .text: return "文本文件 (.txt)"
        case .markdown: return "Markdown (.md)"
        case .rtf: return "富文本 (.rtf)"
        case .csv: return "CSV (.csv)"
        case .json: return "JSON (.json)"
        case .html: return "HTML (.html)"
        case .shell: return "Shell 脚本 (.sh)"
        case .python: return "Python 脚本 (.py)"
        }
    }

    /// 文件扩展名（不含点）
    var fileExtension: String {
        switch self {
        case .text: return "txt"
        case .markdown: return "md"
        case .rtf: return "rtf"
        case .csv: return "csv"
        case .json: return "json"
        case .html: return "html"
        case .shell: return "sh"
        case .python: return "py"
        }
    }

    /// 菜单图标
    var symbol: String {
        switch self {
        case .text: return "doc.text"
        case .markdown: return "text.alignleft"
        case .rtf: return "doc.richtext"
        case .csv: return "tablecells"
        case .json: return "curlybraces"
        case .html: return "globe"
        case .shell: return "terminal"
        case .python: return "chevron.left.forwardslash.chevron.right"
        }
    }

    /// 初始内容：空文件；脚本带 shebang，双击/终端执行时少一步。
    var initialContent: String {
        switch self {
        case .shell: return "#!/bin/zsh\n"
        case .python: return "#!/usr/bin/env python3\n"
        default: return ""
        }
    }

    /// AppKit 菜单项图标：与标题一样统一到 16pt 见方
    var menuImage: NSImage? {
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else {
            return nil
        }
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}
