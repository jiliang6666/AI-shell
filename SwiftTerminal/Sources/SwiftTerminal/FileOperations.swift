import Foundation
import Darwin

/// A snippet of terminal or file content that the user explicitly attached to
/// the next AI message. The source label is always carried along so the model
/// and the transcript can tell which host a snippet came from.
struct AIQuote: Identifiable, Equatable, Sendable {
    var id = UUID()
    var kind: String
    var source: String
    var text: String

    var displayLabel: String { kind.isEmpty ? source : "\(kind) · \(source)" }
}

enum FileOperationError: LocalizedError, Sendable {
    case authentication(String)
    case invalidName(String)
    case notEmptyDirectory(String)
    case notFound(String)
    case unsupported(String)
    case cleanupFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .authentication(let message): return message
        case .invalidName(let message): return message
        case .notEmptyDirectory(let message): return message
        case .notFound(let message): return message
        case .unsupported(let message): return message
        case .cleanupFailed(let path, let reason):
            return "复制失败，且无法清理残留目标 \(path)：\(reason)"
        }
    }
}

enum FileNamePolicy {
    /// Rejects names that would escape the current directory or hide the target.
    static func validate(_ rawName: String) throws -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw FileOperationError.invalidName("名称不能为空。") }
        guard !name.contains("/") && !name.contains("\0") else {
            throw FileOperationError.invalidName("名称不能包含“/”。")
        }
        guard !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw FileOperationError.invalidName("名称不能包含控制字符。")
        }
        guard name != "." && name != ".." else {
            throw FileOperationError.invalidName("“.”和“..”不是有效名称。")
        }
        return name
    }

    /// Appends " 2", " 3"… before the extension until `exists` reports a free name.
    static func uniqueName(for rawName: String, exists: (String) -> Bool) -> String {
        guard exists(rawName) else { return rawName }
        let value = rawName as NSString
        let pathExtension = value.pathExtension
        let base = value.deletingPathExtension
        var counter = 2
        while true {
            let candidate = pathExtension.isEmpty
                ? "\(base) \(counter)"
                : "\(base) \(counter).\(pathExtension)"
            if !exists(candidate) { return candidate }
            counter += 1
        }
    }
}

enum FileTextHeuristics {
    /// Cheap check used before offering a file in the text editor. Binary files
    /// are refused instead of being silently rewritten with replacement characters.
    static func isProbablyText(_ data: Data) -> Bool {
        let sample = data.prefix(8_000)
        if sample.contains(0) { return false }
        return String(data: sample, encoding: .utf8) != nil
    }
}

enum LocalFileOperations {
    static func createDirectory(at path: String, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(atPath: path, withIntermediateDirectories: false)
    }

