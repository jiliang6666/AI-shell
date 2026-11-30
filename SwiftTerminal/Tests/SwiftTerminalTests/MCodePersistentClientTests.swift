import AppKit
import Darwin
import Foundation
import Testing
@testable import SwiftTerminal

private struct MCodeACPTestFixture {
    let directory: URL
    let workspace: URL
    let executable: URL
    let traceFile: URL
    let environment: [String: String]
}

private enum MCodeACPTestFixtureError: Error, CustomStringConvertible {
    case pythonUnavailable

    var description: String {
        switch self {
        case .pythonUnavailable:
            "The deterministic ACP fixture requires python3."
        }
    }
}

private func makeMCodeACPTestFixture(name: String) throws -> MCodeACPTestFixture {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("mcode-acp-\(name)-\(UUID().uuidString)", isDirectory: true)
    let workspace = directory.appendingPathComponent("workspace", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let python = try mcodeACPPythonExecutable()
        let executable = directory.appendingPathComponent("fake-acp.py")
        let script = mcodeACPServerScript.replacingOccurrences(
            of: "__PYTHON__",
            with: python.path
        )
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: executable.path
        )
        return MCodeACPTestFixture(
            directory: directory,
            workspace: workspace,
            executable: executable,
            traceFile: directory.appendingPathComponent("trace.log"),
            environment: [
                "LANG": "en_US.UTF-8",
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "PYTHONUNBUFFERED": "1"
            ]
        )
    } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
    }
}

private func mcodeACPPythonExecutable() throws -> URL {
    for path in ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else {
            continue
        }
        return URL(fileURLWithPath: path)
    }
    throw MCodeACPTestFixtureError.pythonUnavailable
}

private func mcodeACPPrompt(
    _ client: MCodeACPConnection,
    sessionID: String,
    prompt: String,
    timeout: TimeInterval = 10
) async throws -> String {
    let reply = try await client.prompt(
        sessionID: sessionID,
        prompt: prompt,
        timeout: timeout,
        onText: { _ in }
    )
    return reply.text
}

private func mcodeACPTraceLines(_ file: URL) -> [String] {
    (try? String(contentsOf: file, encoding: .utf8))?
        .split(whereSeparator: \.isNewline)
        .map(String.init) ?? []
}

