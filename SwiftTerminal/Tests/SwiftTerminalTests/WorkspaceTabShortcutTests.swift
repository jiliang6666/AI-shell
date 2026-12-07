import Foundation
import Testing
@testable import SwiftTerminal

struct WorkspaceTabShortcutTests {
    @Test("Command-number shortcuts use one-based tab positions")
    func tabNumbersAreOneBased() {
        let sessions = (0..<12).map { _ in TerminalSession(host: nil) }

        #expect(WorkspaceTabSelectionPolicy.session(atTabNumber: 1, in: sessions)?.id == sessions[0].id)
        #expect(WorkspaceTabSelectionPolicy.session(atTabNumber: 9, in: sessions)?.id == sessions[8].id)
    }

    @Test("Command-number shortcuts ignore tabs that do not exist")
    func missingTabsAreIgnored() {
        let sessions = (0..<2).map { _ in TerminalSession(host: nil) }

        #expect(WorkspaceTabSelectionPolicy.session(atTabNumber: 0, in: sessions) == nil)
        #expect(WorkspaceTabSelectionPolicy.session(atTabNumber: 3, in: sessions) == nil)
        #expect(WorkspaceTabSelectionPolicy.session(atTabNumber: 1, in: []) == nil)
    }
}
