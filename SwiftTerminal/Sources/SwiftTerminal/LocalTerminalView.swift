import AppKit
import Darwin
import SwiftTerm
import SwiftUI

/// SwiftTerm pins its own `NSScroller` to the view's trailing edge. When macOS
/// is set to always show scroll bars, that renders as a permanent grey strip
/// inside the terminal, so the scroller is hidden here. Terminal scrolling
/// (trackpad, wheel, ⌥PageUp/⌥PageDown) is not affected.
final class TerminalPaneView: LocalProcessTerminalView {
    private var cursorPreference: TerminalCursorPreference?

    func applyCursorPreference(_ preference: TerminalCursorPreference) {
        if preference == .program, cursorPreference == .program { return }
        cursorPreference = preference
        getTerminal().setCursorStyle(preference.swiftTermStyle ?? .blinkBlock)
    }

    override func showCursor(source: Terminal) {
        super.showCursor(source: source)
        super.cursorStyleChanged(source: source, newStyle: source.options.cursorStyle)
    }

    let proofBox = TerminalProofBox()
    private(set) var connectionGeneration = UUID()
    var remoteWorkingDirectory: String? {
        let prefix = "file://\(connectionGeneration.uuidString.lowercased())"
        guard let report = getTerminal().hostCurrentDirectory, report.hasPrefix(prefix + "/"),
              let path = String(report.dropFirst(prefix.count)).removingPercentEncoding,
              path.utf8.count <= 4096, path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return path
    }
    private var retainedProcessDelegate: TerminalProcessDelegateProxy?
    private var pendingLaunch: (() -> Void)?
    private var sshProgress: SSHConnectionProgress?
    private var sshStateChanged: ((SSHConnectionState) -> Void)?
    private var sshPreparation: Task<Void, Never>?
    private nonisolated(unsafe) var sshRuntimeCredentialFile: URL?
    private(set) var processExitRevision = 0
    private(set) var ptyDataRevision = 0
    private nonisolated(unsafe) var activationObserver: NSObjectProtocol?
    private var aiAutomationDispatched = false
    private var aiCancellationInterruptSent = false
    private var activeAIrunID: UUID?
    private var aiInputColumnsByRow: [Int: Set<Int>] = [:]
    private var aiInputCellCount = 0
    private var aiInputOverflowFromRow: Int?
    private var aiInputEscapeState: UInt8 = 0
    private var aiLastInputWasCarriageReturn = false
    private var awaitingAIOutputStart = false
    private var activeAIOutputStart: (nonce: String, row: Int)?
    private let aiInputCellLimit = 16_384
    #if DEBUG
    private var sshDiagnosticChunks = 0
    private var sshDiagnosticEvents: FileHandle?
    #endif

    func useConnectionGeneration(_ generation: UUID) {
        connectionGeneration = generation
    }

