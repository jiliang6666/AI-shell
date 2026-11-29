import Foundation
import Darwin
import Testing
@testable import SwiftTerminal

private actor MCPCallOutcomeRecorder {
    private var recordedOutcomes: [String] = []

    func record(_ outcome: String) {
        recordedOutcomes.append(outcome)
    }

    func outcomes() -> [String] {
        recordedOutcomes
    }
}

private actor MCPTransportCallbackObserver {
    private var arrivedSources = Set<MCPTransportCloseSource>()
    private var ignoredSources = Set<MCPTransportCloseSource>()
    private var releasedSources = Set<MCPTransportCloseSource>()
    private var releaseWaiters: [MCPTransportCloseSource: [CheckedContinuation<Void, Never>]] = [:]

    func observe(_ event: MCPTransportCloseEvent) async {
        switch event {
        case .arrived(let source):
            arrivedSources.insert(source)
            guard !releasedSources.contains(source) else { return }
            await withCheckedContinuation { continuation in
                releaseWaiters[source, default: []].append(continuation)
            }
        case .ignored(let source):
            ignoredSources.insert(source)
        }
    }

    func release(_ source: MCPTransportCloseSource) {
        releasedSources.insert(source)
        let continuations = releaseWaiters.removeValue(forKey: source) ?? []
        continuations.forEach { $0.resume() }
    }

    func sources(ignored: Bool) -> Set<MCPTransportCloseSource> {
        ignored ? ignoredSources : arrivedSources
    }
}

struct MCPTests {
    private struct TimeoutFixture {
        let directory: URL
        let pidFile: URL
        let callFile: URL
        let client: MCPStdioClient
    }

