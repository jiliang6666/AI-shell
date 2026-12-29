import Combine
import SwiftUI

enum FileTransferDirection: String, Sendable {
    case upload
    case download
    case copy
    case relay

    var title: String {
        switch self {
        case .upload: "上传"
        case .download: "下载"
        case .copy: "复制"
        case .relay: "SSH 互传"
        }
    }

    var symbol: String {
        switch self {
        case .upload: "arrow.up.circle.fill"
        case .download: "arrow.down.circle.fill"
        case .copy: "doc.on.doc.fill"
        case .relay: "arrow.left.arrow.right.circle.fill"
        }
    }
}

enum FileTransferState: Equatable, Sendable {
    case queued
    case running
    case completed
    case failed
    case cancelled

    var title: String {
        switch self {
        case .queued: "等待中"
        case .running: "传输中"
        case .completed: "已完成"
        case .failed: "失败"
        case .cancelled: "已取消"
        }
    }

    var isFinished: Bool {
        switch self {
        case .completed, .failed, .cancelled: true
        case .queued, .running: false
        }
    }
}

struct FileTransferJob: Identifiable, Sendable {
    let id: UUID
    let direction: FileTransferDirection
    let fileName: String
    let sourceName: String
    let sourcePath: String
    let targetName: String
    let targetPath: String
    let isLocalDestination: Bool
    var destinationHostID: UUID?
    var targetIsDirectory = true
    var batchID: UUID?
    var state: FileTransferState
    var detail: String?
    var startedAt: Date?
    var finishedAt: Date?

    var localResult: URL? {
        guard isLocalDestination, state == .completed, let detail else { return nil }
        return URL(fileURLWithPath: detail)
    }

    func matchesDestination(hostID: UUID?, directory: String) -> Bool {
        guard hostID == destinationHostID else { return false }
        // Do not expand a remote "~" using the Mac's home directory.
        func normalized(_ path: String) -> String {
            let parts = path.split(separator: "/").filter { $0 != "." }
            return (path.hasPrefix("/") ? "/" : "") + parts.joined(separator: "/")
        }
        let current = normalized(directory)
        let requested = targetIsDirectory ? targetPath : (targetPath as NSString).deletingLastPathComponent
        if normalized(requested) == current { return true }
        // SFTP may report an absolute destination for a home-relative request.
        guard state == .completed, let detail else { return false }
        return normalized((detail as NSString).deletingLastPathComponent) == current
    }
}

private enum FileTransferSource: Sendable {
    case transfer(sourceHost: SSHHost?, path: String, destinationHost: SSHHost?, directory: String, transport: SFTPTransfer)
    case upload(host: SSHHost?, localPath: String, directory: String, smb: SMBFileContext?, transport: SFTPTransfer)
    case download(host: SSHHost?, path: String, localPath: String, smb: SMBFileContext?)
}

private struct PendingFileTransfer: Sendable {
    let id: UUID
    let source: FileTransferSource
}

@MainActor
final class FileTransferCenter: ObservableObject {
    static let shared = FileTransferCenter()

    @Published private(set) var activeCount = 0
    // Preserve insertion order for both the FIFO executor and the newest-first UI.
    // Cancelled work drops its credentials immediately, leaving only an ID to skip.
    private var order: [UUID] = []
    private var nextIndex = 0
    private var records: [UUID: FileTransferJob] = [:]
    private var pending: [UUID: FileTransferSource] = [:]
    private var remainingByBatch: [UUID: Int] = [:]
    private var finishedIDs: [UUID] = []
    private var activeTask: Task<Void, Never>?
    private var activeJobID: UUID?
    private let maximumJobCount = 60
    private let copyChunkHandler: (@Sendable () throws -> Void)?
    private let copyMetadataHandler: (@Sendable () throws -> Void)?
    private let copyRemoveItem: (@Sendable (String) throws -> Void)?
    private let localCopyCommitHandler: ((UUID) -> Void)?
    private let sendsCompletionNotifications: Bool