private func mcodeACPWaitForTrace(
    _ file: URL,
    containing needle: String,
    count: Int = 1
) async -> [String] {
    for _ in 0..<250 {
        let lines = mcodeACPTraceLines(file)
        if lines.filter({ $0.contains(needle) }).count >= count {
            return lines
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return mcodeACPTraceLines(file)
}

private func mcodeACPProcessIDs(in lines: [String]) -> [Int32] {
    lines.compactMap { line in
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 2, fields[0] == "pid" else { return nil }
        return Int32(fields[1])
    }
}

private func mcodeACPWaitForProcessExit(_ processID: Int32) async -> Bool {
    for _ in 0..<250 {
        if kill(processID, 0) == -1, errno == ESRCH {
            return true
        }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return kill(processID, 0) == -1 && errno == ESRCH
}

private func mcodeACPSamePath(_ lhs: String, _ rhs: String) -> Bool {
    let left = URL(fileURLWithPath: lhs).resolvingSymlinksInPath().standardizedFileURL.path
    let right = URL(fileURLWithPath: rhs).resolvingSymlinksInPath().standardizedFileURL.path
    return left == right
}

struct MCodePersistentClientTests {
    @Test("One actor opens one session and uses one process for two prompts")
    @MainActor
    func reusesProcessAcrossPrompts() async throws {
        let fixture = try makeMCodeACPTestFixture(name: "reuse")
        let client = MCodeACPConnection(
            executable: fixture.executable,
            workspace: fixture.workspace,
            environment: fixture.environment,
            startupTimeout: 5
        )
        var didShutdown = false
        defer {
            if !didShutdown {
                Task { await client.shutdown() }
            }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        let sessionID = try await client.openSession(model: "minimax/MiniMax-M3.1-Flash")
        #expect(sessionID == "alpha")
        #expect(try await mcodeACPPrompt(
            client,
            sessionID: sessionID,
            prompt: "first"
        ) == "alpha:first")
        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "alpha",
            prompt: "second"
        ) == "alpha:second")

        let lines = await mcodeACPWaitForTrace(
            fixture.traceFile,
            containing: "prompt\talpha\tsecond"
        )
        #expect(mcodeACPProcessIDs(in: lines).count == 1)
        #expect(lines.filter { $0 == "initialize\t1" }.count == 1)

        let opened = try #require(lines.first { $0.hasPrefix("new\t") })
        let fields = opened.split(separator: "\t", omittingEmptySubsequences: false)
        try #require(fields.count == 3)
        #expect(mcodeACPSamePath(String(fields[1]), fixture.workspace.path))
        #expect(fields[2] == "[]")
        #expect(lines.filter { $0.hasPrefix("new\t") }.count == 1)
        #expect(!lines.contains { $0.hasPrefix("resume\t") })
        #expect(!lines.contains("tools-disabled\t1"))
        #expect(lines.filter { $0.hasPrefix("option\t") } == [
            "option\talpha\tpermissionMode\tdefault",
            "option\talpha\tmodel\tm:minimax:MiniMax-M3.1-Flash:v:thinking"
        ])
        #expect(lines.filter { $0.hasPrefix("prompt\talpha\t") } == [
            "prompt\talpha\tfirst",
            "prompt\talpha\tsecond"
        ])

        await client.shutdown()
        didShutdown = true
    }

    @Test("The app sends just the new user message on the same MCode session")
    @MainActor
    func appSendsOnlyTheFollowUp() async throws {
        _ = NSApplication.shared
        let fixture = try makeMCodeACPTestFixture(name: "app-turns")
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let client = MCodeACPConnection(executable: fixture.executable, workspace: fixture.workspace,
                                        environment: fixture.environment, startupTimeout: 5)
        defer { Task { await client.shutdown() } }
        let store = ModelProfileStore(directory: fixture.directory.appendingPathComponent("models"))
        let profile = ModelProfile(name: "MCode", model: MCodeModel.defaultModel, channel: .mcode)
        try store.saveAll([profile], activeID: profile.id)
        let coordinator = AISessionCoordinator(
            store: AISessionStore(directory: fixture.directory.appendingPathComponent("sessions")),
            legacyArchiveURL: fixture.directory.appendingPathComponent("legacy.json"),
            resumeExecutionHistory: {}
        )
        let model = TerminalAIModel(terminalSessionID: UUID(), modelProfileStore: store, sessionCoordinator: coordinator,
                                    mcodeConnection: client, archiveLoader: { [] }, archiveWriter: { _ in })
        try #require(await model.send("first-user-message"))
        await model.waitForCurrentTurnCompletion()
        try #require(model.errorMessage == nil)
        try #require(await model.send("second-user-message"))
        await model.waitForCurrentTurnCompletion()
        #expect(model.errorMessage == nil)
        let lines = mcodeACPTraceLines(fixture.traceFile)
        let prompts = lines.filter { $0.hasPrefix("prompt\t") }
        try #require(prompts.count == 2)
        #expect(prompts[0].hasPrefix("prompt\talpha\t用户消息：\\nfirst-user-message"))
        #expect(prompts[1] == "prompt\talpha\t用户消息：\\nsecond-user-message")
        #expect(mcodeACPProcessIDs(in: lines).count == 1)
        #expect(lines.filter { $0.hasPrefix("new\t") }.count == 1)
        await client.shutdown()
    }

    @Test("Sessions stay separated on one reusable actor")
    @MainActor
    func keepsSessionsSeparated() async throws {
        let fixture = try makeMCodeACPTestFixture(name: "sessions")
        let client = MCodeACPConnection(
            executable: fixture.executable,
            workspace: fixture.workspace,
            environment: fixture.environment,
            startupTimeout: 5
        )
        var didShutdown = false
        defer {
            if !didShutdown {
                Task { await client.shutdown() }
            }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "alpha",
            prompt: "one"
        ) == "alpha:one")
        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "beta",
            prompt: "two"
        ) == "beta:two")
        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "alpha",
            prompt: "three"
        ) == "alpha:three")

        let lines = await mcodeACPWaitForTrace(
            fixture.traceFile,
            containing: "prompt\talpha\tthree"
        )
        #expect(mcodeACPProcessIDs(in: lines).count == 1)
        #expect(lines.filter { $0 == "initialize\t1" }.count == 1)
        #expect(lines.filter { $0.hasPrefix("resume\talpha\t") }.count == 1)
        #expect(lines.filter { $0.hasPrefix("resume\tbeta\t") }.count == 1)
        #expect(lines.filter { $0.hasPrefix("prompt\t") } == [
            "prompt\talpha\tone",
            "prompt\tbeta\ttwo",
            "prompt\talpha\tthree"
        ])

        await client.shutdown()
        didShutdown = true
    }

    @Test("An idle process exit is recovered before the next prompt")
    @MainActor
    func recoversFromIdleProcessExit() async throws {
        let fixture = try makeMCodeACPTestFixture(name: "idle-exit")
        let client = MCodeACPConnection(
            executable: fixture.executable,
            workspace: fixture.workspace,
            environment: fixture.environment,
            startupTimeout: 5
        )
        var didShutdown = false
        defer {
            if !didShutdown {
                Task { await client.shutdown() }
            }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "idle",
            prompt: "exit-after-reply"
        ) == "idle:exit-after-reply")

        let firstLines = await mcodeACPWaitForTrace(
            fixture.traceFile,
            containing: "exit\tidle"
        )
        let firstProcessID = try #require(mcodeACPProcessIDs(in: firstLines).first)
        #expect(await mcodeACPWaitForProcessExit(firstProcessID))

        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "idle",
            prompt: "second"
        ) == "idle:second")

        let lines = await mcodeACPWaitForTrace(
            fixture.traceFile,
            containing: "prompt\tidle\tsecond"
        )
        let processIDs = mcodeACPProcessIDs(in: lines)
        #expect(processIDs.count == 2)
        #expect(Set(processIDs).count == 2)
        #expect(lines.filter { $0 == "initialize\t1" }.count == 2)
        #expect(lines.filter { $0.hasPrefix("resume\tidle\t") }.count == 2)
        #expect(lines.filter { $0.hasPrefix("prompt\tidle\t") } == [
            "prompt\tidle\texit-after-reply",
            "prompt\tidle\tsecond"
        ])

        await client.shutdown()
        didShutdown = true
    }

    @Test("Cancellation sends session/cancel and the next prompt recovers")
    @MainActor
    func recoversFromCancellation() async throws {
        let fixture = try makeMCodeACPTestFixture(name: "cancellation")
        let client = MCodeACPConnection(
            executable: fixture.executable,
            workspace: fixture.workspace,
            environment: fixture.environment,
            startupTimeout: 5
        )
        var didShutdown = false
        defer {
            if !didShutdown {
                Task { await client.shutdown() }
            }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        let pending = Task {
            try await mcodeACPPrompt(
                client,
                sessionID: "cancel-session",
                prompt: "hold",
                timeout: 10
            )
        }
        let started = await mcodeACPWaitForTrace(
            fixture.traceFile,
            containing: "prompt\tcancel-session\thold"
        )
        #expect(started.contains("prompt\tcancel-session\thold"))

        pending.cancel()
        var didThrow = false
        do {
            _ = try await pending.value
        } catch {
            didThrow = true
        }
        #expect(didThrow)

        let cancelled = await mcodeACPWaitForTrace(
            fixture.traceFile,
            containing: "cancel\tcancel-session"
        )
        #expect(cancelled.contains("cancel\tcancel-session"))
        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "cancel-session",
            prompt: "after-cancel"
        ) == "cancel-session:after-cancel")

        await client.shutdown()
        didShutdown = true
    }

    @Test("Tool permission requests are allowed and the turn continues")
    @MainActor
    func allowsToolPermissionRequests() async throws {
        let fixture = try makeMCodeACPTestFixture(name: "permission")
        let client = MCodeACPConnection(
            executable: fixture.executable,
            workspace: fixture.workspace,
            environment: fixture.environment,
            startupTimeout: 5
        )
        var didShutdown = false
        defer {
            if !didShutdown {
                Task { await client.shutdown() }
            }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "permission-session",
            prompt: "needs-permission"
        ) == "permission-session:permission-allowed")

        let lines = await mcodeACPWaitForTrace(
            fixture.traceFile,
            containing: "permission-reply"
        )
        #expect(lines.contains("permission-request\tpermission-session\tpermission-1"))
        let replies = lines.filter { $0.hasPrefix("permission-reply\t") }
        #expect(replies.count == 1)
        #expect(replies.first == "permission-reply\tselected\tallow-once")

        await client.shutdown()
        didShutdown = true
    }

    @Test("Tool call updates do not abort the turn")
    @MainActor
    func keepsTurnAliveForToolCalls() async throws {
        let fixture = try makeMCodeACPTestFixture(name: "tool-call")
        let client = MCodeACPConnection(
            executable: fixture.executable,
            workspace: fixture.workspace,
            environment: fixture.environment,
            startupTimeout: 5
        )
        var didShutdown = false
        defer {
            if !didShutdown {
                Task { await client.shutdown() }
            }
            try? FileManager.default.removeItem(at: fixture.directory)
        }

        #expect(try await mcodeACPPrompt(
            client,
            sessionID: "tool-session",
            prompt: "tool-call-update"
        ) == "tool-session:tool-done")

        let lines = await mcodeACPWaitForTrace(
            fixture.traceFile,
            containing: "tool-call\ttool-session"
        )
        #expect(lines.contains("tool-call\ttool-session"))
        #expect(!lines.contains("cancel\ttool-session"))

        await client.shutdown()
        didShutdown = true
    }
}

