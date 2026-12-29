import Darwin
import Foundation

extension WorkspaceFileService {
    /// Every route keeps the source, including transfers between two folders
    /// on one SSH host. Neither remote host receives the other's credentials.
    @discardableResult
    static func transfer(
        sourceHost: SSHHost?,
        path: String,
        destinationHost: SSHHost?,
        directory: String,
        sourceSMB: SMBFileContext? = nil,
        destinationSMB: SMBFileContext? = nil,
        transport: SFTPTransfer = SFTPTransfer()
    ) async throws -> String {
        try Task.checkCancellation()
        let sourceLease = try sourceSMB?.lease(path)
        defer { sourceLease?.close() }
        let destinationLease = try destinationSMB?.lease(directory, writing: true)
        defer { destinationLease?.close() }

        guard let sourceHost else {
            if let destinationHost {
                return try await transport.upload(host: destinationHost, localPath: path, directory: directory)
            }
            return try LocalFileOperations.copy(path, into: directory)
        }

        let name = try FileNamePolicy.validate((path as NSString).lastPathComponent)
        guard let destinationHost else {
            return try await transport.download(host: sourceHost, path: path, to: SFTPService.joined(directory, name))
        }

        return try await SFTPTransfer.withStagingDirectory(in: FileManager.default.temporaryDirectory) { staging in
            let local = try await transport.receive(host: sourceHost, path: path, to: staging.appendingPathComponent(name))
            try Task.checkCancellation()
            return try await transport.upload(host: destinationHost, localPath: local.path, directory: directory)
        }
    }
}

/// OpenSSH's batch protocol is used for data transfers so a failed command
/// cannot be mistaken for a successful client exit.
struct SFTPTransfer: Sendable {
    typealias Batch = @Sendable (SSHHost, String) async throws -> String
    private let destinations = SFTPBatchDestinations()
    var batch: Batch = { host, commands in
        try await SFTPService.run(host: host, commands: commands, transfer: true)
    }