    func prepareSSH(
        _ host: SSHHost,
        environment: [String],
        onState: ((SSHConnectionState) -> Void)?,
        extraOptions: [String] = [],
        resumableSessionName: String? = nil
    ) {
        sshPreparation?.cancel()
        sshPreparation = nil
        cleanupSSHRuntimeCredential()
        sshProgress = SSHConnectionProgress(generation: connectionGeneration, expectsReadyMarker: ["bash", "zsh"].contains(host.remoteShell))
        sshStateChanged = onState
        onState?(.connecting)
        let generation = connectionGeneration
        var options = extraOptions
        #if DEBUG
        let logDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftTerminal-SSHDiagnostics-\(getuid())", isDirectory: true)
        let logFile = logDirectory.appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier)-\(generation.uuidString).log")
        do {
            try SecureFileIO.ensurePrivateDirectory(logDirectory)
            try SecureFileIO.createExclusivePrivateFile(at: logFile, contents: Data())
            let eventsFile = logFile.deletingPathExtension().appendingPathExtension("events.log")
            try SecureFileIO.createExclusivePrivateFile(at: eventsFile, contents: Data())
            sshDiagnosticEvents = try FileHandle(forWritingTo: eventsFile)
            options += ["-vvv", "-E", logFile.path]
            recordSSHDiagnostic("prepared sshLog=\(logFile.lastPathComponent)")
        } catch {
            NSLog("SSH diagnostics unavailable: %@", String(describing: error))
        }
        #endif
        let launchOptions = options
        sshPreparation = Task { [weak self] in
            // Give the navigation and connection indicator a chance to render.
            await Task.yield()
            guard !Task.isCancelled else { return }
            let plan: SSHRemoteLaunch.Plan
            do {
                plan = try await Task.detached(priority: .userInitiated) {
                    try SSHRemoteLaunch.plan(
                    for: host,
                    generation: generation,
                    extraOptions: launchOptions,
                    resumableSessionName: resumableSessionName
                    )
                }.value
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.sshProgress?.fail(.invalidConfiguration)
                self.publishSSHState()
                self.sshPreparation = nil
                return
            }
            guard !Task.isCancelled, let self, self.sshProgress?.state.canRetry == false else {
                if let credential = plan.runtimeCredentialFile {
                    SSHHostStore.deleteRuntimePasswordFile(credential)
                }
                return
            }
            self.sshRuntimeCredentialFile = plan.runtimeCredentialFile
            self.startWhenSized { [weak self] in
                guard let self else { return }
                self.startProcess(executable: "/usr/bin/ssh", args: plan.arguments,
                                  environment: environment + plan.environment, execName: "ssh")
                #if DEBUG
                self.recordSSHDiagnostic("launched pid=\(self.process?.shellPid ?? 0) fd=\(self.process?.childfd ?? -1) running=\(self.process?.running == true)")
                #endif
                if self.process?.running != true {
                    self.cleanupSSHRuntimeCredential()
                    self.sshProgress?.finish()
                    self.publishSSHState()
                }
            }
            self.sshPreparation = nil
        }
    }

    func cancelSSHConnection() {
        guard sshProgress?.state.canCancel == true else { return }
        sshPreparation?.cancel()
        sshPreparation = nil
        pendingLaunch = nil
        cleanupSSHRuntimeCredential()
        sshProgress?.cancel()
        publishSSHState()
        if process?.running == true { terminate() }
    }

    func stopForRemoval() {
        sshPreparation?.cancel()
        sshPreparation = nil
        pendingLaunch = nil
        cleanupSSHRuntimeCredential()
        if let observer = activationObserver {
            NotificationCenter.default.removeObserver(observer)
            activationObserver = nil
        }
        #if DEBUG
        try? sshDiagnosticEvents?.close()
        sshDiagnosticEvents = nil
        #endif
        sshStateChanged = nil
        if process?.running == true { terminate() }
    }

    deinit {
        if let observer = activationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let credential = sshRuntimeCredentialFile {
            SSHHostStore.deleteRuntimePasswordFile(credential)
        }
    }

    private func cleanupSSHRuntimeCredential() {
        guard let credential = sshRuntimeCredentialFile else { return }
        sshRuntimeCredentialFile = nil
        SSHHostStore.deleteRuntimePasswordFile(credential)
    }

    private func publishSSHState() {
        #if DEBUG
        if let state = sshProgress?.state { recordSSHDiagnostic("pane state=\(state.label)") }
        #endif
        if let state = sshProgress?.state { sshStateChanged?(state) }
    }

    /// Debug-only startup metadata; never records terminal contents or credentials.
    func recordSSHDiagnostic(_ event: String) {
        #if DEBUG
        guard let data = "\(Date().timeIntervalSince1970) \(event)\n".data(using: .utf8) else { return }
        try? sshDiagnosticEvents?.write(contentsOf: data)
        #endif
    }

    func receivedTitle(_ title: String) {
        if awaitingAIOutputStart,
           title.hasPrefix("__SWIFTTERMINAL_STARTED="),
           let terminal {
            let nonce = String(title.dropFirst("__SWIFTTERMINAL_STARTED=".count))
            if !nonce.isEmpty {
                activeAIOutputStart = (nonce, absoluteCursorRow(in: terminal))
                awaitingAIOutputStart = false
            }
        }
        #if DEBUG
        if sshProgress != nil { recordSSHDiagnostic("title ready=\(title == "__SWIFTTERMINAL_READY=\(connectionGeneration.uuidString.lowercased())")") }
        #endif
        proofBox.update(title: title)
        if title == "__SWIFTTERMINAL_READY=\(connectionGeneration.uuidString.lowercased())" {
            proofBox.resetPromptState()
            // A fresh prompt is the right moment to undo any OSC 10/11 color
            // override the shell left behind, so the configured palette wins.
            TerminalAppearanceApplier.reassertColors(
                AppPreferences.load().terminalAppearance, to: self)
        }
        let previous = sshProgress?.state
        sshProgress?.receiveTitle(title)
        if previous != sshProgress?.state { publishSSHState() }
    }

    func aiOutputStartRow(for nonce: String) -> Int? {
        guard activeAIOutputStart?.nonce == nonce else { return nil }
        return activeAIOutputStart?.row
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        #if DEBUG
        if sshProgress != nil, sshDiagnosticChunks < 12 {
            sshDiagnosticChunks += 1
            recordSSHDiagnostic("PTY chunk=\(sshDiagnosticChunks) bytes=\(slice.count)")
        }
        #endif
        let previous = sshProgress?.state
        sshProgress?.receive(String(decoding: slice, as: UTF8.self))
        if previous != sshProgress?.state { publishSSHState() }
        super.dataReceived(slice: slice)
        ptyDataRevision += 1
    }

    func startWhenSized(_ launch: @escaping () -> Void) {
        pendingLaunch = launch
        startPendingProcessIfReady()
    }

    private func startPendingProcessIfReady() {
        guard window != nil, frame.width > 0, frame.height > 0,
              let launch = pendingLaunch else { return }
        pendingLaunch = nil
        launch()
    }

    override func setFrameSize(_ newSize: NSSize) {
        // SwiftUI can temporarily lay out restored/background tabs at zero
        // size. Resizing the running PTY to a tiny screen can erase the prompt
        // marks before the tab becomes visible. Keep its last usable size.
        guard newSize.width > 0, newSize.height > 0 else { return }
        super.setFrameSize(newSize)
        startPendingProcessIfReady()
    }

    override func accessibilityPerformPress() -> Bool {
        window?.makeFirstResponder(self) ?? false
    }

    /// True while the AI driver is writing into the PTY, so its command echo
    /// is not mistaken for human typing.
    var aiDispatchInFlight = false

    /// True while a terminal-initiated send (device-attribute responses, focus
    /// reports, semantic click sequences) is being forwarded. Prompt
    /// frameworks like p10k query the terminal and read responses after the
    /// prompt appears; focus changes report too. None of that is human typing.
    var forwardingTerminalInitiatedSend = false

    func sendAIDispatch(_ data: ArraySlice<UInt8>) {
        aiDispatchInFlight = true
        defer { aiDispatchInFlight = false }
        terminal.sendUserInput(data)
    }

    func prepareAIAutomation(runID: UUID? = nil) {
        activeAIrunID = runID ?? UUID()
        aiAutomationDispatched = false
        aiCancellationInterruptSent = false
        clearAIInputExclusions()
        awaitingAIOutputStart = false
        activeAIOutputStart = nil
        aiInputEscapeState = 0
        aiLastInputWasCarriageReturn = false
    }

    func markAIAutomationDispatched(runID: UUID? = nil) {
        guard isActiveAIAutomation(runID: runID) else { return }
        aiAutomationDispatched = true
        aiCancellationInterruptSent = false
        awaitingAIOutputStart = true
        activeAIOutputStart = nil
    }

    func finishAIAutomation(runID: UUID? = nil) {
        guard isActiveAIAutomation(runID: runID) else { return }
        aiAutomationDispatched = false
        aiCancellationInterruptSent = false
        activeAIrunID = nil
        clearAIInputExclusions()
        aiInputEscapeState = 0
        aiLastInputWasCarriageReturn = false
        awaitingAIOutputStart = false
        activeAIOutputStart = nil
    }

    @discardableResult
    func interruptAIAutomation(runID: UUID? = nil) -> Bool {
        guard isActiveAIAutomation(runID: runID),
              aiAutomationDispatched, !aiCancellationInterruptSent else { return false }
        aiCancellationInterruptSent = true
        sendAIDispatch([TerminalCommandDriver.interruptByte][...])
        return true
    }

    @discardableResult
    func retryInterruptAIAutomation(runID: UUID? = nil) -> Bool {
        guard isActiveAIAutomation(runID: runID), aiAutomationDispatched else { return false }
        aiCancellationInterruptSent = true
        sendAIDispatch([TerminalCommandDriver.interruptByte][...])
        return true
    }

    func aiUserInputExclusions() -> TerminalInputExclusions {
        TerminalInputExclusions(
            columnsByAbsoluteRow: aiInputColumnsByRow,
            overflowFromRow: aiInputOverflowFromRow
        )
    }

    private func isActiveAIAutomation(runID: UUID?) -> Bool {
        guard let activeAIrunID else { return false }
        return runID == nil || runID == activeAIrunID
    }

    private func absoluteCursorRow(in terminal: Terminal) -> Int {
        let retainedRowsBeforeScreen = max(
            0, TerminalRunReading.lineCount(terminal) - terminal.getDims().rows)
        return terminal.buffer.totalLinesTrimmed
            + retainedRowsBeforeScreen
            + terminal.getCursorLocation().y
    }

    private func clearAIInputExclusions() {
        aiInputColumnsByRow.removeAll(keepingCapacity: true)
        aiInputCellCount = 0
        aiInputOverflowFromRow = nil
    }

    private func recordAIUserInput(
        _ data: ArraySlice<UInt8>,
        startingAt row: Int,
        column startColumn: Int,
        terminalColumns: Int
    ) {
        guard terminalColumns > 0 else { return }
        var currentRow = row
        var currentColumn = min(max(0, startColumn), terminalColumns - 1)
        for byte in data {
            if aiInputEscapeState != 0 {
                switch aiInputEscapeState {
                case 1:
                    aiInputEscapeState = byte == 0x5B ? 2 : 0
                case 2:
                    if (0x40...0x7E).contains(byte) {
                        switch byte {
                        case 0x41: currentRow = max(0, currentRow - 1)
                        case 0x42: currentRow += 1
                        case 0x43: currentColumn = min(terminalColumns - 1, currentColumn + 1)
                        case 0x44: currentColumn = max(0, currentColumn - 1)
                        case 0x48: currentColumn = 0
                        case 0x46: currentColumn = terminalColumns - 1
                        default: break
                        }
                        aiInputEscapeState = 0
                    }
                default:
                    aiInputEscapeState = 0
                }
                aiLastInputWasCarriageReturn = false
                continue
            }
            if byte == 0x1B {
                recordAIInputRow(currentRow, columns: terminalColumns)
                aiInputEscapeState = 1
                aiLastInputWasCarriageReturn = false
                continue
            }
            if byte == 0x0D {
                recordAIInputCell(
                    row: currentRow,
                    column: min(currentColumn, terminalColumns - 1))
                currentColumn = 0
                aiLastInputWasCarriageReturn = true
                continue
            }
            if byte == 0x0A {
                if !aiLastInputWasCarriageReturn {
                    currentRow += 1
                }
                currentColumn = 0
                aiLastInputWasCarriageReturn = false
                continue
            }
            aiLastInputWasCarriageReturn = false
            if byte < 0x20 || byte == 0x7F {
                recordAIInputRow(currentRow, columns: terminalColumns)
                if byte == 0x08 || byte == 0x7F {
                    currentColumn = max(0, currentColumn - 1)
                }
                continue
            }
            if currentColumn >= terminalColumns {
                currentRow += 1
                currentColumn = 0
            }
            recordAIInputCell(row: currentRow, column: currentColumn)
            currentColumn += 1
        }
    }

    private func recordAIInputRow(_ row: Int, columns: Int) {
        for column in 0..<columns {
            recordAIInputCell(row: row, column: column)
        }
    }

    private func recordAIInputCell(row: Int, column: Int) {
        guard row >= 0, column >= 0 else { return }
        if aiInputColumnsByRow[row]?.contains(column) == true { return }
        if let overflowRow = aiInputOverflowFromRow {
            aiInputOverflowFromRow = min(overflowRow, row)
            return
        }
        guard aiInputCellCount < aiInputCellLimit else {
            aiInputOverflowFromRow = row
            return
        }
        aiInputColumnsByRow[row, default: []].insert(column)
        aiInputCellCount += 1
    }

    /// Terminal-initiated traffic arrives through the TerminalDelegate hop.
    /// Forward it, but do not count it as typing.
    override func send(source: Terminal, data: ArraySlice<UInt8>) {
        forwardingTerminalInitiatedSend = true
        defer { forwardingTerminalInitiatedSend = false }
        super.send(source: source, data: data)
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if !aiDispatchInFlight, !forwardingTerminalInitiatedSend {
            if activeAIrunID != nil, aiAutomationDispatched, let terminal {
                let cursor = terminal.getCursorLocation()
                recordAIUserInput(
                    data,
                    startingAt: absoluteCursorRow(in: terminal),
                    column: cursor.x,
                    terminalColumns: terminal.getDims().cols
                )
            }
            if data.contains(0x0D) {
                proofBox.markCommandSubmitted(generation: connectionGeneration)
            } else {
                proofBox.markUserTyped()
            }
        }
        super.send(source: source, data: data)
    }

    func installProcessDelegate(onExit: ((Int32?) -> Void)? = nil) {
        let relay = TerminalProcessDelegateProxy(pane: self)
        relay.onExit = onExit
        retainedProcessDelegate = relay
        processDelegate = relay
    }

    override func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        processExitRevision += 1
        #if DEBUG
        if sshProgress != nil { recordSSHDiagnostic("exit=\(exitCode.map(String.init) ?? "nil")") }
        #endif
        sshProgress?.finish()
        publishSSHState()
        cleanupSSHRuntimeCredential()
        super.processTerminated(source, exitCode: exitCode)
    }

    override func layout() {
        super.layout()
        hideScroller()
        // The first prompt must arrive after SwiftUI has given this pane its
        // actual screen dimensions; reflowing an already printed startup
        // prompt can discard its OSC 133 origin, especially in restored tabs.
        startPendingProcessIfReady()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // The system switched light/dark: dynamic colors were baked into the
        // terminal as fixed values, so re-resolve them under the new
        // appearance right away.
        TerminalAppearanceApplier.reassertColors(
            AppPreferences.load().terminalAppearance, to: self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hideScroller()
        startPendingProcessIfReady()
        if window != nil {
            if activationObserver == nil {
                activationObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didBecomeActiveNotification, object: nil,
                    queue: .main
                ) { [weak self] _ in
                    guard let self, self.window != nil else { return }
                    self.reassertAppearanceOnActive()
                }
            }
        } else if let observer = activationObserver {
            NotificationCenter.default.removeObserver(observer)
            activationObserver = nil
        }
    }

    @objc private func reassertAppearanceOnActive() {
        TerminalAppearanceApplier.reassertColors(
            AppPreferences.load().terminalAppearance, to: self)
    }

    private func hideScroller() {
        for subview in subviews where subview is NSScroller && !subview.isHidden {
            subview.isHidden = true
        }
    }
}

