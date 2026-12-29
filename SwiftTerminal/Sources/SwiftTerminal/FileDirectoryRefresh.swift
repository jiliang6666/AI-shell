import Darwin
import Foundation

@MainActor
final class FileDirectoryRefresh {
    private var timer: Task<Void, Never>?
    private var firstEvent: ContinuousClock.Instant?
    private var watcher: DispatchSourceFileSystemObject?
    private var watchID = UUID()
    private let delay: Duration
    private let maximumWait: Duration
    private(set) var pending = false
    var isScheduled: Bool { timer != nil }

    init(delay: Duration = .milliseconds(350), maximumWait: Duration = .seconds(2)) {
        self.delay = delay
        self.maximumWait = maximumWait
    }

    func schedule(waitForBatch: Bool = false, _ action: @escaping @MainActor () -> Void) {
        let now = ContinuousClock.now
        let start = firstEvent ?? now
        firstEvent = start
        let deadline = waitForBatch ? start + maximumWait : min(now + delay, start + maximumWait)
        if deadline <= now, timer != nil { return }
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.timer = nil
            self.firstEvent = nil
            self.pending = true
            action()
        }
    }

    func consume() {
        timer?.cancel()
        timer = nil
        firstEvent = nil
        pending = false
    }

    func watch(_ path: String, onChange: @escaping @MainActor () -> Void) {
        stopWatching()
        let descriptor = open(path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let token = watchID
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .revoke], queue: .main
        )
        source.setCancelHandler { close(descriptor) }
        source.setEventHandler { [weak self] in
            guard let self, self.watchID == token else { return }
            self.schedule(onChange)
        }
        watcher = source
        source.resume()
    }

    private func stopWatching() {
        watchID = UUID()
        watcher?.cancel()
        watcher = nil
    }

    func stop() {
        consume()
        stopWatching()
    }
}
