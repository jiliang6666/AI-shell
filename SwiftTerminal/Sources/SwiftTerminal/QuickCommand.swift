import Foundation

struct QuickCommand: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var command: String
}

struct QuickCommandStore: Sendable {
    private let fileURL: URL

    static let live = QuickCommandStore(
        fileURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftTerminal", isDirectory: true)
            .appendingPathComponent("quick-commands.json")
    )

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() throws -> [QuickCommand] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try JSONDecoder().decode([QuickCommand].self, from: Data(contentsOf: fileURL))
    }

    func save(_ commands: [QuickCommand]) throws {
        if FileManager.default.fileExists(atPath: fileURL.path) {
            // Preserve unreadable data instead of replacing it with an empty
            // list when a caller has recovered from a failed load.
            _ = try JSONDecoder().decode([QuickCommand].self, from: Data(contentsOf: fileURL))
        }
        try SecureFileIO.writePrivateFile(JSONEncoder().encode(commands), to: fileURL)
    }
}

extension Notification.Name {
    static let quickCommandsChanged = Notification.Name("SwiftTerminal.quickCommandsChanged")
}
