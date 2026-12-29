import Combine
import Foundation
import XCTest
@testable import SwiftTerminal

final class FileTransferCenterTests: XCTestCase {
    @MainActor
    func testLargeBatchRetainsAllPendingWorkAndEmitsExactlyOneEventPerJob() async throws {
        let center = FileTransferCenter(sendsCompletionNotifications: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = (0..<240).map { root.appendingPathComponent("file-\($0)").path }
        let remaining = paths.enumerated().filter { $0.offset.isMultiple(of: 40) }.map(\.element)
        for path in remaining { try Data(path.utf8).write(to: URL(fileURLWithPath: path)) }
        let ids = center.enqueueTransfer(sourceHost: nil, paths: paths, destinationHost: nil, directory: destination.path)
        var events = [FileTransferJob]()
        let observer = NotificationCenter.default.publisher(for: .fileTransferFinished).sink { note in
            guard let id = note.object as? UUID, ids.contains(id),
                  let job = note.userInfo?["job"] as? FileTransferJob else { return }
            XCTAssertEqual(job.id, id)
            XCTAssertEqual(center.job(id: id)?.state, job.state)
            events.append(job)
        }
        defer { observer.cancel() }
        XCTAssertEqual(center.activeCount, paths.count)
        for job in center.jobs where !remaining.contains(job.sourcePath) {
            center.cancel(id: job.id)
            center.cancel(id: job.id)
        }
        XCTAssertEqual(center.activeCount, remaining.count)
        XCTAssertEqual(center.jobs.filter { $0.state == .cancelled }.count, 60)
        XCTAssertEqual(center.jobs.filter { $0.state == .running }.count, 1)
        try await waitForQueue(center)
        XCTAssertEqual(events.count, paths.count)
        XCTAssertEqual(Set(events.map(\.id)), ids)
        XCTAssertEqual(events.filter { $0.state == .completed }.map(\.sourcePath), remaining)
        XCTAssertEqual(center.jobs.count, 60)
        XCTAssertEqual(center.jobs.filter { $0.state == .completed }.count, remaining.count)
    }

    @MainActor
    func testDestinationMatchesRequestedAndResolvedDirectoryOnlyForTargetHost() async throws {
        let center = FileTransferCenter(sendsCompletionNotifications: false)
        let host = SSHHost(name: "test", address: "test.invalid", username: "test")
        center.enqueueUpload(host: host, localPaths: ["/tmp/source"], directory: "~/dir/", smb: nil, targetName: "test")
        let id = center.enqueueDownload(host: host, path: "/dir/file", localPath: "/tmp/out/file",
                                        smb: nil, targetName: "test")
        center.enqueueTransfer(sourceHost: host, paths: ["~/file"], destinationHost: nil, directory: "/tmp/dir")
        let queued = center.jobs
        for job in queued { center.cancel(id: job.id) }
        try await waitForQueue(center)

        var upload = try XCTUnwrap(queued.last)
        XCTAssertTrue(upload.matchesDestination(hostID: host.id, directory: "~/dir"))
        XCTAssertFalse(upload.matchesDestination(hostID: nil, directory: "~/dir"))
        XCTAssertFalse(upload.matchesDestination(hostID: UUID(), directory: "~/dir"))
        upload.state = .completed
        upload.detail = "/home/test/dir/source 2"
        XCTAssertTrue(upload.matchesDestination(hostID: host.id, directory: "/home/test/dir/"))
        XCTAssertFalse(upload.matchesDestination(hostID: host.id, directory: "/home/test"))
        let download = try XCTUnwrap(center.job(id: id))
        XCTAssertTrue(download.matchesDestination(hostID: nil, directory: "/tmp/out"))
        XCTAssertFalse(download.matchesDestination(hostID: host.id, directory: "/tmp/out"))
        XCTAssertFalse(download.matchesDestination(hostID: nil, directory: "/tmp/out/file"))
        let transfer = try XCTUnwrap(queued.first)
        XCTAssertTrue(transfer.matchesDestination(hostID: nil, directory: "/tmp/dir/"))
        XCTAssertFalse(transfer.matchesDestination(hostID: nil, directory: "/tmp"))
    }

    @MainActor
    private func waitForQueue(_ center: FileTransferCenter) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while center.activeCount > 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(center.activeCount, 0)
    }

    @MainActor
    func testBatchContinuesAfterFailureAndIndividualCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("output")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("文件 A.txt")
        let skipped = root.appendingPathComponent("skip.txt")
        let payload = Data("test".utf8)
        try payload.write(to: source)
        try payload.write(to: skipped)

