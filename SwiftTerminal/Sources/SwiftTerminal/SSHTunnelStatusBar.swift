import AppKit
import SwiftUI

/// Compact, always-visible summary of the jump host and port forwards that
/// belong to an SSH session. The rules live in the host profile; this view
/// only reports whether the running connection has them active.
struct SSHTunnelStatusBar: View {
    let host: SSHHost
    let state: SSHConnectionState

    @State private var showDetails = false

    private var rules: [SSHForwardRule] {
        host.enabledForwardRules
    }

    private var invalidRules: [SSHForwardRule] {
        host.forwardRules.filter { $0.isEnabled && !$0.isValid }
    }

    private var hasJumpHost: Bool { !host.trimmedJumpHost.isEmpty }

    var body: some View {
        if hasJumpHost || !rules.isEmpty || !invalidRules.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.arrow.right.circle")
                    .foregroundStyle(statusColor)
                Text(SSHTunnelPresentation.summary(
                    ruleCount: rules.count,
                    invalidRuleCount: invalidRules.count,
                    hasJumpHost: hasJumpHost,
                    state: state
                ))
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    showDetails.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Text("详情")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .popover(isPresented: $showDetails, arrowEdge: .bottom) {
                    details
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.035))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1)
            }
            .accessibilityIdentifier("ssh.tunnel.status")
        }
    }

    private var statusColor: Color {
        switch state {
        case .connected, .terminalOpen:
            .green
        case .failed:
            .orange
        default:
            .secondary
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接隧道")
                .font(.headline)

            if hasJumpHost {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("跳板主机")
                            .font(.system(size: 12, weight: .medium))
                        Text(host.trimmedJumpHost)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    Text(SSHTunnelPresentation.stateLabel(state))
                        .font(.system(size: 11))
                        .foregroundStyle(statusColor)
                }
            }

            ForEach(rules) { rule in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: icon(for: rule.kind))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rule.kind.title)
                            .font(.system(size: 12, weight: .medium))
                        Text(rule.summary)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    Text(SSHTunnelPresentation.stateLabel(state))
                        .font(.system(size: 11))
                        .foregroundStyle(statusColor)
                }
            }

            if !invalidRules.isEmpty {
                Label(
                    "\(invalidRules.count) 条启用的转发规则无效，已排除。",
                    systemImage: "exclamationmark.triangle"
                )
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            }

            Divider()

            HStack {
                Text("保活 30 秒；连接断开后隧道随之关闭。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("复制参数") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(SSHTunnelPresentation.argumentsText(host: host), forType: .string)
                }
                .font(.system(size: 11))
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    private func icon(for kind: SSHForwardRule.Kind) -> String {
        switch kind {
        case .local: "arrow.right.to.line"
        case .remote: "arrow.left.to.line"
        case .dynamic: "network"
        }
    }
}

enum SSHTunnelPresentation {
    static func stateLabel(_ state: SSHConnectionState) -> String {
        switch state {
        case .connected, .terminalOpen:
            "已启用"
        case .connecting:
            "连接后启用"
        case .needsInput:
            "等待认证"
        case .failed:
            "未启用"
        case .disconnected, .cancelled:
            "已关闭"
        }
    }

    static func summary(
        ruleCount: Int,
        invalidRuleCount: Int = 0,
        hasJumpHost: Bool,
        state: SSHConnectionState
    ) -> String {
        var parts: [String] = []
        if hasJumpHost { parts.append("跳板") }
        if ruleCount > 0 { parts.append("\(ruleCount) 条隧道") }
        if invalidRuleCount > 0 { parts.append("\(invalidRuleCount) 条转发无效") }
        parts.append(stateLabel(state))
        return parts.joined(separator: " · ")
    }

    static func argumentsText(host: SSHHost) -> String {
        var lines: [String] = []
        if !host.trimmedJumpHost.isEmpty {
            lines.append("-J \(host.trimmedJumpHost)")
        }
        for rule in host.enabledForwardRules {
            if let arguments = rule.arguments {
                lines.append(arguments.joined(separator: " "))
            }
        }
        return lines.joined(separator: "\n")
    }
}
