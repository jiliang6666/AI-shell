import Foundation
import Testing
@testable import SwiftTerminal

@Test("MCode model identifiers use the minimax provider prefix")
func mcodeModelIdentifiersAreNormalized() throws {
    #expect(try MCodeModel.normalized("MiniMax-M3.1-Flash") == "minimax/MiniMax-M3.1-Flash")
    #expect(try MCodeModel.normalized(" minimax/MiniMax-M3.1-Flash ") == "minimax/MiniMax-M3.1-Flash")
    #expect(MCodeModel.displayName("minimax/MiniMax-M3.1-Flash") == "MiniMax-M3.1-Flash")
    #expect(throws: MCodeError.self) { try MCodeModel.normalized("") }
    #expect(throws: MCodeError.self) { try MCodeModel.normalized("openai/gpt-5") }
    #expect(throws: MCodeError.self) { try MCodeModel.normalized("minimax/a/b") }
    #expect(throws: MCodeError.self) { try MCodeModel.normalized("-MiniMax") }
    #expect(throws: MCodeError.self) { try MCodeModel.normalized("Mini Max") }
}

@Test("An MCode profile only needs a model name")
func mcodeProfileRequiresOnlyAModelName() throws {
    let profile = ModelProfile(
        name: "MiniMax",
        baseURL: "",
        model: "MiniMax-M3.1-Flash",
        apiKey: "",
        channel: .mcode
    )

    #expect(profile.isConfigured)
    #expect(profile.requestModel == "minimax/MiniMax-M3.1-Flash")
    #expect(profile.summaryText.contains("MiniMax Code"))
}

@Test("MCode profiles are grouped under MiniMax Code in the model menu")
func mcodeProfilesUseAMiniMaxCodeMenuGroup() {
    let profiles = [
        ModelProfile(
            name: "MiniMax",
            baseURL: "",
            model: "minimax/MiniMax-M3.1-Flash",
            apiKey: "",
            channel: .mcode
        ),
        ModelProfile(name: "OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt", apiKey: "key")
    ]

    let groups = AIModelMenuOptions.groups(profiles: profiles, query: "")

    #expect(groups.contains { $0.title == "MiniMax Code" })
    #expect(groups.first { $0.title == "MiniMax Code" }?.profiles.count == 1)
}

@Test("Old model records decode as OpenAI-compatible channels")
func legacyModelRecordsDefaultToOpenAICompatible() throws {
    let id = UUID()
    let json = #"{"id":"\#(id.uuidString)","name":"Legacy","baseURL":"https://example.com/v1","model":"model","apiKey":"secret"}"#

    let profile = try JSONDecoder().decode(ModelProfile.self, from: Data(json.utf8))

    #expect(profile.channel == .openAICompatible)
    #expect(profile.id == id)
}

@Test("The model library stores MCode channel profiles")
func modelProfileStoreRoundTripsMCodeChannel() throws {
    let sandbox = FileManager.default.temporaryDirectory
        .appendingPathComponent("SwiftTerminalMCodeTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: sandbox) }
    let store = ModelProfileStore(directory: sandbox)
    let profile = ModelProfile(
        name: "MiniMax",
        baseURL: "",
        model: "minimax/MiniMax-M3.1-Flash",
        apiKey: "",
        channel: .mcode
    )

    try store.saveAll([profile], activeID: profile.id)

    #expect(try store.loadAll() == [profile])
}

@Test("MCode ACP usage includes cached input once")
func mcodeACPUsageCountsCachedInput() throws {
    let usage = try #require(MCodeUsage.acp([
        "inputTokens": .number(50), "outputTokens": .number(5), "totalTokens": .number(70),
        "cachedReadTokens": .number(11), "cachedWriteTokens": .number(4), "thoughtTokens": .number(2)
    ]))
    #expect(usage == UsageWire(promptTokens: 65, completionTokens: 5, totalTokens: 70,
                               cachedTokens: 11, cacheWriteTokens: 4, reasoningTokens: 2))
}

@Test("MCode failures map to actionable messages")
func mcodeFailuresMapToActionableMessages() {
    #expect(MCodeError.mapped("not logged in") == .notLoggedIn)
    #expect(MCodeError.mapped("insufficient balance") == .quota)
    #expect(MCodeError.mapped("model not found") == .failed("MiniMax Code 模型不可用，请检查模型名称和账号权限。"))
}

@Test("MCode serializes prior history when a new conversation needs context")
func mcodePromptIncludesHistory() throws {
    let messages = [
        ChatMessage(role: "system", content: "摘要"),
        ChatMessage(role: "user", content: "你好"),
        ChatMessage(role: "assistant", content: "正在查看"),
        ChatMessage(role: "tool", content: "命令输出", name: "run_command")
    ]

    let prompt = try MCodePrompt.make(messages: messages)

    #expect(prompt.contains("对话背景：\n摘要"))
    #expect(prompt.contains("用户消息：\n你好"))
    #expect(prompt.contains("助手消息：\n正在查看"))
    #expect(prompt.contains("工具结果（run_command）：\n命令输出"))
    #expect(prompt.hasSuffix("请直接回答最后一条用户消息。"))
}

@Test("MCode follow-ups are text even when the user types an ACP slash command")
func mcodeFollowUpIsPlainText() {
    #expect(MCodePrompt.followUp("/compact") == "用户消息：\n/compact")
}

@Test("The MCode executable resolver honors the explicit environment path")
func mcodeExecutableResolverUsesExplicitPath() throws {
    let sandbox = FileManager.default.temporaryDirectory
        .appendingPathComponent("SwiftTerminalMCodeExecutableTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: sandbox) }
    try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    let executable = sandbox.appendingPathComponent("mcode")
    try Data("#!/bin/sh\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    let resolved = try MCodeExecutable.resolve(
        environment: [MCodeExecutable.environmentKey: executable.path],
        home: sandbox
    )

    #expect(resolved.path == executable.path)
    #expect(throws: MCodeError.self) {
        try MCodeExecutable.resolve(
            environment: [MCodeExecutable.environmentKey: sandbox.appendingPathComponent("missing").path],
            home: sandbox
        )
    }
}

@Test(
    "The installed MCode process remembers a prior prompt on the same session",
    .enabled(if: ProcessInfo.processInfo.environment["ZHANQIAO_MCODE_INTEGRATION"] == "1")
)
@MainActor
func mcodeClientRoundTrip() async throws {
    let workspace = try MCodeExecutable.makeWorkspace()
    defer { try? FileManager.default.removeItem(at: workspace) }
    let client = MCodeACPConnection(
        executable: try MCodeExecutable.resolve(), workspace: workspace,
        environment: MCodeExecutable.childEnvironment()
    )
    defer { Task { await client.shutdown() } }
    let model = "minimax/MiniMax-M3.1-Flash"
    let session = try await client.openSession(model: model)
    let clock = ContinuousClock()
    let firstStart = clock.now
    let first = try await client.prompt(sessionID: session,
        prompt: "本轮对话的代号是蓝莓。请只回复 OK。", timeout: 90) { _ in }
    let firstDuration = firstStart.duration(to: clock.now)
    let second = try await client.prompt(sessionID: session,
        prompt: "之前说的代号是什么？只回复代号。", timeout: 90) { _ in }
    print("MCode ACP first prompt \(firstDuration), follow-up \(firstStart.advanced(by: firstDuration).duration(to: clock.now))")
    #expect(first.text.contains("OK"))
    #expect(second.text.contains("蓝莓"))
    #expect(second.actualModel == model)
    #expect((second.usage?.promptTokens ?? 0) > 0)
    await client.shutdown()
}