@MainActor
final class TerminalProcessDelegateProxy: @preconcurrency LocalProcessTerminalViewDelegate {
    weak var pane: TerminalPaneView?
    var onExit: ((Int32?) -> Void)?

    init(pane: TerminalPaneView) { self.pane = pane }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        pane?.receivedTitle(title)
    }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) { onExit?(exitCode) }
}

final class TerminalProofBox: @unchecked Sendable {
    private let lock = NSLock()
    private var title = ""
    private var completionProofs: [String: TerminalCompletionProof] = [:]
    private var proofOrder: [String] = []
    private var startedEvents: [(sequence: Int, nonce: String)] = []
    private var startSequence = 0
    private var userTypedSincePrompt = false
    private var commandSubmittedSincePrompt = false

    func update(title: String) {
        lock.lock()
        if let proof = TerminalRunReading.completion(fromTitle: title) {
            recordStartedNonce(proof.nonce)
            completionProofs[proof.nonce] = proof
            proofOrder.removeAll { $0 == proof.nonce }
            proofOrder.append(proof.nonce)
            if proofOrder.count > 64 {
                completionProofs.removeValue(forKey: proofOrder.removeFirst())
            }
        } else if title.hasPrefix("__SWIFTTERMINAL_STARTED=") {
            recordStartedNonce(String(title.dropFirst("__SWIFTTERMINAL_STARTED=".count)))
        }
        self.title = title
        lock.unlock()
    }