    @Test("JSON values round-trip and reject invalid payloads")
    func jsonValueRoundTrip() throws {
        let value: JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "path": .object(["type": .string("string")])
            ]),
            "required": .array([.string("path")]),
            "limit": .number(10)
        ])
        let data = try #require(value.encoded())
        #expect(JSONValue.parse(data) == value)
        #expect(JSONValue.parse("{") == nil)
        #expect(value.objectValue?["limit"]?.intValue == 10)
    }

    @Test("Tool function names stay valid, stable and unique")
    func toolFunctionNames() {
        let id = UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!
        let name = MCPToolNaming.functionName(
            serverID: id, serverName: "本地 Docker", toolName: "list containers/v2"
        )
        #expect(name == MCPToolNaming.functionName(
            serverID: id, serverName: "本地 Docker", toolName: "list containers/v2"
        ))
        #expect(name.count <= 64)
        #expect(name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" })
        #expect(name.hasPrefix("mcp_"))

        let other = MCPToolNaming.functionName(
            serverID: id, serverName: "本地 Docker", toolName: "list containers"
        )
        #expect(other != name)
    }

    @Test("MCP configuration round-trips without losing the whitelist")
    func configurationRoundTrip() throws {
        let config = MCPServerConfiguration(
            name: "Files",
            command: "npx",
            arguments: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
            environment: ["TOKEN": "secret"],
            allowedTools: ["read_file", "list_directory"]
        )
        let decoded = try JSONDecoder().decode(
            MCPServerConfiguration.self,
            from: JSONEncoder().encode(config)
        )
        #expect(decoded == config)
        #expect(decoded.allowedTools == ["read_file", "list_directory"])
        #expect(!decoded.transportSignature.isEmpty)
    }

    @Test("MCP launches with package manager paths and configured environment")
    func launchEnvironment() {
        let environment = MCPStdioClient.environment(for: MCPServerConfiguration(
            name: "Files",
            command: "npx",
            environment: ["MCP_TOKEN": "secret"]
        ))

        #expect(environment["MCP_TOKEN"] == "secret")
        #expect(environment["PATH"]?.contains("/opt/homebrew/bin") == true)
        #expect(environment["PATH"]?.contains("/usr/local/bin") == true)
    }

    @Test("MCP output truncation keeps valid text under the byte limit")
    func outputTruncation() {
        let text = String(repeating: "桥", count: 300_000)
        let limited = MCPTextLimit.truncate(text)

        #expect(Data(limited.text.utf8).count <= MCPTextLimit.bytes)
        #expect(limited.omitted > 0)
        #expect(!limited.text.isEmpty)
    }

    @Test("MCP settings and the settings window construct on the main actor")
    @MainActor
    func settingsConstruct() {
        _ = MCPToolsSettingsPanel()
        _ = SettingsView()
    }

    @Test("Stdio client performs handshake, lists tools and calls one")
    func stdioRoundTrip() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("fake-mcp.sh")
        try Self.fakeServerScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let configuration = MCPServerConfiguration(
            name: "Fake",
            command: script.path,
            allowedTools: ["echo", "write"]
        )
        let client = MCPStdioClient(configuration: configuration)
        let tools = try await client.listTools()
        #expect(tools.count == 2)
        #expect(tools.first(where: { $0.name == "echo" })?.isReadOnly == true)
        #expect(tools.first(where: { $0.name == "write" })?.isReadOnly == false)

        let result = try await client.callTool(
            name: "echo",
            arguments: .object(["text": .string("hi")]),
            timeout: 10
        )
        #expect(result.output == "你好 MCP")
        #expect(!result.isError)
        await client.shutdown()
    }

    @Test("Cancelling a pending MCP call ends its continuation")
    func cancellationEndsPendingCall() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-cancel-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("fake-mcp-cancel.sh")
        let callFile = directory.appendingPathComponent("calls.txt")
        let contents = #"""
        #!/bin/sh
        while true; do
          IFS= read -r line || exit 0
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id"
              ;;
            *'"method":"tools/list"'*)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[]}}\n' "$id"
              ;;
            *'"method":"tools/call"'*)
              printf '%s\n' "$line" >> '__CALL_FILE__'
              ;;
          esac
        done
        """#.replacingOccurrences(of: "__CALL_FILE__", with: callFile.path)
        try contents.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let client = MCPStdioClient(configuration: MCPServerConfiguration(name: "Cancel", command: script.path))
        defer { Task { await client.shutdown() } }
        _ = try await client.listTools()

        let pending = Task {
            try await client.callTool(name: "hold", arguments: .object([:]), timeout: 30)
        }
        #expect(await waitForCallCount(at: callFile, count: 1) == 1)
        pending.cancel()
        do {
            _ = try await pending.value
            Issue.record("已取消的 MCP 等待不应返回工具结果。")
        } catch is CancellationError {
        }
        #expect((try? String(contentsOf: callFile, encoding: .utf8))?.split(whereSeparator: \.isNewline).count == 1)
        await client.shutdown()
    }

    @Test("MCP shutdown force-terminates a server ignoring EOF and TERM")
    func shutdownBoundsUnresponsiveServer() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-shutdown-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("fake-mcp-unresponsive.sh")
        let pidFile = directory.appendingPathComponent("process.txt")
        let contents = #"""
        #!/bin/sh
        trap '' TERM
        echo "$$" > '__PID_FILE__'
        while true; do
          IFS= read -r line || continue
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id"
              ;;
            *'"method":"tools/list"'*)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[]}}\n' "$id"
              ;;
          esac
        done
        """#.replacingOccurrences(of: "__PID_FILE__", with: pidFile.path)
        try contents.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let client = MCPStdioClient(configuration: MCPServerConfiguration(name: "Unresponsive", command: script.path))
        _ = try await client.listTools()
        let processIDs = await waitForProcessIDs(at: pidFile, count: 1)
        let processID = try #require(processIDs.first)

        #expect(await client.shutdownAndWait(timeout: 0.1))
        #expect(await waitForProcessExit(processID))
    }

    @Test("A request timeout closes the transport and resolves sibling requests")
    func concurrentRequestTimeoutClosesTransport() async throws {
        let fixture = try makeTimeoutFixture(phase: "call")
        defer {
            Task { await fixture.client.shutdown() }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        async let timedCall = callOutcome(fixture.client, name: "timed", timeout: 2)
        async let siblingCall = callOutcome(fixture.client, name: "sibling", timeout: 10)
        let receivedCalls = await waitForCallCount(at: fixture.callFile, count: 2)
        #expect(receivedCalls >= 2)
        if receivedCalls < 2 {
            await fixture.client.shutdown()
        }
        let outcomes = await (timedCall, siblingCall)
        #expect(outcomes.0 == "timeout")
        #expect(outcomes.1 == "closed")

        let initialProcessIDs = await waitForProcessIDs(at: fixture.pidFile, count: 1)
        let firstProcessID = initialProcessIDs.first
        #expect(firstProcessID != nil)
        if let firstProcessID {
            let exited = await waitForProcessExit(firstProcessID)
            #expect(exited)
        }

        _ = try await fixture.client.listTools()
        let processIDsAfterRetry = await waitForProcessIDs(at: fixture.pidFile, count: 2)
        #expect(processIDsAfterRetry.count >= 2)
        await fixture.client.shutdown()
        if let retryProcessID = processIDsAfterRetry.last {
            let exited = await waitForProcessExit(retryProcessID)
            #expect(exited)
        }
    }

    @Test("Late callbacks from an old transport cannot close a restarted client")
    func lateTransportCallbacksCannotCloseRestartedClient() async throws {
        let observer = MCPTransportCallbackObserver()
        let fixture = try makeLateCallbackFixture(observer: observer)
        defer {
            Task { await fixture.client.shutdown() }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        #expect(try await fixture.client.listTools().isEmpty)
        let firstProcessIDs = await waitForProcessIDs(at: fixture.pidFile, count: 1)
        #expect(firstProcessIDs.count == 1)
        guard let firstProcessID = firstProcessIDs.first else {
            await fixture.client.shutdown()
            return
        }

        await fixture.client.shutdown()
        #expect(try await fixture.client.listTools().isEmpty)
        let processIDs = await waitForProcessIDs(at: fixture.pidFile, count: 2)
        #expect(processIDs.count >= 2)
        guard processIDs.count >= 2, let secondProcessID = processIDs.last else {
            await fixture.client.shutdown()
            return
        }

        let recorder = MCPCallOutcomeRecorder()
        let pendingCall = Task {
            let outcome = await callOutcome(fixture.client, name: "hold", timeout: 8)
            await recorder.record(outcome)
            return outcome
        }
        #expect(await waitForCallCount(at: fixture.callFile, count: 1) == 1)

        let expectedSources: Set<MCPTransportCloseSource> = [.readerEOF, .termination]
        let arrivedSources = await waitForTransportCloseSources(
            observer,
            ignored: false,
            expected: expectedSources
        )
        #expect(arrivedSources == expectedSources)

        await observer.release(.readerEOF)
        let ignoredReaderEOF = await waitForTransportCloseSources(
            observer,
            ignored: true,
            expected: [.readerEOF]
        )
        #expect(ignoredReaderEOF == [.readerEOF])
        #expect(kill(secondProcessID, 0) == 0)
        #expect((await recorder.outcomes()).isEmpty)

        await observer.release(.termination)
        let ignoredCallbacks = await waitForTransportCloseSources(
            observer,
            ignored: true,
            expected: expectedSources
        )
        #expect(ignoredCallbacks == expectedSources)
        #expect(await waitForProcessExit(firstProcessID))
        #expect(kill(secondProcessID, 0) == 0)
        #expect((await recorder.outcomes()).isEmpty)

        let subsequentCall = try await fixture.client.callTool(
            name: "later",
            arguments: .object([:]),
            timeout: 5
        )
        #expect(subsequentCall.output == "new-generation")

        await fixture.client.shutdown()
        await fixture.client.shutdown()
        #expect(await pendingCall.value == "closed")
        #expect(await recorder.outcomes() == ["closed"])
        #expect(await waitForProcessExit(firstProcessID))
        #expect(await waitForProcessExit(secondProcessID))
    }

    @Test("Initialize and tools/list timeouts terminate the process and allow retry", arguments: ["initialize", "tools/list"])
    func startupAndListTimeoutCanRestart(phase: String) async throws {
        let fixture = try makeTimeoutFixture(phase: phase)
        defer {
            Task { await fixture.client.shutdown() }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        var timedOut = false
        do {
            _ = try await fixture.client.listTools()
        } catch MCPClientError.timeout(_) {
            timedOut = true
        } catch {
        }
        #expect(timedOut)

        let firstProcessIDs = await waitForProcessIDs(at: fixture.pidFile, count: 1)
        let firstProcessID = firstProcessIDs.first
        #expect(firstProcessID != nil)
        if let firstProcessID {
            let exited = await waitForProcessExit(firstProcessID)
            #expect(exited)
        }

        let tools = try await fixture.client.listTools()
        #expect(tools.isEmpty)
        let processIDsAfterRetry = await waitForProcessIDs(at: fixture.pidFile, count: 2)
        #expect(processIDsAfterRetry.count >= 2)
        if let firstProcessID, let retryProcessID = processIDsAfterRetry.last {
            #expect(firstProcessID != retryProcessID)
        }
        await fixture.client.shutdown()
        if let retryProcessID = processIDsAfterRetry.last {
            let exited = await waitForProcessExit(retryProcessID)
            #expect(exited)
        }
    }

    private func makeTimeoutFixture(phase: String) throws -> TimeoutFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-timeout-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fake-mcp-timeout.sh")
        let pidFile = directory.appendingPathComponent("processes.txt")
        let callFile = directory.appendingPathComponent("calls.txt")
        let markerFile = directory.appendingPathComponent("first-timeout")
        let scriptContents = Self.timeoutServerScript
            .replacingOccurrences(of: "__PID_FILE__", with: pidFile.path)
            .replacingOccurrences(of: "__CALL_FILE__", with: callFile.path)
            .replacingOccurrences(of: "__MARKER_FILE__", with: markerFile.path)
            .replacingOccurrences(of: "__TIMEOUT_PHASE__", with: phase)
        try scriptContents.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let configuration = MCPServerConfiguration(
            name: "Timeout",
            command: script.path
        )
        return TimeoutFixture(
            directory: directory,
            pidFile: pidFile,
            callFile: callFile,
            client: MCPStdioClient(configuration: configuration, startupTimeoutSeconds: 1.5)
        )
    }

    private func makeLateCallbackFixture(
        observer: MCPTransportCallbackObserver
    ) throws -> TimeoutFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-late-callback-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appendingPathComponent("fake-mcp-late-callback.sh")
        let pidFile = directory.appendingPathComponent("processes.txt")
        let callFile = directory.appendingPathComponent("calls.txt")
        let scriptContents = Self.lateCallbackServerScript
            .replacingOccurrences(of: "__PID_FILE__", with: pidFile.path)
            .replacingOccurrences(of: "__CALL_FILE__", with: callFile.path)
        try scriptContents.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let configuration = MCPServerConfiguration(
            name: "Late callback",
            command: script.path
        )
        return TimeoutFixture(
            directory: directory,
            pidFile: pidFile,
            callFile: callFile,
            client: MCPStdioClient(
                configuration: configuration,
                startupTimeoutSeconds: 5,
                transportCloseObserver: { event in await observer.observe(event) }
            )
        )
    }

    private func waitForTransportCloseSources(
        _ observer: MCPTransportCallbackObserver,
        ignored: Bool,
        expected: Set<MCPTransportCloseSource>
    ) async -> Set<MCPTransportCloseSource> {
        for _ in 0..<250 {
            let sources = await observer.sources(ignored: ignored)
            if expected.isSubset(of: sources) { return sources }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await observer.sources(ignored: ignored)
    }

    private func callOutcome(_ client: MCPStdioClient, name: String, timeout: TimeInterval) async -> String {
        do {
            _ = try await client.callTool(name: name, arguments: .object([:]), timeout: timeout)
            return "result"
        } catch MCPClientError.timeout(_) {
            return "timeout"
        } catch MCPClientError.closed(_, _) {
            return "closed"
        } catch {
            return "unexpected"
        }
    }

    private func waitForProcessIDs(at file: URL, count: Int) async -> [Int32] {
        for _ in 0..<200 {
            let processIDs = readProcessIDs(at: file)
            if processIDs.count >= count { return processIDs }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return readProcessIDs(at: file)
    }

    private func waitForCallCount(at file: URL, count: Int) async -> Int {
        for _ in 0..<200 {
            let currentCount = (try? String(contentsOf: file, encoding: .utf8))?
                .split(whereSeparator: \.isNewline).count ?? 0
            if currentCount >= count { return currentCount }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return (try? String(contentsOf: file, encoding: .utf8))?
            .split(whereSeparator: \.isNewline).count ?? 0
    }

    private func readProcessIDs(at file: URL) -> [Int32] {
        (try? String(contentsOf: file, encoding: .utf8))?
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0) } ?? []
    }

    private func waitForProcessExit(_ processID: Int32) async -> Bool {
        for _ in 0..<150 {
            if kill(processID, 0) == -1, errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return kill(processID, 0) == -1 && errno == ESRCH
    }

    private static let fakeServerScript = #"""
    #!/bin/sh
    while true; do
      IFS= read -r line || exit 0
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"method":"initialize"'*)
          printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id"
          ;;
        *'"method":"tools/list"'*)
          printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","title":"Echo","description":"回显文本","inputSchema":{"type":"object","properties":{"text":{"type":"string"}}},"annotations":{"readOnlyHint":true}},{"name":"write","annotations":{"readOnlyHint":false}}]}}\n' "$id"
          ;;
        *'"method":"tools/call"'*)
          case "$line" in
            *'"name":"echo"'*)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"你好 MCP"}],"isError":false}}\n' "$id"
              ;;
            *)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"写入失败"}],"isError":true}}\n' "$id"
              ;;
          esac
          ;;
      esac
    done
    """#

    private static let timeoutServerScript = #"""
    #!/bin/sh
    echo "$$" >> '__PID_FILE__'
    while true; do
      IFS= read -r line || exit 0
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"method":"initialize"'*)
          if [ "__TIMEOUT_PHASE__" != "initialize" ] || [ -f '__MARKER_FILE__' ]; then
            printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id"
          else
            : > '__MARKER_FILE__'
          fi
          ;;
        *'"method":"tools/list"'*)
          if [ "__TIMEOUT_PHASE__" != "tools/list" ] || [ -f '__MARKER_FILE__' ]; then
            printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[]}}\n' "$id"
          else
            : > '__MARKER_FILE__'
          fi
          ;;
        *'"method":"tools/call"'*)
          printf 'call\n' >> '__CALL_FILE__'
          ;;
      esac
    done
    """#

    private static let lateCallbackServerScript = #"""
    #!/bin/sh
    if [ -f '__PID_FILE__' ]; then
      trap 'exit 0' TERM
    else
      trap 'sleep 1; exit 0' TERM
    fi
    echo "$$" >> '__PID_FILE__'
    while true; do
      IFS= read -r line || exit 0
      id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
      case "$line" in
        *'"method":"initialize"'*)
          printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id"
          ;;
        *'"method":"tools/list"'*)
          printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[]}}\n' "$id"
          ;;
        *'"method":"tools/call"'*)
          printf '%s\n' "$line" >> '__CALL_FILE__'
          case "$line" in
            *'"name":"hold"'*) ;;
            *)
              printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"new-generation"}],"isError":false}}\n' "$id"
              ;;
          esac
          ;;
      esac
    done
    """#
}
