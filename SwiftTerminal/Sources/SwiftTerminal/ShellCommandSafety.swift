import Foundation

/// Classifies a shell command as read-only so the "仅可查看" permission can
/// auto-run queries while still requiring confirmation for anything that
/// writes, mutates state, or leaves the machine.
enum ShellCommandSafety {
    /// Programs that only inspect the system. Programs with mutating
    /// subcommands (brew, git, docker, systemctl) are checked further below.
    private static let readOnlyPrograms: Set<String> = [
        "ls", "cat", "head", "tail", "pwd", "uname", "whoami", "id", "groups",
        "date", "df", "du", "ps", "uptime", "printenv", "which",
        "whereis", "file", "wc", "who", "w", "hostname", "sw_vers", "stat",
        "md5", "md5sum", "shasum", "sha256sum", "cksum", "grep", "egrep",
        "fgrep", "cut", "paste", "sort", "uniq", "diff", "comm", "cmp",
        "sleep", "true", "false", "test", "echo", "printf", "cal", "column",
        "jq", "tr", "basename", "dirname", "realpath", "readlink",
        "otool", "nm", "strings", "lipo", "lsof", "netstat",
        "vm_stat", "ioreg", "mount", "diskutil", "brew", "git", "docker",
        "kubectl", "systemctl", "ping", "dig", "nslookup",
        "host", "cd", "defaults",
    ]

    /// Programs that can mutate the system despite the whitelist above.
    private static let mutatingPrograms: Set<String> = [
        "rm", "mv", "cp", "mkdir", "rmdir", "touch", "chmod", "chown", "chgrp",
        "kill", "killall", "pkill", "dd", "mkfs", "hdiutil", "tmutil",
        "softwareupdate", "caffeinate", "open", "osascript", "launchctl",
        "plutil", "tee", "xargs", "eval", "source", "exec", "env",
        "shutdown", "reboot", "halt", "csrutil", "spctl", "installer",
    ]

    private static let readOnlySubcommands: [String: Set<String>] = [
        "brew": ["list", "search", "info", "--version", "-v", "config", "doctor",
                 "prefix", "cellar", "uses", "installed", "outdated", "deps",
                 "options", "readall"],
        "git": ["status", "log", "diff", "show", "branch", "remote", "tag",
                "describe", "shortlog", "rev-parse", "ls-files", "blame",
                "grep", "stash list"],
        "docker": ["ps", "images", "version", "info", "logs", "top",
                   "inspect", "history", "port"],
        "kubectl": ["get", "version", "cluster-info"],
        "systemctl": ["status", "is-active", "is-enabled", "list-units",
                      "list-unit-files", "cat", "show"],
        "diskutil": ["list", "info"],
        "defaults": ["read"],
    ]

    /// True when every segment of the command (parsed with quote awareness and
    /// split on `;`, `&&`, `||`, `|`, `\r`, and newlines) only reads. Command
    /// substitution, process substitution, subshells, background execution, and
    /// redirections make a command non-read-only, except standalone
    /// `2>/dev/null` and `&>/dev/null`.
    static func isReadOnly(_ command: String) -> Bool {
        guard let segments = tokenizeAndSplit(command) else { return false }
        return segments.allSatisfy(isReadOnlySegment)
    }

