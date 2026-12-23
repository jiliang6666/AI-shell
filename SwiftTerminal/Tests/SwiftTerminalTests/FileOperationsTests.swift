import Foundation
import Darwin
import XCTest
@testable import SwiftTerminal

final class FileOperationsTests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("SwiftTerminalTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let sandbox { try? FileManager.default.removeItem(at: sandbox) }
        sandbox = nil
    }

    func testNamePolicyAcceptsPlainNamesAndRejectsTraversal() throws {
        XCTAssertEqual(try FileNamePolicy.validate("  notes.txt "), "notes.txt")
        for invalid in ["", "   ", "..", ".", "dir/child", "a\u{0}b"] {
            XCTAssertThrowsError(try FileNamePolicy.validate(invalid), "应拒绝名称 \(invalid.debugDescription)")
        }
    }

    func testUniqueNameAppendsCounterBeforeExtension() {
        let taken: Set<String> = ["report.txt", "report 2.txt", "archive"]

        XCTAssertEqual(FileNamePolicy.uniqueName(for: "report.txt") { taken.contains($0) }, "report 3.txt")
        XCTAssertEqual(FileNamePolicy.uniqueName(for: "archive") { taken.contains($0) }, "archive 2")
        XCTAssertEqual(FileNamePolicy.uniqueName(for: "fresh.txt") { taken.contains($0) }, "fresh.txt")
    }

    /// Synology's `internal-sftp` is reached through the interactive client, so
    /// prompt and banner lines appear in the same stream as command results.
    func testSFTPOutputCleaningDropsPromptAndBannerNoise() {
        let raw = """
        Connected to 192.168.1.10.
        sftp> pwd
        Remote working directory: /
        sftp> ls -la "/"
        drwxrwxrwx    1 root     root          126 Jul 29 19:06 docker
        -rw-r--r--    1 admin    users       10240 Sep 28 10:00 notes.txt
        sftp> quit
        Connection to 192.168.1.10 closed.
        """

        let cleaned = SFTPService.cleanedOutput(raw)

        XCTAssertFalse(cleaned.contains("sftp>"))
        XCTAssertFalse(cleaned.contains("Connected to"))
        XCTAssertFalse(cleaned.contains("closed"))
        XCTAssertTrue(cleaned.contains("Remote working directory: /"))
        XCTAssertTrue(cleaned.contains("docker"))
        XCTAssertTrue(cleaned.contains("notes.txt"))
    }

    func testCreateWriteRenameAndRemoveRoundTrip() throws {
        let folder = sandbox.appendingPathComponent("工作区").path
        try LocalFileOperations.createDirectory(at: folder)

        let file = (folder as NSString).appendingPathComponent("说明.txt")
        try LocalFileOperations.writeText("第一行\n第二行", to: file)
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "第一行\n第二行")

        let renamed = (folder as NSString).appendingPathComponent("改名.txt")
        try LocalFileOperations.move(file, to: renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed))

        try LocalFileOperations.remove(renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed))

        try LocalFileOperations.remove(folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder))
    }

    func testRemoveRefusesNonEmptyDirectory() throws {
        let folder = sandbox.appendingPathComponent("keep").path
        try LocalFileOperations.createDirectory(at: folder)
        try LocalFileOperations.writeText("x", to: (folder as NSString).appendingPathComponent("inner.txt"))

        XCTAssertThrowsError(try LocalFileOperations.remove(folder)) { error in
            XCTAssertEqual((error as? FileOperationError)?.errorDescription, "目录不是空的，请先删除其中的内容。")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder))
    }

    func testCopyIntoDirectoryKeepsExistingFile() throws {
        let folder = sandbox.appendingPathComponent("inbox").path
        try LocalFileOperations.createDirectory(at: folder)
        let source = sandbox.appendingPathComponent("notes.txt").path
        try LocalFileOperations.writeText("new", to: source)
        try LocalFileOperations.writeText("old", to: (folder as NSString).appendingPathComponent("notes.txt"))

        let copied = try LocalFileOperations.copy(source, into: folder)

        XCTAssertEqual((copied as NSString).lastPathComponent, "notes 2.txt")
        XCTAssertEqual(try String(contentsOfFile: copied, encoding: .utf8), "new")
        XCTAssertEqual(try String(contentsOfFile: (folder as NSString).appendingPathComponent("notes.txt"), encoding: .utf8), "old")
    }

    func testSFTPCommandPathsRejectLineBreaksAndKeepOrdinaryCharacters() throws {
        for path in ["remote\npwd", "remote\rpwd", "remote\r\npwd"] {
            XCTAssertThrowsError(try SFTPService.validateCommandPath(path)) { error in
                XCTAssertEqual((error as? FileOperationError)?.errorDescription, "SFTP 路径不能包含换行符。")
            }
        }
        for path in ["folder with spaces/file.txt", #"folder\name/"quoted".txt"#] {
            XCTAssertNoThrow(try SFTPService.validateCommandPath(path))
        }
    }

    func testLocalUploadAndDownloadCancellationRemovePartialTargets() async throws {
        let source = sandbox.appendingPathComponent("large.bin")
        try Data(repeating: 0x5A, count: 8 * 1_048_576).write(to: source)
        let uploadDirectory = sandbox.appendingPathComponent("upload", isDirectory: true)
        let downloadDirectory = sandbox.appendingPathComponent("download", isDirectory: true)
        try FileManager.default.createDirectory(at: uploadDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadDirectory, withIntermediateDirectories: true)

        let uploadPause = CopyPause()
        let uploadTask = Task.detached {
            try await WorkspaceFileService.upload(
                host: nil,
                localPaths: [source.path],
                directory: uploadDirectory.path,
                copyChunkHandler: { uploadPause.pauseFirstChunk() }
            )
        }
        XCTAssertEqual(uploadPause.entered.wait(timeout: .now() + 5), .success)
        uploadTask.cancel()
        uploadPause.release.signal()
        do {
            _ = try await uploadTask.value
            XCTFail("上传取消后应抛出 CancellationError。")
        } catch is CancellationError {
        }

        let downloadPause = CopyPause()
        let downloadTask = Task.detached {
            try await WorkspaceFileService.download(
                host: nil,
                path: source.path,
                to: downloadDirectory.appendingPathComponent("copy.bin").path,
                copyChunkHandler: { downloadPause.pauseFirstChunk() }
            )
        }
        XCTAssertEqual(downloadPause.entered.wait(timeout: .now() + 5), .success)
        downloadTask.cancel()
        downloadPause.release.signal()
        do {
            _ = try await downloadTask.value
            XCTFail("下载取消后应抛出 CancellationError。")
        } catch is CancellationError {
        }

        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: uploadDirectory.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: downloadDirectory.path).isEmpty)
        let nextCopy = try await WorkspaceFileService.upload(
            host: nil,
            localPaths: [source.path],
            directory: uploadDirectory.path
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: nextCopy[0]))
    }

    func testCopyCancellationDuringMetadataApplicationRemovesTarget() async throws {
        let source = sandbox.appendingPathComponent("metadata-window.bin")
        try Data(repeating: 0x41, count: 2 * 1_048_576).write(to: source)
        let destination = sandbox.appendingPathComponent("metadata-copy.bin")
        let pause = CopyPause()
        let task = Task.detached {
            try LocalFileOperations.copy(
                source.path,
                to: destination.path,
                metadataHandler: { pause.pauseFirstChunk() }
            )
        }

        await pause.waitUntilEntered()
        task.cancel()
        pause.release.signal()
        do {
            _ = try await task.value
            XCTFail("属性阶段取消后应抛出 CancellationError。")
        } catch is CancellationError {
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCopyCommittedBeforeLateCancellationKeepsDestination() async throws {
        let source = sandbox.appendingPathComponent("committed.bin")
        try Data(repeating: 0x42, count: 1_048_576).write(to: source)
        let destination = sandbox.appendingPathComponent("committed-copy.bin")
        let committed = DispatchSemaphore(value: 0)
        let release = CopyPause()
        let task = Task.detached {
            let result = try LocalFileOperations.copy(source.path, to: destination.path)
            committed.signal()
            release.block()
            return result
        }

        XCTAssertEqual(committed.wait(timeout: .now() + 5), .success)
        task.cancel()
        release.release.signal()
        let copiedPath = try await task.value
        XCTAssertEqual(copiedPath, destination.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    @MainActor
    func testTransferQueueKeepsCommittedCopyCompletedAndContinuesNextJob() async throws {
        let firstSource = sandbox.appendingPathComponent("queue-first.bin")
        let secondSource = sandbox.appendingPathComponent("queue-second.bin")
        let destinationDirectory = sandbox.appendingPathComponent("queue-destination", isDirectory: true)
        try Data("first".utf8).write(to: firstSource)
        try Data("second".utf8).write(to: secondSource)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        var firstID: UUID?
        var center: FileTransferCenter!
        center = FileTransferCenter(
            localCopyCommitHandler: { id in
                if id == firstID {
                    center.cancel(id: id)
                }
            },
            sendsCompletionNotifications: false
        )
        let finished = expectation(description: "both queued transfers finish")
        finished.expectedFulfillmentCount = 2
        let observer = NotificationCenter.default.addObserver(
            forName: .fileTransferFinished,
            object: nil,
            queue: .main
        ) { _ in
            finished.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        XCTAssertEqual(
            center.enqueueUpload(
                host: nil,
                localPaths: [firstSource.path, secondSource.path],
                directory: destinationDirectory.path,
                smb: nil,
                targetName: "本地"
            ),
            2
        )
        firstID = center.jobs.first(where: { $0.fileName == firstSource.lastPathComponent })?.id
        await fulfillment(of: [finished], timeout: 5)

        let firstJob = try XCTUnwrap(center.jobs.first(where: { $0.fileName == firstSource.lastPathComponent }))
        let secondJob = try XCTUnwrap(center.jobs.first(where: { $0.fileName == secondSource.lastPathComponent }))
        XCTAssertEqual(firstJob.state, .completed)
        XCTAssertEqual(secondJob.state, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationDirectory.appendingPathComponent(firstSource.lastPathComponent).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationDirectory.appendingPathComponent(secondSource.lastPathComponent).path))
    }

    @MainActor
    func testTransferQueueReportsCleanupFailureInsteadOfCancelled() async throws {
        let source = sandbox.appendingPathComponent("queue-cleanup-source.bin")
        let destinationDirectory = sandbox.appendingPathComponent("queue-cleanup-destination", isDirectory: true)
        try Data(repeating: 0x44, count: 2 * 1_048_576).write(to: source)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let pause = CopyPause()
        let remover = ThrowingRemover()
        let center = FileTransferCenter(
            copyChunkHandler: { pause.pauseFirstChunk() },
            copyRemoveItem: { try remover.remove($0) },
            sendsCompletionNotifications: false
        )
        let finished = expectation(description: "failed transfer is reported")
        let observer = NotificationCenter.default.addObserver(
            forName: .fileTransferFinished,
            object: nil,
            queue: .main
        ) { _ in
            finished.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        XCTAssertEqual(
            center.enqueueUpload(
                host: nil,
                localPaths: [source.path],
                directory: destinationDirectory.path,
                smb: nil,
                targetName: "本地"
            ),
            1
        )
        await pause.waitUntilEntered()
        let jobID = try XCTUnwrap(center.jobs.first?.id)
        center.cancel(id: jobID)
        pause.release.signal()
        await fulfillment(of: [finished], timeout: 5)

        let job = try XCTUnwrap(center.jobs.first(where: { $0.id == jobID }))
        let residualPath = destinationDirectory.appendingPathComponent(source.lastPathComponent).path
        XCTAssertEqual(job.state, .failed)
        XCTAssertTrue(job.detail?.contains(residualPath) == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: residualPath))
    }

    func testCopyPreservesExtendedAttributesFinderTagsAndResourceFork() throws {
        let source = sandbox.appendingPathComponent("metadata-source.bin")
        let destinationDirectory = sandbox.appendingPathComponent("metadata-destination", isDirectory: true)
        try Data("payload".utf8).write(to: source)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        try setExtendedAttribute("com.example.swiftterminal.test", value: Data("custom-xattr".utf8), at: source)
        try setExtendedAttribute("com.apple.ResourceFork", value: Data("resource-fork".utf8), at: source)
        let finderTags = try PropertyListSerialization.data(
            fromPropertyList: ["SwiftTerminal Test Tag\n0"],
            format: .binary,
            options: 0
        )
        try setExtendedAttribute("com.apple.metadata:_kMDItemUserTags", value: finderTags, at: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: source.path)
        let sourceACL = setTestACL(at: source)

        let copiedPath = try LocalFileOperations.copy(source.path, into: destinationDirectory.path)
        let copied = URL(fileURLWithPath: copiedPath)

        XCTAssertEqual(
            try extendedAttribute("com.example.swiftterminal.test", at: copied),
            Data("custom-xattr".utf8)
        )
        XCTAssertEqual(
            try extendedAttribute("com.apple.ResourceFork", at: copied),
            Data("resource-fork".utf8)
        )
        XCTAssertEqual(
            try extendedAttribute("com.apple.metadata:_kMDItemUserTags", at: copied),
            finderTags
        )
        let copiedAttributes = try FileManager.default.attributesOfItem(atPath: copiedPath)
        XCTAssertEqual(copiedAttributes[.posixPermissions] as? NSNumber, NSNumber(value: 0o640))
        if let sourceACL {
            XCTAssertEqual(try aclEntries(at: copied), sourceACL)
        }
    }

    func testDirectoryCancellationRemovesNewTreeAndSymlinkCopyKeepsLink() async throws {
        let sourceDirectory = sandbox.appendingPathComponent("source-tree", isDirectory: true)
        let destinationDirectory = sandbox.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        for index in 0..<3 {
            let file = sourceDirectory.appendingPathComponent("large-\(index).bin")
            try Data(repeating: UInt8(index), count: 4 * 1_048_576).write(to: file)
        }
        let pause = CopyPause()
        let copyTask = Task.detached {
            try LocalFileOperations.copy(
                sourceDirectory.path,
                into: destinationDirectory.path,
                chunkHandler: { pause.pauseFirstChunk() }
            )
        }
        XCTAssertEqual(pause.entered.wait(timeout: .now() + 5), .success)
        copyTask.cancel()
        pause.release.signal()
        do {
            _ = try await copyTask.value
            XCTFail("递归目录复制应响应取消。")
        } catch is CancellationError {
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destinationDirectory.path).isEmpty)

        let copiedTree = try LocalFileOperations.copy(sourceDirectory.path, into: destinationDirectory.path)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: copiedTree).sorted(),
            ["large-0.bin", "large-1.bin", "large-2.bin"]
        )

        let linkTarget = sandbox.appendingPathComponent("link-target.txt")
        try Data("original target".utf8).write(to: linkTarget)
        let linkSource = sandbox.appendingPathComponent("source-link")
        try FileManager.default.createSymbolicLink(atPath: linkSource.path, withDestinationPath: linkTarget.path)
        let copiedLink = try LocalFileOperations.copy(linkSource.path, into: destinationDirectory.path)
        let copiedAttributes = try FileManager.default.attributesOfItem(atPath: copiedLink)
        XCTAssertEqual(copiedAttributes[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: copiedLink), linkTarget.path)
        XCTAssertEqual(try Data(contentsOf: linkTarget), Data("original target".utf8))
    }

    func testCancellationCleanupFailureReportsResidualTargetPath() async throws {
        let source = sandbox.appendingPathComponent("cleanup-source.bin")
        try Data(repeating: 0x43, count: 2 * 1_048_576).write(to: source)
        let destination = sandbox.appendingPathComponent("cleanup-copy.bin")
        let pause = CopyPause()
        let remover = ThrowingRemover()
        let task = Task.detached {
            try LocalFileOperations.copy(
                source.path,
                to: destination.path,
                chunkHandler: { pause.pauseFirstChunk() },
                removeItem: { try remover.remove($0) }
            )
        }

        XCTAssertEqual(pause.entered.wait(timeout: .now() + 5), .success)
        task.cancel()
        pause.release.signal()
        do {
            _ = try await task.value
            XCTFail("清理失败必须作为显式错误返回。")
        } catch let error as FileOperationError {
            guard case let .cleanupFailed(path, _) = error else {
                return XCTFail("应报告残留目标清理失败，而不是 \(error)")
            }
            XCTAssertEqual(path, destination.path)
            XCTAssertTrue(error.localizedDescription.contains(destination.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    private func setExtendedAttribute(_ name: String, value: Data, at url: URL) throws {
        let result = url.path.withCString { path in
            name.withCString { attribute in
                value.withUnsafeBytes { bytes in
                    setxattr(path, attribute, bytes.baseAddress, value.count, 0, 0)
                }
            }
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func extendedAttribute(_ name: String, at url: URL) throws -> Data {
        let length = url.path.withCString { path in
            name.withCString { attribute in
                getxattr(path, attribute, nil, 0, 0, 0)
            }
        }
        guard length >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var value = Data(count: length)
        let copiedLength = value.withUnsafeMutableBytes { bytes in
            url.path.withCString { path in
                name.withCString { attribute in
                    getxattr(path, attribute, bytes.baseAddress, bytes.count, 0, 0)
                }
            }
        }
        guard copiedLength == length else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return value
    }

    private func setTestACL(at url: URL) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", "everyone allow read", url.path]
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return try aclEntries(at: url)
        } catch {
            return nil
        }
    }

    private func aclEntries(at url: URL) throws -> [String] {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ls")
        process.arguments = ["-lde", url.path]
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw FileOperationError.unsupported("无法读取 ACL：\(url.path)")
        }
        let listing = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return listing
            .split(separator: "\n")
            .dropFirst()
            .map(String.init)
    }

    private final class ThrowingRemover: @unchecked Sendable {
        func remove(_ path: String) throws {
            throw NSError(domain: "FileOperationsTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "injected removal failure at \(path)"
            ])
        }
    }

    private final class CopyPause: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var paused = false

        func pauseFirstChunk() {
            lock.lock()
            let shouldPause = !paused
            paused = true
            lock.unlock()
            guard shouldPause else { return }
            entered.signal()
            release.wait()
        }

        func block() {
            release.wait()
        }

        func waitUntilEntered() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    self.entered.wait()
                    continuation.resume()
                }
            }
        }
    }

    func testTextHeuristicsSeparateBinaryFromUTF8() {
        XCTAssertTrue(FileTextHeuristics.isProbablyText(Data("hello 终端".utf8)))
        XCTAssertFalse(FileTextHeuristics.isProbablyText(Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x0D])))
        XCTAssertFalse(FileTextHeuristics.isProbablyText(Data([0xFF, 0xFE, 0xFD])))
    }

    func testWorkspaceFileServiceUsesLocalTargetWhenHostIsNil() async throws {
        let file = sandbox.appendingPathComponent("远端.txt").path

        try await WorkspaceFileService.writeText("内容", host: nil, path: file)
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), "内容")

        let renamed = try await WorkspaceFileService.rename(host: nil, path: file, to: "本地.txt")
        XCTAssertEqual((renamed as NSString).lastPathComponent, "本地.txt")

        try await WorkspaceFileService.remove(host: nil, path: renamed, isDirectory: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed))
    }

    func testRemotePathJoinKeepsSingleSlash() {
        XCTAssertEqual(SFTPService.joined("/home/user", "notes.txt"), "/home/user/notes.txt")
        XCTAssertEqual(SFTPService.joined("/", "notes.txt"), "/notes.txt")
        XCTAssertEqual(SFTPService.joined("~", "notes.txt"), "~/notes.txt")
    }

    func testSFTPConnectionArgumentsIncludeProxyJumpAndBracketIPv6() throws {
        let host = SSHHost(
            name: "NAS",
            address: "2001:db8::2",
            username: "admin",
            jumpHost: "ops@bastion:2222"
        )

        let arguments = try SFTPService.connectionArguments(for: host)

        XCTAssertTrue(arguments.contains("-J"))
        XCTAssertTrue(arguments.contains("ops@bastion:2222"))
        XCTAssertEqual(arguments.last, "admin@[2001:db8::2]")
        XCTAssertFalse(arguments.contains("-L"))
        XCTAssertFalse(arguments.contains("ServerAliveInterval=30"))
    }

    func testSFTPPasswordPromptStopsAfterOneJumpHostAttempt() throws {
        let jumpPasswordHost = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            authentication: .password,
            jumpHost: "ops@bastion"
        )
        XCTAssertTrue(SFTPPasswordPromptPolicy.shouldPrompt(
            host: jumpPasswordHost,
            sessionPassword: nil,
            hasSubmittedPassword: false
        ))
        XCTAssertFalse(SFTPPasswordPromptPolicy.shouldPrompt(
            host: jumpPasswordHost,
            sessionPassword: nil,
            hasSubmittedPassword: true
        ))
        XCTAssertTrue(SFTPPasswordPromptPolicy.canManuallyRequestPassword(
            for: jumpPasswordHost,
            hasSubmittedPassword: false
        ))
        XCTAssertFalse(SFTPPasswordPromptPolicy.canManuallyRequestPassword(
            for: jumpPasswordHost,
            hasSubmittedPassword: true
        ))

        let failureMessage = try XCTUnwrap(
            SFTPPasswordPromptPolicy.authenticationFailureMessage(for: jumpPasswordHost)
        )
        XCTAssertTrue(failureMessage.contains("SSH Agent"))
        XCTAssertTrue(failureMessage.contains("私钥"))
        XCTAssertTrue(failureMessage.contains("外部 SSH 配置"))

        let directPasswordHost = SSHHost(
            name: "Direct",
            address: "nas.internal",
            username: "admin",
            authentication: .password
        )
        XCTAssertTrue(SFTPPasswordPromptPolicy.shouldPrompt(
            host: directPasswordHost,
            sessionPassword: nil,
            hasSubmittedPassword: true
        ))
        XCTAssertTrue(SFTPPasswordPromptPolicy.canManuallyRequestPassword(
            for: directPasswordHost,
            hasSubmittedPassword: true
        ))

        let agentHost = SSHHost(
            name: "Agent",
            address: "nas.internal",
            username: "admin",
            authentication: .agent,
            jumpHost: "ops@bastion"
        )
        let keyHost = SSHHost(
            name: "Key",
            address: "nas.internal",
            username: "admin",
            authentication: .privateKey,
            privateKeyPath: "~/.ssh/id_ed25519",
            jumpHost: "ops@bastion"
        )
        XCTAssertFalse(SFTPPasswordPromptPolicy.shouldPrompt(
            host: agentHost,
            sessionPassword: nil,
            hasSubmittedPassword: false
        ))
        XCTAssertFalse(SFTPPasswordPromptPolicy.shouldPrompt(
            host: keyHost,
            sessionPassword: nil,
            hasSubmittedPassword: false
        ))
        XCTAssertNil(SFTPPasswordPromptPolicy.authenticationFailureMessage(for: agentHost))
        XCTAssertNil(SFTPPasswordPromptPolicy.authenticationFailureMessage(for: keyHost))
        XCTAssertTrue(try SFTPService.connectionArguments(for: agentHost)
            .contains("-oPreferredAuthentications=publickey"))
        XCTAssertTrue(try SFTPService.connectionArguments(for: keyHost).contains("-i"))
    }

    func testSFTPAuthenticationFailureMapsToStructuredErrorAndPromptState() throws {
        let jumpPasswordHost = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            authentication: .password,
            jumpHost: "ops@bastion"
        )
        let jumpFailure = try XCTUnwrap(
            SFTPService.authenticationFailure(for: jumpPasswordHost, output: "Permission denied")
        )
        guard case .authentication(let jumpMessage) = jumpFailure else {
            XCTFail("Permission denied 应保留为结构化认证失败")
            return
        }
        XCTAssertTrue(jumpMessage.contains("远端拒绝认证"))

        let jumpState = try XCTUnwrap(SFTPPasswordPromptPolicy.authenticationFailureState(
            for: jumpFailure,
            host: jumpPasswordHost,
            hasSubmittedPassword: false
        ))
        XCTAssertNil(jumpState.sessionPassword)
        XCTAssertTrue(jumpState.hasSubmittedPassword)
        XCTAssertFalse(jumpState.showPasswordPrompt)
        XCTAssertNil(jumpState.passwordMessage)
        XCTAssertEqual(jumpState.errorMessage, SFTPPasswordPromptPolicy.jumpHostCredentialMessage)
        XCTAssertFalse(SFTPPasswordPromptPolicy.shouldPrompt(
            host: jumpPasswordHost,
            sessionPassword: jumpState.sessionPassword,
            hasSubmittedPassword: jumpState.hasSubmittedPassword
        ))
        XCTAssertFalse(SFTPPasswordPromptPolicy.canManuallyRequestPassword(
            for: jumpPasswordHost,
            hasSubmittedPassword: jumpState.hasSubmittedPassword
        ))

        let directPasswordHost = SSHHost(
            name: "Direct",
            address: "nas.internal",
            username: "admin",
            authentication: .password
        )
        let directFailure = try XCTUnwrap(
            SFTPService.authenticationFailure(for: directPasswordHost, output: "Permission denied")
        )
        let directState = try XCTUnwrap(SFTPPasswordPromptPolicy.authenticationFailureState(
            for: directFailure,
            host: directPasswordHost,
            hasSubmittedPassword: true
        ))
        XCTAssertNil(directState.sessionPassword)
        XCTAssertTrue(directState.hasSubmittedPassword)
        XCTAssertTrue(directState.showPasswordPrompt)
        XCTAssertTrue(directState.passwordMessage?.contains("重新输入密码") == true)
        XCTAssertNil(directState.errorMessage)
        XCTAssertTrue(SFTPPasswordPromptPolicy.shouldPrompt(
            host: directPasswordHost,
            sessionPassword: directState.sessionPassword,
            hasSubmittedPassword: directState.hasSubmittedPassword
        ))
        XCTAssertTrue(SFTPPasswordPromptPolicy.canManuallyRequestPassword(
            for: directPasswordHost,
            hasSubmittedPassword: directState.hasSubmittedPassword
        ))
    }

    func testSFTPProxyJumpEnvironmentKeepsTargetPasswordIsolated() {
        let askpassEnvironment = [
            "SSH_ASKPASS": "/tmp/test-askpass",
            "SSH_ASKPASS_REQUIRE": "force",
            "DISPLAY": "SwiftTerminal",
            "SWIFTTERMINAL_SSH_PASSWORD_FILE": "/tmp/target-password",
            "SWIFTTERMINAL_TEST_SECRET": "target-password"
        ]
        let jumpPasswordHost = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            authentication: .password,
            password: "target-password",
            jumpHost: "ops@bastion"
        )
        let jumpEnvironment = SFTPService.connectionEnvironment(
            for: jumpPasswordHost,
            inheritedAgentSocket: "/tmp/ssh-agent.sock",
            askpassEnvironment: askpassEnvironment
        )

        XCTAssertEqual(jumpEnvironment["SSH_AUTH_SOCK"], "/tmp/ssh-agent.sock")
        XCTAssertNil(jumpEnvironment["SSH_ASKPASS"])
        XCTAssertNil(jumpEnvironment["SSH_ASKPASS_REQUIRE"])
        XCTAssertNil(jumpEnvironment["SWIFTTERMINAL_SSH_PASSWORD_FILE"])
        XCTAssertFalse(jumpEnvironment.values.contains("target-password"))

        let directHost = SSHHost(
            name: "Direct",
            address: "nas.internal",
            username: "admin",
            authentication: .password,
            password: "target-password"
        )
        let directEnvironment = SFTPService.connectionEnvironment(
            for: directHost,
            inheritedAgentSocket: nil,
            askpassEnvironment: askpassEnvironment
        )
        XCTAssertEqual(directEnvironment["SSH_ASKPASS"], "/tmp/test-askpass")
        XCTAssertEqual(
            directEnvironment["SWIFTTERMINAL_SSH_PASSWORD_FILE"],
            "/tmp/target-password"
        )
    }
}
