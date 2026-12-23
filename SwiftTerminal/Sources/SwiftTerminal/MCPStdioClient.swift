import Foundation

enum MCPClientError: LocalizedError {
    case notConfigured
    case launchFailed(command: String, detail: String)
    case closed(status: Int32?, detail: String)
    case timeout(String)
    case rpc(code: Int, message: String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "MCP 服务未填写启动命令。"
        case .launchFailed(let command, let detail):
            "无法启动 MCP 服务「\(command)」：\(detail)"
        case .closed(let status, let detail):
            {
                let code = status.map { "，退出码 \($0)" } ?? ""
                let tail = detail.isEmpty ? "" : "。服务输出：\(detail)"
                return "MCP 服务已断开\(code)\(tail)"
            }()
        case .timeout(let operation):
            "MCP 调用超时：\(operation)"
        case .rpc(let code, let message):
            "MCP 服务返回错误（\(code)）：\(message)"
        case .invalidResponse(let detail):
            "MCP 返回格式无效：\(detail)"
        }
    }
}

struct MCPCallResult: Sendable {
    var output: String
    var isError: Bool
    var capturedBytes: Int
    var omittedBytes: Int
}

enum MCPTransportCloseSource: Hashable, Sendable {
    case readerEOF
    case termination
}

enum MCPTransportCloseEvent: Sendable {
    case arrived(MCPTransportCloseSource)
    case ignored(MCPTransportCloseSource)
}

private final class MCPRequestCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false

    func cancel() {
        lock.lock()
        isCancelled = true
        lock.unlock()
    }

    func performUnlessCancelled(_ operation: () throws -> Void) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { return false }
        try operation()
        return true
    }
}

