import Darwin
import Foundation

enum SSHHostConfigurationError: Error, LocalizedError, Equatable, Sendable {
    case invalidJumpHost
    case invalidConnectionTarget(String)
    case passwordAskpassUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidJumpHost:
            "跳板主机格式无效。使用 user@host:port，多级跳板用逗号分隔。"
        case .invalidConnectionTarget(let reason):
            reason
        case .passwordAskpassUnavailable:
            "配置跳板后不会向 SSH 代理提供目标主机保存的密码。"
        }
    }
}

/// POSIX-backed helpers for private directories and files, avoiding write-then-chmod
/// windows and symlink following.
enum SecureFileIO {
    static func ensurePrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        var st = stat()
        if lstat(url.path, &st) != 0 {
            try fm.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            guard lstat(url.path, &st) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw POSIXError(.ENOTDIR)
        }
        guard st.st_uid == getuid() else {
            throw POSIXError(.EACCES)
        }
        if (st.st_mode & 0o777) != 0o700 {
            guard chmod(url.path, 0o700) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += n
            }
        }
    }

    static func writePrivateFile(_ data: Data, to url: URL, mode: mode_t = S_IRUSR | S_IWUSR) throws {
        let directory = url.deletingLastPathComponent()
        try ensurePrivateDirectory(directory)
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = tempURL.path.withCString { path in
            Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
        }
        do {
            try writeAll(data, to: fd)
            _ = Darwin.fchmod(fd, mode)
            _ = Darwin.fsync(fd)
            Darwin.close(fd)
            closed = true
            let rc = tempURL.path.withCString { src in
                url.path.withCString { dst in
                    Darwin.rename(src, dst)
                }
            }
            guard rc == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            if !closed {
                Darwin.close(fd)
                closed = true
            }
            _ = tempURL.path.withCString { Darwin.unlink($0) }
            throw error
        }
    }

    static func createExclusivePrivateFile(at url: URL, contents: Data, mode: mode_t = S_IRUSR | S_IWUSR) throws {
        let directory = url.deletingLastPathComponent()
        try ensurePrivateDirectory(directory)
        let fd = url.path.withCString { path in
            Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        do {
            try writeAll(contents, to: fd)
            _ = Darwin.fchmod(fd, mode)
            Darwin.close(fd)
            closed = true
        } catch {
            if !closed { Darwin.close(fd) }
            _ = url.path.withCString { Darwin.unlink($0) }
            throw error
        }
    }

    static func readRegularFile(at url: URL) -> Data? {
        let fd = url.path.withCString { path in
            Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try? handle.readToEnd()
    }

    static func isRegularFile(at path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }
}

enum SSHHostAddress {
    static func openSSHHost(_ value: String) -> String {
        guard let address = normalizedIPv6Value(value) else { return value }
        return "[\(address)]"
    }

    static func unbracketedHost(_ value: String) -> String {
        normalizedIPv6Value(value) ?? value
    }

    static func isIPv6Literal(_ value: String) -> Bool {
        guard !value.hasPrefix("["), !value.hasSuffix("]") else { return false }
        return normalizedIPv6Value(value) != nil
    }

    static func isValidIPv6(_ value: String) -> Bool {
        normalizedIPv6Value(value) != nil
    }

    static func hasValidIPv6ScopeIfPresent(_ value: String) -> Bool {
        !value.contains("%") || normalizedIPv6Value(value) != nil
    }

    private static func normalizedIPv6Value(_ value: String) -> String? {
        let addressValue: String
        if value.hasPrefix("[") || value.hasSuffix("]") {
            guard value.hasPrefix("["), value.hasSuffix("]"), value.count > 2 else { return nil }
            addressValue = String(value.dropFirst().dropLast())
        } else {
            addressValue = value
        }
        guard !addressValue.contains("["), !addressValue.contains("]") else { return nil }

        let addressAndScope = addressValue.split(separator: "%", omittingEmptySubsequences: false)
        guard (1...2).contains(addressAndScope.count),
              let addressPart = addressAndScope.first,
              !addressPart.isEmpty else { return nil }
        if addressAndScope.count == 2 {
            let scope = addressAndScope[1]
            guard !scope.isEmpty,
                  scope.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }) else {
                return nil
            }
        }

        var ipv6Address = in6_addr()
        guard String(addressPart).withCString({ inet_pton(AF_INET6, $0, &ipv6Address) == 1 }) else {
            return nil
        }
        return addressValue
    }
}

