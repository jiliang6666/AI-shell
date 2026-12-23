import SwiftUI

enum FileTransferDirection: String, Sendable {
    case upload
    case download

    var title: String {
        switch self {
        case .upload: "上传"
        case .download: "下载"
        }
    }

    var symbol: String {
        switch self {
        case .upload: "arrow.up.circle.fill"
        case .download: "arrow.down.circle.fill"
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
    let targetName: String
    var state: FileTransferState
    var detail: String?
    var startedAt: Date?
    var finishedAt: Date?
}

private enum FileTransferSource: Sendable {
    case upload(host: SSHHost?, localPath: String, directory: String, smb: SMBFileContext?)
    case download(host: SSHHost?, path: String, localPath: String, smb: SMBFileContext?)
}

private struct PendingFileTransfer: Sendable {
    let id: UUID
    let source: FileTransferSource
}

@MainActor
final class FileTransferCenter: ObservableObject {
    static let shared = FileTransferCenter()

    @Published private(set) var jobs: [FileTransferJob] = []

    private var pending: [PendingFileTransfer] = []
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

    var activeCount: Int {
        jobs.filter { !$0.state.isFinished }.count
    }

    var hasFinishedJobs: Bool {
        jobs.contains { $0.state.isFinished }
    }

    @discardableResult
    func enqueueUpload(
        host: SSHHost?,
        localPaths: [String],
        directory: String,
        smb: SMBFileContext?,
        targetName: String
    ) -> Int {
        var added = 0
        for localPath in localPaths {
            let fileName = URL(fileURLWithPath: localPath).lastPathComponent
            add(
                job: FileTransferJob(
                    id: UUID(),
                    direction: .upload,
                    fileName: fileName,
                    targetName: targetName,
                    state: .queued,
                    detail: directory
                ),
                source: .upload(host: host, localPath: localPath, directory: directory, smb: smb)
            )
            added += 1
        }
        return added
    }

    @discardableResult
    func enqueueDownload(
        host: SSHHost?,
        path: String,
        localPath: String,
        smb: SMBFileContext?,
        targetName: String
    ) -> UUID {
        let id = UUID()
        let fileName = URL(fileURLWithPath: path).lastPathComponent
        add(
            job: FileTransferJob(
                id: id,
                direction: .download,
                fileName: fileName.isEmpty ? path : fileName,
                targetName: targetName,
                state: .queued,
                detail: localPath
            ),
            source: .download(host: host, path: path, localPath: localPath, smb: smb)
        )
        return id
    }

    func cancel(id: UUID) {
        if let index = pending.firstIndex(where: { $0.id == id }) {
            pending.remove(at: index)
            update(id) {
                $0.state = .cancelled
                $0.detail = "已从队列移除。"
                $0.finishedAt = Date()
            }
            return
        }
        guard activeJobID == id else { return }
        update(id) { $0.detail = "正在取消…" }
        activeTask?.cancel()
    }

    func clearFinished() {
        jobs.removeAll { $0.state.isFinished }
    }

    private func add(job: FileTransferJob, source: FileTransferSource) {
        jobs.insert(job, at: 0)
        pending.append(PendingFileTransfer(id: job.id, source: source))
        trimFinishedJobs()
        startNextIfNeeded()
    }

    private func trimFinishedJobs() {
        guard jobs.count > maximumJobCount else { return }
        let unfinished = jobs.filter { !$0.state.isFinished }.count
        var remaining = max(0, maximumJobCount - unfinished)
        jobs = jobs.filter { job in
            if job.state.isFinished {
                guard remaining > 0 else { return false }
                remaining -= 1
            }
            return true
        }
    }

    private func startNextIfNeeded() {
        guard activeTask == nil, !pending.isEmpty else { return }
        let next = pending.removeFirst()
        guard jobs.contains(where: { $0.id == next.id }) else {
            startNextIfNeeded()
            return
        }
        update(next.id) {
            $0.state = .running
            $0.startedAt = Date()
            $0.detail = "准备连接…"
        }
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
            let result: String
            let localCopy: Bool
            switch transfer.source {
            case let .upload(host, localPath, directory, smb):
                localCopy = host == nil
                let saved = try await WorkspaceFileService.upload(
                    host: host,
                    localPaths: [localPath],
                    directory: directory,
                    smb: smb,
                    copyChunkHandler: copyChunkHandler,
                    copyMetadataHandler: copyMetadataHandler,
                    copyRemoveItem: copyRemoveItem
                )
                result = saved.first ?? localPath
            case let .download(host, path, localPath, smb):
                localCopy = host == nil
                result = try await WorkspaceFileService.download(
                    host: host,
                    path: path,
                    to: localPath,
                    smb: smb,
                    copyChunkHandler: copyChunkHandler,
                    copyMetadataHandler: copyMetadataHandler,
                    copyRemoveItem: copyRemoveItem
                )
            }
            if localCopy {
                localCopyCommitHandler?(transfer.id)
            }
            if !localCopy {
                try Task.checkCancellation()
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
        update(id) {
            $0.state = state
            $0.detail = detail
            $0.finishedAt = Date()
        }
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        NotificationCenter.default.post(name: .fileTransferFinished, object: id)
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

    private func update(_ id: UUID, _ change: (inout FileTransferJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        change(&jobs[index])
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

            if center.jobs.isEmpty {
                ContentUnavailableView(
                    "没有传输任务",
                    systemImage: "arrow.up.arrow.down.circle",
                    description: Text("从文件页上传或下载文件后，任务会继续在后台运行。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(center.jobs) { job in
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
                Text(job.targetName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let detail = job.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(job.state == .failed ? .orange : .secondary)
                        .lineLimit(2)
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
                }
            }
        }
        .padding(.vertical, 4)
    }
}
