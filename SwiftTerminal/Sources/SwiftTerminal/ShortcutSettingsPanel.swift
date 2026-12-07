import SwiftUI

/// Read-only reference for the app-wide shortcuts defined by the menu bar.
/// Keep the entries in sync with `SwiftTerminalApp.commands`.
struct ShortcutSettingsPanel: View {
    var body: some View {
        Form {
            Section {
                shortcut("新建终端标签", "⌘T")
                shortcut("关闭当前标签", "⌘W")
                shortcut("切换到第 1 – 9 个标签", "⌘1 – ⌘9")
            } header: {
                Text("标签页")
            } footer: {
                Text("数字快捷键对应标签栏中的顺序；该位置没有标签时不执行任何操作。")
            }

            Section("终端") {
                shortcut("打开搜索", "⌘F")
                shortcut("查找下一个 / 上一个", "⌘G / ⇧⌘G")
                shortcut("清除屏幕与回滚内容", "⌘K")
            }

            Section("工作区") {
                shortcut("显示或隐藏侧边栏", "⌃⌘S")
                shortcut("显示或隐藏 AI 助手", "⌥⌘A")
                shortcut("打开命令面板", "⇧⌘P")
            }

            Section("应用") {
                shortcut("打开设置", "⌘,")
            }
        }
        .formStyle(.grouped)
    }

    private func shortcut(_ title: String, _ keys: String) -> some View {
        LabeledContent(title) {
            ShortcutKeyCap(keys)
        }
    }
}

private struct ShortcutKeyCap: View {
    let keys: String

    init(_ keys: String) {
        self.keys = keys
    }

    var body: some View {
        Text(keys)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            }
            .accessibilityLabel(Text("快捷键 \(keys)"))
    }
}
