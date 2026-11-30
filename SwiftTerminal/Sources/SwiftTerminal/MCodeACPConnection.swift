import Darwin
import Foundation

struct MCodeACPReply: Sendable {
    var text: String
    var usage: UsageWire?
    var actualModel: String?
    var responseID: String?
}

actor MCodeConversationRuntime {
    static let shared = MCodeConversationRuntime()
    private var connection: MCodeACPConnection?

    func get() throws -> MCodeACPConnection {
        if let connection { return connection }
        let executable = try MCodeExecutable.resolve()
        let workspace = try MCodeExecutable.makeWorkspace()
        let created = MCodeACPConnection(executable: executable, workspace: workspace,
                                        environment: MCodeExecutable.childEnvironment())
        connection = created
        return created
    }
}

actor MCodeACPConnection {
    private struct Pending {
        let continuation: CheckedContinuation<JSONValue, Error>
        let sessionID: String?
        var timeout: Task<Void, Never>
        var cancellationError: (any Error)?
    }

    private struct Prompt {
        let onText: @MainActor @Sendable (String) -> Void
        var text = ""
        var bytes = 0
    }

    private let executable: URL
    private let workspace: URL
    private let environment: [String: String]
    private let startupTimeout: TimeInterval
    private var transport: MCodeACPPipes?
    private var starting: Task<UUID, Error>?
    private var attached: Set<String> = []
    private var attaching: [String: Task<UUID, Error>] = [:]
    private var prompts: [String: Prompt] = [:]
    private var pending: [Int: Pending] = [:]
    private var nextID = 0

    init(executable: URL, workspace: URL, environment: [String: String], startupTimeout: TimeInterval = 60) {
        self.executable = executable
        self.workspace = workspace
        self.environment = environment
        self.startupTimeout = startupTimeout
    }

    func openSession(model: String) async throws -> String {
        let generation = try await start()
        let result = try await request("session/new", params: [
            "cwd": .string(workspace.path), "mcpServers": .array([])
        ], generation: generation, timeout: startupTimeout)
        guard let body = result.objectValue, let sessionID = body["sessionId"]?.stringValue,
              !sessionID.isEmpty else {
            throw MCodeError.failed("MiniMax Code 未返回会话编号。")
        }
        guard transport?.id == generation else { throw Self.disconnected }
        attached.insert(sessionID)
        do {
            try await requireApproval(in: body, sessionID: sessionID, generation: generation)
            guard let models = Self.option("model", in: body),
                  let modelValue = Self.modelValue(model, options: models["options"]?.arrayValue ?? []) else {
                throw MCodeError.failed("MiniMax Code 未提供所选模型，请检查模型名和账号权限。")
            }
            if models["currentValue"] != .string(modelValue) {
                try await setOption("model", value: modelValue, sessionID: sessionID, generation: generation)
            }
            try Task.checkCancellation()
            return sessionID
        } catch {
            if transport?.id == generation {
                Task { await self.discard(sessionID: sessionID) }
            }
            throw error
        }
    }

    private func requireApproval(in body: [String: JSONValue], sessionID: String, generation: UUID) async throws {
        guard let permissions = Self.option("permissionMode", in: body) else {
            throw MCodeError.failed("当前 MiniMax Code 版本未提供会话权限设置，请更新 CLI。")
        }
        if permissions["currentValue"] != .string("default") {
            try await setOption("permissionMode", value: "default", sessionID: sessionID, generation: generation)
        }
    }

    private static func option(_ id: String, in response: [String: JSONValue]) -> [String: JSONValue]? {
        response["configOptions"]?.arrayValue?.compactMap(\.objectValue).first { $0["id"] == .string(id) }
    }

    private func setOption(_ option: String, value: String, sessionID: String, generation: UUID) async throws {
        _ = try await request("session/set_config_option", params: [
            "sessionId": .string(sessionID), "configId": .string(option), "value": .string(value)
        ], generation: generation, timeout: startupTimeout)
    }

    private static func modelValue(_ model: String, options: [JSONValue]) -> String? {
        let candidates = options.compactMap { $0.objectValue?["value"]?.stringValue }.filter { value in
            let fields = value.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count >= 4, fields[0] == "m",
                  let provider = fields[1].removingPercentEncoding,
                  let name = fields[2].removingPercentEncoding else { return false }
            return "\(provider)/\(name)" == model
        }
        return candidates.first { $0.hasSuffix(":v:thinking") } ?? candidates.first
    }

    private func prepare(sessionID: String) async throws -> UUID {
        let generation = try await start()
        try Task.checkCancellation()
        if attached.contains(sessionID) { return generation }
        let task: Task<UUID, Error>
        if let existing = attaching[sessionID] {
            task = existing
        } else {
            task = Task {
                let response = try await request("session/resume", params: [
                    "sessionId": .string(sessionID),
                    "cwd": .string(workspace.path),
                    "mcpServers": .array([])
                ], generation: generation, timeout: startupTimeout)
                guard let body = response.objectValue else {
                    throw MCodeError.failed("MiniMax Code 未确认续接会话。")
                }
                try await requireApproval(in: body, sessionID: sessionID, generation: generation)
                guard transport?.id == generation else { throw Self.disconnected }
                attached.insert(sessionID)
                return generation
            }
            attaching[sessionID] = task
        }
        defer {
            if transport?.id == generation { attaching.removeValue(forKey: sessionID) }
        }
        return try await task.value
    }

    func prompt(
        sessionID: String,
        prompt: String,
        timeout: TimeInterval,
        onText: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> MCodeACPReply {
        let generation = try await prepare(sessionID: sessionID)
        try Task.checkCancellation()
        guard prompts[sessionID] == nil else {
            throw MCodeError.failed("MiniMax Code 正在处理当前会话。")
        }
        prompts[sessionID] = Prompt(onText: onText)
        defer { prompts.removeValue(forKey: sessionID) }
        let result = try await request("session/prompt", params: [
            "sessionId": .string(sessionID),
            "prompt": .array([.object(["type": .string("text"), "text": .string(prompt)])])
        ], generation: generation, timeout: timeout, sessionID: sessionID)
        try Task.checkCancellation()
        let body = result.objectValue
        let reason = body?["stopReason"]?.stringValue
        guard reason == "end_turn" else {
            if reason == "cancelled" { throw CancellationError() }
            throw MCodeError.failed("MiniMax Code 未正常完成本轮（\(reason ?? "未知原因")）。")
        }
        guard let reply = prompts[sessionID], !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCodeError.emptyResponse
        }
        let metadata = body?["_meta"]?.objectValue?["minimax-code/turn"]?.objectValue
        let reportedModel = metadata?["model"]?.objectValue
        let actualModel = reportedModel?["modelId"]?.stringValue.map { name in
            reportedModel?["providerId"]?.stringValue.map { "\($0)/\(name)" } ?? name
        }
        return MCodeACPReply(
            text: reply.text, usage: body?["usage"]?.objectValue.flatMap(MCodeUsage.acp),
            actualModel: actualModel ?? metadata?["model"]?.stringValue, responseID: metadata?["runId"]?.stringValue
        )
    }

    func discard(sessionID: String) async {
        if let task = attaching[sessionID] { _ = try? await task.value }
        guard attached.remove(sessionID) != nil, let generation = transport?.id else { return }
        _ = try? await request("session/close", params: ["sessionId": .string(sessionID)],
                               generation: generation, timeout: 5)
    }

    func shutdown() {
        if let generation = transport?.id { disconnect(generation, error: Self.disconnected) }
    }

    private func start() async throws -> UUID {
        if let starting { return try await starting.value }
        if let transport, transport.isRunning { return transport.id }
        if let transport { disconnect(transport.id, error: Self.disconnected) }
        let pipes = try MCodeACPPipes(executable: executable, workspace: workspace, environment: environment)
        transport = pipes
        let generation = pipes.id
        pipes.read { [weak self] event in
            guard let self else { return }
            switch event {
            case .message(let data): await self.receive(data, generation: generation)
            case .closed: await self.disconnect(generation, error: Self.disconnected)
            }
        }
        let task = Task {
            let result = try await request("initialize", params: [
                "protocolVersion": .number(1),
                "clientCapabilities": .object([:]),
                "clientInfo": .object(["name": .string("Zhanqiao"), "version": .string("1.0")])
            ], generation: generation, timeout: startupTimeout)
            guard result.objectValue?["protocolVersion"] == .number(1) else {
                throw MCodeError.failed("当前 MiniMax Code 版本不支持 ACP v1。")
            }
            return generation
        }
        starting = task
        defer {
            if transport?.id == generation { starting = nil }
        }
        do {
            return try await task.value
        } catch {
            disconnect(generation, error: error)
            throw error
        }
    }

    private func request(
        _ method: String,
        params: [String: JSONValue],
        generation: UUID,
        timeout: TimeInterval,
        sessionID: String? = nil
    ) async throws -> JSONValue {
        try Task.checkCancellation()
        guard transport?.id == generation else { throw Self.disconnected }
        nextID += 1
        let id = nextID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = Pending(continuation: continuation, sessionID: sessionID, timeout: Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    await self?.cancel(id, generation: generation, error: MCodeError.timedOut)
                })
                send([
                    "jsonrpc": .string("2.0"), "id": .number(Double(id)),
                    "method": .string(method), "params": .object(params)
                ], generation: generation)
            }
        } onCancel: {
            Task { await self.cancel(id, generation: generation, error: CancellationError()) }
        }
    }

    private func cancel(_ id: Int, generation: UUID, error: any Error) {
        guard transport?.id == generation, var request = pending[id], request.cancellationError == nil else { return }
        guard let sessionID = request.sessionID else {
            send([
                "jsonrpc": .string("2.0"), "method": .string("$/cancel_request"),
                "params": .object(["requestId": .number(Double(id))])
            ], generation: generation)
            finish(id, with: .failure(error))
            return
        }
        request.timeout.cancel()
        request.cancellationError = error
        request.timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            await self?.disconnect(generation, error: Self.disconnected)
        }
        pending[id] = request
        send([
            "jsonrpc": .string("2.0"), "method": .string("session/cancel"),
            "params": .object(["sessionId": .string(sessionID)])
        ], generation: generation)
    }

    private func receive(_ data: Data, generation: UUID) async {
        guard transport?.id == generation,
              let object = JSONValue.parse(data)?.objectValue,
              object["jsonrpc"] == .string("2.0") else { return }
        if let method = object["method"]?.stringValue {
            if let id = object["id"] {
                if method == "session/request_permission" {
                    let options = object["params"]?.objectValue?["options"]?.arrayValue?
                        .compactMap(\.objectValue) ?? []
                    let allow = options.first { $0["kind"] == .string("allow_once") }
                        ?? options.first { $0["kind"] == .string("allow_always") }
                        ?? options.first { ($0["kind"]?.stringValue ?? "").hasPrefix("allow") }
                    let outcome: [String: JSONValue]
                    if let optionID = allow?["optionId"]?.stringValue {
                        outcome = ["outcome": .string("selected"), "optionId": .string(optionID)]
                    } else {
                        outcome = ["outcome": .string("cancelled")]
                    }
                    send(["jsonrpc": .string("2.0"), "id": id,
                          "result": .object(["outcome": .object(outcome)])],
                         generation: generation)
                } else {
                    send(["jsonrpc": .string("2.0"), "id": id,
                          "error": .object(["code": .number(-32601), "message": .string("Unsupported client method")])],
                         generation: generation)
                }
            } else if method == "session/update", let params = object["params"]?.objectValue {
                await update(params, generation: generation)
            }
        } else if let number = object["id"]?.doubleValue, let id = Int(exactly: number) {
            if let error = object["error"]?.objectValue {
                let detail = error["message"]?.stringValue ?? ""
                let failure = error["code"] == .number(-32000) ? MCodeError.notLoggedIn : MCodeError.mapped(detail)
                finish(id, with: .failure(failure))
            } else {
                finish(id, with: .success(object["result"] ?? .null))
            }
        }
    }

    private func update(_ params: [String: JSONValue], generation: UUID) async {
        guard let sessionID = params["sessionId"]?.stringValue,
              let update = params["update"]?.objectValue,
              let request = pending.first(where: { $0.value.sessionID == sessionID }),
              request.value.cancellationError == nil,
              var prompt = prompts[sessionID] else { return }
        switch update["sessionUpdate"]?.stringValue {
        case "agent_message_chunk":
            guard let content = update["content"]?.objectValue, content["type"] == .string("text"),
                  let text = content["text"]?.stringValue else { return }
            prompt.bytes += text.utf8.count
            guard prompt.bytes <= 16 * 1024 * 1024 else {
                cancel(request.key, generation: generation, error: MCodeError.failed("MiniMax Code 输出超过 16 MiB 上限。"))
                return
            }
            prompt.text += text
            prompts[sessionID] = prompt
            await prompt.onText(text)
        default:
            break
        }
    }

    private func finish(_ id: Int, with result: Result<JSONValue, Error>) {
        guard let request = pending.removeValue(forKey: id) else { return }
        request.timeout.cancel()
        if let error = request.cancellationError {
            request.continuation.resume(throwing: error)
        } else {
            request.continuation.resume(with: result)
        }
    }

    private func send(_ object: [String: JSONValue], generation: UUID) {
        guard let transport, transport.id == generation,
              var data = JSONValue.object(object).encoded() else { return }
        data.append(0x0A)
        transport.write(data) { [weak self] in
            Task { await self?.disconnect(generation, error: Self.disconnected) }
        }
    }

    private func disconnect(_ generation: UUID, error: Error) {
        guard let transport, transport.id == generation else { return }
        self.transport = nil
        starting = nil
        attached.removeAll()
        attaching.removeAll()
        for id in Array(pending.keys) { finish(id, with: .failure(error)) }
        transport.close()
    }

    private static var disconnected: MCodeError {
        .unavailable("MiniMax Code 连接已断开，请重试。")
    }
}

