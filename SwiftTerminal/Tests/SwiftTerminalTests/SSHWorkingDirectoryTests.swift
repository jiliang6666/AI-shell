import AppKit
import Darwin
import Foundation
import Testing
@testable import SwiftTerminal

@MainActor
private func waitForRemoteDirectory(_ expected: String, from pane: TerminalPaneView, timeout: Duration = .seconds(8)) async -> String? {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if pane.remoteWorkingDirectory == expected { return expected }
        try? await Task.sleep(for: .milliseconds(30))
    }
    return pane.remoteWorkingDirectory
}

private func canonicalPath(_ url: URL) -> String {
    guard let resolved = realpath(url.path, nil) else { return url.path }
    defer { free(resolved) }
    return String(cString: resolved)
}

@Test("SSH shell prompt reports cd directory including percent signs and spaces", arguments: ["zsh", "bash"])
@MainActor
func sshPromptReportsWorkingDirectory(_ shell: String) async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("SSHWorkingDirectory-\(UUID().uuidString)", isDirectory: true)
    let home = root.appendingPathComponent("home", isDirectory: true)
    let project = root.appendingPathComponent("project 100% done", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let resolvedHome = canonicalPath(home)
    let resolvedProject = canonicalPath(project)
    let pane = TerminalPaneView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
    defer {
        if pane.process?.running == true { pane.terminate() }
        try? FileManager.default.removeItem(at: root)
    }
    pane.installProcessDelegate()
    let generation = pane.connectionGeneration
    let command = SSHRemoteLaunch.remoteCommand(shell: shell, generation: generation)
    pane.startProcess(
        executable: "/bin/bash",
        args: ["-c", command],
        environment: [
            "HOME=\(home.path)",
            "TERM=xterm-256color",
            "LANG=en_US.UTF-8",
            "PATH=/usr/bin:/bin",
            "SWIFTTERMINAL_CONNECTION_GENERATION=\(generation.uuidString.lowercased())"
        ],
        execName: nil,
        currentDirectory: home.path
    )
    let initial = await waitForRemoteDirectory(resolvedHome, from: pane)
    let diagnostic = "raw=\(String(describing: pane.getTerminal().hostCurrentDirectory)) title=\(pane.proofBox.currentTitle) exited=\(pane.process?.running != true)"
    #expect(initial == resolvedHome, "\(diagnostic)")
    #expect(!pane.getTerminal().hostCurrentDirectory!.contains("%2F"))
    pane.send(txt: "cd '\(resolvedProject)'\r")
    let updated = await waitForRemoteDirectory(resolvedProject, from: pane)
    #expect(updated == resolvedProject, "\(diagnostic)")
}

@Test("Only a valid directory report from the current SSH connection generation is accepted")
@MainActor
func remoteDirectoryValidation() {
    let pane = TerminalPaneView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
    let generation = pane.connectionGeneration.uuidString.lowercased()
    pane.feed(text: "\u{1b}]7;file://\(generation)/opt/a%25b/目录\u{1b}\\")
    #expect(pane.remoteWorkingDirectory == "/opt/a%b/目录")
    pane.feed(text: "\u{1b}]7;file://00000000-0000-0000-0000-000000000000/opt/stale\u{1b}\\")
    #expect(pane.remoteWorkingDirectory == nil)
    pane.feed(text: "\u{1b}]7;file://\(generation)/opt/line%0Abreak\u{1b}\\")
    #expect(pane.remoteWorkingDirectory == nil)
}
