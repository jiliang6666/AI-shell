import Testing
@testable import SwiftTerminal

struct CommandPaletteTests {
    private func entry(
        id: String,
        title: String,
        subtitle: String = "",
        group: String = "操作",
        keywords: [String] = []
    ) -> CommandPaletteEntry {
        CommandPaletteEntry(
            id: id,
            title: title,
            subtitle: subtitle,
            systemImage: "terminal",
            group: group,
            keywords: keywords,
            action: {}
        )
    }

    @Test("Empty query keeps the original order")
    func emptyQueryPreservesOrder() {
        let entries = [
            entry(id: "a", title: "终端"),
            entry(id: "b", title: "文件")
        ]

        #expect(CommandPaletteFilter.ranked(entries, query: "   ").map(\.id) == ["a", "b"])
    }

    @Test("Title matches rank before subtitle and keyword matches")
    func titleMatchesRankHigher() {
        let entries = [
            entry(id: "subtitle", title: "新建终端", subtitle: "nas.example.com"),
            entry(id: "title", title: "NAS", subtitle: "主机"),
            entry(id: "keyword", title: "远程连接", keywords: ["nas"])
        ]

        let result = CommandPaletteFilter.ranked(entries, query: "nas")

        #expect(result.first?.id == "title")
        #expect(result.map(\.id).contains("subtitle"))
        #expect(result.map(\.id).contains("keyword"))
    }

    @Test("Every token has to match one of the searchable fields")
    func allTokensMustMatch() {
        let entries = [
            entry(id: "match", title: "上传文件", subtitle: "NAS", keywords: ["transfer"]),
            entry(id: "partial", title: "上传文件", subtitle: "本机")
        ]

        #expect(CommandPaletteFilter.ranked(entries, query: "上传 nas").map(\.id) == ["match"])
        #expect(CommandPaletteFilter.ranked(entries, query: "上传 transfer").map(\.id) == ["match"])
    }
}
