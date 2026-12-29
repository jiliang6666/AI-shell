import Foundation
import XCTest
@testable import SwiftTerminal

final class SSHHostTests: XCTestCase {
    func testFirstConnectionShowsFingerprintAndForwardsTerminalReply() throws {
        let host = SSHHost(name: "new", address: "example.org", username: "fixture",
                           password: "fixture-password", savePassword: true)
        let plan = try SSHRemoteLaunch.plan(for: host, generation: UUID())
        let credential = try XCTUnwrap(plan.runtimeCredentialFile)
        defer { SSHHostStore.deleteRuntimePasswordFile(credential) }
        var environment = [String: String]()
        for entry in plan.environment {
            let parts = entry.split(separator: "=", maxSplits: 1)
            environment[String(parts[0])] = String(parts[1])
        }
        // script provides the controlling terminal used by the interactive helper.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        let question = "Host key fingerprint: SHA256:fixture (yes/no/[fingerprint])? "
        process.arguments = ["-q", "/dev/null", "/bin/sh", "-c",
            #"reply=$("$SSH_ASKPASS" "$1") && echo "reply=$reply""#, "fixture", question]
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try input.fileHandleForWriting.write(contentsOf: Data("no\n".utf8))
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        guard !process.isRunning else { return XCTFail("Host key confirmation stalled") }
        let transcript = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(transcript.contains(question))
        XCTAssertTrue(transcript.contains("reply=no"))
        XCTAssertFalse(transcript.contains(host.password))
    }

    func testAskpassOnlyReturnsCredentialForPasswordPrompts() throws {
        let host = SSHHost(name: "new", address: "example.org", username: "fixture",
                           password: "fixture-password", savePassword: true)
        let config = try SSHHostStore.runtimeAskpassConfiguration(for: host, generation: UUID())
        defer { SSHHostStore.deleteRuntimePasswordFile(config.credentialFile) }
        var environment = [String: String]()
        for entry in config.environment {
            let parts = entry.split(separator: "=", maxSplits: 1)
            environment[String(parts[0])] = String(parts[1])
        }
        func response(_ prompt: String, kind: String? = nil) throws -> Data {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: try XCTUnwrap(environment["SSH_ASKPASS"]))
            environment["SSH_ASKPASS_PROMPT"] = kind
            process.environment = environment
            process.arguments = [prompt]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            process.waitUntilExit()
            return output.fileHandleForReading.readDataToEndOfFile()
        }
        XCTAssertTrue(try response("Are you sure you want to continue connecting (yes/no/[fingerprint])? ").isEmpty)
        XCTAssertTrue(try response("Please type 'yes', 'no' or the fingerprint: ").isEmpty)
        XCTAssertTrue(try response("Password:", kind: "confirm").isEmpty)
        XCTAssertTrue(try response("Verification code: ").isEmpty)
        XCTAssertEqual(try response("fixture@example.org's password: "), Data(host.password.utf8))
        XCTAssertEqual(try response("(fixture@example.org) Password:"), Data(host.password.utf8))
    }