    private func recordStartedNonce(_ nonce: String) {
        guard !startedEvents.contains(where: { $0.nonce == nonce }) else { return }
        startSequence += 1
        startedEvents.append((sequence: startSequence, nonce: nonce))
        if startedEvents.count > 64 { startedEvents.removeFirst() }
    }

    var latestStartSequence: Int {
        lock.lock()
        defer { lock.unlock() }
        return startSequence
    }

    func startedNonce(after sequence: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return startedEvents.first(where: { $0.sequence > sequence })?.nonce
    }

    var currentTitle: String {
        lock.lock()
        let value = title
        lock.unlock()
        return value
    }

    /// Human typing is the only source of genuinely unsubmitted prompt input;
    /// everything else that lands after the OSC 133 B marker (RPROMPT,
    /// suggestion ghost text, ZLE decorations) is display-only. The pane marks
    /// this when bytes arrive outside an AI dispatch, and the READY title of
    /// each new prompt clears it.
    var hasUserTypedSincePrompt: Bool {
        lock.lock()
        defer { lock.unlock() }
        return userTypedSincePrompt
    }

    var hasSubmittedCommandSincePrompt: Bool {
        lock.lock()
        defer { lock.unlock() }
        return commandSubmittedSincePrompt
    }

    func markUserTyped() {
        lock.lock()
        userTypedSincePrompt = true
        lock.unlock()
    }