/// One OpenSSH port-forward rule. Rules are stored with the host and applied
/// every time the session connects; disabling a rule keeps it for later.
struct SSHForwardRule: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case local, remote, dynamic

        var id: String { rawValue }

        var title: String {
            switch self {
            case .local: "本地转发"
            case .remote: "远程转发"
            case .dynamic: "动态代理"
            }
        }

        var flag: String {
            switch self {
            case .local: "-L"
            case .remote: "-R"
            case .dynamic: "-D"
            }
        }

        var detail: String {
            switch self {
            case .local: "把本机端口映射到远端可访问的地址"
            case .remote: "把远端端口映射到本机可访问的地址"
            case .dynamic: "在本地启动 SOCKS5 代理，经 SSH 访问内网"
            }
        }

        var needsDestination: Bool { self != .dynamic }
    }

    var id = UUID()
    var kind: Kind = .local
    var bindAddress = "127.0.0.1"
    var bindPort = 8080
    var destinationHost = ""
    var destinationPort = 80
    var isEnabled = true

    init(
        id: UUID = UUID(),
        kind: Kind = .local,
        bindAddress: String = "127.0.0.1",
        bindPort: Int = 8080,
        destinationHost: String = "",
        destinationPort: Int = 80,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.kind = kind
        self.bindAddress = bindAddress
        self.bindPort = bindPort
        self.destinationHost = destinationHost
        self.destinationPort = destinationPort
        self.isEnabled = isEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, bindAddress, bindPort, destinationHost, destinationPort, isEnabled
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try values.decodeIfPresent(Kind.self, forKey: .kind) ?? .local
        bindAddress = try values.decodeIfPresent(String.self, forKey: .bindAddress) ?? "127.0.0.1"
        bindPort = try values.decodeIfPresent(Int.self, forKey: .bindPort) ?? 8080
        destinationHost = try values.decodeIfPresent(String.self, forKey: .destinationHost) ?? ""
        destinationPort = try values.decodeIfPresent(Int.self, forKey: .destinationPort) ?? 80
        isEnabled = try values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    }

    var trimmedBindAddress: String {
        bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedDestinationHost: String {
        destinationHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func endpointHost(_ value: String) -> String {
        SSHHostAddress.openSSHHost(value)
    }

    private static func isSafeToken(_ value: String) -> Bool {
        guard !value.isEmpty,
              !value.hasPrefix("-"),
              !value.contains(where: { character in
                  character.isWhitespace || character.isNewline || character == ","
                      || character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
              }),
              SSHHostAddress.hasValidIPv6ScopeIfPresent(value) else {
            return false
        }
        return !value.contains(":") || SSHHostAddress.isValidIPv6(value)
    }

    var isValid: Bool {
        guard (1...65_535).contains(bindPort),
              trimmedBindAddress.isEmpty || Self.isSafeToken(trimmedBindAddress) else { return false }
        guard kind.needsDestination else { return true }
        return (1...65_535).contains(destinationPort) && Self.isSafeToken(trimmedDestinationHost)
    }

    var listenEndpoint: String {
        trimmedBindAddress.isEmpty ? "\(bindPort)" : "\(Self.endpointHost(trimmedBindAddress)):\(bindPort)"
    }

    var summary: String {
        switch kind {
        case .dynamic:
            "SOCKS5 \(listenEndpoint)"
        case .local, .remote:
            "\(listenEndpoint) → \(trimmedDestinationHost):\(destinationPort)"
        }
    }

    /// Arguments are passed as separate argv entries, so no shell quoting is
    /// involved; validation only guards the OpenSSH forward syntax.
    var arguments: [String]? {
        guard isValid else { return nil }
        switch kind {
        case .dynamic:
            return [kind.flag, listenEndpoint]
        case .local, .remote:
            return [kind.flag, "\(listenEndpoint):\(Self.endpointHost(trimmedDestinationHost)):\(destinationPort)"]
        }
    }
}

struct SSHHost: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String
    var address: String
    var username: String
    var port: Int = 22
    var authentication: Authentication = .password
    var password = ""
    var privateKeyPath = ""
    var savePassword = true
    var group = ""
    var remoteShell = "bash"
    var jumpHost = ""
    var forwardRules: [SSHForwardRule] = []

    init(
        id: UUID = UUID(),
        name: String,
        address: String,
        username: String,
        port: Int = 22,
        authentication: Authentication = .password,
        password: String = "",
        privateKeyPath: String = "",
        savePassword: Bool = true,
        group: String = ""
        ,
        remoteShell: String = "bash",
        jumpHost: String = "",
        forwardRules: [SSHForwardRule] = []
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.username = username
        self.port = port
        self.authentication = authentication
        self.password = password
        self.privateKeyPath = privateKeyPath
        self.savePassword = savePassword
        self.group = group
        self.remoteShell = remoteShell
        self.jumpHost = jumpHost
        self.forwardRules = forwardRules
    }

    enum Authentication: String, Codable, CaseIterable, Identifiable, Sendable {
        case password = "密码"
        case privateKey = "私钥"
        case agent = "SSH Agent"
        var id: String { rawValue }
    }

    var displayName: String { name.isEmpty ? address : name }
    var endpoint: String { "\(username)@\(address):\(port)" }
    var trimmedGroup: String { group.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedJumpHost: String { jumpHost.trimmingCharacters(in: .whitespacesAndNewlines) }
    var enabledForwardRules: [SSHForwardRule] {
        forwardRules.filter { $0.isEnabled && $0.isValid }
    }

    static func proxyJumpHop(username: String, address: String, port: Int) -> String {
        "\(username)@\(SSHHostAddress.openSSHHost(address)):\(port)"
    }

    var proxyJumpArguments: [String] {
        guard !trimmedJumpHost.isEmpty else { return [] }
        return ["-J", trimmedJumpHost]
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, address, username, port, authentication
        case password, privateKeyPath, savePassword, group
        case remoteShell, jumpHost, forwardRules
    }

    /// Older `hosts.json` files have no `group` key; every field falls back to
    /// its default instead of failing the whole file.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        address = try values.decodeIfPresent(String.self, forKey: .address) ?? ""
        username = try values.decodeIfPresent(String.self, forKey: .username) ?? ""
        port = try values.decodeIfPresent(Int.self, forKey: .port) ?? 22
        authentication = try values.decodeIfPresent(Authentication.self, forKey: .authentication) ?? .password
        password = try values.decodeIfPresent(String.self, forKey: .password) ?? ""
        privateKeyPath = try values.decodeIfPresent(String.self, forKey: .privateKeyPath) ?? ""
        savePassword = try values.decodeIfPresent(Bool.self, forKey: .savePassword) ?? true
        group = try values.decodeIfPresent(String.self, forKey: .group) ?? ""
        remoteShell = try values.decodeIfPresent(String.self, forKey: .remoteShell) ?? "bash"
        jumpHost = try values.decodeIfPresent(String.self, forKey: .jumpHost) ?? ""
        forwardRules = try values.decodeIfPresent([SSHForwardRule].self, forKey: .forwardRules) ?? []
    }

    /// Accepts the `ProxyJump` syntax: `[user@]host[:port]`, optionally a
    /// comma-separated chain.
    static func isValidJumpHost(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let hops = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        return !hops.isEmpty && hops.allSatisfy { isValidJumpHop(String($0)) }
    }

    func validatedConnectionTarget(bracketIPv6: Bool = false) throws -> String {
        guard (1...65_535).contains(port) else {
            throw SSHHostConfigurationError.invalidConnectionTarget("SSH 端口必须在 1–65535 之间。")
        }
        guard !username.isEmpty,
              !username.hasPrefix("-"),
              !username.contains(where: { character in
                  character.isWhitespace || character.isNewline || character == "@"
                      || character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
              }) else {
            throw SSHHostConfigurationError.invalidConnectionTarget("SSH 用户名格式无效。")
        }
        guard !address.isEmpty,
              !address.hasPrefix("-"),
              !address.contains(where: { character in
                  character.isWhitespace || character.isNewline || character == "@"
                      || character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
              }),
              SSHHostAddress.hasValidIPv6ScopeIfPresent(address) else {
            throw SSHHostConfigurationError.invalidConnectionTarget("SSH 主机地址格式无效。")
        }
        if authentication == .privateKey {
            let expanded = (privateKeyPath as NSString).expandingTildeInPath
            guard !expanded.contains(where: { character in
                character.isNewline || character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
            }) else {
                throw SSHHostConfigurationError.invalidConnectionTarget("私钥路径不能包含控制字符或换行符。")
            }
        }
        let formattedHost = bracketIPv6
            ? SSHHostAddress.openSSHHost(address)
            : SSHHostAddress.unbracketedHost(address)
        return "\(username)@\(formattedHost)"
    }

    static func isValidRemoteShell(_ shell: String) -> Bool {
        if shell.isEmpty { return true }
        let allowedNames: Set<String> = ["bash", "zsh", "sh", "fish", "dash", "ash", "ksh", "csh", "tcsh"]
        if allowedNames.contains(shell) { return true }
        guard shell.hasPrefix("/"),
              shell.range(of: #"^/[A-Za-z0-9._/+:-]+$"#, options: .regularExpression) != nil else {
            return false
        }
        return !shell.split(separator: "/").contains("..")
    }

    func proxyJumpArgumentsValidated() throws -> [String] {
        guard Self.isValidJumpHost(trimmedJumpHost) else {
            throw SSHHostConfigurationError.invalidJumpHost
        }
        return proxyJumpArguments
    }

    static func isValidJumpHop(_ hop: String) -> Bool {
        guard !hop.isEmpty,
              !hop.contains(where: { character in
                  character.isWhitespace || character.isNewline
                      || character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
              }) else { return false }
        let userAndHost = hop.split(separator: "@", omittingEmptySubsequences: false)
        guard userAndHost.count <= 2 else { return false }
        if userAndHost.count == 2 {
            let username = String(userAndHost[0])
            guard !username.isEmpty,
                  !username.hasPrefix("-"),
                  username.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-+".contains($0)) }) else {
                return false
            }
        }
        let hostPort = String(userAndHost.last ?? "")
        guard !hostPort.isEmpty, !hostPort.hasPrefix("-") else { return false }

        let hostname: String
        if hostPort.hasPrefix("[") {
            guard let closingBracket = hostPort.firstIndex(of: "]") else { return false }
            let address = String(hostPort[hostPort.index(after: hostPort.startIndex)..<closingBracket])
            guard SSHHostAddress.isIPv6Literal(address) else { return false }
            let suffix = hostPort[hostPort.index(after: closingBracket)...]
            if suffix.isEmpty {
                return true
            }
            guard suffix.first == ":" else { return false }
            return isValidJumpPort(String(suffix.dropFirst()))
        }

        let colons = hostPort.indices.filter { hostPort[$0] == ":" }
        if colons.count > 1 { return false }
        if let colon = colons.first {
            hostname = String(hostPort[..<colon])
            guard isValidJumpPort(String(hostPort[hostPort.index(after: colon)...])) else { return false }
        } else {
            hostname = hostPort
        }
        return isValidJumpHostname(hostname)
    }

    private static func isValidJumpPort(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = Int(value) else { return false }
        return (1...65_535).contains(port)
    }

    private static func isValidJumpHostname(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 253,
              value.unicodeScalars.allSatisfy({ $0.isASCII }) else { return false }
        let hostname = value.hasSuffix(".") ? String(value.dropLast()) : value
        let labels = hostname.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        if hostname.contains("."), hostname.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            var address = in_addr()
            return hostname.withCString { inet_pton(AF_INET, $0, &address) == 1 }
        }
        return labels.allSatisfy { label in
            guard (1...63).contains(label.utf8.count),
                  let first = label.first, let last = label.last,
                  first != "-", last != "-" else { return false }
            return label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }
}