    func testLegacyHostFileWithoutGroupStillDecodes() throws {
        let legacy = Data(#"""
        [{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"旧主机","address":"10.0.0.1","username":"root","port":2222,"authentication":"密码","password":"","privateKeyPath":"","savePassword":true}]
        """#.utf8)

        let hosts = try JSONDecoder().decode([SSHHost].self, from: legacy)

        XCTAssertEqual(hosts.count, 1)
        XCTAssertEqual(hosts[0].displayName, "旧主机")
        XCTAssertEqual(hosts[0].port, 2222)
        XCTAssertEqual(hosts[0].authentication, .password)
        XCTAssertEqual(hosts[0].group, "")
    }

    func testHostRoundTripKeepsGroupAndEndpoint() throws {
        let host = SSHHost(name: "生产", address: "prod.example.com", username: "deploy", port: 2200, group: "生产环境")

        let decoded = try JSONDecoder().decode(SSHHost.self, from: JSONEncoder().encode(host))

        XCTAssertEqual(decoded.group, "生产环境")
        XCTAssertEqual(decoded.endpoint, "deploy@prod.example.com:2200")
    }

    func testHostEditorPresentationRefreshesIdentityAndKeepsExistingHostData() {
        let host = SSHHost(
            name: "生产网关",
            address: "prod.example.com",
            username: "deploy",
            port: 2200,
            authentication: .privateKey,
            privateKeyPath: "~/.ssh/prod_ed25519",
            savePassword: false,
            group: "生产环境",
            remoteShell: "zsh"
        )

        let first = SSHHostEditorPresentation(host: host, isNewHost: false)
        let next = SSHHostEditorPresentation(host: host, isNewHost: false)

        XCTAssertNotEqual(first.id, next.id)
        XCTAssertEqual(first.host, host)
        XCTAssertFalse(first.isNewHost)
    }

    func testFilterMatchesNameAddressUserAndGroup() {
        let hosts = [
            SSHHost(name: "生产网关", address: "10.0.0.2", username: "deploy", group: "生产"),
            SSHHost(name: "测试机", address: "192.168.1.9", username: "tester", group: "测试")
        ]

        XCTAssertEqual(SSHHostGrouping.filter(hosts, query: "生产").map(\.name), ["生产网关"])
        XCTAssertEqual(SSHHostGrouping.filter(hosts, query: "tester").map(\.name), ["测试机"])
        XCTAssertEqual(SSHHostGrouping.filter(hosts, query: "192.168").map(\.name), ["测试机"])
        XCTAssertEqual(SSHHostGrouping.filter(hosts, query: "   ").count, 2)
        XCTAssertTrue(SSHHostGrouping.filter(hosts, query: "不存在").isEmpty)
    }

    func testGroupingListsNamedGroupsFirstAndUngroupedLast() {
        let hosts = [
            SSHHost(name: "b", address: "b", username: "u", group: "test"),
            SSHHost(name: "a", address: "a", username: "u", group: "prod"),
            SSHHost(name: "c", address: "c", username: "u"),
            SSHHost(name: "d", address: "d", username: "u", group: "   "),
            SSHHost(name: "b2", address: "b2", username: "u", group: "prod")
        ]

        let grouped = SSHHostGrouping.grouped(hosts)

        XCTAssertEqual(grouped.map(\.title), ["prod", "test", SSHHostGrouping.ungroupedTitle])
        XCTAssertEqual(grouped[0].hosts.map(\.name), ["a", "b2"])
        XCTAssertEqual(grouped[1].hosts.map(\.name), ["b"])
        XCTAssertEqual(grouped[2].hosts.map(\.name), ["c", "d"])
        XCTAssertEqual(SSHHostGrouping.knownGroups(hosts), ["prod", "test"])
    }

    func testRuntimeAskpassCredentialIsIndependentFromSavedCredential() throws {
        let host = SSHHost(
            name: "runtime",
            address: "127.0.0.1",
            username: "fixture",
            password: "fixture-password",
            savePassword: true
        )
        let askpass = try SSHHostStore.runtimeAskpassConfiguration(for: host, generation: UUID())
        defer { SSHHostStore.deleteRuntimePasswordFile(askpass.credentialFile) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: askpass.credentialFile.path))
        SSHHostStore.deletePasswordFile(for: host.id)

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: askpass.credentialFile.path),
            "Deleting saved credentials must not remove a running connection's runtime credential"
        )
        XCTAssertTrue(askpass.environment.contains {
            $0 == "SWIFTTERMINAL_SSH_PASSWORD_FILE=\(askpass.credentialFile.path)"
        })
    }

    func testStaleRuntimeCredentialFromDeadProcessIsRemoved() throws {
        let host = SSHHost(
            name: "orphan",
            address: "127.0.0.1",
            username: "fixture",
            password: "fixture-password",
            savePassword: true
        )
        let orphan = try SSHHostStore.runtimeAskpassConfiguration(
            for: host,
            generation: UUID(),
            processIdentifier: 999_999
        )
        defer { SSHHostStore.deleteRuntimePasswordFile(orphan.credentialFile) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.credentialFile.path))

        SSHHostStore.cleanupStaleRuntimePasswordFiles()

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.credentialFile.path))
    }
}
