import Foundation
import Testing
@testable import SwiftTerminal

struct SSHTunnelTests {
    @Test("Forward rules render OpenSSH arguments for each mode")
    func forwardRuleArguments() {
        let local = SSHForwardRule(
            kind: .local, bindAddress: "127.0.0.1", bindPort: 5433,
            destinationHost: "db.internal", destinationPort: 5432
        )
        let remote = SSHForwardRule(
            kind: .remote, bindAddress: "0.0.0.0", bindPort: 9000,
            destinationHost: "127.0.0.1", destinationPort: 3000
        )
        let dynamic = SSHForwardRule(
            kind: .dynamic, bindAddress: "127.0.0.1", bindPort: 1080
        )
        let ipv6Local = SSHForwardRule(
            kind: .local, bindAddress: "::1", bindPort: 5433,
            destinationHost: "2001:db8::1", destinationPort: 5432
        )
        let bracketedRemote = SSHForwardRule(
            kind: .remote, bindAddress: "[::1]", bindPort: 9000,
            destinationHost: "[2001:db8::1]", destinationPort: 3000
        )
        let ipv6Dynamic = SSHForwardRule(
            kind: .dynamic, bindAddress: "2001:db8::1", bindPort: 1080
        )
        let scopedLocal = SSHForwardRule(
            kind: .local, bindAddress: "fe80::1%lo0", bindPort: 5433,
            destinationHost: "2001:db8::2%en0", destinationPort: 5432
        )
        let scopedRemote = SSHForwardRule(
            kind: .remote, bindAddress: "[fe80::2%en0]", bindPort: 9000,
            destinationHost: "[fe80::3%lo0]", destinationPort: 3000
        )
        let scopedDynamic = SSHForwardRule(
            kind: .dynamic, bindAddress: "fe80::4%lo0", bindPort: 1080
        )

        #expect(local.arguments == ["-L", "127.0.0.1:5433:db.internal:5432"])
        #expect(remote.arguments == ["-R", "0.0.0.0:9000:127.0.0.1:3000"])
        #expect(dynamic.arguments == ["-D", "127.0.0.1:1080"])
        #expect(ipv6Local.arguments == ["-L", "[::1]:5433:[2001:db8::1]:5432"])
        #expect(bracketedRemote.arguments == ["-R", "[::1]:9000:[2001:db8::1]:3000"])
        #expect(ipv6Dynamic.arguments == ["-D", "[2001:db8::1]:1080"])
        #expect(scopedLocal.arguments == ["-L", "[fe80::1%lo0]:5433:[2001:db8::2%en0]:5432"])
        #expect(scopedRemote.arguments == ["-R", "[fe80::2%en0]:9000:[fe80::3%lo0]:3000"])
        #expect(scopedDynamic.arguments == ["-D", "[fe80::4%lo0]:1080"])
        #expect(local.summary == "127.0.0.1:5433 → db.internal:5432")
    }

    @Test("Invalid rules never reach ssh")
    func invalidForwardRules() {
        let missingDestination = SSHForwardRule(
            kind: .local, bindAddress: "127.0.0.1", bindPort: 8080,
            destinationHost: "  ", destinationPort: 80
        )
        let badPort = SSHForwardRule(
            kind: .dynamic, bindAddress: "127.0.0.1", bindPort: 0
        )
        let injected = SSHForwardRule(
            kind: .local, bindAddress: "127.0.0.1", bindPort: 8080,
            destinationHost: "db;rm -rf /", destinationPort: 80
        )
        let invalidScopeBind = SSHForwardRule(
            kind: .dynamic, bindAddress: "fe80::1%lo0;bad", bindPort: 1080
        )
        let invalidScopeDestination = SSHForwardRule(
            kind: .local, bindPort: 8080,
            destinationHost: "[fe80::1%lo0,bad]", destinationPort: 80
        )

        #expect(!missingDestination.isValid)
        #expect(missingDestination.arguments == nil)
        #expect(!badPort.isValid)
        #expect(!injected.isValid)
        #expect(!invalidScopeBind.isValid)
        #expect(!invalidScopeDestination.isValid)
    }