    init(
        copyChunkHandler: (@Sendable () throws -> Void)? = nil,
        copyMetadataHandler: (@Sendable () throws -> Void)? = nil,
        copyRemoveItem: (@Sendable (String) throws -> Void)? = nil,
        localCopyCommitHandler: ((UUID) -> Void)? = nil,
        sendsCompletionNotifications: Bool = true
    ) {
        self.copyChunkHandler = copyChunkHandler
        self.copyMetadataHandler = copyMetadataHandler
        self.copyRemoveItem = copyRemoveItem
        self.localCopyCommitHandler = localCopyCommitHandler
        self.sendsCompletionNotifications = sendsCompletionNotifications
    }

    var jobs: [FileTransferJob] { order.reversed().compactMap { records[$0] } }
    func job(id: UUID) -> FileTransferJob? { records[id] }
    var hasFinishedJobs: Bool { !finishedIDs.isEmpty }

    @discardableResult
    func enqueueTransfer(
        sourceHost: SSHHost?,
        paths: [String],
        destinationHost: SSHHost?,
        directory: String
    ) -> Set<UUID> {
        guard !paths.isEmpty else { return [] }
        activeCount += paths.count
        let batchID = UUID()
        remainingByBatch[batchID] = paths.count
        let transport = SFTPTransfer()
        let direction: FileTransferDirection = switch (sourceHost, destinationHost) {
        case (nil, nil): .copy
        case (nil, _): .upload
        case (_, nil): .download
        case (_, _): .relay
        }
        func label(_ host: SSHHost?) -> String {
            guard let host else { return "本机" }
            return "\(host.displayName) (\(host.endpoint))"
        }
        // Only pending work holds the credentials. History retains display strings.
        let sourceName = label(sourceHost)
        let targetName = label(destinationHost)
        var ids = Set<UUID>(minimumCapacity: paths.count)
        for path in paths {
            let id = UUID()
            ids.insert(id)
            add(
                job: FileTransferJob(
                    id: id,
                    direction: direction,
                    fileName: (path as NSString).lastPathComponent,
                    sourceName: sourceName,
                    sourcePath: path,
                    targetName: targetName,
                    targetPath: directory,
                    isLocalDestination: destinationHost == nil,
                    destinationHostID: destinationHost?.id,
                    batchID: batchID,
                    state: .queued
                ),
                source: .transfer(sourceHost: sourceHost, path: path, destinationHost: destinationHost,
                                  directory: directory, transport: transport)
            )
        }
        startNextIfNeeded()
        return ids
    }

    @discardableResult
    func enqueueUpload(
        host: SSHHost?,
        localPaths: [String],
        directory: String,
        smb: SMBFileContext?,
        targetName: String
    ) -> Int {
        guard !localPaths.isEmpty else { return 0 }
        activeCount += localPaths.count
        let batchID = UUID()
        remainingByBatch[batchID] = localPaths.count
        let transport = SFTPTransfer()
        for localPath in localPaths {
            let fileName = URL(fileURLWithPath: localPath).lastPathComponent
            add(
                job: FileTransferJob(
                    id: UUID(),
                    direction: .upload,
                    fileName: fileName,
                    sourceName: "本机",
                    sourcePath: localPath,
                    targetName: targetName,
                    targetPath: directory,
                    isLocalDestination: host == nil && smb == nil,
                    destinationHostID: host?.id,
                    batchID: batchID,
                    state: .queued,
                    detail: directory
                ),
                source: .upload(host: host, localPath: localPath, directory: directory, smb: smb, transport: transport)
            )
        }
        startNextIfNeeded()
        return localPaths.count
    }

    @discardableResult
    func enqueueDownload(
        host: SSHHost?,
        path: String,
        localPath: String,
        smb: SMBFileContext?,
        targetName: String
    ) -> UUID {
        activeCount += 1
        let id = UUID()
        let fileName = URL(fileURLWithPath: path).lastPathComponent
        add(
            job: FileTransferJob(
                id: id,
                direction: .download,
                fileName: fileName.isEmpty ? path : fileName,
                sourceName: targetName,
                sourcePath: path,
                targetName: "本机",
                targetPath: localPath,
                isLocalDestination: true,
                targetIsDirectory: false,
                state: .queued,
                detail: localPath
            ),
            source: .download(host: host, path: path, localPath: localPath, smb: smb)
        )
        startNextIfNeeded()
        return id
    }