    static func writeText(_ text: String, to path: String, fileManager: FileManager = .default) throws {
        guard let data = text.data(using: .utf8) else {
            throw FileOperationError.unsupported("文本无法转换成 UTF-8。")
        }
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    static func move(_ path: String, to destination: String, fileManager: FileManager = .default) throws {
        var st = stat()
        guard lstat(destination, &st) != 0 else {
            throw FileOperationError.invalidName("目标名称已存在。")
        }
        try fileManager.moveItem(atPath: path, toPath: destination)
    }

    /// Only empty directories are removed, matching what `sftp`/`rmdir` can do
    /// on a remote host. Refusing a recursive delete keeps the two targets honest.
    static func remove(_ path: String, fileManager: FileManager = .default) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw FileOperationError.notFound("找不到 \(path)。")
        }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            let contents = try fileManager.contentsOfDirectory(atPath: path)
            guard contents.isEmpty else {
                throw FileOperationError.notEmptyDirectory("目录不是空的，请先删除其中的内容。")
            }
            try fileManager.removeItem(atPath: path)
        } else {
            try fileManager.removeItem(atPath: path)
        }
    }

    /// Copies a file next to `directory`, appending a counter when the name is taken.
    @discardableResult
    static func copy(
        _ source: String,
        into directory: String,
        fileManager: FileManager = .default,
        chunkHandler: (() throws -> Void)? = nil,
        metadataHandler: (@Sendable () throws -> Void)? = nil,
        removeItem: (@Sendable (String) throws -> Void)? = nil
    ) throws -> String {
        let name = try FileNamePolicy.validate(URL(fileURLWithPath: source).lastPathComponent)
        let destination = try uniqueDestination(for: name, in: directory, fileManager: fileManager)
        try copyCancellable(
            source,
            to: destination,
            fileManager: fileManager,
            chunkHandler: chunkHandler,
            metadataHandler: metadataHandler,
            removeItem: removeItem
        )
        return destination
    }

    /// Copies a file to an exact destination, appending a counter when needed.
    @discardableResult
    static func copy(
        _ source: String,
        to destination: String,
        fileManager: FileManager = .default,
        chunkHandler: (() throws -> Void)? = nil,
        metadataHandler: (@Sendable () throws -> Void)? = nil,
        removeItem: (@Sendable (String) throws -> Void)? = nil
    ) throws -> String {
        let directory = (destination as NSString).deletingLastPathComponent
        let name = try FileNamePolicy.validate((destination as NSString).lastPathComponent)
        let target = try uniqueDestination(for: name, in: directory, fileManager: fileManager)
        try copyCancellable(
            source,
            to: target,
            fileManager: fileManager,
            chunkHandler: chunkHandler,
            metadataHandler: metadataHandler,
            removeItem: removeItem
        )
        return target
    }

    private static func copyCancellable(
        _ source: String,
        to destination: String,
        fileManager: FileManager,
        chunkHandler: (() throws -> Void)?,
        metadataHandler: (@Sendable () throws -> Void)?,
        removeItem: (@Sendable (String) throws -> Void)?,
        depth: Int = 0
    ) throws {
        guard depth <= 64 else {
            throw FileOperationError.unsupported("目录层级过深，已停止复制。")
        }
        var destinationCreated = false
        do {
            try Task.checkCancellation()
            var sourceStat = stat()
            guard lstat(source, &sourceStat) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            let fileType = sourceStat.st_mode & S_IFMT
            if fileType == S_IFLNK {
                let linkDestination = try fileManager.destinationOfSymbolicLink(atPath: source)
                try Task.checkCancellation()
                try fileManager.createSymbolicLink(atPath: destination, withDestinationPath: linkDestination)
                destinationCreated = true
                try Task.checkCancellation()
                return
            }
            guard fileType == S_IFREG || fileType == S_IFDIR else {
                throw FileOperationError.unsupported("不支持复制此类文件：\(source)")
            }
            if fileType == S_IFDIR {
                if depth == 0 {
                    let root = URL(fileURLWithPath: source).resolvingSymlinksInPath().standardizedFileURL
                    let parent = URL(fileURLWithPath: destination).deletingLastPathComponent()
                        .resolvingSymlinksInPath().standardizedFileURL
                    var relationship = FileManager.URLRelationship.other
                    try fileManager.getRelationship(&relationship, ofDirectoryAt: root, toItemAt: parent)
                    guard relationship == .other else {
                        throw FileOperationError.invalidName("不能把文件夹复制到它自身或子目录中。")
                    }
                }
                try fileManager.createDirectory(atPath: destination, withIntermediateDirectories: false)
                destinationCreated = true
                for name in try fileManager.contentsOfDirectory(atPath: source) {
                    try Task.checkCancellation()
                    try copyCancellable(
                        (source as NSString).appendingPathComponent(name),
                        to: (destination as NSString).appendingPathComponent(name),
                        fileManager: fileManager,
                        chunkHandler: chunkHandler,
                        metadataHandler: metadataHandler,
                        removeItem: removeItem,
                        depth: depth + 1
                    )
                }
            } else {
                let inputFD = source.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
                guard inputFD >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                var inputClosed = false
                defer { if !inputClosed { _ = Darwin.close(inputFD) } }
                var openedStat = stat()
                guard fstat(inputFD, &openedStat) == 0, (openedStat.st_mode & S_IFMT) == S_IFREG else {
                    throw FileOperationError.unsupported("不支持复制此类文件：\(source)")
                }
                let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: false)

                let outputFD = destination.withCString {
                    Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
                }
                guard outputFD >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                destinationCreated = true
                var outputClosed = false
                defer { if !outputClosed { _ = Darwin.close(outputFD) } }
                while true {
                    try Task.checkCancellation()
                    let chunk = try input.read(upToCount: 1_048_576) ?? Data()
                    guard !chunk.isEmpty else { break }
                    try SecureFileIO.writeAll(chunk, to: outputFD)
                    try chunkHandler?()
                }
                Darwin.close(outputFD)
                outputClosed = true
                Darwin.close(inputFD)
                inputClosed = true
            }
            try metadataHandler?()
            try Task.checkCancellation()
            let flags = copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST)
            guard copyfile(source, destination, nil, flags) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try Task.checkCancellation()
        } catch {
            guard destinationCreated else { throw error }
            do {
                try removeItem?(destination) ?? fileManager.removeItem(atPath: destination)
            } catch {
                throw FileOperationError.cleanupFailed(path: destination, reason: error.localizedDescription)
            }
            throw error
        }
    }

    static func uniqueDestination(
        for name: String,
        in directory: String,
        fileManager: FileManager = .default
    ) throws -> String {
        let trimmed = directory.isEmpty ? "." : directory
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: trimmed, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw FileOperationError.notFound("找不到目录 \(trimmed)。")
        }
        let resolved = FileNamePolicy.uniqueName(for: name) { candidate in
            var st = stat()
            let candidatePath = (trimmed as NSString).appendingPathComponent(candidate)
            return lstat(candidatePath, &st) == 0
        }
        return (trimmed as NSString).appendingPathComponent(resolved)
    }
}