    func resetPromptState() {
        lock.lock()
        userTypedSincePrompt = false
        commandSubmittedSincePrompt = false
        lock.unlock()
    }

    /// Enter submits the visible line. Invalidate the old READY title until a
    /// fresh prompt arrives; otherwise a nested shell can inherit both the
    /// stale title and the parent shell's semantic prompt markers.
    func markCommandSubmitted(generation: UUID) {
        lock.lock()
        userTypedSincePrompt = false
        commandSubmittedSincePrompt = true
        let ready = "__SWIFTTERMINAL_READY=\(generation.uuidString.lowercased())"
        if title == ready {
            title = "__SWIFTTERMINAL_BUSY=\(generation.uuidString.lowercased())"
        }
        lock.unlock()
    }

    /// Completion proofs arrive as transient titles between the command's
    /// proof marker and the next prompt hook. Retain a small window so a fast
    /// command cannot overwrite its proof before the driver's next poll.
    func completionProof(matching nonce: String) -> TerminalCompletionProof? {
        lock.lock()
        let proof = completionProofs[nonce]
        lock.unlock()
        return proof
    }

    func hasStarted(nonce: String) -> Bool {
        lock.lock()
        let started = startedEvents.contains(where: { $0.nonce == nonce })
        lock.unlock()
        return started
    }
}

struct LocalTerminalView: NSViewRepresentable {
    let id: UUID
    var sshHost: SSHHost? = nil
    var appearance = TerminalAppearance()
    var workingDirectory: String? = nil
    var preferredWorkingDirectory: String? = nil
    var resumableSessionName: String? = nil
    var stableConnectionGeneration: UUID? = nil
    /// Called once per created terminal view so the workspace can read the
    /// current selection from the visible session, together with the file the
    /// shell writes its exit status to.
    var registerView: ((TerminalPaneView, TerminalProofSource) -> Void)? = nil
    /// Invoked when the shell or SSH process exits.
    var onExit: ((Int32?) -> Void)? = nil
    var onSSHState: ((SSHConnectionState) -> Void)? = nil

    func makeNSView(context: Context) -> TerminalPaneView {
        let terminal = TerminalPaneView(frame: .zero)
        if let stableConnectionGeneration {
            terminal.useConnectionGeneration(stableConnectionGeneration)
        }
        terminal.setAccessibilityElement(true)
        terminal.setAccessibilityRole(.textArea)
        terminal.setAccessibilityLabel("\(sshHost?.displayName ?? "本机")终端")
        terminal.installProcessDelegate(onExit: onExit)
        TerminalAppearanceApplier.apply(appearance, to: terminal)
        let exitStatusFile = Self.exitStatusFile(for: id)
        var proofSource = TerminalProofSource.unavailable(generation: terminal.connectionGeneration)
        try? FileManager.default.removeItem(at: exitStatusFile)
        // SwiftTerm routes unmodified clicks into the active command only when
        // zsh has marked that input using OSC 133. Output and alternate-screen
        // applications retain their normal selection/mouse handling.
        terminal.terminal.semanticPromptClickBehavior = .enabled

        var environment = [
            "TERM=xterm-256color",
            "COLORTERM=truecolor",
            "LANG=en_US.UTF-8"
        ]
        if let sshHost {
            if let agentSocket = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] {
                environment.append("SSH_AUTH_SOCK=\(agentSocket)")
            }
            if ["bash", "zsh"].contains(sshHost.remoteShell) {
                proofSource = .title(generation: terminal.connectionGeneration)
            }
            terminal.prepareSSH(
                sshHost,
                environment: environment,
                onState: onSSHState,
                resumableSessionName: resumableSessionName
            )
        } else {
            let shell = Self.resolvedShell(appearance.shellPath)
            let isZsh = (shell as NSString).lastPathComponent == "zsh"
            if isZsh, let integration = ZshShellIntegration.prepare(generation: terminal.connectionGeneration) {
                environment.append(contentsOf: integration.environment)
                environment.append("SWIFTTERMINAL_EXIT_STATUS_FILE=\(exitStatusFile.path)")
                proofSource = .statusFile(exitStatusFile, generation: terminal.connectionGeneration)
            }
            let launchEnvironment = environment
            let startDirectory = Self.startDirectory(appearance: appearance, fallback: workingDirectory, preferred: preferredWorkingDirectory)
            terminal.startWhenSized { [weak terminal] in
                if let resumableSessionName {
                    terminal?.startProcess(
                        executable: "/bin/sh",
                        args: ["-lc", Self.resumableLaunchCommand(shell: shell, sessionName: resumableSessionName)],
                        environment: launchEnvironment,
                        execName: nil,
                        currentDirectory: startDirectory
                    )
                } else {
                    terminal?.startProcess(executable: shell, args: ["-l"],
                                           environment: launchEnvironment, execName: nil,
                                           currentDirectory: startDirectory)
                }
            }
        }
        registerView?(terminal, proofSource)
        return terminal
    }

    func updateNSView(_ nsView: TerminalPaneView, context: Context) {
        TerminalAppearanceApplier.apply(appearance, to: nsView)
    }

    static func dismantleNSView(_ nsView: TerminalPaneView, coordinator: ()) {
        nsView.stopForRemoval()
    }

    /// Per-session file the shell's prompt hook writes the last exit status to.
    static func exitStatusFile(for id: UUID) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftterminal-exit-status-\(id.uuidString)")
    }

    /// Falls back to the login shell when the configured path is missing or not
    /// executable, so a bad setting can never leave the window without a shell.
    static func resolvedShell(_ path: String) -> String {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard !expanded.isEmpty, FileManager.default.isExecutableFile(atPath: expanded) else { return "/bin/zsh" }
        return expanded
    }

    static func resumableLaunchCommand(shell: String, sessionName: String) -> String {
        let quotedShell = singleQuoted(shell)
        let quotedName = singleQuoted(sessionName)
        return "if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s \(quotedName) \(quotedShell) -l; else exec \(quotedShell) -l; fi"
    }

    private static func singleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func startDirectory(appearance: TerminalAppearance, fallback: String?, preferred: String? = nil) -> String? {
        if let preferred {
            let expanded = (preferred as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue { return expanded }
        }
        let configured = (appearance.startDirectory as NSString).expandingTildeInPath
        guard !appearance.startDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallback }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: configured, isDirectory: &isDirectory), isDirectory.boolValue else {
            return fallback
        }
        return configured
    }
}