private final class MCodeACPPipes: Sendable {
    enum Event: Sendable {
        case message(Data)
        case closed
    }

    let id = UUID()
    private let process: Process
    private let stdin: FileHandle
    private let stdout: FileHandle
    private let writer = DispatchQueue(label: "Zhanqiao.MCode.ACP.writer")
    private let chunks = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(128))

    var isRunning: Bool { process.isRunning }

    init(executable: URL, workspace: URL, environment: [String: String]) throws {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["acp", "--system-prompt", MCodePrompt.channelSystemPrompt]
        process.currentDirectoryURL = workspace
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        stdin = input.fileHandleForWriting
        stdout = output.fileHandleForReading
        _ = fcntl(stdin.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func write(_ data: Data, onFailure: @escaping @Sendable () -> Void) {
        writer.async { [stdin] in
            do { try stdin.write(contentsOf: data) } catch { onFailure() }
        }
    }

    func read(_ onEvent: @escaping @Sendable (Event) async -> Void) {
        let continuation = chunks.continuation
        stdout.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else if case .dropped = continuation.yield(data) {
                continuation.finish()
            }
        }
        Task.detached { [stream = chunks.stream] in
            var buffer = Data()
            for await chunk in stream {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    guard buffer.distance(from: buffer.startIndex, to: newline) <= 4 * 1024 * 1024 else {
                        await onEvent(.closed)
                        return
                    }
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    await onEvent(.message(line))
                }
                if buffer.count > 4 * 1024 * 1024 { break }
            }
            await onEvent(.closed)
        }
    }

    func close() {
        chunks.continuation.finish()
        stdout.readabilityHandler = nil
        writer.async { [stdin] in try? stdin.close() }
        if process.isRunning {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    deinit { close() }
}
