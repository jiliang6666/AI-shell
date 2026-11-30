import AppKit
import Foundation

enum MCodeModel {
    static let defaultModel = "MiniMax-M3.1-Flash"

    static func normalized(_ value: String) throws -> String {
        let model = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = model.split(separator: "/", omittingEmptySubsequences: false)
        guard model.count <= 160, let name = parts.last, !name.isEmpty, !name.hasPrefix("-"),
              !model.unicodeScalars.contains(where: {
                  $0.properties.isWhitespace || $0.properties.generalCategory == .control
              }),
              parts.count == 1 || (parts.count == 2 && parts[0].lowercased() == "minimax") else {
            throw MCodeError.invalidModel
        }
        return "minimax/" + name
    }

    static func displayName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("minimax/") else { return trimmed }
        return String(trimmed.dropFirst("minimax/".count))
    }
}

enum MCodeError: LocalizedError, Equatable {
    case invalidModel
    case executableMissing(String)
    case notLoggedIn
    case quota
    case timedOut
    case emptyResponse
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .invalidModel:
            "MiniMax Code 模型名无效。可填写 MiniMax-M3.1-Flash 或 minimax/MiniMax-M3.1-Flash。"
        case .notLoggedIn:
            "MiniMax 账号未登录或登录已失效，请先在终端运行 mcode login。"
        case .quota:
            "MiniMax 账号额度不足或请求受限，请检查套餐用量后重试。"
        case .timedOut:
            "MiniMax Code 响应超时。"
        case .emptyResponse:
            "MiniMax Code 没有返回文字内容。"
        case .executableMissing(let detail), .unavailable(let detail), .failed(let detail):
            detail
        }
    }

    static func mapped(_ detail: String) -> MCodeError {
        let lowered = detail.lowercased()
        if ["not logged", "log in", "login", "unauthorized", "authentication",
            "oauth", "credential", "401", "未登录", "登录", "凭证"].contains(where: lowered.contains) {
            return .notLoggedIn
        }
        if ["insufficient balance", "quota", "rate limit", "too many requests",
            "limit exceeded", "429", "额度", "余额", "积分", "套餐"].contains(where: lowered.contains) {
            return .quota
        }
        if ["model not found", "unknown model", "模型不存在", "模型不可用"].contains(where: lowered.contains) {
            return .failed("MiniMax Code 模型不可用，请检查模型名称和账号权限。")
        }
        return .failed("MiniMax Code 请求失败，请检查账号登录、模型和命令行工具状态。")
    }
}

enum MCodeExecutable {
    static let environmentKey = "ZHANQIAO_MCODE_PATH"

    static let missingMessage =
        "未找到 MiniMax Code 命令行工具。请先安装 mcode 并在终端运行 mcode login，或设置 ZHANQIAO_MCODE_PATH。"

    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) throws -> URL {
        let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let pathEntries = (environment["PATH"] ?? defaultPath).split(separator: ":")
        func executable(_ path: String) -> Bool {
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: path, isDirectory: &isDirectory) &&
                !isDirectory.boolValue && fileManager.isExecutableFile(atPath: path)
        }
        func pathCandidates(_ command: String) -> [String] {
            pathEntries.filter { $0.hasPrefix("/") }.map { "\($0)/\(command)" }
        }
        if let explicit = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            let expanded = (explicit as NSString).expandingTildeInPath
            let candidates = expanded.contains("/") ? [expanded] : pathCandidates(expanded)
            if let candidate = candidates.first(where: executable) { return URL(fileURLWithPath: candidate) }
            throw MCodeError.executableMissing("\(environmentKey) 指向的 MiniMax Code 命令不可执行。")
        }

        let candidates = [home.appendingPathComponent(".minimax-code/bin/mcode").path]
            + pathCandidates("mcode")
            + [home.appendingPathComponent(".local/bin/mcode").path]
        guard let candidate = candidates.first(where: executable) else {
            throw MCodeError.executableMissing(missingMessage)
        }
        return URL(fileURLWithPath: candidate)
    }

    static func makeWorkspace() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "zhanqiao-mcode-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return url.resolvingSymlinksInPath()
    }

    static func childEnvironment() -> [String: String] {
        let source = ProcessInfo.processInfo.environment
        let allowed = Set([
            "HOME", "PATH", "USER", "LOGNAME", "SHELL", "TMPDIR", "TMP", "TEMP",
            "LANG", "LC_ALL", "LC_CTYPE", "TZ", "TERM", "COLORTERM", "NO_COLOR",
            "SSL_CERT_FILE", "SSL_CERT_DIR", "NODE_EXTRA_CA_CERTS",
            "MINIMAX_DATA_DIR", "MAVIS_DATA_DIR"
        ])
        var environment = source.filter { allowed.contains($0.key) && !$0.value.isEmpty }
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
                    "http_proxy", "https_proxy", "all_proxy", "no_proxy"] {
            guard let value = source[key], !value.isEmpty,
                  let components = URLComponents(string: value.contains("://") ? value : "http://" + value),
                  components.user == nil, components.password == nil else { continue }
            environment[key] = value
        }
        environment["HOME"] = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        environment["PATH"] = environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return environment
    }
}