/// Keeps weak references to the terminal views so the workspace can read the
/// text the user selected without keeping closed sessions alive.
@MainActor
final class TerminalViewRegistry {
    private final class Entry {
        weak var view: LocalProcessTerminalView?
        var proofSource: TerminalProofSource

        init(_ view: LocalProcessTerminalView, proofSource: TerminalProofSource) {
            self.view = view
            self.proofSource = proofSource
        }
    }

    private var entries: [UUID: Entry] = [:]

    func register(_ pane: TerminalPaneView, proofSource: TerminalProofSource, for id: UUID) {
        var generationSource = proofSource
        switch generationSource {
        case .statusFile(let url, _):
            generationSource = .statusFile(url, generation: pane.connectionGeneration)
        case .title:
            generationSource = .title(generation: pane.connectionGeneration)
        case .unavailable:
            generationSource = .unavailable(generation: pane.connectionGeneration)
        }
        entries[id] = Entry(pane, proofSource: generationSource)
        entries = entries.filter { $0.value.view != nil }
    }

    /// Live terminal and its exit-status file, or nil when the session has no
    /// running view (closed tab, exited shell, …).
    func liveTerminal(for id: UUID) -> (view: TerminalPaneView, proofSource: TerminalProofSource)? {
        guard let entry = entries[id], let view = entry.view as? TerminalPaneView, view.process?.running == true else { return nil }
        return (view, entry.proofSource)
    }

    func view(for id: UUID) -> TerminalPaneView? {
        entries[id]?.view as? TerminalPaneView
    }

    @discardableResult
    func focus(id: UUID, in window: NSWindow) -> Bool {
        guard let view = view(for: id), view.window === window else { return false }
        window.initialFirstResponder = view
        return window.makeFirstResponder(view)
    }

    /// Sends Ctrl+L so the running shell clears the screen and scrollback.
    func clear(id: UUID) {
        entries[id]?.view?.send(data: [UInt8(0x0C)][...])
    }

    func cancelSSHConnection(id: UUID) {
        (entries[id]?.view as? TerminalPaneView)?.cancelSSHConnection()
    }