    func cancel(id: UUID) {
        if pending.removeValue(forKey: id) != nil {
            finish(id, state: .cancelled, detail: "已从队列移除。")
            return
        }
        guard activeJobID == id, records[id]?.state == .running else { return }
        objectWillChange.send()
        records[id]?.detail = "正在取消…"
        activeTask?.cancel()
    }

    func clearFinished() {
        guard hasFinishedJobs else { return }
        objectWillChange.send()
        for id in finishedIDs { records[id] = nil }
        finishedIDs.removeAll()
        compactOrder()
    }

    private func add(job: FileTransferJob, source: FileTransferSource) {
        order.append(job.id)
        records[job.id] = job
        pending[job.id] = source
    }

    private func compactOrder() {
        nextIndex = order.prefix(nextIndex).reduce(0) { $0 + (records[$1] == nil ? 0 : 1) }
        order.removeAll { records[$0] == nil }
    }

    private func startNextIfNeeded() {
        guard activeTask == nil, !pending.isEmpty else { return }
        while nextIndex < order.count {
            let id = order[nextIndex]
            nextIndex += 1
            guard let source = pending.removeValue(forKey: id) else { continue }
            start(PendingFileTransfer(id: id, source: source))
            return
        }
    }

    private func start(_ next: PendingFileTransfer) {
        objectWillChange.send()
        records[next.id]?.state = .running
        records[next.id]?.startedAt = Date()
        records[next.id]?.detail = nil
        activeJobID = next.id
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.run(next)
            self.activeTask = nil
            self.activeJobID = nil
            self.startNextIfNeeded()
        }
    }

    private func run(_ transfer: PendingFileTransfer) async {
        do {
            try Task.checkCancellation()
            let result: String
            switch transfer.source {
            case let .transfer(sourceHost, path, destinationHost, directory, transport):
                result = try await WorkspaceFileService.transfer(
                    sourceHost: sourceHost, path: path, destinationHost: destinationHost,
                    directory: directory, transport: transport
                )
                if sourceHost == nil && destinationHost == nil { localCopyCommitHandler?(transfer.id) }
            case let .upload(host, localPath, directory, smb, transport):
                let saved = try await WorkspaceFileService.upload(
                    host: host,
                    localPaths: [localPath],
                    directory: directory,
                    smb: smb,
                    copyChunkHandler: copyChunkHandler,
                    copyMetadataHandler: copyMetadataHandler,
                    copyRemoveItem: copyRemoveItem,
                    transport: transport
                )
                result = saved.first ?? localPath
                if host == nil { localCopyCommitHandler?(transfer.id) }
            case let .download(host, path, localPath, smb):
                result = try await WorkspaceFileService.download(
                    host: host,
                    path: path,
                    to: localPath,
                    smb: smb,
                    copyChunkHandler: copyChunkHandler,
                    copyMetadataHandler: copyMetadataHandler,
                    copyRemoveItem: copyRemoveItem
                )
                if host == nil { localCopyCommitHandler?(transfer.id) }
            }
            finish(transfer.id, state: .completed, detail: result)
        } catch is CancellationError {
            finish(transfer.id, state: .cancelled, detail: "传输已取消。")
        } catch let error as FileOperationError {
            if case .cleanupFailed = error {
                finish(transfer.id, state: .failed, detail: error.localizedDescription)
            } else if Task.isCancelled {
                finish(transfer.id, state: .cancelled, detail: "传输已取消。")
            } else {
                finish(transfer.id, state: .failed, detail: error.localizedDescription)
            }
        } catch {
            if Task.isCancelled {
                finish(transfer.id, state: .cancelled, detail: "传输已取消。")
            } else {
                finish(transfer.id, state: .failed, detail: error.localizedDescription)
            }
        }
    }

    private func finish(_ id: UUID, state: FileTransferState, detail: String) {
        guard var job = records[id], !job.state.isFinished else { return }
        activeCount -= 1
        job.state = state
        job.detail = detail
        job.finishedAt = Date()
        records[id] = job
        finishedIDs.append(id)
        if finishedIDs.count > maximumJobCount {
            records[finishedIDs.removeFirst()] = nil
            // Amortize compaction across many completions, never dropping pending work.
            if order.count > 2 * records.count { compactOrder() }
        }
        var hasMore = false
        if let batchID = job.batchID, let remaining = remainingByBatch[batchID] {
            hasMore = remaining > 1
            remainingByBatch[batchID] = hasMore ? remaining - 1 : nil
        }
        NotificationCenter.default.post(
            name: .fileTransferFinished, object: id, userInfo: ["job": job, "hasMore": hasMore]
        )
        switch state {
        case .completed:
            if sendsCompletionNotifications {
                CompletionNotifier.shared.notify(
                    title: "\(job.direction.title)完成",
                    body: "\(job.fileName) → \(job.targetName)",
                    identifier: "transfer-\(id.uuidString)"
                )
            }
        case .failed:
            if sendsCompletionNotifications {
                CompletionNotifier.shared.notify(
                    title: "\(job.direction.title)失败",
                    body: "\(job.fileName) → \(job.targetName)：\(detail)",
                    identifier: "transfer-\(id.uuidString)"
                )
            }
        case .queued, .running, .cancelled:
            break
        }
    }

}

