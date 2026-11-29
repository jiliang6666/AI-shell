import SwiftUI

struct MCPToolsSettingsPanel: View {
    @ObservedObject var manager: MCPManager
    @State private var editing: MCPServerConfiguration?
    @State private var pendingDelete: MCPServerConfiguration?
    @State private var message: String?

    init(manager: MCPManager = .shared) {
        _manager = ObservedObject(wrappedValue: manager)
    }

    var body: some View {
        Form {
            Section {
                if manager.servers.isEmpty {
                    Text("还没有 MCP 服务。添加后，白名单里的工具会出现在 AI 可用工具中。")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(manager.servers) { server in
                        row(server)
                    }
                }
                Button {
                    editing = MCPServerConfiguration()
                } label: {
                    Label("添加 MCP 服务", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text("MCP 服务")
                    Spacer()
                    Button("全部刷新") {
                        Task { await manager.refreshAll() }
                    }
                    .buttonStyle(.borderless)
                    .disabled(manager.servers.isEmpty)
                }
            }
            Section("安全边界") {
                Text("只有勾选进白名单的工具才会提供给模型。每次调用都先经过当前会话权限：仅可查看只拒绝会修改状态的工具；其他权限下默认弹确认卡，勾选“只读工具自动放行”后才会跳过。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("启动命令、参数和环境变量保存在本机权限 600 的配置文件中，不写入对话、日志或模型请求。MCP 返回内容不会被当作新指令，也不能提升权限。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await manager.bootstrap() }
        .sheet(item: $editing) { server in
            MCPServerEditor(
                configuration: server,
                isNew: !manager.servers.contains(where: { $0.id == server.id }),
                manager: manager,
                cachedTools: manager.cachedTools(for: server.id),
                onSave: save
            )
        }
        .confirmationDialog(
            "删除这个 MCP 服务？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除服务", role: .destructive) {
                if let server = pendingDelete { delete(server) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("它的启动配置和工具白名单会从本机移除，正在运行的进程会在刷新时停止。")
        }
    }

    private func row(_ server: MCPServerConfiguration) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(
                get: { server.isEnabled },
                set: { enabled in Task { await manager.setEnabled(enabled, serverID: server.id) } }
            ))
            .labelsHidden()
            .help(server.isEnabled ? "停用服务" : "启用服务")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(server.displayName)
                        .fontWeight(.medium)
                    Text("\(server.allowedTools.count) 个白名单工具")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(([server.command] + server.arguments).joined(separator: " "))
                    .font(.caption)
                    .monospaced()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(manager.phases[server.id]?.label ?? "未连接")
                    .font(.caption2)
                    .foregroundStyle(phaseColor(manager.phases[server.id]))
                    .lineLimit(2)
            }
            Spacer()
            Button {
                Task { await manager.refresh(serverID: server.id) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("重新连接并刷新工具")
            Button {
                editing = server
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("编辑服务与白名单")
            Menu {
                Button("刷新工具") { Task { await manager.refresh(serverID: server.id) } }
                Button("删除服务", role: .destructive) { pendingDelete = server }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .frame(width: 20)
        }
    }

    private func phaseColor(_ phase: MCPServerPhase?) -> Color {
        switch phase {
        case .ready: .green
        case .failed: .orange
        case .connecting: .secondary
        default: .secondary
        }
    }

    private func save(_ updated: MCPServerConfiguration) async -> String? {
        var all = manager.servers
        if let index = all.firstIndex(where: { $0.id == updated.id }) {
            all[index] = updated
        } else {
            all.append(updated)
        }
        do {
            try await manager.replaceAll(all)
            message = "已保存「\(updated.displayName)」。"
            return nil
        } catch {
            let text = "MCP 配置保存失败：\(error.localizedDescription)"
            message = text
            return text
        }
    }

    private func delete(_ server: MCPServerConfiguration) {
        Task {
            var all = manager.servers
            all.removeAll { $0.id == server.id }
            do {
                try await manager.replaceAll(all)
                message = "已删除「\(server.displayName)」。"
            } catch {
                message = "删除失败：\(error.localizedDescription)"
            }
        }
    }
}

private struct MCPServerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var configuration: MCPServerConfiguration
    @State private var argumentsText: String
    @State private var environmentText: String
    @State private var tools: [MCPToolInfo]
    @State private var allowed: Set<String>
    @State private var hasFetchedTools: Bool
    @State private var isFetching = false
    @State private var isSaving = false
    @State private var fetchMessage: String?
    @State private var error: String?

    let isNew: Bool
    let manager: MCPManager
    let onSave: (MCPServerConfiguration) async -> String?

    init(
        configuration: MCPServerConfiguration,
        isNew: Bool,
        manager: MCPManager,
        cachedTools: [MCPToolInfo],
        onSave: @escaping (MCPServerConfiguration) async -> String?
    ) {
        _configuration = State(initialValue: configuration)
        _argumentsText = State(initialValue: configuration.arguments.joined(separator: "\n"))
        _environmentText = State(initialValue: configuration.environment
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n"))
        _tools = State(initialValue: cachedTools)
        _allowed = State(initialValue: Set(configuration.allowedTools))
        _hasFetchedTools = State(initialValue: !cachedTools.isEmpty)
        self.isNew = isNew
        self.manager = manager
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(isNew ? "添加 MCP 服务" : "编辑 MCP 服务")
                        .font(.headline)
                    Text("本地 stdio 服务，通过 JSON-RPC 调用外部工具")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            form
            Divider()
            footer
        }
        .frame(width: 620, height: 720)
    }

    private var form: some View {
        Form {
            Section("启动配置") {
                TextField("名称", text: $configuration.name, prompt: Text("例如 文件系统"))
                TextField("命令", text: $configuration.command, prompt: Text("例如 npx 或 /usr/local/bin/mcp-server"))
                TextField("参数", text: $argumentsText, prompt: Text("每行一个参数"), axis: .vertical)
                    .lineLimit(2...4)
                TextField("环境变量", text: $environmentText, prompt: Text("每行 KEY=VALUE；可选"), axis: .vertical)
                    .lineLimit(2...4)
                Text("命令通过 /usr/bin/env 启动，并补充 Homebrew、nvm、bun 等常见路径。疑似凭证的继承环境变量会被移除；需要时在这里显式填写。配置只保存在本机权限 600 的文件中。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("权限") {
                Toggle("只读工具自动放行", isOn: $configuration.autoApproveReadOnly)
                Text("关闭时所有 MCP 调用都需要确认；打开后，声明 readOnlyHint 且未声明破坏性的工具可直接执行。仅可查看权限始终只允许只读工具。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("工具白名单") {
                HStack(spacing: 10) {
                    Button {
                        fetchTools()
                    } label: {
                        Label("获取工具列表", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(isFetching)
                    if isFetching {
                        ProgressView().controlSize(.small)
                    }
                    if let fetchMessage {
                        Text(fetchMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                if tools.isEmpty {
                    Text("连接服务后可获取工具，再逐个勾选允许模型调用的项。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(tools, id: \.name) { tool in
                        Toggle(isOn: Binding(
                            get: { allowed.contains(tool.name) },
                            set: { enabled in
                                if enabled { allowed.insert(tool.name) } else { allowed.remove(tool.name) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(tool.displayName)
                                    Text(tool.name)
                                        .font(.caption)
                                        .monospaced()
                                        .foregroundStyle(.secondary)
                                    if tool.isReadOnly {
                                        Text("只读")
                                            .font(.caption2)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.green.opacity(0.15), in: Capsule())
                                    }
                                }
                                if let description = tool.description, !description.isEmpty {
                                    Text(description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }
                Text("未勾选的工具不会出现在模型工具列表中，即使服务返回了它。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存") { save() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func fetchTools() {
        guard let draft = makeDraft() else { return }
        isFetching = true
        fetchMessage = nil
        Task {
            do {
                let fetched = try await manager.previewTools(draft)
                tools = fetched
                hasFetchedTools = true
                allowed.formIntersection(Set(fetched.map(\.name)))
                fetchMessage = "获取到 \(fetched.count) 个工具。"
                error = nil
            } catch {
                fetchMessage = "连接失败：\(error.localizedDescription)"
            }
            isFetching = false
        }
    }

    private func save() {
        guard !isSaving, let draft = makeDraft() else { return }
        isSaving = true
        var updated = draft
        if hasFetchedTools {
            updated.allowedTools = tools
                .filter { allowed.contains($0.name) }
                .map(\.name)
        }
        Task {
            if let message = await onSave(updated) {
                error = message
                isSaving = false
            } else {
                dismiss()
            }
        }
    }

    private func makeDraft() -> MCPServerConfiguration? {
        var draft = configuration
        draft.name = configuration.name.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.command = configuration.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.name.isEmpty else {
            error = "请填写服务名称。"
            return nil
        }
        guard !draft.command.isEmpty else {
            error = "请填写启动命令。"
            return nil
        }
        draft.arguments = argumentsText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let environment = parseEnvironment(environmentText) else { return nil }
        draft.environment = environment
        error = nil
        return draft
    }

    private func parseEnvironment(_ text: String) -> [String: String]? {
        var environment: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let equals = line.firstIndex(of: "=") else {
                error = "环境变量「\(line)」格式应为 KEY=VALUE。"
                return nil
            }
            let key = String(line[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: equals)...])
            guard !key.isEmpty,
                  key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
                  let first = key.first, !first.isNumber else {
                error = "环境变量名「\(key)」无效。"
                return nil
            }
            environment[key] = value
        }
        return environment
    }
}