        let center = FileTransferCenter(sendsCompletionNotifications: false)
        let ids = center.enqueueTransfer(
            sourceHost: nil,
            paths: [root.appendingPathComponent("missing").path, skipped.path, source.path],
            destinationHost: nil,
            directory: destination.path
        )
        XCTAssertEqual(ids, Set(center.jobs.map(\.id)))
        XCTAssertEqual(ids.count, 3)
        let skippedID = try XCTUnwrap(center.jobs.first { $0.sourcePath == skipped.path }?.id)
        center.cancel(id: skippedID)
        try await waitForQueue(center)

        let failed = try XCTUnwrap(center.jobs.first { $0.fileName == "missing" })
        XCTAssertEqual(failed.state, .failed)
        XCTAssertFalse(failed.detail?.isEmpty ?? true)
        XCTAssertNil(failed.localResult)
        XCTAssertEqual(center.jobs.first { $0.id == skippedID }?.state, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("skip.txt").path))
        let copied = try XCTUnwrap(center.jobs.first { $0.sourcePath == source.path })
        XCTAssertEqual(copied.direction, .copy)
        XCTAssertEqual(copied.state, .completed)
        let saved = try XCTUnwrap(copied.localResult)
        XCTAssertEqual(saved.path, destination.appendingPathComponent(source.lastPathComponent).path)
        XCTAssertEqual(try Data(contentsOf: saved), payload)
        XCTAssertEqual(try Data(contentsOf: source), payload)
        var batch = FileTransferBatch(pending: ids)
        XCTAssertNotNil(batch.record(failed))
        XCTAssertNil(batch.record(failed))
        let cancelled = try XCTUnwrap(center.jobs.first { $0.id == skippedID })
        XCTAssertNotNil(batch.record(cancelled))
        XCTAssertNotNil(batch.record(copied))
        XCTAssertTrue(batch.pending.isEmpty)
        XCTAssertEqual(batch.completed, 1)
        XCTAssertEqual(batch.failed, 1)
        XCTAssertEqual(batch.cancelled, 1)
        center.clearFinished()
        XCTAssertTrue(center.jobs.isEmpty)
    }

    @MainActor
    func testCopiesSelectedFolderAndFileToOppositePaneWithoutOverwriting() async throws {
        let center = FileTransferCenter(sendsCompletionNotifications: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = root.appendingPathComponent("对侧")
        let folder = root.appendingPathComponent("示例文件夹")
        let source = root.appendingPathComponent("说明.txt")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let data = Data("new".utf8)
        let original = Data("original".utf8)
        try data.write(to: folder.appendingPathComponent("test.txt"))
        try data.write(to: source)
        try original.write(to: destination.appendingPathComponent("说明.txt"))
        let ids = center.enqueueTransfer(sourceHost: nil, paths: [source.path, folder.path],
                                         destinationHost: nil, directory: destination.path)
        try await waitForQueue(center)
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(center.jobs.allSatisfy { $0.state == .completed })
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("说明.txt")), original)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("说明 2.txt")), data)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("示例文件夹/test.txt")), data)
        XCTAssertEqual(try Data(contentsOf: source), data)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("test.txt")), data)
    }

    @MainActor
    func testRemoteRoutesCanBeCancelledBeforeStartingWithoutExposingPasswords() async throws {
        let center = FileTransferCenter(sendsCompletionNotifications: false)
        let first = SSHHost(name: "SSH", address: "a.invalid", username: "a", password: "fixture-a-secret")
        let second = SSHHost(name: "SSH", address: "b.invalid", username: "b", password: "fixture-b-secret")
        // Keep the main actor until all jobs are cancelled so none can open a transport.
        center.enqueueTransfer(sourceHost: first, paths: ["~/file"], destinationHost: second, directory: "/data")
        center.enqueueTransfer(sourceHost: nil, paths: ["/local"], destinationHost: second, directory: "/data")
        center.enqueueTransfer(sourceHost: first, paths: ["~/file"], destinationHost: nil, directory: "/local")
        for job in center.jobs { center.cancel(id: job.id) }
        try await waitForQueue(center)

        XCTAssertEqual(center.jobs.map(\.direction), [.download, .upload, .relay])
        XCTAssertTrue(center.jobs.allSatisfy { $0.state == .cancelled && $0.localResult == nil })
        let relay = try XCTUnwrap(center.jobs.last)
        XCTAssertTrue(relay.sourceName.contains(first.endpoint))
        XCTAssertTrue(relay.targetName.contains(second.endpoint))
        XCTAssertEqual(relay.sourcePath, "~/file")
        XCTAssertEqual(relay.targetPath, "/data")
        let history = String(reflecting: center.jobs)
        XCTAssertFalse(history.contains(first.password))
        XCTAssertFalse(history.contains(second.password))
    }
}