    static func withStagingDirectory<T: Sendable>(
        in parent: URL, perform: (URL) async throws -> T
    ) async throws -> T {
        let staging = parent.appendingPathComponent(".zhanqiao-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let result: Result<T, Error>
        do { result = .success(try await perform(staging)) }
        catch { result = .failure(error) }
        do { try FileManager.default.removeItem(at: staging) }
        catch { throw FileOperationError.cleanupFailed(path: staging.path, reason: error.localizedDescription) }
        return try result.get()
    }

    func receive(host: SSHHost, path: String, to local: URL) async throws -> URL {
        let source = try SFTPService.commandPath(path)
        try SFTPService.validateCommandPath(local.path)
        let output = try await batch(host, "get -R \(SFTPService.quote(source)) \(SFTPService.quote(local.path))\n")
        // OpenSSH reports skipped symlinks and special files on stderr even
        // when recursive get returns zero. Do not publish an incomplete tree.
        guard !output.contains(": not a regular file") else {
            throw FileOperationError.unsupported("目录包含无法通过 SFTP 传输的链接或特殊文件。")
        }
        try Task.checkCancellation()
        return local
    }

    func download(host: SSHHost, path: String, to localPath: String) async throws -> String {
        let directory = (localPath as NSString).deletingLastPathComponent
        let name = try FileNamePolicy.validate((localPath as NSString).lastPathComponent)
        return try await Self.withStagingDirectory(in: URL(fileURLWithPath: directory)) { staging in
            let local = try await receive(host: host, path: path, to: staging.appendingPathComponent("payload"))
            let target = try LocalFileOperations.uniqueDestination(for: name, in: directory)
            try Task.checkCancellation()
            // The temporary directory is on the destination volume. Publish
            // atomically without replacing a name created during the download.
            guard renamex_np(local.path, target, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return target
        }
    }

    func upload(host: SSHHost, localPath: String, directory: String) async throws -> String {
        let name = try FileNamePolicy.validate((localPath as NSString).lastPathComponent)
        try SFTPService.validateCommandPath(localPath)
        let root = try SFTPService.commandPath(directory)
        let unique = try await destinations.reserve(name, host: host, root: root, batch: batch)
        let target = SFTPService.joined(root, unique)
        do {
            try await publish(host: host, localPath: localPath, root: root, target: target)
        } catch {
            await destinations.invalidate(unique, host: host, root: root)
            throw error
        }
        return SFTPService.joined(directory, unique)
    }

    private func publish(host: SSHHost, localPath: String, root: String, target: String) async throws {
        let quotedTarget = SFTPService.quote(target)
        var rollback = ""
        let isDirectory = try Self.inspect(localPath, target: target, rollback: &rollback)
        try Task.checkCancellation()
        if isDirectory {
            // mkdir is exclusive. Uploading source/. places its contents
            // directly inside the reserved directory, including dotfiles.
            _ = try await batch(host, "mkdir \(quotedTarget)\n")
            do {
                try Task.checkCancellation()
                _ = try await batch(host, "put -R \(SFTPService.quote(localPath + "/.")) \(quotedTarget)\n")
            } catch {
                try await cleanup(host: host, path: target, commands: rollback + "rmdir \(quotedTarget)\n")
                throw error
            }
        } else {
            // SFTP rename may silently replace an existing file. Linking the
            // completed regular file instead makes the final create exclusive.
            let staging = SFTPService.joined(root, ".zhanqiao-\(UUID().uuidString)")
            let quotedStage = SFTPService.quote(staging)
            do {
                _ = try await batch(host, """
                put \(SFTPService.quote(localPath)) \(quotedStage)
                ln \(quotedStage) \(quotedTarget)
                rm \(quotedStage)

                """)
            } catch {
                try await cleanup(host: host, path: staging, commands: "-rm \(quotedStage)\n")
                if error.localizedDescription.localizedCaseInsensitiveContains("link")
                    && error.localizedDescription.localizedCaseInsensitiveContains("not supported") {
                    throw FileOperationError.unsupported("目标 SFTP 服务不支持硬链接，无法安全保存文件。原文件已保留。")
                }
                throw error
            }
        }
    }

    // Record exactly the tree selected at launch. Never re-enumerate a
    // changed or disconnected source to decide what to delete on failure.
    private static func inspect(
        _ path: String, target: String, rollback: inout String, depth: Int = 0
    ) throws -> Bool {
        try Task.checkCancellation()
        try SFTPService.validateCommandPath(path)
        guard depth <= 64 else { throw FileOperationError.unsupported("目录层级过深，已停止复制。") }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            for child in try FileManager.default.contentsOfDirectory(atPath: path) {
                let childTarget = SFTPService.joined(target, child)
                let folder = try inspect(SFTPService.joined(path, child), target: childTarget,
                                         rollback: &rollback, depth: depth + 1)
                rollback += "-@\(folder ? "rmdir" : "rm") \(SFTPService.quote(childTarget))\n"
            }
            return true
        case S_IFREG: return false
        default: throw FileOperationError.unsupported("无法通过 SFTP 上传链接或特殊文件：\(path)")
        }
    }

    private func cleanup(host: SSHHost, path: String, commands: String) async throws {
        // Cancellation of the transfer must not immediately cancel its cleanup.
        do {
            _ = try await Task.detached { try await batch(host, commands) }.value
        } catch {
            throw FileOperationError.cleanupFailed(path: path, reason: error.localizedDescription)
        }
    }
}

/// Scoped to one enqueue operation. The snapshot is only a naming hint;
/// exclusive mkdir/link on the server still decides whether creation is safe.
private actor SFTPBatchDestinations {
    private struct Key: Hashable {
        let id: UUID
        let endpoint: String
        let jumpHost: String
        let root: String

        init(_ host: SSHHost, _ root: String) {
            id = host.id
            endpoint = host.endpoint
            jumpHost = host.trimmedJumpHost
            self.root = root
        }
    }

    private var existing: [Key: Set<String>] = [:]
    private var reserved: [Key: Set<String>] = [:]
    private var waiting: [Key: [CheckedContinuation<Void, Never>]] = [:]

    func reserve(_ name: String, host: SSHHost, root: String, batch: SFTPTransfer.Batch) async throws -> String {
        let key = Key(host, root)
        while existing[key] == nil {
            try Task.checkCancellation()
            if waiting[key] != nil {
                await withCheckedContinuation { waiting[key, default: []].append($0) }
                continue
            }
            waiting[key] = []
            defer { waiting.removeValue(forKey: key)?.forEach { $0.resume() } }
            let output = try await batch(host, "cd \(SFTPService.quote(root))\nls -1a .\n")
            existing[key] = Set(output.split(whereSeparator: \.isNewline).compactMap { line in
                guard line.hasPrefix("./") else { return nil }
                return String(line.dropFirst(2))
            })
        }
        try Task.checkCancellation()
        let unique = FileNamePolicy.uniqueName(for: name) { candidate in
            existing[key]?.contains(candidate) == true || reserved[key]?.contains(candidate) == true
        }
        reserved[key, default: []].insert(unique)
        return unique
    }

    func invalidate(_ name: String, host: SSHHost, root: String) {
        let key = Key(host, root)
        existing[key] = nil
        reserved[key]?.remove(name)
    }
}
