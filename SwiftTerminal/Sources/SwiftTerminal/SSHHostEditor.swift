import Foundation
import SwiftUI

struct SSHHostEditorPresentation: Identifiable {
    let id: UUID
    let host: SSHHost
    let isNewHost: Bool

    init(host: SSHHost, isNewHost: Bool) {
        id = UUID()
        self.host = host
        self.isNewHost = isNewHost
    }
}

struct SSHHostEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var host: SSHHost
    @State private var error: String?
    let knownGroups: [String]
    let knownHosts: [SSHHost]
    let isNewHost: Bool
    let onSave: (SSHHost, Bool) throws -> Void

    init(
        host: SSHHost = SSHHost(name: "", address: "", username: ""),
        knownGroups: [String] = [],
        knownHosts: [SSHHost] = [],
        isNewHost: Bool = true,
        onSave: @escaping (SSHHost, Bool) throws -> Void
    ) {
        _host = State(initialValue: host)
        self.knownGroups = knownGroups
        self.knownHosts = knownHosts
        self.isNewHost = isNewHost
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            form
            Divider()
            footer
        }
        .frame(width: 560, height: 720)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(.tint)
                .frame(width: 38, height: 38)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(isNewHost ? "新建 SSH 主机" : "编辑 SSH 主机")
                    .font(.headline)
                Text(host.address.isEmpty ? "填写主机地址、用户名和认证方式" : host.address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    private var form: some View {
        Form {
            Section("连接") {
                TextField("名称", text: $host.name, prompt: Text("可选，默认显示地址"))
                TextField("主机地址", text: $host.address, prompt: Text("例如 192.168.1.10 或 server.example.com"))
                TextField("用户名", text: $host.username)
                TextField("端口", value: $host.port, format: .number)
                groupField
            }
            Section("AI 自动执行") {
                Picker("远端 Shell", selection: $host.remoteShell) {
                    Text("bash").tag("bash")
                    Text("zsh").tag("zsh")
                }
                Text("完成证明依赖 bash 或 zsh。其他 Shell 不用于 AI 自动执行。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("跳板主机") {
                HStack {
                    TextField("跳板主机", text: $host.jumpHost,
                              prompt: Text("user@bastion:22，多级用逗号分隔"))
                    if !knownHosts.isEmpty {
                        Menu {
                            ForEach(knownHosts.filter { $0.id != host.id }) { candidate in
                                Button(candidate.displayName) {
                                host.jumpHost = SSHHost.proxyJumpHop(
                                    username: candidate.username,
                                    address: candidate.address,
                                    port: candidate.port
                                )
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 18)
                        .help("选择已保存的主机作为跳板")
                    }
                }
                Text("通过 \(host.jumpHost.isEmpty ? "跳板机" : host.jumpHost) 建立连接；支持 OpenSSH 的 ProxyJump 语法，可填写多级跳板。配置跳板后不会向 SSH 代理提供目标主机保存的密码；请为跳板和目标分别使用 SSH Agent 或独立凭据。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("端口转发") {
                if host.forwardRules.isEmpty {
                    Text("还没有转发规则。连接时会由系统 OpenSSH 建立。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach($host.forwardRules) { $rule in
                    forwardRuleEditor(rule: $rule)
                }
                Menu {
                    Button("本地转发（-L）") { addForwardRule(.local) }
                    Button("远程转发（-R）") { addForwardRule(.remote) }
                    Button("动态代理（-D）") { addForwardRule(.dynamic) }
                } label: {
                    Label("添加转发", systemImage: "plus")
                }
                Text("隧道随连接建立、断开时关闭；连接保活为 30 秒一次。转发失败会中止连接并在终端上方显示原因。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("认证") {
                Picker("认证方式", selection: $host.authentication) {
                    ForEach(SSHHost.Authentication.allCases) { method in
                        Text(method.rawValue).tag(method)
                    }
                }
                .pickerStyle(.segmented)
                switch host.authentication {
                case .password:
                    SecureField("密码", text: $host.password)
                    Toggle("保存密码以便连接时自动使用", isOn: $host.savePassword)
                    Text("密码单独保存在本机凭据文件中（权限 600），不会写入主机资料、日志或模型请求。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .privateKey:
                    TextField("私钥路径", text: $host.privateKeyPath, prompt: Text("~/.ssh/id_ed25519"))
                    Text("使用系统 OpenSSH 连接；私钥口令由 ssh 自己提示，不会保存在应用内。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .agent:
                    Text("使用本机 ssh-agent 中已加载的密钥。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var groupField: some View {
        HStack {
            TextField("分组", text: $host.group, prompt: Text("可选，例如 生产环境"))
            if !knownGroups.isEmpty {
                Menu {
                    ForEach(knownGroups, id: \.self) { name in
                        Button(name) { host.group = name }
                    }
                    Divider()
                    Button("清除分组") { host.group = "" }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 18)
                .help("选择已有分组")
            }
        }
    }

    private func forwardRuleEditor(rule: Binding<SSHForwardRule>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("类型", selection: rule.kind) {
                    ForEach(SSHForwardRule.Kind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 130)
                Toggle("启用", isOn: rule.isEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Spacer()
                Button {
                    host.forwardRules.removeAll { $0.id == rule.wrappedValue.id }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("删除这条转发")
            }
            HStack(spacing: 8) {
                TextField("监听地址", text: rule.bindAddress,
                          prompt: Text("127.0.0.1"))
                TextField("端口", value: rule.bindPort, format: .number)
                    .frame(width: 76)
            }
            if rule.wrappedValue.kind.needsDestination {
                HStack(spacing: 8) {
                    TextField("目标主机", text: rule.destinationHost,
                              prompt: Text("例如 db.internal"))
                    TextField("端口", value: rule.destinationPort, format: .number)
                        .frame(width: 76)
                }
            }
            Text(rule.wrappedValue.kind.detail + " · " + rule.wrappedValue.kind.flag)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func addForwardRule(_ kind: SSHForwardRule.Kind) {
        let rule = SSHForwardRule(
            kind: kind,
            bindAddress: "127.0.0.1",
            bindPort: kind == .dynamic ? 1080 : 8080,
            destinationHost: kind == .dynamic ? "" : "127.0.0.1",
            destinationPort: 80
        )
        host.forwardRules.append(rule)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("保存并连接") { submit(connect: true) }
            Button("保存主机") { submit(connect: false) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func submit(connect: Bool) {
        host.name = host.name.trimmingCharacters(in: .whitespacesAndNewlines)
        host.address = host.address.trimmingCharacters(in: .whitespacesAndNewlines)
        host.username = host.username.trimmingCharacters(in: .whitespacesAndNewlines)
        host.group = host.group.trimmingCharacters(in: .whitespacesAndNewlines)
        host.jumpHost = host.jumpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.address.isEmpty, !host.username.isEmpty, (1...65_535).contains(host.port) else {
            error = "请填写主机地址、用户名和 1–65535 之间的端口。"
            return
        }
        do {
            _ = try host.validatedConnectionTarget()
        } catch {
            self.error = error.localizedDescription
            return
        }
        guard SSHHost.isValidRemoteShell(host.remoteShell) else {
            error = "远端 shell 名称或路径无效。"
            return
        }
        guard SSHHost.isValidJumpHost(host.jumpHost) else {
            error = "跳板主机格式无效。使用 user@host:port，多级跳板用逗号分隔。"
            return
        }
        host.forwardRules = host.forwardRules.map { rule in
            var cleaned = rule
            cleaned.bindAddress = rule.trimmedBindAddress
            cleaned.destinationHost = rule.trimmedDestinationHost
            return cleaned
        }
        if let index = host.forwardRules.firstIndex(where: { $0.isEnabled && !$0.isValid }) {
            error = "第 \(index + 1) 条端口转发无效。请填写监听端口、目标主机和目标端口，或关闭这条转发。"
            return
        }
        if host.authentication == .password && host.savePassword && host.password.isEmpty {
            error = "请填写密码，或关闭“保存密码”。"
            return
        }
        if host.authentication == .privateKey && host.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            error = "使用私钥认证时请填写私钥路径。"
            return
        }
        if !host.savePassword { host.password = "" }
        do {
            try onSave(host, connect)
            dismiss()
        } catch {
            self.error = "主机资料保存失败：\(error.localizedDescription)"
        }
    }
}