    @Test("SSH plan includes jump host, forwards and keepalive")
    func planBuildsTunnelArguments() throws {
        let host = SSHHost(
            name: "NAS",
            address: "nas.local",
            username: "admin",
            jumpHost: "ops@bastion:2222",
            forwardRules: [
                SSHForwardRule(kind: .local, bindPort: 5433, destinationHost: "db.internal", destinationPort: 5432),
                SSHForwardRule(kind: .dynamic, bindPort: 1080, isEnabled: false)
            ]
        )
        let plan = try SSHRemoteLaunch.plan(for: host, generation: UUID())

        #expect(plan.arguments.contains("-J"))
        #expect(plan.arguments.contains("ops@bastion:2222"))
        #expect(plan.arguments.contains("-L"))
        #expect(plan.arguments.contains("127.0.0.1:5433:db.internal:5432"))
        #expect(!plan.arguments.contains("-D"))
        #expect(plan.arguments.contains("ServerAliveInterval=30"))
        #expect(plan.arguments.contains("ExitOnForwardFailure=yes"))
    }

    @Test("A host without tunnels keeps its existing SSH plan")
    func planWithoutTunnels() throws {
        let host = SSHHost(name: "NAS", address: "nas.local", username: "admin")
        let plan = try SSHRemoteLaunch.plan(for: host, generation: UUID())

        #expect(!plan.arguments.contains("-J"))
        #expect(!plan.arguments.contains("-L"))
        #expect(!plan.arguments.contains("ExitOnForwardFailure=yes"))
    }

    @Test("Jump host validation accepts ProxyJump syntax and rejects injections")
    func jumpHostValidation() {
        #expect(SSHHost.isValidJumpHost(""))
        #expect(SSHHost.isValidJumpHost("bastion"))
        #expect(SSHHost.isValidJumpHost("ops@bastion:2222"))
        #expect(SSHHost.isValidJumpHost("ops@edge,ops@bastion:2222"))
        #expect(SSHHost.isValidJumpHost("[::1]:2222"))
        #expect(SSHHost.isValidJumpHost("gateway.example.com,192.0.2.10,ops@[2001:db8::1]:2222"))
        #expect(SSHHost.isValidJumpHost("stage_jump"))
        #expect(SSHHost.isValidJumpHost("ops_b@bastion_prod:2222"))
        #expect(SSHHost.isValidJumpHost("ops_b@bastion_prod:2222,stage_jump"))
        #expect(SSHHost.isValidJumpHost("_stage_jump"))
        #expect(SSHHost.isValidJumpHost("stage_jump_"))
        #expect(SSHHost.isValidJumpHost("u+name@bastion_prod:2222"))
        #expect(SSHHost.isValidJumpHost("_stage_jump,u+name@stage_jump_:2222,ops@bastion_prod"))
        #expect(SSHHost.isValidJumpHost("ops@[fe80::1%lo0]:2222"))
        #expect(SSHHost.isValidJumpHost("ops@[fe80::1%lo0]:2222,stage_jump"))
        #expect(!SSHHost.isValidJumpHost("ops@bastion -o ProxyCommand=sh"))
        #expect(!SSHHost.isValidJumpHost("ops@bastion\u{1F}bad"))
        #expect(!SSHHost.isValidJumpHost("ops\u{7F}@bastion"))
        #expect(!SSHHost.isValidJumpHost("ops@bastion:0"))
        #expect(!SSHHost.isValidJumpHost("ops@bastion,"))
        #expect(!SSHHost.isValidJumpHost("bastion;bad"))
        #expect(!SSHHost.isValidJumpHost("-oProxyCommand=sh"))
        #expect(!SSHHost.isValidJumpHost("ops@-bastion"))
        #expect(!SSHHost.isValidJumpHost("bastion,,edge"))
        #expect(!SSHHost.isValidJumpHost("bastion:abc"))
        #expect(!SSHHost.isValidJumpHost("bastion:65536"))
        #expect(!SSHHost.isValidJumpHost("bastion::22"))
        #expect(!SSHHost.isValidJumpHost("ops@@bastion"))
        #expect(!SSHHost.isValidJumpHost("-stage_jump"))
        #expect(!SSHHost.isValidJumpHost("stage_jump-"))
        #expect(!SSHHost.isValidJumpHost("stage_jump:0"))
        #expect(!SSHHost.isValidJumpHost("ops@[fe80::1%]:2222"))
        #expect(!SSHHost.isValidJumpHost("ops@[fe80::1%lo 0]:2222"))
        #expect(!SSHHost.isValidJumpHost("ops@[fe80::1%lo0;bad]:2222"))
        #expect(!SSHHost.isValidJumpHost("ops@[fe80::1%lo0,backup]:2222"))
    }

