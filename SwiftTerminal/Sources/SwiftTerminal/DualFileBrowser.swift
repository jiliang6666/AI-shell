import SwiftUI

enum FileBrowserDevice: Equatable {
    case local
    case ssh(SSHHost)
    case unselected

    var host: SSHHost? {
        if case .ssh(let host) = self { return host }
        return nil
    }

    var title: String {
        switch self {
        case .local: "本机"
        case .ssh(let host): host.displayName
        case .unselected: "选择 SSH 主机"
        }
    }

    var key: String {
        switch self {
        case .local: "local"
        case .ssh(let host): host.id.uuidString
        case .unselected: "none"
        }
    }
}

struct FileBrowserDestination: Equatable {
    let host: SSHHost?
    let directory: String

    static func ready(host: SSHHost?, path: String, draft: String, loaded: Bool, busy: Bool) -> Self? {
        guard loaded, !busy, path == draft, !path.isEmpty else { return nil }
        return Self(host: host, directory: path)
    }
}

struct FileBrowserPeer {
    let direction: String
    let symbol: String
    let destination: FileBrowserDestination?
    let report: (FileBrowserDestination?) -> Void

    var hint: String {
        guard let destination else { return "请先在\(direction)打开目标目录" }
        return "复制到\(destination.host?.displayName ?? "本机") · \(destination.directory)，保留源文件"
    }
}

enum TransferDirectory {
    static func normalized(_ input: String, remote: Bool) throws -> String {
        guard input.hasPrefix("/") || input == "~" || input.hasPrefix("~/"),
              !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw FileOperationError.invalidName("请输入以 / 或 ~/ 开头的目录路径。")
        }
        if !remote && input.hasPrefix("~") {
            return (input as NSString).expandingTildeInPath
        }
        return input
    }
}

struct DualFileBrowser: View {
    let hosts: [SSHHost]
    let showHiddenFiles: Bool
    let onQuote: (AIQuote) -> Void
    @State private var left = FileBrowserDevice.local
    @State private var right: FileBrowserDevice
    @State private var leftDirectory: FileBrowserDestination?
    @State private var rightDirectory: FileBrowserDestination?

    init(host: SSHHost?, hosts: [SSHHost], showHiddenFiles: Bool, onQuote: @escaping (AIQuote) -> Void) {
        self.hosts = hosts
        self.showHiddenFiles = showHiddenFiles
        self.onQuote = onQuote
        _right = State(initialValue: host.map(FileBrowserDevice.ssh) ?? .unselected)
    }

    var body: some View {
        HStack(spacing: 0) {
            pane(device: $left, directory: $leftDirectory, opposite: rightDirectory, isLeft: true)
            Divider()
            pane(device: $right, directory: $rightDirectory, opposite: leftDirectory, isLeft: false)
        }
    }

    private func pane(device: Binding<FileBrowserDevice>, directory: Binding<FileBrowserDestination?>,
                      opposite: FileBrowserDestination?, isLeft: Bool) -> some View {
        let current = device.wrappedValue
        let peer = FileBrowserPeer(direction: isLeft ? "右侧" : "左侧",
                                   symbol: isLeft ? "arrow.right" : "arrow.left",
                                   destination: opposite) { value in
            guard device.wrappedValue == current else { return }
            directory.wrappedValue = value
        }
        return VStack(spacing: 0) {
            Menu {
                Button {
                    directory.wrappedValue = nil
                    device.wrappedValue = .local
                } label: {
                    Label("本机", systemImage: current == .local ? "checkmark" : "laptopcomputer")
                }.disabled(current == .local)
                Divider()
                ForEach(hosts) { host in
                    Button {
                        directory.wrappedValue = nil
                        device.wrappedValue = .ssh(host)
                    } label: {
                        Label("\(host.displayName) · \(host.endpoint)",
                              systemImage: current.host?.id == host.id ? "checkmark" : "server.rack")
                    }.disabled(current.host?.id == host.id)
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: current == .local ? "laptopcomputer" : "server.rack")
                        .font(.title3).foregroundStyle(current == .local ? Color.secondary : .blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(current.title).font(.headline)
                        Text(current.host?.endpoint ?? (current == .local ? "本地文件" : "远程文件"))
                            .font(.caption).foregroundStyle(.secondary)
                    }.lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel("\(isLeft ? "左侧" : "右侧")位置，\(current.title)")
            .padding(.horizontal, 14).frame(height: 56).background(.bar)
            Divider()
            if current == .unselected {
                if hosts.isEmpty {
                    ContentUnavailableView("还没有 SSH 主机", systemImage: "server.rack",
                                           description: Text("从侧栏添加主机，或在上方选择本机。"))
                } else {
                    List(hosts) { host in
                        Button { device.wrappedValue = .ssh(host) } label: {
                            HStack {
                                Image(systemName: "server.rack").foregroundStyle(.blue)
                                VStack(alignment: .leading) {
                                    Text(host.displayName).fontWeight(.medium)
                                    Text(host.endpoint).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }.padding(.vertical, 5).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }.listStyle(.inset)
                }
            } else {
                FileBrowserPanel(host: current.host, peer: peer, showHiddenFiles: showHiddenFiles, onQuote: onQuote)
                    .id(current.key)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