enum SFTPService {
    /// Progress lines and prompt echoes from the interactive `sftp` client are
    /// not part of the command result and must be removed before parsing.
    static func cleanedOutput(_ output: String) -> String {
        output
            .split(whereSeparator: \.isNewline)
            .filter { rawLine in
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.hasPrefix("sftp>") else { return false }
                guard !line.hasPrefix("Connected to ") else { return false }
                guard !line.hasPrefix("Connection to ") || !line.contains("closed") else { return false }
                guard !line.hasPrefix("Could not chdir") else { return false }
                guard !line.isEmpty else { return false }
                return true
            }
            .joined(separator: "\n")
    }

    static func list(host: SSHHost, path: String) async throws -> [RemoteFileEntry] {
        let resolved = try commandPath(path)
        let output = cleanedOutput(try await run(host: host, commands: "cd \(quote(resolved))\nls -la .\nquit\n"))
        return output.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = String(raw)
            guard line.first == "d" || line.first == "-" || line.first == "l" else { return nil }
            let columns = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard columns.count == 9 else { return nil }
            // `sftp ls -la <absolute-path>` echoes the full path in the name
            // column; symlinks include " -> target", so strip that before taking the name.
            var fullName = String(columns[8])
            if line.first == "l", let arrow = fullName.range(of: " -> ") {
                fullName = String(fullName[..<arrow.lowerBound])
            }
            let name = (fullName as NSString).lastPathComponent
            guard name != ".", name != ".." else { return nil }
            let size = Int64(columns[4])
            return RemoteFileEntry(name: name, isDirectory: line.first == "d", id: joined(path, name), size: size)
        }
    }

    static func read(host: SSHHost, path: String) async throws -> String {
        let resolved = try commandPath(path)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftTerminal-sftp-\(UUID().uuidString)", isDirectory: true)
        try SecureFileIO.ensurePrivateDirectory(tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let local = tempDir.appendingPathComponent("preview")
        try SecureFileIO.createExclusivePrivateFile(at: local, contents: Data())
        _ = try await run(host: host, commands: "get \(quote(resolved)) \(quote(local.path))\nquit\n")
        let fd = local.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: 1_000_000) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func makeDirectory(host: SSHHost, path: String) async throws {
        let resolved = try commandPath(path)
        _ = try await run(host: host, commands: "mkdir \(quote(resolved))\nquit\n")
    }

    static func writeText(_ text: String, host: SSHHost, path: String) async throws {
        let resolved = try commandPath(path)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftTerminal-sftp-\(UUID().uuidString)", isDirectory: true)
        try SecureFileIO.ensurePrivateDirectory(tempDir)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let local = tempDir.appendingPathComponent("upload")
        try SecureFileIO.createExclusivePrivateFile(at: local, contents: Data(text.utf8))
        _ = try await run(host: host, commands: "put \(quote(local.path)) \(quote(resolved))\nquit\n")
    }

    static func move(host: SSHHost, path: String, to destination: String) async throws {
        let resolved = try commandPath(path)
        let target = try commandPath(destination)
        _ = try await run(host: host, commands: "rename \(quote(resolved)) \(quote(target))\nquit\n")
    }

    static func remove(host: SSHHost, path: String, isDirectory: Bool) async throws {
        let resolved = try commandPath(path)
        _ = try await run(host: host, commands: "\(isDirectory ? "rmdir" : "rm") \(quote(resolved))\nquit\n")
    }

    static func joined(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    /// Each SFTP process starts in the account's home directory. Anchor
    /// ~/ paths there without opening a second SSH connection just for pwd.
    static func commandPath(_ path: String) throws -> String {
        try validateCommandPath(path)
        if path == "~" { return "." }
        if path.hasPrefix("~/") { return "." + path.dropFirst() }
        return path
    }

    static func validateCommandPath(_ path: String) throws {
        guard !path.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
            throw FileOperationError.invalidName("SFTP 路径不能包含换行符。")
        }
        guard !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw FileOperationError.invalidName("SFTP 路径不能包含控制字符。")
        }
    }

    static func quote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func connectionEnvironment(
        for host: SSHHost,
        inheritedAgentSocket: String? = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"],
        askpassEnvironment: [String: String] = [:]
    ) -> [String: String] {
        var environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "LANG": "en_US.UTF-8"
        ]
        if let inheritedAgentSocket {
            environment["SSH_AUTH_SOCK"] = inheritedAgentSocket
        }
        if SSHHostStore.canUseAutomaticAskpass(for: host) {
            environment.merge(askpassEnvironment) { _, newValue in newValue }
        }
        return environment
    }

    static func connectionArguments(for host: SSHHost) throws -> [String] {
        let target = try host.validatedConnectionTarget(bracketIPv6: true)
        var arguments = ["-P", String(host.port), "-oStrictHostKeyChecking=yes", "-oConnectTimeout=15"]
        arguments += try host.proxyJumpArgumentsValidated()
        switch host.authentication {
        case .password:
            arguments += [
                "-oPreferredAuthentications=password,keyboard-interactive",
                "-oPubkeyAuthentication=no",
                "-oNumberOfPasswordPrompts=1"
            ]
        case .privateKey:
            arguments += ["-oPreferredAuthentications=publickey", "-i", (host.privateKeyPath as NSString).expandingTildeInPath]
        case .agent:
            arguments += ["-oPreferredAuthentications=publickey"]
        }
        arguments.append("--")
        arguments.append(target)
        return arguments
    }

    static func authenticationFailure(for host: SSHHost, output: String) -> FileOperationError? {
        guard host.authentication == .password,
              output.localizedCaseInsensitiveContains("permission denied") else { return nil }
        return .authentication("远端拒绝认证。请在文件页输入该主机的 SSH 密码；若密码确认无误，请检查 NAS 的 SFTP 与账号权限。")
    }

    static func run(host: SSHHost, commands: String, transfer: Bool = false) async throws -> String {
        let state = SFTPProcessState()
        return try await withTaskCancellationHandler {
            let result = try await Task.detached(priority: .userInitiated) {
            let task = state.process
            let output = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/sftp")
            // Interactive sftp can exit successfully even when a command failed.
            // OpenSSH takes the first BatchMode setting. Set it before -b so
            // password askpass still works, while batch failures stop the job.
            // A large failed tree can need thousands of cleanup commands.
            // Avoid blocking on stdin while the child blocks on stdout.
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("zhanqiao-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: temporary) }
            let script = temporary.appendingPathComponent("commands.sftp")
            try SecureFileIO.createExclusivePrivateFile(at: script, contents: Data(commands.utf8))
            let options = ["-oBatchMode=no", "-b", script.path] + (transfer ? ["-oServerAliveInterval=30", "-oServerAliveCountMax=3"] : [])
            task.arguments = try options + connectionArguments(for: host)
            task.standardInput = FileHandle.nullDevice
            task.standardOutput = output
            task.standardError = output
            var transientCredential: URL?
            defer { if let transientCredential { SSHHostStore.deleteRuntimePasswordFile(transientCredential) } }
            var askpassEnvironment: [String: String] = [:]
            if SSHHostStore.canUseAutomaticAskpass(for: host) {
                let askpass = try SSHHostStore.runtimeAskpassConfiguration(for: host, generation: UUID())
                transientCredential = askpass.credentialFile
                for entry in askpass.environment {
                    guard let separator = entry.firstIndex(of: "=") else { continue }
                    askpassEnvironment[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
                }
            }
            task.environment = connectionEnvironment(for: host, askpassEnvironment: askpassEnvironment)
            try state.start()
            let timeoutItem = DispatchWorkItem { state.timeoutIfRunning() }
            // Large transfers can legitimately exceed the metadata timeout.
            if !transfer { DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: timeoutItem) }
            defer { timeoutItem.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            if state.didTimeOut { throw FileOperationError.unsupported("SFTP 操作超过 180 秒，已停止。") }
            let result = String(decoding: data, as: UTF8.self)
            guard task.terminationStatus == 0 else {
                // A command echo means authentication already succeeded. A
                // later permission error concerns the path, not the password.
                if !result.contains("sftp> "), let authenticationFailure = authenticationFailure(for: host, output: result) {
                    throw authenticationFailure
                }
                if result.localizedCaseInsensitiveContains("host key verification failed") {
                    throw FileOperationError.unsupported("请先在 SSH 终端核对主机指纹，再进行文件操作。")
                }
                let message = cleanedOutput(result)
                throw NSError(domain: "SwiftTerminal.SFTP", code: Int(task.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message.isEmpty ? "SFTP 操作失败。" : message])
            }
            return result
            }.value
            // A completed transfer may already have committed its destination.
            if !transfer { try Task.checkCancellation() }
            return result
        } onCancel: {
            state.cancel()
        }
    }
}

final class SFTPProcessState: @unchecked Sendable {
    let process = Process()
    private let lock = NSLock()
    private var cancelled = false
    private var timedOut = false

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        try process.run()
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if process.isRunning { process.terminate() }
    }

    func timeoutIfRunning() {
        lock.lock()
        defer { lock.unlock() }
        guard process.isRunning else { return }
        timedOut = true
        process.terminate()
    }
}

