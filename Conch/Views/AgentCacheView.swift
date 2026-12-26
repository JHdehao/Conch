import SwiftUI

/// Settings › 视频与文件缓存: what the agent chats downloaded from a computer.
struct AgentCacheView: View {
    @State private var bytes: Int64?
    @State private var cleared = false

    var body: some View {
        Form {
            Section {
                LabeledContent("已用") {
                    Text(bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…")
                        .monospacedDigit()
                }
                Button("清理缓存", role: .destructive) {
                    AgentFileCache.clear()
                    bytes = 0
                    cleared = true
                }
                .disabled(bytes == 0)
            } footer: {
                Text(cleared ? "已清理。" : "代理聊天里看过的视频和下载过的文件。清理不影响电脑上的原件。")
            }
        }
        .conchGroupedBackground()
        .navigationTitle("视频与文件缓存")
        .task {
            bytes = await Task.detached { AgentFileCache.size() }.value
        }
    }
}
