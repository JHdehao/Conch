import SwiftUI
#if canImport(QuickLookThumbnailing)
import QuickLookThumbnailing
#endif

/// 通过 `[[conch-doc:/绝对路径]]` / `[[conch-file:/绝对路径]]` 指向的文档卡片，
/// 也用于内置助手生成到本地的 pdf / docx / pptx / xlsx 等文件。
///
/// 远程文件按需经 SFTP 拉取并缓存到本地；卡片内用 QuickLook 生成首页缩略图，
/// 点击卡片直接调起原生 QuickLook 全屏预览（翻页 / 缩放 / 切换工作表）。
struct InlineDocumentCard: View {
    enum Source {
        case localFile(URL)
        case remote(Attachment, fetch: (Attachment) async throws -> URL)
    }

    let source: Source
    var height: CGFloat = 210

    @Environment(\.colorScheme) private var colorScheme
    @State private var localURL: URL?
    @State private var loadedTaskID: String?
    @State private var loading = true
    @State private var error: String?
    @State private var thumbnail: Image?
    @State private var fileSize: Int?
    @State private var previewURL: URL?

    init(fileURL: URL, height: CGFloat = 210) {
        self.source = .localFile(fileURL)
        self.height = height
    }

    init(attachment: Attachment, height: CGFloat = 210, fetch: @escaping (Attachment) async throws -> URL) {
        self.source = .remote(attachment, fetch: fetch)
        self.height = height
    }

    /// 匹配 pdf / docx / doc / pptx / ppt / xlsx / xls。
    static func isDocumentFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ["pdf", "docx", "doc", "pptx", "ppt", "xlsx", "xls"].contains(ext)
    }

    private var isRemote: Bool {
        if case .remote = source { return true }
        return false
    }

    private var extensionName: String {
        switch source {
        case .localFile(let url):
            return url.pathExtension.lowercased()
        case .remote(let attachment, _):
            let fromName = (attachment.name as NSString).pathExtension.lowercased()
            if !fromName.isEmpty { return fromName }
            if let path = attachment.remotePath {
                return (path as NSString).pathExtension.lowercased()
            }
            return ""
        }
    }

    private var title: String {
        switch source {
        case .localFile(let url):
            return url.lastPathComponent
        case .remote(let attachment, _):
            if !attachment.name.isEmpty { return attachment.name }
            if let path = attachment.remotePath {
                let name = (path as NSString).lastPathComponent
                if !name.isEmpty { return name }
            }
            return "document"
        }
    }

    private var taskID: String {
        switch source {
        case .localFile(let url):
            return "file:\(url.path)"
        case .remote(let attachment, _):
            return "remote:\(attachment.id.uuidString)"
        }
    }

    private var badgeText: String {
        switch extensionName {
        case "pdf": return "PDF"
        case "doc", "docx": return "Word"
        case "ppt", "pptx": return "PPT"
        case "xls", "xlsx": return "Excel"
        default: return "文档"
        }
    }

    private var badgeColor: Color {
        switch extensionName {
        case "pdf": return .red
        case "doc", "docx": return .blue
        case "ppt", "pptx": return .orange
        case "xls", "xlsx": return .green
        default: return .accentColor
        }
    }

    private var fallbackSymbol: String {
        switch extensionName {
        case "pdf": return "doc.richtext"
        case "doc", "docx": return "doc.text"
        case "ppt", "pptx": return "rectangle.on.rectangle"
        case "xls", "xlsx": return "tablecells"
        default: return "doc"
        }
    }

    private var sizeText: String? {
        if let fileSize, fileSize > 0 {
            return ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
        }
        if case .remote(let attachment, _) = source, attachment.byteCount > 0 {
            return attachment.formattedSize
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
                .opacity(colorScheme == .dark ? 0.25 : 0.5)
            previewArea
            footer
        }
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            if let localURL { previewURL = localURL }
        }
        .task(id: taskID) { await load(forceRedownload: false) }
        .conchQuickLook($previewURL)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(badgeText)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(badgeColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .accessibilityLabel("\(badgeText) 文档")
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if isRemote {
                Button {
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 28)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .disabled(loading)
                .accessibilityLabel("刷新")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var previewArea: some View {
        ZStack {
            if let thumbnail {
                thumbnail
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(8)
            } else if loading {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载 \(title)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: error == nil ? fallbackSymbol : "exclamationmark.triangle")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    if let error {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 16)
                    } else {
                        Text(sizeText ?? badgeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(Color.white.opacity(colorScheme == .dark ? 0.04 : 0.5))
        .clipped()
    }

    private var footer: some View {
        HStack(spacing: 5) {
            Image(systemName: "hand.tap")
                .font(.caption2)
                .foregroundStyle(.tint)
            Text(localURL != nil ? "点击全屏预览" : "加载后可全屏预览")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if let sizeText {
                Text(sizeText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func refresh() async {
        await load(forceRedownload: true)
    }

    private func load(forceRedownload: Bool) async {
        if loadedTaskID != taskID {
            localURL = nil
            thumbnail = nil
            fileSize = nil
            previewURL = nil
            loadedTaskID = taskID
        }
        loading = localURL == nil
        error = nil

        switch source {
        case .localFile(let url):
            if FileManager.default.fileExists(atPath: url.path) {
                localURL = url
            } else {
                localURL = nil
                thumbnail = nil
                fileSize = nil
                error = "找不到文件：\(url.lastPathComponent)"
                loading = false
                return
            }

        case .remote(let attachment, let fetch):
            if forceRedownload, let cached = localURL {
                try? FileManager.default.removeItem(at: cached)
                localURL = nil
                thumbnail = nil
                fileSize = nil
                previewURL = nil
                loading = true
            }
            do {
                let url = try await fetch(attachment)
                guard !Task.isCancelled else { return }
                // 来源切换后旧任务的结果可能晚到，直接丢弃。
                guard loadedTaskID == taskID else { return }
                localURL = url
            } catch {
                guard !Task.isCancelled else { return }
                guard loadedTaskID == taskID else { return }
                localURL = nil
                thumbnail = nil
                fileSize = nil
                self.error = error.localizedDescription
                loading = false
                return
            }
        }

        guard !Task.isCancelled else { return }
        loading = false
        guard let localURL else { return }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
           let size = attrs[.size] as? NSNumber {
            fileSize = size.intValue
        }
        await generateThumbnail(for: localURL)
    }

    private func generateThumbnail(for url: URL) async {
        #if canImport(QuickLookThumbnailing)
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: 900, height: 562),
            scale: 2,
            representationTypes: .thumbnail
        )
        do {
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            guard !Task.isCancelled, loadedTaskID == taskID, localURL == url else { return }
            #if os(iOS)
            thumbnail = Image(uiImage: representation.uiImage)
            #elseif os(macOS)
            thumbnail = Image(nsImage: representation.nsImage)
            #endif
        } catch {
            // 缩略图生成失败（如不支持的格式）：保留文件图标与大小回退，不覆盖主流程错误状态。
            guard !Task.isCancelled, loadedTaskID == taskID else { return }
            thumbnail = nil
        }
        #else
        _ = url
        #endif
    }
}