/// Thin switch used by the file page so local and SSH targets behave the same way.
enum WorkspaceFileService {
    static func createDirectory(host: SSHHost?, path: String, smb: SMBFileContext? = nil) async throws {
        if let host {
            try await SFTPService.makeDirectory(host: host, path: path)
        } else {
            try await Task.detached { let lease = try smb?.lease(path, writing: true); defer { lease?.close() }; try LocalFileOperations.createDirectory(at: path) }.value
        }
    }

    static func writeText(_ text: String, host: SSHHost?, path: String, smb: SMBFileContext? = nil) async throws {
        if let host {
            try await SFTPService.writeText(text, host: host, path: path)
        } else {
            try await Task.detached { let lease = try smb?.lease(path, writing: true); defer { lease?.close() }; try LocalFileOperations.writeText(text, to: path) }.value
        }
    }

    @discardableResult
    static func rename(host: SSHHost?, path: String, to name: String, smb: SMBFileContext? = nil) async throws -> String {
        let directory = (path as NSString).deletingLastPathComponent
        let validated = try FileNamePolicy.validate(name)
        let destination = (directory as NSString).appendingPathComponent(validated)
        guard destination != path else { return path }
        if let host {
            try await SFTPService.move(host: host, path: path, to: destination)
        } else {
            try await Task.detached { let lease = try smb?.lease(path, writing: true); defer { lease?.close() }; try smb?.validate(destination, writing: true); try LocalFileOperations.move(path, to: destination) }.value
        }
        return destination
    }