    private static func tokenizeAndSplit(_ command: String) -> [[String]]? {
        let chars = Array(command)
        var segments: [[String]] = []
        var currentSegment: [String] = []
        var currentToken = ""
        var tokenStarted = false
        var inSingle = false
        var inDouble = false
        var index = 0

        func flushToken() {
            if tokenStarted {
                currentSegment.append(currentToken)
                currentToken = ""
                tokenStarted = false
            }
        }

        func flushSegment() {
            flushToken()
            if !currentSegment.isEmpty {
                segments.append(currentSegment)
                currentSegment = []
            }
        }

        func skipHorizontalWhitespace() {
            while index < chars.count && (chars[index] == " " || chars[index] == "\t") {
                index += 1
            }
        }

        func consumeHarmlessRedirect() -> Bool {
            let saved = index
            if chars[index] == "&", index + 1 < chars.count, chars[index + 1] == ">" {
                index += 2
            } else if chars[index] == "2", index + 1 < chars.count, chars[index + 1] == ">" {
                index += 2
            } else {
                return false
            }
            // Reject `2>>` or `2>&1` / `2>&...`.
            if index < chars.count && (chars[index] == ">" || chars[index] == "&") {
                index = saved
                return false
            }
            skipHorizontalWhitespace()
            let target = "/dev/null"
            let targetChars = Array(target)
            guard index + targetChars.count <= chars.count else {
                index = saved
                return false
            }
            for offset in 0..<targetChars.count {
                if chars[index + offset] != targetChars[offset] {
                    index = saved
                    return false
                }
            }
            let after = index + targetChars.count
            if after < chars.count {
                let next = chars[after]
                if !next.isWhitespace && !";|&\r\n".contains(next) {
                    index = saved
                    return false
                }
            }
            index = after
            return true
        }

        while index < chars.count {
            let ch = chars[index]

            if inSingle {
                if ch == "'" {
                    inSingle = false
                } else {
                    currentToken.append(ch)
                }
                index += 1
                continue
            }

            if inDouble {
                if ch == "\\" {
                    guard index + 1 < chars.count else { return nil }
                    currentToken.append(chars[index + 1])
                    index += 2
                    continue
                }
                if ch == "`" { return nil }
                if ch == "$", index + 1 < chars.count, chars[index + 1] == "(" { return nil }
                if ch == "\"" {
                    inDouble = false
                } else {
                    currentToken.append(ch)
                }
                index += 1
                continue
            }

            // Outside quotes.
            if ch == "\\" {
                guard index + 1 < chars.count else { return nil }
                tokenStarted = true
                let next = chars[index + 1]
                if next == "\n" || next == "\r" {
                    return nil
                }
                currentToken.append(next)
                index += 2
                continue
            }
            if ch == "'" {
                inSingle = true
                tokenStarted = true
                index += 1
                continue
            }
            if ch == "\"" {
                inDouble = true
                tokenStarted = true
                index += 1
                continue
            }
            if ch == "#" && !tokenStarted {
                while index < chars.count && chars[index] != "\n" && chars[index] != "\r" {
                    index += 1
                }
                continue
            }
            if ch == "`" { return nil }
            if ch == "$" && index + 1 < chars.count && chars[index + 1] == "(" { return nil }
            if ch == "(" || ch == ")" { return nil }

            if ch == "2", !tokenStarted, consumeHarmlessRedirect() {
                continue
            }
            if ch == "&", !tokenStarted, consumeHarmlessRedirect() {
                continue
            }

            if ch == ">" || ch == "<" { return nil }
            if ch == "=", index + 1 < chars.count, chars[index + 1] == "(" { return nil }

            if ch == ";" || ch == "\n" || ch == "\r" {
                flushSegment()
                index += 1
                continue
            }
            if ch == "|" {
                flushSegment()
                if index + 1 < chars.count && chars[index + 1] == "|" {
                    index += 2
                } else {
                    index += 1
                }
                continue
            }
            if ch == "&" {
                guard index + 1 < chars.count && chars[index + 1] == "&" else {
                    // Reject background execution (`&`).
                    return nil
                }
                flushSegment()
                index += 2
                continue
            }
            if ch == " " || ch == "\t" {
                flushToken()
                index += 1
                continue
            }
            tokenStarted = true
            currentToken.append(ch)
            index += 1
        }

        if inSingle || inDouble { return nil }
        flushSegment()
        return segments
    }

    private static func isReadOnlySegment(_ tokens: [String]) -> Bool {
        guard let program = tokens.first else { return true }
        let name = (program as NSString).lastPathComponent
        guard !mutatingPrograms.contains(name), name != "sudo" else { return false }
        guard readOnlyPrograms.contains(name) else { return false }
        let arguments = Array(tokens.dropFirst())
        if let subcommands = readOnlySubcommands[name] {
            let matched = subcommands.contains { sub in
                let parts = sub.split(separator: " ").map(String.init)
                guard parts.count <= arguments.count else { return false }
                return Array(arguments.prefix(parts.count)) == parts
            }
            guard matched else { return false }
        }
        switch name {
        case "git":
            return isReadOnlyGit(arguments)
        case "sort":
            return isReadOnlySort(arguments)
        case "uniq":
            return isReadOnlyUniq(arguments)
        case "printf":
            return isReadOnlyPrintf(arguments)
        case "date":
            return isReadOnlyDate(arguments)
        case "lipo":
            return isReadOnlyLipo(arguments)
        case "hostname":
            return arguments.isEmpty || arguments.allSatisfy { ["-s", "-f", "-d", "-i", "-I"].contains($0) }
        case "mount":
            return arguments.isEmpty
        default:
            return true
        }
    }

