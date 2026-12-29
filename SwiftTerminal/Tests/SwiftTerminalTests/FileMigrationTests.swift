import Foundation
import Testing
@testable import SwiftTerminal

struct FileMigrationTests {
    // OpenSSH direct mode exercises real SFTP commands against a throwaway
    // filesystem without a network connection, sshd or account credentials.
    private static func run(_ host: SSHHost, _ commands: String) throws -> String {
        try run(commands, in: nil)
    }

    private static func run(_ commands: String, in home: URL?) throws -> String {
        let client = Process()
        client.currentDirectoryURL = home
        client.executableURL = URL(fileURLWithPath: "/usr/bin/sftp")
        client.arguments = ["-oBatchMode=no", "-b", "-", "-D", "/usr/libexec/sftp-server"]
        let input = Pipe(), output = Pipe()
        client.standardInput = input
        client.standardOutput = output
        client.standardError = output
        try client.run()
        try input.fileHandleForWriting.write(contentsOf: Data(commands.utf8))
        try input.fileHandleForWriting.close()
        let transcript = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        client.waitUntilExit()
        guard client.terminationStatus == 0 else { throw FileOperationError.unsupported(transcript) }
        return transcript
    }

    private let first = SSHHost(name: "First", address: "one.example", username: "fixture")
    private let second = SSHHost(name: "Second", address: "two.example", username: "fixture")
    private let transport = SFTPTransfer(batch: Self.run)

    private func folder(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private actor Calls {
        var commands: [String] = []
        func record(_ command: String) { commands.append(command) }
    }

    @Test func concurrentHomeTransfersShareOneListingAndKeepUniqueNames() async throws {
        try await SFTPTransfer.withStagingDirectory(in: FileManager.default.temporaryDirectory) { root in
            let home = try folder(root, "home")
            let dest = try folder(home, "saved")
            let source = root.appendingPathComponent("item.txt")
            try Data("data".utf8).write(to: source)
            try Data("existing".utf8).write(to: dest.appendingPathComponent("item.txt"))
            let calls = Calls()
            let shared = SFTPTransfer { _, command in
                await calls.record(command)
                return try Self.run(command, in: home)
            }
            async let one = shared.upload(host: first, localPath: source.path, directory: "~/saved")
            async let two = shared.upload(host: first, localPath: source.path, directory: "~/saved")
            let saved = try await [one, two].sorted()
            #expect(saved == ["~/saved/item 2.txt", "~/saved/item 3.txt"])
            let result = try await shared.download(host: first, path: saved[0], to: root.appendingPathComponent("copy").path)
            #expect(try Data(contentsOf: URL(fileURLWithPath: result)) == Data("data".utf8))
            let commands = await calls.commands
            #expect(commands.count == 4)
            #expect(commands.filter { $0.contains("ls -1a") }.count == 1)
            #expect(!commands.contains { $0.contains("pwd") })
            #expect(try SFTPService.commandPath("~") == ".")
            #expect(try SFTPService.commandPath("~/folder") == "./folder")
            #expect(try SFTPService.commandPath("/etc") == "/etc")
        }
    }

    @Test func failedBatchRefreshesNamesBeforeRetry() async throws {
        try await SFTPTransfer.withStagingDirectory(in: FileManager.default.temporaryDirectory) { root in
            let dest = try folder(root, "remote")
            let source = root.appendingPathComponent("item.txt")
            try Data("data".utf8).write(to: source)
            let calls = Calls()
            let shared = SFTPTransfer { host, command in
                await calls.record(command)
                if command.hasPrefix("put "), await calls.commands.count == 2 { throw CancellationError() }
                return try Self.run(host, command)
            }
            await #expect(throws: CancellationError.self) {
                try await shared.upload(host: first, localPath: source.path, directory: dest.path)
            }
            let saved = try await shared.upload(host: first, localPath: source.path, directory: dest.path)
            #expect(saved == dest.appendingPathComponent("item.txt").path)
            #expect(await calls.commands.filter { $0.contains("ls -1a") }.count == 2)
        }
    }