    static func remove(host: SSHHost?, path: String, isDirectory: Bool, smb: SMBFileContext? = nil) async throws {
        if let host {
            try await SFTPService.remove(host: host, path: path, isDirectory: isDirectory)
        } else {
            try await Task.detached { let lease = try smb?.lease(path, writing: true); defer { lease?.close() }; try LocalFileOperations.remove(path) }.value
        }
    }

    @discardableResult
    static func upload(
        host: SSHHost?,
        localPaths: [String],
        directory: String,
        smb: SMBFileContext? = nil,
        copyChunkHandler: (@Sendable () throws -> Void)? = nil,
        copyMetadataHandler: (@Sendable () throws -> Void)? = nil,
        copyRemoveItem: (@Sendable (String) throws -> Void)? = nil,
        transport: SFTPTransfer = SFTPTransfer()
    ) async throws -> [String] {
        var results: [String] = []
        for localPath in localPaths {
            if let host {
                results.append(try await transfer(sourceHost: nil, path: localPath, destinationHost: host,
                                                  directory: directory, transport: transport))
            } else {
                let copyTask = Task.detached {
                    let lease = try smb?.lease(directory, writing: true)
                    defer { lease?.close() }
                    return try LocalFileOperations.copy(
                        localPath,
                        into: directory,
                        chunkHandler: copyChunkHandler,
                        metadataHandler: copyMetadataHandler,
                        removeItem: copyRemoveItem
                    )
                }
                results.append(try await withTaskCancellationHandler {
                    try await copyTask.value
                } onCancel: {
                    copyTask.cancel()
                })
            }
        }
        return results
    }

    @discardableResult
    static func download(
        host: SSHHost?,
        path: String,
        to localPath: String,
        smb: SMBFileContext? = nil,
        copyChunkHandler: (@Sendable () throws -> Void)? = nil,
        copyMetadataHandler: (@Sendable () throws -> Void)? = nil,
        copyRemoveItem: (@Sendable (String) throws -> Void)? = nil
    ) async throws -> String {
        if let host {
            return try await SFTPTransfer().download(host: host, path: path, to: localPath)
        }
        let copyTask = Task.detached {
            let lease = try smb?.lease(path)
            defer { lease?.close() }
            return try LocalFileOperations.copy(
                path,
                to: localPath,
                chunkHandler: copyChunkHandler,
                metadataHandler: copyMetadataHandler,
                removeItem: copyRemoveItem
            )
        }
        return try await withTaskCancellationHandler {
            try await copyTask.value
        } onCancel: {
            copyTask.cancel()
        }
    }
}