/// A stdio MCP client for one configured server. Requests are serialized by the
/// actor; each call waits for its matching JSON-RPC response and has a bounded
/// timeout so a broken server cannot freeze the assistant.
actor MCPStdioClient {
    private let configuration: MCPServerConfiguration
    private let startupTimeoutSeconds: TimeInterval
    private let transportCloseObserver: (@Sendable (MCPTransportCloseEvent) async -> Void)?
    private var activeTransportID: UUID?
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var readerTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var stdoutContinuation: AsyncStream<Data>.Continuation?
    private var stderrContinuation: AsyncStream<Data>.Continuation?
    private var startupTask: Task<Void, Error>?
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var timeoutTasks: [Int: Task<Void, Never>] = [:]
    private var nextRequestID = 0
    private var initialized = false
    private var stderrTail = ""
    private var processTerminationSignal: DispatchSemaphore?

    init(
        configuration: MCPServerConfiguration,
        startupTimeoutSeconds: TimeInterval = MCPServerConfiguration.startupTimeoutSeconds,
        transportCloseObserver: (@Sendable (MCPTransportCloseEvent) async -> Void)? = nil
    ) {
        self.configuration = configuration
        self.startupTimeoutSeconds = startupTimeoutSeconds
        self.transportCloseObserver = transportCloseObserver
    }

    func startIfNeeded() async throws {
        if initialized { return }
        if let startupTask {
            try await startupTask.value
            return
        }
        let task = Task { try await self.performStart() }
        startupTask = task
        do {
            try await task.value
            startupTask = nil
        } catch {
            startupTask = nil
            throw error
        }
    }

    private func performStart() async throws {
        shutdownTransport()
        let command = configuration.trimmedCommand
        guard !command.isEmpty else { throw MCPClientError.notConfigured }

        let process = Process()
        if command.contains("/") {
            process.executableURL = URL(fileURLWithPath: (command as NSString).expandingTildeInPath)
            process.arguments = configuration.arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [command] + configuration.arguments
        }
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = Self.environment(for: configuration)

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let transportID = UUID()
        let terminationSignal = DispatchSemaphore(value: 0)
        process.terminationHandler = { [weak self] exited in
            terminationSignal.signal()
            Task {
                await self?.transportClosed(
                    transportID: transportID,
                    source: .termination,
                    status: exited.terminationStatus
                )
            }
        }

        do {
            try process.run()
        } catch {
            throw MCPClientError.launchFailed(command: command, detail: error.localizedDescription)
        }

        activeTransportID = transportID
        self.process = process
        processTerminationSignal = terminationSignal
        self.stdinPipe = stdinPipe
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        stderrTail = ""

        installReaders(
            stdout: stdoutPipe.fileHandleForReading,
            stderr: stderrPipe.fileHandleForReading,
            transportID: transportID
        )

        let params: JSONValue = .object([
            "protocolVersion": .string("2024-11-05"),
            "capabilities": .object([:]),
            "clientInfo": .object([
                "name": .string("SwiftTerminal"),
                "version": .string(Self.appVersion)
            ])
        ])
        do {
            _ = try await request("initialize", params: params, timeout: startupTimeoutSeconds)
            try sendNotification("notifications/initialized")
            initialized = true
        } catch {
            shutdownTransport(transportID: transportID, pendingError: error)
            throw error
        }
    }

    func listTools() async throws -> [MCPToolInfo] {
        try await startIfNeeded()
        var tools: [MCPToolInfo] = []
        var cursor: String?
        var pageCount = 0
        repeat {
            var params: [String: JSONValue] = [:]
            if let cursor, !cursor.isEmpty {
                params["cursor"] = .string(cursor)
            }
            let result = try await request(
                "tools/list",
                params: .object(params),
                timeout: startupTimeoutSeconds
            )
            guard let data = result.encoded(),
                  let page = try? JSONDecoder().decode(MCPToolsPage.self, from: data) else {
                throw MCPClientError.invalidResponse("tools/list")
            }
            tools.append(contentsOf: page.tools)
            cursor = page.nextCursor
            pageCount += 1
        } while cursor?.isEmpty == false && pageCount < 20
        return tools
    }

    /// `readabilityHandler` is backed by a dispatch source, so data written
    /// before the handler is installed stays buffered in the pipe. An
    /// `AsyncStream` keeps the chunks ordered for the line splitter.
    private func installReaders(stdout: FileHandle, stderr: FileHandle, transportID: UUID) {
        let maxStdoutLineBytes = 16 * 1024 * 1024
        let maxStderrLineBytes = 256 * 1024
        let (stdoutStream, stdoutContinuation) = AsyncStream<Data>.makeStream()
        self.stdoutContinuation = stdoutContinuation
        stdout.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                stdoutContinuation.finish()
            } else {
                stdoutContinuation.yield(data)
            }
        }
        readerTask = Task.detached(priority: .userInitiated) { [weak self] in
            var buffer = Data()
            var overflowed = false
            for await chunk in stdoutStream {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if overflowed {
                        overflowed = false
                        continue
                    }
                    if let line = String(data: lineData, encoding: .utf8) {
                        await self?.receive(line: line, transportID: transportID)
                    }
                }
                if buffer.count > maxStdoutLineBytes {
                    buffer.removeAll(keepingCapacity: false)
                    overflowed = true
                }
            }
            if !overflowed, !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8) {
                await self?.receive(line: line, transportID: transportID)
            }
            await self?.transportClosed(
                transportID: transportID,
                source: .readerEOF,
                status: nil
            )
        }

        let (stderrStream, stderrContinuation) = AsyncStream<Data>.makeStream()
        self.stderrContinuation = stderrContinuation
        stderr.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                stderrContinuation.finish()
            } else {
                stderrContinuation.yield(data)
            }
        }
        stderrTask = Task.detached(priority: .utility) { [weak self] in
            var buffer = Data()
            var dropping = false
            for await chunk in stderrStream {
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if dropping {
                        dropping = false
                        continue
                    }
                    if let line = String(data: lineData, encoding: .utf8) {
                        await self?.appendStderr(line, transportID: transportID)
                    }
                }
                if buffer.count > maxStderrLineBytes {
                    buffer.removeAll(keepingCapacity: false)
                    dropping = true
                }
            }
            if !dropping, !buffer.isEmpty, let line = String(data: buffer, encoding: .utf8) {
                await self?.appendStderr(line, transportID: transportID)
            }
        }
    }

    func callTool(
        name: String,
        arguments: JSONValue,
        timeout: TimeInterval
    ) async throws -> MCPCallResult {
        try await startIfNeeded()
        let params: JSONValue = .object([
            "name": .string(name),
            "arguments": arguments
        ])
        let result = try await request("tools/call", params: params, timeout: timeout)
        return try Self.decodeCallResult(result)
    }

    func shutdown() {
        let error = MCPClientError.closed(
            status: terminationStatusIfExited(),
            detail: stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        shutdownTransport(transportID: activeTransportID, pendingError: error)
    }

    func shutdownAndWait(timeout: TimeInterval) -> Bool {
        let closingProcess = process
        let terminationSignal = processTerminationSignal
        shutdown()
        guard let closingProcess, closingProcess.isRunning else { return true }
        guard terminationSignal?.wait(timeout: .now() + timeout) == .success else {
            guard closingProcess.isRunning else { return true }
            kill(closingProcess.processIdentifier, SIGKILL)
            return terminationSignal?.wait(timeout: .now() + 0.5) == .success
        }
        return true
    }

    // MARK: - Transport

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// A Finder-launched app inherits a minimal PATH. MCP servers are usually
    /// installed through Homebrew, nvm, bun or volta, so add those locations
    /// without invoking a login shell (which could print prompts to stderr).
    /// Credential-looking variables are not inherited; a server that needs one
    /// must declare it explicitly in its environment configuration.
    static func environment(for configuration: MCPServerConfiguration) -> [String: String] {
        let sensitiveMarkers = ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH"]
        let allowedSensitiveNames = Set(["SSH_AUTH_SOCK", "GPG_AGENT_INFO"])
        var environment = ProcessInfo.processInfo.environment.filter { entry in
            let key = entry.key
            if allowedSensitiveNames.contains(key) { return true }
            let upper = key.uppercased()
            return !sensitiveMarkers.contains { upper.contains($0) }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let manager = FileManager.default
        var paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set(paths)
        var candidates = [
            "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin",
            "\(home)/.local/bin", "\(home)/.bun/bin",
            "\(home)/.volta/bin", "\(home)/.asdf/shims"
        ]
        let nvmRoot = "\(home)/.nvm/versions/node"
        if let versions = try? manager.contentsOfDirectory(atPath: nvmRoot),
           let newest = versions.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }).last {
            candidates.append("\(nvmRoot)/\(newest)/bin")
        }
        for path in candidates where !seen.contains(path) {
            paths.append(path)
            seen.insert(path)
        }
        if !paths.isEmpty { environment["PATH"] = paths.joined(separator: ":") }
        for (key, value) in configuration.environment where !key.isEmpty {
            environment[key] = value
        }
        return environment
    }

    private func receive(line: String, transportID: UUID) {
        guard activeTransportID == transportID else { return }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let value = JSONValue.parse(trimmed),
              let object = value.objectValue else { return }

        if let method = object["method"]?.stringValue {
            if let id = object["id"] {
                respondToServerRequest(id: id, method: method)
            }
            return
        }

        guard let id = object["id"]?.intValue,
              let continuation = pending.removeValue(forKey: id) else { return }
        timeoutTasks.removeValue(forKey: id)?.cancel()
        if let error = object["error"]?.objectValue {
            let code = error["code"]?.intValue ?? 0
            let message = error["message"]?.stringValue ?? "未知错误"
            continuation.resume(throwing: MCPClientError.rpc(code: code, message: message))
        } else {
            continuation.resume(returning: object["result"] ?? .null)
        }
    }

    private func respondToServerRequest(id: JSONValue, method: String) {
        let result: JSONValue?
        switch method {
        case "ping":
            result = .object([:])
        case "roots/list":
            result = .object(["roots": .array([])])
        default:
            result = nil
        }
        let response: JSONValue
        if let result {
            response = .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
        } else {
            response = .object([
                "jsonrpc": .string("2.0"),
                "id": id,
                "error": .object([
                    "code": .number(-32601),
                    "message": .string("客户端不支持 \(method)")
                ])
            ])
        }
        try? writeJSON(response)
    }

    private func appendStderr(_ line: String, transportID: UUID) {
        guard activeTransportID == transportID else { return }
        stderrTail += line + "\n"
        if stderrTail.count > 1_500 {
            stderrTail = String(stderrTail.suffix(1_500))
        }
    }

    private func request(
        _ method: String,
        params: JSONValue,
        timeout: TimeInterval
    ) async throws -> JSONValue {
        guard let transportID = activeTransportID, process?.isRunning == true else {
            throw MCPClientError.closed(status: terminationStatusIfExited(), detail: stderrTail)
        }
        let id = nextRequestID
        nextRequestID += 1
        let payload: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": .number(Double(id)),
            "method": .string(method),
            "params": params
        ])
        let cancellationState = MCPRequestCancellationState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = continuation
                do {
                    guard try cancellationState.performUnlessCancelled({
                        try writeJSON(payload)
                    }) else {
                        pending.removeValue(forKey: id)
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                } catch {
                    pending.removeValue(forKey: id)
                    continuation.resume(throwing: error)
                    return
                }
                timeoutTasks[id] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled else { return }
                    await self?.requestTimedOut(
                        id: id,
                        transportID: transportID,
                        method: method,
                        timeout: timeout
                    )
                }
            }
        } onCancel: {
            cancellationState.cancel()
            Task { await self.cancelRequest(id: id, transportID: transportID) }
        }
    }

    private func cancelRequest(id: Int, transportID: UUID) {
        guard activeTransportID == transportID else { return }
        failPending(id: id, error: CancellationError())
    }

    private func sendNotification(_ method: String) throws {
        let payload: JSONValue = .object([
            "jsonrpc": .string("2.0"),
            "method": .string(method)
        ])
        try writeJSON(payload)
    }

    private func writeJSON(_ value: JSONValue) throws {
        guard let handle = stdinPipe?.fileHandleForWriting,
              let data = value.encoded() else {
            throw MCPClientError.closed(status: terminationStatusIfExited(), detail: stderrTail)
        }
        var line = data
        line.append(0x0A)
        do {
            try handle.write(contentsOf: line)
        } catch {
            throw MCPClientError.closed(status: terminationStatusIfExited(), detail: stderrTail)
        }
    }

    private func terminationStatusIfExited() -> Int32? {
        guard let process, !process.isRunning else { return nil }
        return process.terminationStatus
    }

    private func failPending(id: Int, error: Error) {
        timeoutTasks.removeValue(forKey: id)?.cancel()
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    private func requestTimedOut(
        id: Int,
        transportID: UUID,
        method: String,
        timeout: TimeInterval
    ) {
        guard activeTransportID == transportID else { return }
        guard pending[id] != nil else { return }
        failPending(
            id: id,
            error: MCPClientError.timeout("\(method) 超过 \(Int(timeout)) 秒")
        )
        let detail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        shutdownTransport(
            transportID: transportID,
            pendingError: MCPClientError.closed(status: terminationStatusIfExited(), detail: detail)
        )
    }

    private func transportClosed(
        transportID: UUID,
        source: MCPTransportCloseSource,
        status: Int32?
    ) async {
        if let transportCloseObserver {
            await transportCloseObserver(.arrived(source))
        }
        guard activeTransportID == transportID, process != nil else {
            if let transportCloseObserver {
                await transportCloseObserver(.ignored(source))
            }
            return
        }
        let detail = stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        let error = MCPClientError.closed(status: status, detail: detail)
        shutdownTransport(transportID: transportID, pendingError: error)
    }

    private func shutdownTransport(transportID: UUID? = nil, pendingError: Error? = nil) {
        if let transportID, activeTransportID != transportID { return }
        let error = pendingError ?? MCPClientError.closed(
            status: terminationStatusIfExited(),
            detail: stderrTail.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let closingProcess = process
        activeTransportID = nil
        failAllPending(error)
        initialized = false
        readerTask?.cancel()
        stderrTask?.cancel()
        readerTask = nil
        stderrTask = nil
        timeoutTasks.values.forEach { $0.cancel() }
        timeoutTasks.removeAll()
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stdoutContinuation?.finish()
        stderrContinuation?.finish()
        stdoutContinuation = nil
        stderrContinuation = nil
        if let closingProcess, closingProcess.isRunning {
            closingProcess.terminate()
        }
        process = nil
        try? stdinPipe?.fileHandleForWriting.close()
        try? stdoutPipe?.fileHandleForReading.close()
        try? stderrPipe?.fileHandleForReading.close()
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
    }

    private func failAllPending(_ error: Error) {
        timeoutTasks.values.forEach { $0.cancel() }
        timeoutTasks.removeAll()
        let continuations = pending.values
        pending.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Result shaping

    private struct MCPToolsPage: Decodable {
        var tools: [MCPToolInfo]
        var nextCursor: String?
    }

    private static func decodeCallResult(_ result: JSONValue) throws -> MCPCallResult {
        guard let object = result.objectValue else {
            throw MCPClientError.invalidResponse("tools/call")
        }
        let isError = object["isError"]?.boolValue ?? false
        var pieces: [String] = []
        if let text = object["content"]?.stringValue {
            pieces.append(text)
        }
        if let content = object["content"]?.arrayValue {
            for item in content {
                guard let block = item.objectValue else { continue }
                switch block["type"]?.stringValue {
                case "text":
                    if let text = block["text"]?.stringValue { pieces.append(text) }
                case "image":
                    pieces.append("[图片 \(block["mimeType"]?.stringValue ?? "image")]")
                case "audio":
                    pieces.append("[音频 \(block["mimeType"]?.stringValue ?? "audio")]")
                case "resource":
                    if let resource = block["resource"]?.objectValue {
                        if let text = resource["text"]?.stringValue {
                            pieces.append(text)
                        } else if let uri = resource["uri"]?.stringValue {
                            pieces.append("[资源 \(uri)]")
                        }
                    }
                case "resource_link":
                    if let uri = block["uri"]?.stringValue {
                        pieces.append("[资源 \(uri)]")
                    }
                default:
                    if let text = block["text"]?.stringValue { pieces.append(text) }
                }
            }
        }
        if pieces.isEmpty, let structured = object["structuredContent"] {
            pieces.append(structured.prettyString())
        }
        let joined = pieces.joined(separator: "\n")
        let limited = MCPTextLimit.truncate(joined)
        return MCPCallResult(
            output: limited.text,
            isError: isError,
            capturedBytes: Data(joined.utf8).count,
            omittedBytes: limited.omitted
        )
    }
}

enum MCPTextLimit {
    static let bytes = 512 * 1024

    static func truncate(_ text: String) -> (text: String, omitted: Int) {
        let total = Data(text.utf8).count
        guard total > bytes else { return (text, 0) }
        var result = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            if used + size > bytes { break }
            result.append(character)
            used += size
        }
        return (result, total - used)
    }
}
