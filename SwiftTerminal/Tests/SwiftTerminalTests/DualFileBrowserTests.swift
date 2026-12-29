import Foundation
import XCTest
@testable import SwiftTerminal

final class DualFileBrowserTests: XCTestCase {
    @MainActor
    func testBatchCompletionAdvancesScheduledRefresh() async throws {
        let events = FileDirectoryRefresh(delay: .milliseconds(20), maximumWait: .seconds(3))
        var refreshes = 0
        events.schedule(waitForBatch: true) { refreshes += 1 }
        try await Task.sleep(for: .milliseconds(75))
        XCTAssertTrue(events.isScheduled)
        XCTAssertEqual(refreshes, 0)
        events.schedule { refreshes += 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(refreshes, 1)
        XCTAssertFalse(events.isScheduled)
    }

    @MainActor
    func testBurstCoalescesAndExplicitRefreshConsumesPendingWork() async throws {
        let events = FileDirectoryRefresh(delay: .milliseconds(25))
        var refreshes = 0
        for _ in 0..<100 {
            events.schedule { refreshes += 1 }
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(refreshes, 1)
        XCTAssertTrue(events.pending)
        events.schedule { refreshes += 1 }
        events.consume()
        try await Task.sleep(for: .milliseconds(75))
        XCTAssertFalse(events.pending)
        XCTAssertEqual(refreshes, 1)
    }

    @MainActor
    func testLocalChangesFollowOnlyTheCurrentFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let events = FileDirectoryRefresh(delay: .milliseconds(30))
        defer {
            events.stop()
            try? FileManager.default.removeItem(at: root)
        }
        var staleCount = 0
        var currentCount = 0
        events.watch(first.path) { staleCount += 1 }
        events.schedule { staleCount += 1 }
        events.stop()
        events.watch(second.path) { currentCount += 1 }
        try Data().write(to: first.appendingPathComponent("ignore"))
        try Data().write(to: second.appendingPathComponent("new"))
        let deadline = ContinuousClock.now + .seconds(3)
        while currentCount == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(currentCount, 1)
        XCTAssertEqual(staleCount, 0)
        events.stop()
        XCTAssertFalse(events.pending)
    }

    func testTransferDirectoryKeepsRemoteHomeOnTheRemoteHost() throws {
        XCTAssertEqual(try TransferDirectory.normalized("~/资料", remote: true), "~/资料")
        XCTAssertEqual(try TransferDirectory.normalized("~", remote: false),
                       FileManager.default.homeDirectoryForCurrentUser.path)
        XCTAssertEqual(try TransferDirectory.normalized("/data/with spaces", remote: true), "/data/with spaces")
        for invalid in ["", "../data", "~other", "/tmp/x\nquit", "/tmp/\0"] {
            XCTAssertThrowsError(try TransferDirectory.normalized(invalid, remote: true))
        }
    }

    func testDestinationOnlyUsesTheSuccessfullyListedDirectory() {
        let host = SSHHost(name: "A", address: "a.invalid", username: "user")
        func destination(_ draft: String, loaded: Bool = true, busy: Bool = false) -> FileBrowserDestination? {
            .ready(host: host, path: "~/资料", draft: draft, loaded: loaded, busy: busy)
        }
        XCTAssertNil(destination("/other"))
        XCTAssertNil(destination("~/资料", loaded: false))
        XCTAssertNil(destination("~/资料", busy: true))
        XCTAssertEqual(destination("~/资料"), FileBrowserDestination(host: host, directory: "~/资料"))
    }
}
