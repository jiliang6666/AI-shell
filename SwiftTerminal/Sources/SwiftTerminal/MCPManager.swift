import Combine
import Foundation

/// Owns one stdio client per configured MCP server and restarts a client when
/// its command, arguments or environment change.
actor MCPConnectionPool {
    static let shared = MCPConnectionPool()

    private var clients: [UUID: MCPStdioClient] = [:]
    private var signatures: [UUID: String] = [:]

    func tools(for configuration: MCPServerConfiguration) async throws -> [MCPToolInfo] {
        let client = client(for: configuration)
        return try await client.listTools()
    }

    func call(
        for configuration: MCPServerConfiguration,
        tool: String,
        arguments: JSONValue,
        timeout: TimeInterval
    ) async throws -> MCPCallResult {
        let client = client(for: configuration)
        return try await client.callTool(name: tool, arguments: arguments, timeout: timeout)
    }

    func reset(serverID: UUID) async {
        signatures.removeValue(forKey: serverID)
        guard let client = clients.removeValue(forKey: serverID) else { return }
        await client.shutdown()
    }

    func resetAll(shutdownTimeout: TimeInterval = 2) async {
        let all = Array(clients.values)
        clients.removeAll()
        signatures.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for client in all {
                group.addTask {
                    _ = await client.shutdownAndWait(timeout: shutdownTimeout)
                }
            }
            await group.waitForAll()
        }
    }

    private func client(for configuration: MCPServerConfiguration) -> MCPStdioClient {
        let signature = configuration.transportSignature
        if let existing = clients[configuration.id], signatures[configuration.id] == signature {
            return existing
        }
        if let existing = clients.removeValue(forKey: configuration.id) {
            Task.detached { await existing.shutdown() }
        }
        let client = MCPStdioClient(configuration: configuration)
        clients[configuration.id] = client
        signatures[configuration.id] = signature
        return client
    }
}

@MainActor
final class MCPManager: ObservableObject {
    static let shared = MCPManager()

    @Published private(set) var servers: [MCPServerConfiguration] = []
    @Published private(set) var phases: [UUID: MCPServerPhase] = [:]
    @Published private(set) var toolsByServer: [UUID: [MCPToolInfo]] = [:]
    @Published private(set) var lastError: String?

    private(set) var descriptors: [MCPToolDescriptor] = []
    private var descriptorIndex: [String: MCPToolDescriptor] = [:]
    private var didLoad = false
    private var isRefreshing = false
    private var needsAnotherRefresh = false
    private var pendingRefreshTask: Task<Void, Never>?

    var enabledDescriptors: [MCPToolDescriptor] { descriptors }

    private init() {
        servers = MCPServerStore.load()
        phases = Dictionary(uniqueKeysWithValues: servers.map {
            ($0.id, $0.isEnabled ? .idle : .disabled)
        })
        didLoad = true
    }

    func bootstrap() async {
        if !didLoad { loadFromDisk() }
        await refreshAll()
    }

    func refreshFromDisk() async {
        loadFromDisk()
        await refreshAll()
    }

    func loadFromDisk() {
        servers = MCPServerStore.load()
        toolsByServer = [:]
        phases = Dictionary(uniqueKeysWithValues: servers.map {
            ($0.id, $0.isEnabled ? .idle : .disabled)
        })
        didLoad = true
        rebuildDescriptors()
    }

    func refreshAll() async {
        if isRefreshing {
            needsAnotherRefresh = true
            return
        }
        isRefreshing = true
        defer {
            isRefreshing = false
            needsAnotherRefresh = false
        }
        repeat {
            needsAnotherRefresh = false
            let snapshot = servers
            for server in snapshot {
                await refresh(serverID: server.id)
            }
        } while needsAnotherRefresh
    }

    func refresh(serverID: UUID) async {
        guard let server = servers.first(where: { $0.id == serverID }) else { return }
        guard server.isEnabled else {
            phases[serverID] = .disabled
            toolsByServer[serverID] = []
            rebuildDescriptors()
            return
        }
        guard server.isConfigured else {
            phases[serverID] = .failed("请填写名称和启动命令")
            toolsByServer[serverID] = []
            rebuildDescriptors()
            return
        }
        phases[serverID] = .connecting
        do {
            let tools = try await MCPConnectionPool.shared.tools(for: server)
            guard let current = servers.first(where: { $0.id == serverID }),
                  current.isEnabled,
                  current.transportSignature == server.transportSignature else {
                return
            }
            toolsByServer[serverID] = tools
            phases[serverID] = .ready(toolCount: tools.count)
            lastError = nil
        } catch {
            guard let current = servers.first(where: { $0.id == serverID }),
                  current.isEnabled,
                  current.transportSignature == server.transportSignature else {
                return
            }
            toolsByServer[serverID] = []
            phases[serverID] = .failed(error.localizedDescription)
        }
        rebuildDescriptors()
    }

    func replaceAll(_ updated: [MCPServerConfiguration]) async throws {
        let previous = servers
        try MCPServerStore.save(updated)
        pendingRefreshTask?.cancel()
        pendingRefreshTask = nil
        servers = updated
        lastError = nil
        let ids = Set(updated.map(\.id))
        toolsByServer = toolsByServer.filter { ids.contains($0.key) }
        phases = Dictionary(uniqueKeysWithValues: updated.map {
            ($0.id, $0.isEnabled ? .idle : .disabled)
        })
        rebuildDescriptors()

        let updatedByID = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        for old in previous where updatedByID[old.id]?.transportSignature != old.transportSignature {
            toolsByServer[old.id] = []
            await MCPConnectionPool.shared.reset(serverID: old.id)
        }
        rebuildDescriptors()
        pendingRefreshTask = Task { [weak self] in
            guard let self else { return }
            for server in updated where server.isEnabled {
                guard !Task.isCancelled else { return }
                await self.refresh(serverID: server.id)
            }
        }
    }