    @Test func endToEndAcrossHostsAndLocalDisk() async throws {
        try await SFTPTransfer.withStagingDirectory(in: FileManager.default.temporaryDirectory) { root in
            let a = try folder(root, "remote A")
            let b = try folder(root, "remote B")
            let original = root.appendingPathComponent(#"文件 *?[1] \ "a".bin"#)
            let data = Data([0, 1, 2, 255])
            try data.write(to: original)
            try Data("existing".utf8).write(to: a.appendingPathComponent(original.lastPathComponent))
            let uploaded = try await WorkspaceFileService.transfer(sourceHost: nil, path: original.path,
                destinationHost: first, directory: a.path, transport: transport)
            #expect(uploaded.hasSuffix(" 2.bin"))
            #expect(try Data(contentsOf: a.appendingPathComponent(original.lastPathComponent)) == Data("existing".utf8))
            let remoteCopy = try await WorkspaceFileService.transfer(sourceHost: first, path: uploaded,
                destinationHost: second, directory: b.path, transport: transport)
            let downloaded = try await WorkspaceFileService.transfer(sourceHost: second, path: remoteCopy,
                destinationHost: nil, directory: a.path, transport: transport)
            #expect(downloaded != uploaded)
            for path in [uploaded, remoteCopy, downloaded, original.path] {
                #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == data)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: b.path).count == 1)
        }
    }

    @Test func folderTransferIncludesDotfilesAndEmptyDirectories() async throws {
        try await SFTPTransfer.withStagingDirectory(in: FileManager.default.temporaryDirectory) { root in
            let source = try folder(root, "原始文件夹")
            _ = try folder(source, "empty")
            try Data("abc".utf8).write(to: source.appendingPathComponent(".hidden"))
            let dest = try folder(root, "destination")
            let saved = try await WorkspaceFileService.transfer(sourceHost: first, path: source.path,
                destinationHost: second, directory: dest.path, transport: transport)
            #expect(try FileManager.default.contentsOfDirectory(atPath: saved).sorted() == [".hidden", "empty"])
            #expect(try FileManager.default.contentsOfDirectory(atPath: source.path).count == 2)
        }
    }

    @Test func refusesNestedCopiesAndRegularFileDestinations() async throws {
        try await SFTPTransfer.withStagingDirectory(in: FileManager.default.temporaryDirectory) { root in
            let child = try folder(root, "child")
            let file = root.appendingPathComponent("data")
            try Data("abc".utf8).write(to: file)
            await #expect(throws: Error.self) {
                try await WorkspaceFileService.transfer(sourceHost: nil, path: root.path,
                    destinationHost: nil, directory: child.path)
            }
            await #expect(throws: Error.self) {
                try await WorkspaceFileService.transfer(sourceHost: nil, path: file.path,
                    destinationHost: first, directory: file.path, transport: transport)
            }
            await #expect(throws: Error.self) {
                try await WorkspaceFileService.transfer(sourceHost: first, path: root.appendingPathComponent("missing").path,
                    destinationHost: nil, directory: child.path, transport: transport)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: child.path).isEmpty)
        }
    }

    @Test func fileAppearingDuringUploadCannotBeReplaced() async throws {
        try await SFTPTransfer.withStagingDirectory(in: FileManager.default.temporaryDirectory) { root in
            let dest = try folder(root, "remote")
            let source = root.appendingPathComponent("file.txt")
            let target = dest.appendingPathComponent("file.txt")
            try Data("new".utf8).write(to: source)
            let racing = SFTPTransfer { host, command in
                if command.hasPrefix("put ") {
                    try Data("existing".utf8).write(to: target)
                }
                return try Self.run(host, command)
            }
            await #expect(throws: Error.self) {
                try await WorkspaceFileService.transfer(sourceHost: nil, path: source.path,
                    destinationHost: first, directory: dest.path, transport: racing)
            }
            #expect(try Data(contentsOf: target) == Data("existing".utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: dest.path) == ["file.txt"])
        }
    }

    @Test func cancelledFolderCleansOnlyItsOwnPaths() async throws {
        try await SFTPTransfer.withStagingDirectory(in: FileManager.default.temporaryDirectory) { root in
            let source = try folder(root, "source")
            let dest = try folder(root, "remote")
            let file = try folder(source, "sub").appendingPathComponent("file*")
            try Data("abc".utf8).write(to: file)
            let cancelled = SFTPTransfer { host, command in
                let output = try Self.run(host, command)
                if command.hasPrefix("put -R") { throw CancellationError() }
                return output
            }
            await #expect(throws: CancellationError.self) {
                try await WorkspaceFileService.transfer(sourceHost: nil, path: source.path,
                    destinationHost: first, directory: dest.path, transport: cancelled)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: dest.path).isEmpty)
            #expect(try Data(contentsOf: file) == Data("abc".utf8))
        }
    }
}
