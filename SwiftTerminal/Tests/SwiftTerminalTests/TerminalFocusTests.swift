import AppKit
import Foundation
import Testing
@testable import SwiftTerminal

@Test("Selecting a terminal transfers keyboard focus from the previous responder")
@MainActor
func terminalRegistryFocusesSelectedPane() throws {
    _ = NSApplication.shared
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered,
        defer: false
    )
    defer { window.orderOut(nil) }
    let pane = TerminalPaneView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
    window.contentView?.addSubview(pane)
    let id = UUID()
    let registry = TerminalViewRegistry()
    registry.register(pane, proofSource: .unavailable(generation: pane.connectionGeneration), for: id)
    window.makeFirstResponder(nil)
    #expect(registry.focus(id: id, in: window))
    #expect(window.firstResponder === pane)
    #expect(!registry.focus(id: UUID(), in: window))
    #expect(window.firstResponder === pane)
}
