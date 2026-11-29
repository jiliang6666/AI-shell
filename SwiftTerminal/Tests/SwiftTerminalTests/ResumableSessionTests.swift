import Foundation
import Testing
@testable import SwiftTerminal

struct ResumableSessionTests {
    @Test("A terminal keeps a stable tmux session name across restoration")
    func terminalTmuxNameIsStable() {
        let id = UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!
        let session = TerminalSession(id: id, host: nil)

        #expect(session.resumableSessionName == "zhanqiao-12345678")
        #expect(session.resumableSessionName == session.resumableSessionName)
    }

    @Test("Local launch falls back when tmux is unavailable")
    @MainActor
    func localLaunchChecksTmuxAndFallsBack() {
        let command = LocalTerminalView.resumableLaunchCommand(
            shell: "/bin/zsh",
            sessionName: "zhanqiao-test"
        )

        #expect(command.contains("command -v tmux"))
        #expect(command.contains("tmux new-session -A -s 'zhanqiao-test' '/bin/zsh' -l"))
        #expect(command.contains("else exec '/bin/zsh' -l"))
    }

    @Test("Remote zsh sessions create and clean up a tmux session")
    func remoteZshUsesTmux() {
        let command = SSHRemoteLaunch.remoteCommand(
            shell: "zsh",
            generation: UUID(),
            resumableSessionName: "zhanqiao-test"
        )

        #expect(command.contains("tmux new-session -A -s 'zhanqiao-test'"))
        #expect(command.contains("tmux has-session") == false)
        #expect(command.contains("mktemp"))
        #expect(command.contains("ZDOTDIR=\"$__d\""))
    }

    @Test("Remote zsh reuses tmux before creating its hook directory")
    func remoteZshReuseSkipsTemporaryHookDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tmux-reuse-\(UUID().uuidString)", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let marker = root.appendingPathComponent("session")
        try Data().write(to: marker)
        let tmux = bin.appendingPathComponent("tmux")
        try """
        #!/bin/sh
        case "$1" in
          new-session)
            test "$2" = -A && test "$3" = -s || exit 8
            test -f "$TMUX_SESSION"
            ;;
          *) exit 1 ;;
        esac
        """.write(to: tmux, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmux.path)