    func setEnabled(_ enabled: Bool, serverID: UUID) async {
        guard let index = servers.firstIndex(where: { $0.id == serverID }) else { return }
        let previous = servers
        servers[index].isEnabled = enabled
        do {
            try MCPServerStore.save(servers)
        } catch {
            servers = previous
            lastError = "MCP 配置保存失败：\(error.localizedDescription)"
            return
        }
        if enabled {
            phases[serverID] = .connecting
            await refresh(serverID: serverID)
        } else {
            await MCPConnectionPool.shared.reset(serverID: serverID)
            toolsByServer[serverID] = []
            phases[serverID] = .disabled
            rebuildDescriptors()
        }
    }

    func cachedTools(for serverID: UUID) -> [MCPToolInfo] {
        toolsByServer[serverID] ?? []
    }

    func previewTools(_ configuration: MCPServerConfiguration) async throws -> [MCPToolInfo] {
        let client = MCPStdioClient(configuration: configuration)
        do {
            let tools = try await client.listTools()
            await client.shutdown()
            return tools
        } catch {
            await client.shutdown()
            throw error
        }
    }

    func descriptor(forFunction name: String) -> MCPToolDescriptor? {
        descriptorIndex[name]
    }

    func call(
        _ descriptor: MCPToolDescriptor,
        argumentsJSON: String
    ) async -> MCPCallReceipt {
        let started = Date()
        let receiptID = "MCP-" + String(
            UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)
        ).uppercased()
        func receipt(
            _ output: String,
            error: Bool,
            timedOut: Bool = false,
            cancelled: Bool = false,
            result: MCPCallResult? = nil
        ) -> MCPCallReceipt {
            MCPCallReceipt(
                id: receiptID,
                serverName: descriptor.serverName,
                toolName: descriptor.tool.name,
                output: output,
                isError: error,
                timedOut: timedOut,
                cancelled: cancelled,
                durationSeconds: max(0, Date().timeIntervalSince(started)),
                capturedBytes: result?.capturedBytes ?? 0,
                omittedBytes: result?.omittedBytes ?? 0
            )
        }

        guard let server = servers.first(where: { $0.id == descriptor.serverID }), server.isEnabled else {
            return receipt("MCP 服务已停用，调用未发送。", error: true)
        }
        guard server.allowedTools.contains(descriptor.tool.name) else {
            return receipt("工具「\(descriptor.tool.name)」不在白名单中，调用未发送。", error: true)
        }
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments: JSONValue
        if trimmed.isEmpty {
            arguments = .object([:])
        } else if let parsed = JSONValue.parse(trimmed), parsed.objectValue != nil {
            arguments = parsed
        } else {
            return receipt("工具参数不是有效的 JSON 对象，调用未发送。", error: true)
        }

        do {
            let result = try await MCPConnectionPool.shared.call(
                for: server,
                tool: descriptor.tool.name,
                arguments: arguments,
                timeout: MCPServerConfiguration.toolTimeoutSeconds
            )
            return receipt(
                result.output.isEmpty ? "工具返回空结果。" : result.output,
                error: result.isError,
                result: result
            )
        } catch {
            if case MCPClientError.timeout = error {
                return receipt(
                    "MCP 调用超时（\(Int(MCPServerConfiguration.toolTimeoutSeconds)) 秒）。服务已断开，下次调用会重新启动。",
                    error: true,
                    timedOut: true
                )
            }
            if error is CancellationError {
                return receipt(
                    "本地等待已取消；已派发操作的远端结果未知。",
                    error: true,
                    cancelled: true
                )
            }
            return receipt("MCP 调用失败：\(error.localizedDescription)", error: true)
        }
    }

    func stopAll() {
        Task { await MCPConnectionPool.shared.resetAll() }
    }

    func stopAllAndWait(timeout: TimeInterval = 2.5) {
        let completed = DispatchSemaphore(value: 0)
        Task.detached {
            await MCPConnectionPool.shared.resetAll(shutdownTimeout: timeout)
            completed.signal()
        }
        _ = completed.wait(timeout: .now() + timeout + 0.5)
    }

    private func rebuildDescriptors() {
        var descriptors: [MCPToolDescriptor] = []
        var index: [String: MCPToolDescriptor] = [:]
        for server in servers where server.isEnabled {
            let allowed = Set(server.allowedTools)
            for tool in toolsByServer[server.id] ?? [] where allowed.contains(tool.name) {
                let functionName = MCPToolNaming.functionName(
                    serverID: server.id,
                    serverName: server.displayName,
                    toolName: tool.name
                )
                guard index[functionName] == nil else { continue }
                let descriptor = MCPToolDescriptor(
                    serverID: server.id,
                    serverName: server.displayName,
                    tool: tool,
                    functionName: functionName
                )
                descriptors.append(descriptor)
                index[functionName] = descriptor
            }
        }
        descriptors.sort {
            if $0.serverName.localizedStandardCompare($1.serverName) != .orderedSame {
                return $0.serverName.localizedStandardCompare($1.serverName) == .orderedAscending
            }
            return $0.tool.name.localizedStandardCompare($1.tool.name) == .orderedAscending
        }
        self.descriptors = descriptors
        descriptorIndex = index
    }
}
