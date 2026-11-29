import Foundation

struct MCPToolInvocationContext: Sendable {
    var serverID: UUID
    var toolName: String
    var isReadOnly: Bool
    /// True only when the server is configured to auto-run read-only tools and
    /// the tool itself declares that annotation.
    var autoApproved: Bool
}

struct AIToolInvocation: Sendable {
    var callID: String
    var name: String
    var argumentsJSON: Data
    var command: String?
    var isSavedAction: Bool = false
    var isSMBMutation: Bool = false
    var mcpTool: MCPToolInvocationContext? = nil

    var action: AIToolAction {
        if mcpTool != nil { return .mcp }
        switch name {
        case "inspect_target", "run_inspection":
            return .fixedInspection
        case "list_saved_actions":
            return .metadataRead
        case "run_saved_action":
            return isSMBMutation ? .nativeMutation : .savedShell
        case "run_command":
            return .arbitraryShell
        default:
            return .arbitraryShell
        }
    }
}

struct AIExecutionContext: Sendable {
    var sessionID: UUID
    var turnID: UUID
    var requestID: UUID
    var permission: AIPermissionMode
    var permissionVersion: Int64
    var target: AITargetSnapshot
    var terminalReady: Bool
    var terminalGeneration: UUID? = nil
}

enum AIPermissionOutcome: Equatable, Sendable {
    case allow(AIExecutionBackend)
    case deny(AIErrorCode)
    /// The command mutates state; run it only after the user confirms.
    case confirm
}

enum AIPermissionPolicy {
    static let allowedInspections = ["system", "disk", "docker", "services"]

    static func evaluate(_ invocation: AIToolInvocation, context: AIExecutionContext) -> AIPermissionOutcome {
        switch invocation.action {
        case .metadataRead:
            return .allow(.restrictedInspection)
        case .fixedInspection:
            switch context.permission {
            case .readOnly:
                return .allow(.restrictedInspection)
            case .terminalOnly, .fullAccess:
                if context.terminalReady { return .allow(.terminal) }
                if context.permission == .fullAccess { return .allow(.restrictedInspection) }
                return .deny(.terminalUnavailable)
            }
        case .savedShell:
            switch context.permission {
            case .readOnly:
                return ShellCommandSafety.isReadOnly(invocation.command ?? "")
                    ? (context.terminalReady ? .allow(.terminal) : .allow(.background))
                    : (context.terminalReady ? .confirm : .deny(.terminalUnavailable))
            case .terminalOnly:
                return context.terminalReady ? .allow(.terminal) : .deny(.terminalUnavailable)
            case .fullAccess:
                return context.terminalReady ? .allow(.terminal) : .allow(.background)
            }
        case .arbitraryShell:
            switch context.permission {
            case .readOnly:
                return ShellCommandSafety.isReadOnly(invocation.command ?? "")
                    ? (context.terminalReady ? .allow(.terminal) : .allow(.background))
                    : (context.terminalReady ? .confirm : .deny(.terminalUnavailable))
            case .terminalOnly:
                return context.terminalReady ? .allow(.terminal) : .deny(.terminalUnavailable)
            case .fullAccess:
                return context.terminalReady ? .allow(.terminal) : .allow(.background)
            }
        case .nativeMutation:
            switch context.permission {
            case .readOnly, .terminalOnly:
                return .deny(.permissionDenied)
            case .fullAccess:
                return .allow(.native)
            }
        case .mcp:
            guard let mcp = invocation.mcpTool else { return .deny(.permissionDenied) }
            switch context.permission {
            case .readOnly:
                guard mcp.isReadOnly else { return .deny(.permissionDenied) }
                return mcp.autoApproved ? .allow(.mcp) : .confirm
            case .terminalOnly, .fullAccess:
                return (mcp.isReadOnly && mcp.autoApproved) ? .allow(.mcp) : .confirm
            }
        }
    }
}