enum MCodeUsage {
    static func acp(_ object: [String: JSONValue]) -> UsageWire? {
        func count(_ key: String) -> Int64? {
            guard let value = object[key]?.doubleValue, value >= 0 else { return nil }
            return Int64(exactly: value)
        }
        guard let input = count("inputTokens"), let output = count("outputTokens") else { return nil }
        let cacheRead = count("cachedReadTokens")
        let cacheWrite = count("cachedWriteTokens")
        let (withRead, readOverflow) = input.addingReportingOverflow(cacheRead ?? 0)
        let (totalInput, writeOverflow) = withRead.addingReportingOverflow(cacheWrite ?? 0)
        guard !readOverflow, !writeOverflow else { return nil }
        return UsageWire(promptTokens: totalInput, completionTokens: output, totalTokens: count("totalTokens"),
                         cachedTokens: cacheRead, cacheWriteTokens: cacheWrite, reasoningTokens: count("thoughtTokens"))
    }
}

struct MCodeRequestBody: Encodable {
    var model: String
    var prompt: String
    var maxOutputTokens: Int?

    enum CodingKeys: String, CodingKey {
        case model, prompt
        case maxOutputTokens = "max_output_tokens"
    }
}

enum MCodePrompt {
    static let maxCharacters = 400_000
    static let maxMessageCharacters = 100_000

    static let channelSystemPrompt = """
    你是栈桥中的 MiniMax 本机助手，运行在用户本机的 MiniMax Code 环境中。
    可以使用 MiniMax Code 自带的工具查看本机状态、执行命令和完成任务。
    涉及删除、覆盖、发布等不可逆操作时，先说明意图再执行。
    回答使用清晰、简洁的 Markdown。
    """

    static func followUp(_ content: String) -> String {
        "用户消息：\n\(truncate(content))"
    }

    static func make(messages: [ChatMessage], maxOutputTokens: Int? = nil) throws -> String {
        var systemParts: [String] = []
        var history: [String] = []
        var hasUser = false
        for message in messages {
            let content = truncate(message.content ?? "")
            switch message.role {
            case "system":
                if !content.isEmpty { systemParts.append(content) }
            case "user":
                hasUser = true
                history.append(followUp(message.content ?? ""))
            case "assistant":
                if !content.isEmpty { history.append("助手消息：\n\(content)") }
            case "tool":
                let name = message.name.map { "（\($0)）" } ?? ""
                history.append("此前的工具结果\(name)：\n\(content)")
            default:
                break
            }
        }
        guard hasUser else { throw MCodeError.failed("MiniMax Code 渠道需要至少一条用户消息。") }
        let systemBlock = systemParts.isEmpty ? "" : "对话背景：\n\(systemParts.joined(separator: "\n\n"))\n\n"
        let limit = maxOutputTokens.map { "\n请将回答控制在约 \($0) 个 token 以内。" } ?? ""
        let footer = "\n\n请直接回答最后一条用户消息。" + limit
        var remaining = maxCharacters - systemBlock.count - footer.count
        var kept: [String] = []
        for block in history.reversed() {
            let cost = block.count + (kept.isEmpty ? 0 : 2)
            guard cost <= remaining else { break }
            kept.append(block)
            remaining -= cost
        }
        guard !kept.isEmpty else { throw MCodeError.failed("对话内容超出 MiniMax Code 渠道上限。") }
        return systemBlock + kept.reversed().joined(separator: "\n\n") + footer
    }

    private static func truncate(_ value: String) -> String {
        guard value.count > maxMessageCharacters else { return value }
        return String(value.prefix(maxMessageCharacters - 20)) + "\n…（内容已截断）"
    }
}

enum MCodeAccountSetup {
    enum Region: String, CaseIterable, Identifiable {
        case china = "cn"
        case global

        var id: String { rawValue }

        var title: String {
            switch self {
            case .china: "中国大陆账号"
            case .global: "国际账号"
            }
        }
    }

    @MainActor
    static func open(region: Region) async throws {
        guard let terminal = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.apple.Terminal"
        ) else {
            throw MCodeError.unavailable("找不到 macOS 终端，无法启动 MiniMax 登录。")
        }
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("zhanqiao-mcode-login-\(UUID().uuidString).command")
        let body = """
        #!/bin/sh
        set -eu
        umask 077
        mcode="$HOME/.minimax-code/bin/mcode"
        if [ ! -x "$mcode" ]; then
            echo '正在下载并安装 MiniMax Code 官方命令行工具…'
            installer=$(/usr/bin/mktemp "${TMPDIR:-/tmp}/zhanqiao-mcode-installer.XXXXXXXX")
            trap '/bin/rm -f -- "$installer"' EXIT
            /usr/bin/curl --disable --fail --silent --show-error --location \
                --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 90 \
                --output "$installer" https://filecdn.minimax.chat/public/install.sh
            MCODE_INSTALL_DIR="$HOME/.minimax-code" MCODE_NO_MODIFY_PATH=1 \
                /bin/bash --noprofile --norc "$installer"
            if [ ! -x "$mcode" ]; then
                echo '安装结束后找不到 MiniMax Code，请查看上方安装信息。' >&2
                exit 1
            fi
        fi
        echo '请在浏览器中完成 MiniMax 账号授权…'
        exec "$mcode" login --region \(region.rawValue)
        """
        do {
            try Data(body.utf8).write(to: script, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminal,
                                                  configuration: NSWorkspace.OpenConfiguration())
        } catch {
            try? FileManager.default.removeItem(at: script)
            throw MCodeError.unavailable("无法启动 MiniMax 登录：\(error.localizedDescription)")
        }
    }
}