struct FileTransferQueueView: View {
    @ObservedObject var center = FileTransferCenter.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("传输队列", systemImage: "arrow.up.arrow.down.circle")
                    .font(.headline)
                Spacer()
                if center.hasFinishedJobs {
                    Button("清空已完成") { center.clearFinished() }
                        .controlSize(.small)
                }
                Button("关闭") { dismiss() }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()

            let jobs = center.jobs
            if jobs.isEmpty {
                ContentUnavailableView(
                    "没有传输任务",
                    systemImage: "arrow.up.arrow.down.circle",
                    description: Text("从文件页发起传输后，可以在这里查看进度和结果。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(jobs) { job in
                    row(job)
                        .listRowSeparator(.visible)
                }
                .listStyle(.inset)
            }
        }
        .frame(width: 560, height: 420)
    }

    private func row(_ job: FileTransferJob) -> some View {
        HStack(spacing: 10) {
            Image(systemName: job.direction.symbol)
                .font(.system(size: 18))
                .foregroundStyle(job.state == .failed ? .orange : .blue)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(job.fileName).font(.body.weight(.medium)).lineLimit(1)
                    Text(job.direction.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                routeLine(symbol: "arrow.up.right", name: job.sourceName, path: job.sourcePath)
                routeLine(symbol: "arrow.down.right", name: job.targetName,
                          path: job.state == .completed ? job.detail ?? job.targetPath : job.targetPath)
                if job.state != .completed && job.state != .queued, let detail = job.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(job.state == .failed ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                HStack(spacing: 5) {
                    if job.state == .running {
                        ProgressView().controlSize(.mini)
                    }
                    Text(job.state.title)
                        .font(.caption)
                        .foregroundStyle(job.state == .failed ? .orange : .secondary)
                }
                if !job.state.isFinished {
                    Button("取消") { center.cancel(id: job.id) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                } else if let url = job.localResult {
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func routeLine(symbol: String, name: String, path: String) -> some View {
        Label("\(name) · \(path)", systemImage: symbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .help("\(name) · \(path)")
    }
}

/// Keep counts independently from the bounded queue history for large batches.
struct FileTransferBatch {
    var pending = Set<UUID>()
    var completed = 0
    var failed = 0
    var cancelled = 0

    mutating func record(_ job: FileTransferJob) -> String? {
        guard job.state.isFinished, pending.remove(job.id) != nil else { return nil }
        switch job.state {
        case .completed: completed += 1
        case .failed: failed += 1
        case .cancelled: cancelled += 1
        case .queued, .running: return nil
        }
        if completed == 1 && pending.isEmpty && failed + cancelled == 0 {
            return "已传输至 \(job.targetName) · \(job.detail ?? job.targetPath)"
        }
        var parts = ["已完成 \(completed) 项"]
        if !pending.isEmpty { parts.append("剩余 \(pending.count) 项") }
        if failed > 0 { parts.append("失败 \(failed) 项，详见传输队列") }
        if cancelled > 0 { parts.append("已取消 \(cancelled) 项") }
        return parts.joined(separator: " · ")
    }
}