    private static func isReadOnlyGit(_ arguments: [String]) -> Bool {
        guard let subcommand = arguments.first else { return false }
        let rest = Array(arguments.dropFirst())
        let forbiddenPrefixes = ["--output=", "--open-files-in-pager=", "--exec=", "--upload-pack=", "--receive-pack="]
        let forbiddenExact: Set<String> = ["--output", "--open-files-in-pager", "--ext-diff", "--exec", "-O", "-c"]
        for arg in rest {
            if forbiddenExact.contains(arg) || forbiddenPrefixes.contains(where: { arg.hasPrefix($0) }) {
                return false
            }
            if arg.hasPrefix("-O"), arg.count > 2 {
                return false
            }
        }
        switch subcommand {
        case "branch":
            let allowedFlags: Set<String> = ["-a", "--all", "-r", "--remotes", "-v", "-vv", "--verbose", "--list", "--show-current", "--no-color", "--color"]
            return rest.allSatisfy { allowedFlags.contains($0) }
        case "remote":
            return rest.isEmpty || rest == ["-v"] || rest == ["--verbose"]
        case "tag":
            return rest.isEmpty || rest == ["-l"] || rest == ["--list"]
        case "push", "commit", "merge", "rebase", "reset", "checkout",
             "clean", "rm", "mv", "apply", "revert", "cherry-pick",
             "config", "am":
            return false
        default:
            return true
        }
    }

    private static func isReadOnlySort(_ arguments: [String]) -> Bool {
        for arg in arguments {
            if arg == "--" { break }
            if arg == "-o" || arg == "--output" || arg.hasPrefix("--output=")
                || arg == "--compress-program" || arg.hasPrefix("--compress-program=")
                || arg == "-T" || arg == "--temporary-directory" || arg.hasPrefix("--temporary-directory=") {
                return false
            }
            if arg.hasPrefix("-o") && arg.count > 2 { return false }
            if arg.hasPrefix("-T") && arg.count > 2 { return false }
            if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.contains("o") || arg.contains("T") {
                return false
            }
        }
        return true
    }

    private static func isReadOnlyUniq(_ arguments: [String]) -> Bool {
        var positionals = 0
        var afterDoubleDash = false
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if !afterDoubleDash && arg == "--" {
                afterDoubleDash = true
                index += 1
                continue
            }
            if !afterDoubleDash && arg.hasPrefix("-") && arg != "-" {
                if arg == "-f" || arg == "-s" || arg == "-w"
                    || arg == "--skip-fields" || arg == "--skip-chars" || arg == "--check-chars" {
                    index += 2
                    continue
                }
                index += 1
                continue
            }
            positionals += 1
            if positionals > 1 { return false }
            index += 1
        }
        return true
    }

    private static func isReadOnlyPrintf(_ arguments: [String]) -> Bool {
        guard let first = arguments.first else { return true }
        if first == "-v" || first.hasPrefix("-v") { return false }
        return true
    }

    private static func isReadOnlyDate(_ arguments: [String]) -> Bool {
        for arg in arguments {
            if arg == "-u" || arg == "-R" || arg == "--utc" || arg == "--universal" || arg == "--rfc-2822" || arg.hasPrefix("+") {
                continue
            }
            return false
        }
        return true
    }

    private static func isReadOnlyLipo(_ arguments: [String]) -> Bool {
        let queryModes: Set<String> = ["-info", "-detailed_info", "-archs", "-verify_arch"]
        guard arguments.contains(where: queryModes.contains) else { return false }
        return arguments.allSatisfy { !$0.hasPrefix("-") || queryModes.contains($0) }
    }
}