enum SSHHostGrouping {
    static let ungroupedTitle = "未分组"

    static func filter(_ hosts: [SSHHost], query: String) -> [SSHHost] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return hosts }
        return hosts.filter { host in
            host.name.localizedCaseInsensitiveContains(trimmed)
                || host.address.localizedCaseInsensitiveContains(trimmed)
                || host.username.localizedCaseInsensitiveContains(trimmed)
                || host.trimmedGroup.localizedCaseInsensitiveContains(trimmed)
                || host.endpoint.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Hosts grouped by their group name; ungrouped hosts are listed last.
    static func grouped(_ hosts: [SSHHost]) -> [(title: String, hosts: [SSHHost])] {
        var buckets: [String: [SSHHost]] = [:]
        for host in hosts {
            buckets[host.trimmedGroup, default: []].append(host)
        }
        let named = buckets.keys
            .filter { !$0.isEmpty }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var result = named.map { (title: $0, hosts: sorted(buckets[$0] ?? [])) }
        if let ungrouped = buckets[""], !ungrouped.isEmpty {
            result.append((title: ungroupedTitle, hosts: sorted(ungrouped)))
        }
        return result
    }

    static func knownGroups(_ hosts: [SSHHost]) -> [String] {
        Array(Set(hosts.map(\.trimmedGroup).filter { !$0.isEmpty }))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func sorted(_ hosts: [SSHHost]) -> [SSHHost] {
        hosts.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
}

enum SSHHostStore {
    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftTerminal", isDirectory: true)
    }

    private static var file: URL { directory.appendingPathComponent("hosts.json") }

    static func load() -> [SSHHost] {
        guard let data = SecureFileIO.readRegularFile(at: file),
              var hosts = try? JSONDecoder().decode([SSHHost].self, from: data) else { return [] }
        var hasLegacyPasswords = false
        for index in hosts.indices where hosts[index].authentication == .password && hosts[index].savePassword {
            let url = credentialFile(for: hosts[index].id)
            if let credential = SecureFileIO.readRegularFile(at: url) {
                hosts[index].password = String(decoding: credential, as: UTF8.self)
            } else if !hosts[index].password.isEmpty {
                hasLegacyPasswords = true
            }
        }
        if hasLegacyPasswords { try? save(hosts) }
        return hosts
    }

    static func save(_ hosts: [SSHHost]) throws {
        try SecureFileIO.ensurePrivateDirectory(directory)
        for host in hosts {
            let credential = credentialFile(for: host.id)
            if host.authentication == .password && host.savePassword && !host.password.isEmpty {
                try SecureFileIO.writePrivateFile(Data(host.password.utf8), to: credential)
            } else {
                try? FileManager.default.removeItem(at: credential)
            }
        }
        let sanitizedHosts = hosts.map { host -> SSHHost in
            var sanitized = host
            sanitized.password = ""
            return sanitized
        }
        try SecureFileIO.writePrivateFile(JSONEncoder().encode(sanitizedHosts), to: file)
    }

    private static func credentialFile(for hostID: UUID) -> URL {
        directory.appendingPathComponent("ssh-\(hostID.uuidString).credential")
    }

    private static func runtimeCredentialFile(
        for hostID: UUID,
        generation: UUID,
        processIdentifier: Int32
    ) -> URL {
        directory.appendingPathComponent(
            "ssh-\(hostID.uuidString)-\(generation.uuidString)-\(processIdentifier).runtime.credential"
        )
    }

    static func ensureAskpassHelper() throws -> URL {
        try SecureFileIO.ensurePrivateDirectory(directory)
        let helper = directory.appendingPathComponent("ssh-askpass")
        let quotedDir = "'" + directory.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = """
        #!/bin/sh
        set -eu
        # Forced askpass also receives first-contact host key questions.
        # Keep stdout exclusively for the reply OpenSSH expects.
        prompt="${1:-}"
        case "${SSH_ASKPASS_PROMPT:-}:$prompt" in
          confirm:*|:*yes/no*|:*"or the fingerprint:"*)
            [ "${SWIFTTERMINAL_SSH_INTERACTIVE:-}" = 1 ] || exit 1
            printf '%s' "$prompt" >/dev/tty
            IFS= read -r reply </dev/tty || exit 1
            printf '%s\\n' "$reply"
            exit 0 ;;
          :*[Pp]assword:|:*[Pp]assword:" ") ;;
          *) exit 1 ;;
        esac
        f="${SWIFTTERMINAL_SSH_PASSWORD_FILE:-}"
        case "$f" in
          \(quotedDir)/ssh-*.runtime.credential) ;;
          *) exit 1 ;;
        esac
        base="${f#\(quotedDir)/}"
        case "$base" in
          */*|..|.) exit 1 ;;
        esac
        nl='
        '
        case "$f" in
          *"$nl"*) exit 1 ;;
        esac
        [ -f "$f" ] && [ ! -L "$f" ] || exit 1
        exec /bin/cat -- "$f"
        """ + "\n"
        try SecureFileIO.writePrivateFile(Data(script.utf8), to: helper, mode: 0o700)
        return helper
    }

    struct AskpassConfiguration: Sendable {
        let environment: [String]
        let credentialFile: URL
    }

    static func runtimeAskpassConfiguration(
        for host: SSHHost,
        generation: UUID,
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier
    ) throws -> AskpassConfiguration {
        guard canUseAutomaticAskpass(for: host) else {
            throw SSHHostConfigurationError.passwordAskpassUnavailable
        }
        let helper = try ensureAskpassHelper()
        let credential = runtimeCredentialFile(
            for: host.id,
            generation: generation,
            processIdentifier: processIdentifier
        )
        try SecureFileIO.createExclusivePrivateFile(at: credential, contents: Data(host.password.utf8))
        return AskpassConfiguration(
            environment: [
                "SSH_ASKPASS=\(helper.path)",
                "SSH_ASKPASS_REQUIRE=force",
                "DISPLAY=SwiftTerminal",
                "SWIFTTERMINAL_SSH_PASSWORD_FILE=\(credential.path)"
            ],
            credentialFile: credential
        )
    }

    static func canUseAutomaticAskpass(for host: SSHHost) -> Bool {
        host.authentication == .password
            && !host.password.isEmpty
            && host.trimmedJumpHost.isEmpty
    }

    static func deleteRuntimePasswordFile(_ credential: URL) {
        try? FileManager.default.removeItem(at: credential)
    }

    static func cleanupStaleRuntimePasswordFiles() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }
        let currentProcess = ProcessInfo.processInfo.processIdentifier
        for file in files where file.lastPathComponent.hasSuffix(".runtime.credential") {
            guard SecureFileIO.isRegularFile(at: file.path) else { continue }
            let stem = String(file.lastPathComponent.dropLast(".runtime.credential".count))
            guard let separator = stem.lastIndex(of: "-"),
                  let processID = pid_t(stem[stem.index(after: separator)...]),
                  processID > 0,
                  processID != currentProcess else { continue }
            if kill(processID, 0) == -1, errno == ESRCH {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    static func deletePasswordFile(for hostID: UUID) {
        let credential = credentialFile(for: hostID)
        try? FileManager.default.removeItem(at: credential)
    }
}

struct AppPreferences: Codable, Equatable {
    var appearance = "system"
    var terminalFontSize = 13.0
    var assistantFontSize = 14.0
    var defaultPermissionMode = "修改前确认"
    var language = "简体中文"
    var workingDirectory = FileManager.default.homeDirectoryForCurrentUser.path
    var historyRetentionDays = 90
    var shellPath = "/bin/zsh"
    var startDirectory = ""
    var terminalPaletteID = TerminalPalette.system.id
    var terminalCursorID = TerminalCursorPreference.steadyBlock.rawValue
    var scrollbackLines = 5_000
    var showHiddenFiles = false
    var keepRecentTurns = 4
    var triggerRatio = 0.8
    var completionNotificationsEnabled = true
    var resumableSessions = false
    /// How long the assistant waits for a terminal to come back to a prompt
    /// with no pending input before it refuses to type a command into it.
    var aiReadinessTimeoutSeconds = AIReadinessTimeout.defaultSeconds

    var terminalAppearance: TerminalAppearance {
        TerminalAppearance(
            fontSize: terminalFontSize,
            paletteID: terminalPaletteID,
            cursorID: terminalCursorID,
            scrollbackLines: scrollbackLines,
            shellPath: shellPath,
            startDirectory: startDirectory
        )
    }

    private enum CodingKeys: String, CodingKey {
        case appearance, terminalFontSize, assistantFontSize, defaultPermissionMode, language
        case workingDirectory, historyRetentionDays
        case shellPath, startDirectory, terminalPaletteID, terminalCursorID, scrollbackLines
        case showHiddenFiles
        case keepRecentTurns, triggerRatio, aiReadinessTimeoutSeconds
        case completionNotificationsEnabled, resumableSessions
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        appearance = try values.decodeIfPresent(String.self, forKey: .appearance) ?? "system"
        terminalFontSize = try values.decodeIfPresent(Double.self, forKey: .terminalFontSize) ?? 13
        assistantFontSize = try values.decodeIfPresent(Double.self, forKey: .assistantFontSize) ?? 14
        defaultPermissionMode = try values.decodeIfPresent(String.self, forKey: .defaultPermissionMode) ?? "修改前确认"
        language = try values.decodeIfPresent(String.self, forKey: .language) ?? "简体中文"
        workingDirectory = try values.decodeIfPresent(String.self, forKey: .workingDirectory) ?? FileManager.default.homeDirectoryForCurrentUser.path
        historyRetentionDays = try values.decodeIfPresent(Int.self, forKey: .historyRetentionDays) ?? 90
        shellPath = try values.decodeIfPresent(String.self, forKey: .shellPath) ?? "/bin/zsh"
        startDirectory = try values.decodeIfPresent(String.self, forKey: .startDirectory) ?? ""
        terminalPaletteID = try values.decodeIfPresent(String.self, forKey: .terminalPaletteID) ?? TerminalPalette.system.id
        terminalCursorID = try values.decodeIfPresent(String.self, forKey: .terminalCursorID) ?? TerminalCursorPreference.steadyBlock.rawValue
        scrollbackLines = try values.decodeIfPresent(Int.self, forKey: .scrollbackLines) ?? 5_000
        showHiddenFiles = try values.decodeIfPresent(Bool.self, forKey: .showHiddenFiles) ?? false
        keepRecentTurns = try values.decodeIfPresent(Int.self, forKey: .keepRecentTurns) ?? 4
        triggerRatio = try values.decodeIfPresent(Double.self, forKey: .triggerRatio) ?? 0.8
        completionNotificationsEnabled = try values.decodeIfPresent(Bool.self, forKey: .completionNotificationsEnabled) ?? true
        resumableSessions = try values.decodeIfPresent(Bool.self, forKey: .resumableSessions) ?? false
        let readiness = try values.decodeIfPresent(Int.self, forKey: .aiReadinessTimeoutSeconds) ?? AIReadinessTimeout.defaultSeconds
        aiReadinessTimeoutSeconds = AIReadinessTimeout.clamp(readiness)
    }

    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftTerminal/preferences.json")
    }

    static func load() -> AppPreferences {
        guard let data = try? Data(contentsOf: file),
              let value = try? JSONDecoder().decode(AppPreferences.self, from: data) else { return .init() }
        return value
    }

    func save() throws {
        defer { NotificationCenter.default.post(name: .preferencesChanged, object: nil) }
        let directory = Self.file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
    }
}