    @Test("Background SSH and SFTP use the shared ProxyJump arguments")
    func backgroundAndSFTPUseProxyJump() throws {
        let host = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            jumpHost: "ops@[2001:db8::1]:2222,backup@bastion:22"
        )
        let backgroundArguments = try LocalShellCommandRunner.backgroundSSHArguments(for: host)
        let sftpArguments = try SFTPService.connectionArguments(for: host)

        #expect(backgroundArguments.contains("-J"))
        #expect(backgroundArguments.contains(host.trimmedJumpHost))
        #expect(sftpArguments.contains("-J"))
        #expect(sftpArguments.contains(host.trimmedJumpHost))
        #expect(!backgroundArguments.contains("-L"))
        #expect(!backgroundArguments.contains("ServerAliveInterval=30"))
        #expect(!sftpArguments.contains("-L"))
        #expect(!sftpArguments.contains("ServerAliveInterval=30"))
    }

    @Test("SSH config aliases with underscores reach every ProxyJump plan")
    func underscoreAliasesReachConnectionPlans() throws {
        let jumpHost = "_stage_jump,u+name@bastion_prod:2222,stage_jump_"
        let host = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            jumpHost: jumpHost
        )
        let interactiveArguments = try SSHRemoteLaunch.plan(for: host, generation: UUID()).arguments
        let backgroundArguments = try LocalShellCommandRunner.backgroundSSHArguments(for: host)
        let sftpArguments = try SFTPService.connectionArguments(for: host)

        #expect(SSHHost.isValidJumpHost(jumpHost))
        #expect(interactiveArguments.contains(jumpHost))
        #expect(backgroundArguments.contains(jumpHost))
        #expect(sftpArguments.contains(jumpHost))
        #expect(SSHHost.proxyJumpHop(username: "u+name", address: "bastion_prod", port: 2222)
            == "u+name@bastion_prod:2222")
    }

    @Test("Saved IPv6 jump hosts are bracketed and target askpass stays isolated")
    func jumpHostIPv6AndAskpassPolicy() throws {
        let jumpHost = SSHHost.proxyJumpHop(
            username: "ops",
            address: "2001:db8::1",
            port: 2222
        )
        #expect(jumpHost == "ops@[2001:db8::1]:2222")
        #expect(SSHHost.proxyJumpHop(username: "ops", address: "[2001:db8::1]", port: 2222)
            == "ops@[2001:db8::1]:2222")
        #expect(SSHHostAddress.isIPv6Literal("fe80::1%lo0"))
        #expect(SSHHostAddress.openSSHHost("fe80::1%lo0") == "[fe80::1%lo0]")
        #expect(SSHHostAddress.openSSHHost("[fe80::1%lo0]") == "[fe80::1%lo0]")
        #expect(SSHHostAddress.openSSHHost("2001:db8::1") == "[2001:db8::1]")
        #expect(SSHHost.proxyJumpHop(username: "ops", address: "fe80::1%lo0", port: 2222)
            == "ops@[fe80::1%lo0]:2222")

        let hostWithJump = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            password: "target-password",
            savePassword: true,
            jumpHost: jumpHost
        )
        let plan = try SSHRemoteLaunch.plan(for: hostWithJump, generation: UUID())
        #expect(plan.environment.isEmpty)
        #expect(!SSHHostStore.canUseAutomaticAskpass(for: hostWithJump))
        #expect(throws: SSHHostConfigurationError.passwordAskpassUnavailable) {
            try SSHHostStore.runtimeAskpassConfiguration(for: hostWithJump, generation: UUID())
        }

        let directHost = SSHHost(
            name: "Direct",
            address: "nas.internal",
            username: "admin",
            password: "target-password",
            savePassword: true
        )
        #expect(SSHHostStore.canUseAutomaticAskpass(for: directHost))
    }

    @Test("Scoped IPv6 jump and forward endpoints are serialized once")
    func scopedIPv6JumpAndForwardEndpoints() throws {
        let jumpHost = "ops@[fe80::1%lo0]:2222"
        let host = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            jumpHost: jumpHost,
            forwardRules: [
                SSHForwardRule(
                    kind: .local,
                    bindAddress: "fe80::2%en0",
                    bindPort: 5433,
                    destinationHost: "2001:db8::2%lo0",
                    destinationPort: 5432
                ),
                SSHForwardRule(
                    kind: .remote,
                    bindAddress: "[fe80::3%lo0]",
                    bindPort: 9000,
                    destinationHost: "[fe80::4%en0]",
                    destinationPort: 3000
                ),
                SSHForwardRule(kind: .dynamic, bindAddress: "fe80::5%lo0", bindPort: 1080)
            ]
        )
        let plan = try SSHRemoteLaunch.plan(for: host, generation: UUID())

        #expect(plan.arguments.contains(jumpHost))
        #expect(plan.arguments.contains("[fe80::2%en0]:5433:[2001:db8::2%lo0]:5432"))
        #expect(plan.arguments.contains("[fe80::3%lo0]:9000:[fe80::4%en0]:3000"))
        #expect(plan.arguments.contains("[fe80::5%lo0]:1080"))
        #expect(!SSHHostAddress.isIPv6Literal("fe80::1%"))
        #expect(!SSHHostAddress.isIPv6Literal("fe80::1%lo 0"))
        #expect(!SSHHostAddress.isIPv6Literal("fe80::1%lo0;bad"))
        #expect(!SSHHostAddress.isIPv6Literal("fe80::1%lo0,bad"))
        #expect(!SSHHostAddress.isIPv6Literal("fe80::1%lo0%1"))
        #expect(!SSHHostAddress.isIPv6Literal("fe80::1%lo0]"))
        #expect(!SSHHostAddress.isIPv6Literal("fe80::1%lo0\u{7f}"))
        #expect(!SSHHost.isValidJumpHost("ops@[fe80::1%lo0]]:2222"))
    }

    @Test("Invalid jump hosts cannot enter SSH plans")
    func invalidJumpHostCannotBuildPlan() {
        let host = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            jumpHost: "bastion;bad"
        )
        #expect(throws: SSHHostConfigurationError.invalidJumpHost) {
            try SSHRemoteLaunch.plan(for: host, generation: UUID())
        }
        #expect(throws: SSHHostConfigurationError.invalidJumpHost) {
            try LocalShellCommandRunner.backgroundSSHArguments(for: host)
        }
        #expect(throws: SSHHostConfigurationError.invalidJumpHost) {
            try SFTPService.connectionArguments(for: host)
        }
    }

    @Test("Legacy host JSON loads with empty tunnel configuration")
    func legacyHostDecoding() throws {
        let legacy = Data(#"""
        {"id":"12345678-1234-1234-1234-123456789ABC","name":"NAS","address":"nas.local","username":"admin"}
        """#.utf8)
        let host = try JSONDecoder().decode(SSHHost.self, from: legacy)

        #expect(host.jumpHost.isEmpty)
        #expect(host.forwardRules.isEmpty)
    }

    @Test("Tunnel summary reports state without exposing credentials")
    func tunnelSummary() {
        #expect(SSHTunnelPresentation.summary(ruleCount: 2, hasJumpHost: true, state: .connected)
            == "跳板 · 2 条隧道 · 已启用")
        #expect(SSHTunnelPresentation.summary(ruleCount: 0, hasJumpHost: true, state: .connecting)
            == "跳板 · 连接后启用")

        let host = SSHHost(
            name: "NAS",
            address: "nas.internal",
            username: "admin",
            forwardRules: [
                SSHForwardRule(kind: .local, bindPort: 5433, destinationHost: "db.internal", destinationPort: 5432),
                SSHForwardRule(kind: .dynamic, bindPort: 0)
            ]
        )
        #expect(host.enabledForwardRules.count == 1)
        #expect(SSHTunnelPresentation.summary(
            ruleCount: host.enabledForwardRules.count,
            invalidRuleCount: 1,
            hasJumpHost: false,
            state: .connected
        ) == "1 条隧道 · 1 条转发无效 · 已启用")
    }
}