private let mcodeACPServerScript = #"""
#!__PYTHON__
import json
import os
import sys

DIRECTORY = os.path.dirname(os.path.abspath(__file__))
TRACE_FILE = os.path.join(DIRECTORY, "trace.log")
PENDING_PROMPTS = {}
PENDING_PERMISSIONS = {}
PERMISSION_COUNT = 0


def trace(*fields):
    with open(TRACE_FILE, "a", encoding="utf-8") as handle:
        handle.write("\t".join(str(field) for field in fields) + "\n")


def send(payload):
    sys.stdout.write(
        json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n"
    )
    sys.stdout.flush()


def respond(request_id, result):
    send({"jsonrpc": "2.0", "id": request_id, "result": result})


def text_update(session_id, text):
    send(
        {
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": session_id,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": text},
                },
            },
        }
    )


def prompt_text(params):
    blocks = params.get("prompt")
    if blocks is None:
        blocks = params.get("content", [])
    if isinstance(blocks, str):
        return blocks
    if not isinstance(blocks, list):
        return ""
    return "".join(
        block.get("text", "")
        for block in blocks
        if isinstance(block, dict) and block.get("type", "text") == "text"
    )


def finish_prompt(session_id, request_id, prompt):
    text = session_id + ":" + prompt
    midpoint = max(1, len(text) // 2)
    text_update(session_id, text[:midpoint])
    text_update(session_id, text[midpoint:])
    respond(request_id, {"stopReason": "end_turn"})
    if prompt == "exit-after-reply":
        trace("exit", session_id)
        sys.stdout.flush()
        os._exit(0)


def handle_permission_response(message):
    request_id = message.get("id")
    pending = PENDING_PERMISSIONS.pop(request_id, None)
    if pending is None:
        trace(
            "unexpected-client-response",
            json.dumps(message, ensure_ascii=False, separators=(",", ":")),
        )
        return
    session_id, prompt_request_id = pending
    allowed = False
    if message.get("error") is not None:
        trace("permission-reply", "error", message["error"].get("code", "unknown"))
    else:
        outcome = (message.get("result") or {}).get("outcome") or {}
        decision = outcome.get("outcome", "invalid")
        if decision == "selected":
            option = outcome.get("optionId", "")
            trace("permission-reply", "selected", option)
            allowed = option.startswith("allow")
        else:
            trace("permission-reply", str(decision))
    PENDING_PROMPTS.pop(prompt_request_id, None)
    text_update(
        session_id,
        session_id + (":permission-allowed" if allowed else ":permission-denied"),
    )
    respond(prompt_request_id, {"stopReason": "end_turn"})


trace("pid", os.getpid())
for line in sys.stdin:
    try:
        message = json.loads(line)
    except json.JSONDecodeError:
        continue

    method = message.get("method")
    request_id = message.get("id")
    params = message.get("params") or {}

    if method == "initialize":
        trace("initialize", params.get("protocolVersion", "missing"))
        respond(
            request_id,
            {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "loadSession": False,
                    "sessionCapabilities": {"resume": {}},
                    "promptCapabilities": {"image": False},
                },
                "agentInfo": {
                    "name": "mcode-deterministic-fixture",
                    "version": "1",
                },
                "authMethods": [],
            },
        )
    elif method == "authenticate":
        respond(request_id, {})
    elif method == "session/new":
        trace("new", params.get("cwd", ""), json.dumps(params.get("mcpServers", [])))
        trace("tools-disabled", os.environ.get("MAVIS_LOCAL_RUNTIME_DISABLE_TOOLS", ""))
        respond(request_id, {
            "sessionId": "alpha",
            "configOptions": [
                {"id": "permissionMode", "currentValue": "bypassPermissions"},
                {"id": "model", "currentValue": "m:other:Other:u", "options": [
                    {"value": "m:other:MiniMax-M3.1-Flash:u"},
                    {"value": "m:minimax:MiniMax-M3.1-Flash:v:"},
                    {"value": "m:minimax:MiniMax-M3.1-Flash:v:thinking"},
                ]},
            ],
        })
    elif method == "session/set_config_option":
        trace("option", params.get("sessionId"), params.get("configId"), params.get("value"))
        respond(request_id, {})
    elif method == "session/resume":
        session_id = params.get("sessionId")
        servers = params.get("mcpServers", [])
        trace(
            "resume",
            session_id,
            params.get("cwd", ""),
            json.dumps(servers, ensure_ascii=False, separators=(",", ":")),
        )
        respond(request_id, {"sessionId": session_id, "configOptions": [
            {"id": "permissionMode", "currentValue": "default"},
        ]})
    elif method == "session/prompt":
        session_id = params.get("sessionId")
        prompt = prompt_text(params)
        trace("prompt", session_id, prompt.replace("\n", "\\n"))
        if prompt == "hold":
            PENDING_PROMPTS[request_id] = (session_id, prompt)
            text_update(session_id, session_id + ":holding")
        elif prompt == "needs-permission":
            PENDING_PROMPTS[request_id] = (session_id, prompt)
            PERMISSION_COUNT += 1
            permission_id = "permission-" + str(PERMISSION_COUNT)
            PENDING_PERMISSIONS[permission_id] = (session_id, request_id)
            trace("permission-request", session_id, permission_id)
            send(
                {
                    "jsonrpc": "2.0",
                    "id": permission_id,
                    "method": "session/request_permission",
                    "params": {
                        "sessionId": session_id,
                        "toolCall": {
                            "toolCallId": "tool-1",
                            "title": "Run deterministic fixture tool",
                            "kind": "execute",
                            "status": "pending",
                        },
                        "options": [
                            {
                                "optionId": "allow-once",
                                "name": "Allow once",
                                "kind": "allow_once",
                            },
                            {
                                "optionId": "allow-always",
                                "name": "Always allow",
                                "kind": "allow_always",
                            },
                            {
                                "optionId": "reject-once",
                                "name": "Reject",
                                "kind": "reject_once",
                            },
                        ],
                    },
                }
            )
        elif prompt == "tool-call-update":
            trace("tool-call", session_id)
            send(
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": session_id,
                        "update": {
                            "sessionUpdate": "tool_call",
                            "toolCallId": "tool-1",
                            "title": "Run deterministic fixture tool",
                            "kind": "execute",
                            "status": "pending",
                        },
                    },
                }
            )
            text_update(session_id, session_id + ":tool-done")
            respond(request_id, {"stopReason": "end_turn"})
        else:
            finish_prompt(session_id, request_id, prompt)
    elif method == "session/cancel":
        session_id = params.get("sessionId")
        trace("cancel", session_id)
        if request_id is not None:
            respond(request_id, {})
        for prompt_id, (pending_session, _) in list(PENDING_PROMPTS.items()):
            if pending_session == session_id:
                PENDING_PROMPTS.pop(prompt_id, None)
                respond(prompt_id, {"stopReason": "cancelled"})
    elif method == "session/close":
        session_id = params.get("sessionId")
        trace("close", session_id)
        for prompt_id, (pending_session, _) in list(PENDING_PROMPTS.items()):
            if pending_session == session_id:
                PENDING_PROMPTS.pop(prompt_id, None)
                respond(prompt_id, {"stopReason": "cancelled"})
        respond(request_id, {})
    elif method is None:
        handle_permission_response(message)
    else:
        trace("unsupported", method)
        if request_id is not None:
            send(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "error": {
                        "code": -32601,
                        "message": "unsupported fixture method " + str(method),
                    },
                }
            )
"""#