        try runRemoteZshCommand(
            root: root,
            bin: bin,
            temp: temp,
            marker: marker,
            command: SSHRemoteLaunch.remoteCommand(
                shell: "zsh",
                generation: UUID(),
                resumableSessionName: "zhanqiao-test"
            )
        )

        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path).isEmpty)
    }

    @Test("Remote zsh creates a hook for a new session and cleans it after exit")
    func remoteZshNewSessionUsesAndCleansHookDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tmux-new-\(UUID().uuidString)", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let marker = root.appendingPathComponent("session")
        let hookPath = root.appendingPathComponent("hook-path")
        let tmux = bin.appendingPathComponent("tmux")
        let zsh = bin.appendingPathComponent("zsh")
        try """
        #!/bin/sh
        test -s "$ZDOTDIR/.zshrc" || exit 9
        printf '%s' "$ZDOTDIR" > "$TMUX_HOOK_PATH"
        exit 0
        """.write(to: zsh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: zsh.path)
        try """
        #!/bin/sh
        case "$1" in
          new-session)
            test "$2" = -A && test "$3" = -s || exit 8
            if mkdir "$TMUX_SESSION.lock" 2>/dev/null; then
              : > "$TMUX_SESSION"
              /bin/sh -c "$5"
              status=$?
              rmdir "$TMUX_SESSION.lock"
              exit "$status"
            fi
            exit 0
            ;;
          *) exit 1 ;;
        esac
        """.write(to: tmux, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmux.path)

        try runRemoteZshCommand(
            root: root,
            bin: bin,
            temp: temp,
            marker: marker,
            hookPath: hookPath,
            command: SSHRemoteLaunch.remoteCommand(
                shell: "zsh",
                generation: UUID(),
                resumableSessionName: "zhanqiao-test",
                zshPath: zsh.path
            )
        )

        let recordedPath = try String(contentsOf: hookPath, encoding: .utf8)
        #expect(!FileManager.default.fileExists(atPath: recordedPath))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path).isEmpty)
    }

    @Test("Remote zsh atomically creates after a session disappears")
    func remoteZshAttachOrCreateSurvivesSessionDisappearance() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tmux-disappear-\(UUID().uuidString)", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let marker = root.appendingPathComponent("session")
        try Data().write(to: marker)
        let hookPath = root.appendingPathComponent("hook-path")
        let zsh = bin.appendingPathComponent("zsh")
        try """
        #!/bin/sh
        test -s "$ZDOTDIR/.zshrc" || exit 9
        printf '%s' "$ZDOTDIR" > "$TMUX_HOOK_PATH"
        exit 0
        """.write(to: zsh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: zsh.path)
        let tmux = bin.appendingPathComponent("tmux")
        try """
        #!/bin/sh
        test "$1" = new-session && test "$2" = -A || exit 8
        if test -f "$TMUX_SESSION"; then
          rm -f "$TMUX_SESSION"
        fi
        : > "$TMUX_SESSION"
        /bin/sh -c "$5"
        """.write(to: tmux, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmux.path)

        try runRemoteZshCommand(
            root: root,
            bin: bin,
            temp: temp,
            marker: marker,
            hookPath: hookPath,
            command: SSHRemoteLaunch.remoteCommand(
                shell: "zsh",
                generation: UUID(),
                resumableSessionName: "zhanqiao-test",
                zshPath: zsh.path
            )
        )

        let recordedPath = try String(contentsOf: hookPath, encoding: .utf8)
        #expect(!FileManager.default.fileExists(atPath: recordedPath))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path).isEmpty)
    }

    @Test("Remote zsh falls back and cleans its hook without tmux")
    func remoteZshWithoutTmuxUsesOrdinaryShellAndCleansHook() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tmux-unavailable-\(UUID().uuidString)", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let marker = root.appendingPathComponent("session")
        let hookPath = root.appendingPathComponent("hook-path")
        let zsh = bin.appendingPathComponent("zsh")
        try """
        #!/bin/sh
        test -s "$ZDOTDIR/.zshrc" || exit 9
        printf '%s' "$ZDOTDIR" > "$TMUX_HOOK_PATH"
        exit 0
        """.write(to: zsh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: zsh.path)

        try runRemoteZshCommand(
            root: root,
            bin: bin,
            temp: temp,
            marker: marker,
            hookPath: hookPath,
            command: SSHRemoteLaunch.remoteCommand(
                shell: "zsh",
                generation: UUID(),
                resumableSessionName: "zhanqiao-test",
                zshPath: zsh.path
            )
        )

        let recordedPath = try String(contentsOf: hookPath, encoding: .utf8)
        #expect(!FileManager.default.fileExists(atPath: recordedPath))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path).isEmpty)
    }

    @Test("Concurrent zsh clients leave one hook directory owned by the winner")
    func remoteZshConcurrentAttachOrCreateHasSingleHookOwner() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tmux-concurrent-\(UUID().uuidString)", isDirectory: true)
        let bin = root.appendingPathComponent("bin", isDirectory: true)
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let marker = root.appendingPathComponent("session")
        let lock = root.appendingPathComponent("session.lock")
        let hookPath = root.appendingPathComponent("hook-path")
        let releaseFIFO = root.appendingPathComponent("release")
        let makeFIFO = Process()
        makeFIFO.executableURL = URL(fileURLWithPath: "/usr/bin/mkfifo")
        makeFIFO.arguments = [releaseFIFO.path]
        try makeFIFO.run()
        makeFIFO.waitUntilExit()
        #expect(makeFIFO.terminationStatus == 0)

        let zsh = bin.appendingPathComponent("zsh")
        try """
        #!/bin/sh
        test -s "$ZDOTDIR/.zshrc" || exit 9
        printf '%s' "$ZDOTDIR" > "$TMUX_HOOK_PATH"
        printf 'ready\\n'
        IFS= read -r release < "$TMUX_RELEASE_FIFO"
        exit 0
        """.write(to: zsh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: zsh.path)
        let tmux = bin.appendingPathComponent("tmux")
        try """
        #!/bin/sh
        test "$1" = new-session && test "$2" = -A || exit 8
        test ! -f "$TMUX_SESSION" || exit 0
        mkdir "$TMUX_LOCK" 2>/dev/null || exit 0
        : > "$TMUX_SESSION"
        /bin/sh -c "$5"
        status=$?
        rmdir "$TMUX_LOCK"
        exit "$status"
        """.write(to: tmux, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmux.path)

        let command = SSHRemoteLaunch.remoteCommand(
            shell: "zsh",
            generation: UUID(),
            resumableSessionName: "zhanqiao-test",
            zshPath: zsh.path
        )
        func makeProcess() -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "\(bin.path):/usr/bin:/bin"
            environment["TMPDIR"] = temp.path
            environment["TMUX_SESSION"] = marker.path
            environment["TMUX_LOCK"] = lock.path
            environment["TMUX_HOOK_PATH"] = hookPath.path
            environment["TMUX_RELEASE_FIFO"] = releaseFIFO.path
            process.environment = environment
            return process
        }

        let winner = makeProcess()
        let winnerOutput = Pipe()
        winner.standardOutput = winnerOutput
        try winner.run()
        let ready = try winnerOutput.fileHandleForReading.read(upToCount: 6) ?? Data()
        #expect(String(data: ready, encoding: .utf8) == "ready\n")

        let second = makeProcess()
        try second.run()
        second.waitUntilExit()
        #expect(second.terminationStatus == 0)
        let winnerHookPath = try String(contentsOf: hookPath, encoding: .utf8)
        #expect(FileManager.default.fileExists(atPath: winnerHookPath))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path).count == 1)

        let release = try FileHandle(forWritingTo: releaseFIFO)
        try release.write(contentsOf: Data("\n".utf8))
        try release.close()
        winner.waitUntilExit()
        #expect(winner.terminationStatus == 0)
        #expect(!FileManager.default.fileExists(atPath: winnerHookPath))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path).isEmpty)
    }

    private func runRemoteZshCommand(
        root: URL,
        bin: URL,
        temp: URL,
        marker: URL,
        hookPath: URL? = nil,
        command: String
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(bin.path):/usr/bin:/bin"
        environment["TMPDIR"] = temp.path
        environment["TMUX_SESSION"] = marker.path
        if let hookPath { environment["TMUX_HOOK_PATH"] = hookPath.path }
        process.environment = environment
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        _ = root
    }

    @Test("Remote bash sessions use tmux through the exported prompt hook")
    func remoteBashUsesTmux() {
        let command = SSHRemoteLaunch.remoteCommand(
            shell: "bash",
            generation: UUID(),
            resumableSessionName: "zhanqiao-test"
        )

        #expect(command.contains("tmux new-session -A -s 'zhanqiao-test' /bin/bash -i"))
        #expect(command.contains("PROMPT_COMMAND="))
    }

    @Test("Non-resumable SSH plans keep their existing command")
    func ordinarySSHPlanHasNoTmux() throws {
        let host = SSHHost(name: "NAS", address: "nas.local", username: "admin")
        let plan = try SSHRemoteLaunch.plan(for: host, generation: UUID())

        #expect(plan.arguments.last?.contains("tmux") == false)
    }

    @Test("Generated launch commands are valid POSIX shell")
    @MainActor
    func launchCommandsParse() throws {
        let local = LocalTerminalView.resumableLaunchCommand(
            shell: "/bin/zsh",
            sessionName: "zhanqiao-test"
        )
        let remoteZsh = SSHRemoteLaunch.remoteCommand(
            shell: "zsh",
            generation: UUID(),
            resumableSessionName: "zhanqiao-test"
        )
        let remoteBash = SSHRemoteLaunch.remoteCommand(
            shell: "bash",
            generation: UUID(),
            resumableSessionName: "zhanqiao-test"
        )

        for command in [local, remoteZsh, remoteBash] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-n", "-c", command]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
    }
}
