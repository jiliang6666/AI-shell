import Foundation
import Testing
@testable import SwiftTerminal

struct MCPPermissionTests {
    private func context(_ mode: AIPermissionMode) -> AIExecutionContext {
        AIExecutionContext(
            sessionID: UUID(),
            turnID: UUID(),
            requestID: UUID(),
            permission: mode,
            permissionVersion: 1,
            target: .local(workingDirectory: nil),
            terminalReady: false
        )
    }

    private func invocation(readOnly: Bool, autoApproved: Bool) -> AIToolInvocation {
        AIToolInvocation(
            callID: "call",
            name: "mcp_files_read",
            argumentsJSON: Data(),
            mcpTool: MCPToolInvocationContext(
                serverID: UUID(),
                toolName: "read_file",
                isReadOnly: readOnly,
                autoApproved: autoApproved
            )
        )
    }

    @Test("Read-only MCP tools require explicit automatic approval or confirmation")
    func readOnlyMode() {
        #expect(AIPermissionPolicy.evaluate(invocation(readOnly: true, autoApproved: false), context: context(.readOnly))
            == .confirm)
        #expect(AIPermissionPolicy.evaluate(invocation(readOnly: true, autoApproved: true), context: context(.readOnly))
            == .allow(.mcp))
        #expect(AIPermissionPolicy.evaluate(invocation(readOnly: false, autoApproved: true), context: context(.readOnly))
            == .deny(.permissionDenied))
    }

    @Test("Other modes confirm MCP calls unless read-only auto approval is on")
    func confirmationModes() {
        #expect(AIPermissionPolicy.evaluate(invocation(readOnly: true, autoApproved: false), context: context(.terminalOnly))
            == .confirm)
        #expect(AIPermissionPolicy.evaluate(invocation(readOnly: true, autoApproved: true), context: context(.fullAccess))
            == .allow(.mcp))
        #expect(AIPermissionPolicy.evaluate(invocation(readOnly: false, autoApproved: true), context: context(.fullAccess))
            == .confirm)
    }

    @Test("Tool action reports MCP even when the function name is opaque")
    func actionClassification() {
        #expect(invocation(readOnly: true, autoApproved: false).action == .mcp)
    }

    @Test("Older command metadata still decodes without MCP fields")
    func legacyMetadataDecoding() throws {
        let data = Data(#"{"status":"completed","command":"pwd","purpose":"检查目录"}"#.utf8)
        let metadata = try JSONDecoder().decode(AICommandResultMetadata.self, from: data)

        #expect(metadata.toolName == nil)
        #expect(metadata.receiptID == nil)
    }
}