    func selection(for id: UUID) -> String? {
        guard let value = entries[id]?.view?.getSelection() else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Adds OSC 133 shell markers without editing the user's existing zsh files.
/// The wrapper files live in Application Support and source the user's normal
/// startup files before enabling click-to-position for this app's shell.
enum ZshShellIntegration {
    private static let userZdotdirVariable = "SWIFTTERMINAL_USER_ZDOTDIR"

    static func prepare(
        generation: UUID,
        directory: URL? = nil,
        userStartupDirectory: String? = nil
    ) -> (directory: URL, environment: [String])? {
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser
        let originalZdotdir = userStartupDirectory ?? ProcessInfo.processInfo.environment["ZDOTDIR"] ?? home.path
        let supportRoot = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let integrationDirectory = directory ?? supportRoot
            .appendingPathComponent("SwiftTerminal/ShellIntegration/zsh", isDirectory: true)

        do {
            try fileManager.createDirectory(
                at: integrationDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            let startupFiles = [".zshenv", ".zprofile", ".zshrc", ".zlogin"]
            for file in startupFiles {
                let contents: String
                if file == ".zshenv" {
                    contents = zshenv
                } else {
                    let userStartup = "__swiftterminal_source_user_file \(file)"
                    contents = file == ".zshrc" ? "\(userStartup)\n\(interactiveHooks)" : userStartup + "\n"
                }
                let url = integrationDirectory.appendingPathComponent(file)
                try Data(contents.utf8).write(to: url, options: .atomic)
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }

            return (
                integrationDirectory,
                [
                    "ZDOTDIR=\(integrationDirectory.path)",
                    "SWIFTTERMINAL_INTEGRATION_ZDOTDIR=\(integrationDirectory.path)",
                    "\(userZdotdirVariable)=\(originalZdotdir)",
                    "SWIFTTERMINAL_CONNECTION_GENERATION=\(generation.uuidString.lowercased())"
                ]
            )
        } catch {
            NSLog("SwiftTerminal: could not prepare zsh shell integration: %@", String(describing: error))
            return nil
        }
    }

    private static let zshenv = #"""
# Generated by SwiftTerminal; user startup files are sourced unchanged.
function __swiftterminal_source_user_file() {
  local file="$1"
  local integration_zdotdir="$ZDOTDIR"
  local user_file="$SWIFTTERMINAL_USER_ZDOTDIR/$file"
  if [[ -r "$user_file" ]]; then
    export ZDOTDIR="$SWIFTTERMINAL_USER_ZDOTDIR"
    source "$user_file"
  fi
  export ZDOTDIR="$integration_zdotdir"
}
__swiftterminal_source_user_file .zshenv
export ZDOTDIR="$SWIFTTERMINAL_INTEGRATION_ZDOTDIR"
"""#

    private static let interactiveHooks = TerminalCommandEnvelope.shellHelpers + "\n" + #"""
# OSC 133 lets SwiftTerm distinguish the editable command from output.
if [[ -o interactive ]]; then
  autoload -Uz add-zsh-hook
  __swiftterminal_prompt_start=$'%{\e]133;A;cl=line\a%}'
  __swiftterminal_prompt_end=$'%{\e]133;B\a%}'

  function __swiftterminal_precmd() {
    local exit_status=$?
    if [[ -n "${__SWIFTTERMINAL_NONCE:-}" ]]; then
      __swiftterminal_end "$exit_status"
    fi
    printf '\e]133;D;%d\a' "$exit_status"
    # ZLE line-init runs before its initial prompt redraw. Put the markers
    # inside PROMPT so every redraw classifies the prompt before editable input.
    PROMPT="${PROMPT#"$__swiftterminal_prompt_start"}"
    PROMPT="${PROMPT%"$__swiftterminal_prompt_end"}"
    PROMPT="${__swiftterminal_prompt_start}${PROMPT}${__swiftterminal_prompt_end}"
    if [[ -n "$SWIFTTERMINAL_CONNECTION_GENERATION" ]]; then
      printf '\e]0;__SWIFTTERMINAL_READY=%s\a' "$SWIFTTERMINAL_CONNECTION_GENERATION"
    fi
  }

  function __swiftterminal_preexec() {
    if [[ -n "$SWIFTTERMINAL_CONNECTION_GENERATION" ]]; then
      __swiftterminal_command_sequence=$((__swiftterminal_command_sequence + 1))
      __swiftterminal_begin "${SWIFTTERMINAL_CONNECTION_GENERATION}-${__swiftterminal_command_sequence}"
      printf '\e]0;__SWIFTTERMINAL_BUSY=%s\a' "$SWIFTTERMINAL_CONNECTION_GENERATION"
    else
      printf '\e]133;C\a'
    fi
  }

  typeset -gi __swiftterminal_command_sequence=0
  add-zsh-hook precmd __swiftterminal_precmd
  add-zsh-hook preexec __swiftterminal_preexec
fi
"""#
}

/// Plans a real `/usr/bin/ssh` launch. bash/zsh targets get temporary remote
/// completion hooks (OSC 133 prompt marks plus READY title) written to a
/// remote mktemp directory, so the AI driver can prove command completion
/// without touching any permanent remote startup file. Other shells keep the
/// unavailable proof source, which refuses AI auto-input but never blocks the
/// person typing.
enum SSHRemoteLaunch {
    struct Plan: Sendable {
        let arguments: [String]
        let environment: [String]
        let proofSource: TerminalProofSource
        let runtimeCredentialFile: URL?
    }

    static func plan(
        for host: SSHHost,
        generation: UUID,
        extraOptions: [String] = [],
        resumableSessionName: String? = nil
    ) throws -> Plan {
        var arguments = ["-tt", "-p", String(host.port), "-o", "ConnectTimeout=\(SSHConnectionPolicy.connectTimeout(address: host.address))", "-o", "ConnectionAttempts=1"]
        arguments += extraOptions
        arguments += try host.proxyJumpArgumentsValidated()
        // Keep idle tunnels alive through NAT and short server timeouts.
        arguments += ["-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3"]
        let forwards = host.enabledForwardRules
        if !forwards.isEmpty {
            // A failed forward must be visible instead of silently running a
            // shell without the tunnel the user configured.
            arguments += ["-o", "ExitOnForwardFailure=yes"]
            for rule in forwards {
                if let ruleArguments = rule.arguments { arguments += ruleArguments }
            }
        }
        let target = try host.validatedConnectionTarget(bracketIPv6: false)
        guard SSHHost.isValidRemoteShell(host.remoteShell) else {
            throw SSHHostConfigurationError.invalidConnectionTarget("远端 shell 名称或路径无效。")
        }
        var environment: [String] = []
        var runtimeCredentialFile: URL?
        if host.authentication == .password {
            arguments += ["-o", "PreferredAuthentications=password,keyboard-interactive", "-o", "PubkeyAuthentication=no"]
            if host.savePassword, SSHHostStore.canUseAutomaticAskpass(for: host),
               let askpass = try? SSHHostStore.runtimeAskpassConfiguration(for: host, generation: generation) {
                environment.append(contentsOf: askpass.environment)
                environment.append("SWIFTTERMINAL_SSH_INTERACTIVE=1")
                runtimeCredentialFile = askpass.credentialFile
            }
        } else if host.authentication == .privateKey {
            arguments += ["-i", (host.privateKeyPath as NSString).expandingTildeInPath]
        }
        arguments.append("--")
        arguments.append(target)

        switch host.remoteShell {
        case "bash", "zsh":
            arguments.append(remoteCommand(
                shell: host.remoteShell,
                generation: generation,
                resumableSessionName: resumableSessionName
            ))
            return Plan(arguments: arguments, environment: environment,
                proofSource: .title(generation: generation), runtimeCredentialFile: runtimeCredentialFile)
        default:
            if !host.remoteShell.isEmpty {
                arguments.append("exec \(singleQuoted(host.remoteShell))")
            }
            return Plan(arguments: arguments, environment: environment,
                proofSource: .unavailable(generation: generation), runtimeCredentialFile: runtimeCredentialFile)
        }
    }

    /// Internal so PTY tests can run the real remote command locally.
    static func remoteCommand(
        shell: String,
        generation: UUID,
        resumableSessionName: String? = nil,
        zshPath: String = "/bin/zsh"
    ) -> String {
        let generationID = generation.uuidString.lowercased()
        let reportDirectory = """
        case "$PWD" in
          *[[:cntrl:]]*) printf '\\033]7;unknown\\a' ;;
          *)
            __swiftterminal_dir=${PWD//\\%/%25}
            printf '\\033]7;file://%s%s\\a' "$SWIFTTERMINAL_CONNECTION_GENERATION" "$__swiftterminal_dir"
            unset __swiftterminal_dir ;;
        esac
        """
        if shell == "zsh" {
            // zsh registers hooks through a temporary ZDOTDIR rc file.
            let hooks = """
            [[ -r "$HOME/.zshrc" ]] && source "$HOME/.zshrc"
            \(TerminalCommandEnvelope.shellHelpers)
            autoload -Uz add-zsh-hook
            __swiftterminal_prompt_start=$'%{\\e]133;A;cl=line\\a%}'
            __swiftterminal_prompt_end=$'%{\\e]133;B\\a%}'
            __swiftterminal_precmd() {
              local st=$?
              printf '\\e]133;D;%d\\a' "$st"
              \(reportDirectory)
              PROMPT="${PROMPT#"$__swiftterminal_prompt_start"}"
              PROMPT="${PROMPT%"$__swiftterminal_prompt_end"}"
              PROMPT="${__swiftterminal_prompt_start}${PROMPT}${__swiftterminal_prompt_end}"
              printf '\\e]0;__SWIFTTERMINAL_READY=%s\\a' "$SWIFTTERMINAL_CONNECTION_GENERATION"
            }
            __swiftterminal_preexec() { printf '\\e]133;C\\a'; printf '\\e]0;__SWIFTTERMINAL_BUSY=%s\\a' "$SWIFTTERMINAL_CONNECTION_GENERATION"; }
            [[ -o interactive ]] && add-zsh-hook precmd __swiftterminal_precmd && add-zsh-hook preexec __swiftterminal_preexec
            """
            let encoded = Data(hooks.utf8).base64EncodedString()
            let quotedZshPath = singleQuoted(zshPath)
            let bootstrap = "__d=$(mktemp -d \"${TMPDIR:-/tmp}/swiftterminal-ssh-XXXXXX\") || exit 127; trap 'rm -rf \"$__d\"' EXIT; trap 'rm -rf \"$__d\"; exit 129' HUP; trap 'rm -rf \"$__d\"; exit 130' INT; trap 'rm -rf \"$__d\"; exit 143' TERM; if ! printf %s \(encoded) | (base64 -d 2>/dev/null || base64 -D) > \"$__d/.zshrc\"; then exit 127; fi; ZDOTDIR=\"$__d\" \(quotedZshPath) -i; __st=$?; exit $__st"
            if let resumableSessionName {
                let name = singleQuoted(resumableSessionName)
                let tmuxCommand = "/bin/sh -c \(singleQuoted(bootstrap))"
                return "export SWIFTTERMINAL_CONNECTION_GENERATION='\(generationID)'; if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s \(name) \(singleQuoted(tmuxCommand)); fi; \(bootstrap)"
            }
            return "export SWIFTTERMINAL_CONNECTION_GENERATION='\(generationID)'; \(bootstrap)"
        }
        // bash needs no remote files at all: PROMPT_COMMAND is set inline,
        // removing every remote dependency (mktemp, base64, writable $HOME).
        // Interactive bash still sources the user's own ~/.bashrc, and the
        // outer command is plain POSIX sh for Synology/busybox login shells.
        // Readline redraws PS1 when a restored tab gets its visible dimensions.
        // Marking only PROMPT_COMMAND loses the active origin during that redraw.
        let promptCommand = "__st=$?\nif ! declare -F __swiftterminal_begin >/dev/null; then\n" + TerminalCommandEnvelope.shellHelpers + "\nfi\n" + #"""
        printf '\033]133;D;%d\a' "$__st"
        \#(reportDirectory)
        __swiftterminal_prompt_start='\[\e]133;A;cl=line\a\]'
        __swiftterminal_prompt_end='\[\e]133;B\a\]'
        PS1="${PS1#"$__swiftterminal_prompt_start"}"
        PS1="${PS1%"$__swiftterminal_prompt_end"}"
        PS1="${__swiftterminal_prompt_start}${PS1}${__swiftterminal_prompt_end}"
        printf '\033]0;__SWIFTTERMINAL_READY=%s\a' "$SWIFTTERMINAL_CONNECTION_GENERATION"
        """#
        let quotedPromptCommand = "'" + promptCommand.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let launch: String
        if let resumableSessionName {
            let name = singleQuoted(resumableSessionName)
            launch = "if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s \(name) /bin/bash -i; else exec /bin/bash -i; fi"
        } else {
            launch = "exec /bin/bash -i"
        }
        return "export SWIFTTERMINAL_CONNECTION_GENERATION='\(generationID)' PROMPT_COMMAND=\(quotedPromptCommand); \(launch)"
    }

    private static func singleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
