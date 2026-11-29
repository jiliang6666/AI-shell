import SwiftUI

struct CommandPaletteEntry: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let systemImage: String
    let group: String
    let keywords: [String]
    let shortcut: String?
    let action: () -> Void

    init(
        id: String,
        title: String,
        subtitle: String = "",
        systemImage: String,
        group: String,
        keywords: [String] = [],
        shortcut: String? = nil,
        action: @escaping () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.group = group
        self.keywords = keywords
        self.shortcut = shortcut
        self.action = action
    }
}

enum CommandPaletteFilter {
    static func ranked(_ entries: [CommandPaletteEntry], query: String) -> [CommandPaletteEntry] {
        let tokens = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)

        guard !tokens.isEmpty else { return entries }

        return entries.enumerated().compactMap { item -> (entry: CommandPaletteEntry, score: Int, order: Int)? in
            let index = item.offset
            let entry = item.element
            let fields = [entry.title, entry.subtitle, entry.group] + entry.keywords
            var score = 0
            for token in tokens {
                guard fields.contains(where: { $0.localizedCaseInsensitiveContains(token) }) else {
                    return nil
                }
                if entry.title.localizedCaseInsensitiveContains(token) {
                    score += 20
                }
                if entry.title.lowercased().hasPrefix(token) {
                    score += 30
                }
                if entry.keywords.contains(where: { $0.lowercased() == token }) {
                    score += 10
                }
            }
            return (entry: entry, score: score, order: index)
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.order < rhs.order
        }
        .map(\.entry)
    }
}

struct CommandPaletteView: View {
    let entries: [CommandPaletteEntry]
    var onExecute: ((CommandPaletteEntry) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private var filteredEntries: [CommandPaletteEntry] {
        CommandPaletteFilter.ranked(entries, query: query)
    }

    private var sections: [(title: String, entries: [CommandPaletteEntry])] {
        var order: [String] = []
        var grouped: [String: [CommandPaletteEntry]] = [:]
        for entry in filteredEntries {
            if grouped[entry.group] == nil { order.append(entry.group) }
            grouped[entry.group, default: []].append(entry)
        }
        return order.map { ($0, grouped[$0, default: []]) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索页面、终端、主机或操作…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .focused($searchFocused)
                    .onSubmit(executeSelected)
                    .onKeyPress(.downArrow) {
                        moveSelection(by: 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        moveSelection(by: -1)
                        return .handled
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("清除搜索")
                }
                Text("esc")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            }
            .padding(.horizontal, 18)
            .frame(height: 54)

            Divider()

            if filteredEntries.isEmpty {
                ContentUnavailableView(
                    "没有匹配的操作",
                    systemImage: "magnifyingglass",
                    description: Text("换个关键词，或清空搜索查看全部操作。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(sections, id: \.title) { section in
                                Text(section.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.top, 10)
                                    .padding(.bottom, 4)
                                ForEach(section.entries) { entry in
                                    row(entry)
                                        .id(entry.id)
                                }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.bottom, 8)
                    }
                    .onChange(of: selectedIndex) { _, value in
                        guard filteredEntries.indices.contains(value) else { return }
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(filteredEntries[value].id, anchor: .center)
                        }
                    }
                }
            }

            Divider()
            HStack(spacing: 14) {
                Text("↑↓ 选择")
                Text("↵ 执行")
                Text("esc 关闭")
                Spacer()
                Text("\(filteredEntries.count) 项")
                    .monospacedDigit()
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(height: 32)
        }
        .frame(width: 620, height: 460)
        .background(.regularMaterial)
        .onAppear {
            searchFocused = true
            selectedIndex = 0
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onExitCommand { dismiss() }
    }

    private func row(_ entry: CommandPaletteEntry) -> some View {
        let index = filteredEntries.firstIndex(where: { $0.id == entry.id }) ?? 0
        let selected = index == selectedIndex
        return Button {
            selectedIndex = index
            executeSelected()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: entry.systemImage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(selected ? Color.white : Color.accentColor)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .lineLimit(1)
                    if !entry.subtitle.isEmpty {
                        Text(entry.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(selected ? Color.white.opacity(0.78) : Color.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let shortcut = entry.shortcut {
                    Text(shortcut)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(selected ? Color.white.opacity(0.8) : Color.secondary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: entry.subtitle.isEmpty ? 36 : 44)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? Color.accentColor : Color.clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { selectedIndex = index }
        }
    }

    private func moveSelection(by offset: Int) {
        guard !filteredEntries.isEmpty else { return }
        selectedIndex = min(
            max(0, selectedIndex + offset),
            filteredEntries.count - 1
        )
    }

    private func executeSelected() {
        guard filteredEntries.indices.contains(selectedIndex) else { return }
        let entry = filteredEntries[selectedIndex]
        if let onExecute {
            onExecute(entry)
            return
        }
        dismiss()
        DispatchQueue.main.async {
            entry.action()
        }
    }
}
