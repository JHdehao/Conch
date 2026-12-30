import AVKit
import ImageIO
#if os(iOS)
import Photos
#endif
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Thumbnails

/// A small CGImage of an image file or image data, decoded off the main thread.
private enum Thumbnailer {
    static func make(from data: Data, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return make(from: source, maxPixel: maxPixel)
    }

    static func make(from url: URL, maxPixel: Int) -> CGImage? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           let cg = make(from: source, maxPixel: maxPixel) {
            return cg
        }
        if let data = try? Data(contentsOf: url) {
            return make(from: data, maxPixel: maxPixel)
        }
        return nil
    }

    private static func make(from source: CGImageSource, maxPixel: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// An image tile, or an icon for anything that isn't a (local) image.
struct AttachmentTile: View {
    let attachment: Attachment
    var size: CGFloat = 88
    /// When true (single inline image), renders with the image's natural aspect ratio instead of a square crop.
    var naturalAspect = false
    /// Supplied by the gallery once a tap-to-open download completes, so a tile whose earlier fetch failed refreshes too.
    var downloadedURL: URL? = nil
    /// Gets a local copy of an image that's only on the server (from history or inline media).
    var fetch: ((Attachment) async throws -> URL)?
    @State private var image: CGImage?
    @State private var isLoading = false
    @CurrentTheme private var theme

    private var cornerRadius: CGFloat { naturalAspect ? 12 : size * 0.14 }

    private func fittedSize(for cg: CGImage) -> CGSize {
        let w = CGFloat(max(cg.width, 1))
        let h = CGFloat(max(cg.height, 1))
        let maxW: CGFloat = 230
        let maxH: CGFloat = 220
        let scale = min(maxW / w, maxH / h, 1)
        let fw = max(w * scale, 64)
        let fh = max(h * scale, 64)
        return CGSize(width: min(fw, maxW), height: min(fh, maxH))
    }

    var body: some View {
        Group {
            if let image, naturalAspect {
                let box = fittedSize(for: image)
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .frame(width: box.width, height: box.height)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    }
            } else {
                ZStack {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFill()
                    } else {
                        theme.chrome.cardColor
                        VStack(spacing: 5) {
                            if isLoading {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: attachment.symbol)
                                    .font(.system(size: min(size * 0.26, 28)))
                                    .foregroundStyle(.tint)
                            }
                            Text(attachment.name)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 6)
                        }
                    }
                }
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
            }
        }
        .task(id: TaskKey(id: attachment.id, remotePath: attachment.remotePath, downloadedURL: downloadedURL)) {
            guard attachment.category == .image else { return }
            var url = downloadedURL ?? attachment.localURL ?? AgentFileCache.cachedURL(for: attachment)
            if url == nil, let fetch {
                isLoading = true
                defer { isLoading = false }
                for attempt in 0..<2 {
                    if Task.isCancelled { return }
                    if let fetched = try? await fetch(attachment) {
                        url = fetched
                        break
                    }
                    if attempt == 0 {
                        try? await Task.sleep(for: .milliseconds(1200))
                    }
                }
            }
            guard let url, !Task.isCancelled else { return }
            let pixels = Int((naturalAspect ? 240 : size) * 3)
            image = await Task.detached { Thumbnailer.make(from: url, maxPixel: pixels) }.value
        }
    }

    private struct TaskKey: Equatable {
        let id: UUID
        let remotePath: String?
        let downloadedURL: URL?
    }
}

/// A file as a compact card: icon, name, size.
struct AttachmentChip: View {
    let attachment: Attachment
    @CurrentTheme private var theme

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: attachment.symbol)
                .font(.system(size: 15))
                .foregroundStyle(.tint)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(attachment.name)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(attachment.byteCount > 0 ? attachment.formattedSize : (attachment.type.localizedDescription ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.leading, 7)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: 260, alignment: .leading)
        .background(theme.chrome.cardColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
    }
}

// MARK: - In a message

/// The files sent with a message: images as tiles, other files as chips, right
/// aligned above the user's bubble. Tapping opens a preview; `fetch` gets a local
/// copy of one that only exists on the server (from history).
struct AttachmentGallery: View {
    let attachments: [Attachment]
    /// Right-aligned under a user's message; left-aligned under the agent's reply.
    var alignsRight = true
    var fetch: ((Attachment) async throws -> URL)?
    @State private var preview: URL?
    @State private var playback: Playback?
    @State private var loading: UUID?
    @State private var failure: String?
    @State private var downloaded: [UUID: URL] = [:]

    private struct Playback: Identifiable {
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        let images = attachments.filter { $0.category == .image }
        let videos = attachments.filter(\.isVideo)
        let files = attachments.filter { $0.category != .image && !$0.isVideo }
        VStack(alignment: alignsRight ? .trailing : .leading, spacing: 6) {
            if !images.isEmpty {
                FlowLayout(spacing: 6, alignment: alignsRight ? .trailing : .leading) {
                    ForEach(images) { attachment in
                        button(for: attachment) {
                            AttachmentTile(
                                attachment: attachment,
                                size: images.count == 1 ? 150 : 96,
                                naturalAspect: images.count == 1,
                                downloadedURL: downloaded[attachment.id],
                                fetch: fetch
                            )
                        }
                    }
                }
            }
            if !videos.isEmpty {
                FlowLayout(spacing: 6, alignment: alignsRight ? .trailing : .leading) {
                    ForEach(videos) { attachment in
                        button(for: attachment) { VideoTile(attachment: attachment, size: videos.count == 1 ? 150 : 96, fetch: fetch) }
                    }
                }
            }
            ForEach(files) { attachment in
                button(for: attachment) { AttachmentChip(attachment: attachment) }
            }
            if let failure {
                Text(failure).font(.caption).foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: alignsRight ? .trailing : .leading)
        .conchQuickLook($preview)
        #if os(iOS)
        .fullScreenCover(item: $playback) { VideoSheet(url: $0.url) }
        #else
        .sheet(item: $playback) { VideoSheet(url: $0.url) }
        #endif
    }

    private func button<Label: View>(for attachment: Attachment, @ViewBuilder label: () -> Label) -> some View {
        Button { open(attachment) } label: {
            label()
                .overlay {
                    if loading == attachment.id { ProgressView().controlSize(.small) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(attachment.name)
    }

    private func open(_ attachment: Attachment) {
        if attachment.isVideo { play(attachment); return }
        if let url = downloaded[attachment.id] ?? attachment.localURL ?? AgentFileCache.cachedURL(for: attachment) {
            downloaded[attachment.id] = url
            preview = url
            return
        }
        guard let fetch, loading == nil else { return }
        loading = attachment.id
        failure = nil
        Task {
            do {
                let url = try await fetch(attachment)
                downloaded[attachment.id] = url
                preview = url
            } catch {
                failure = String(localized: "打不开“\(attachment.name)”：\(TerminalSession.describe(error))")
            }
            loading = nil
        }
    }

    /// AVPlayer needs the whole file locally: SFTP has no range reads to stream from.
    private func play(_ attachment: Attachment) {
        if let url = attachment.localURL { playback = Playback(url: url); return }
        guard let fetch, loading == nil else { return }
        loading = attachment.id
        failure = nil
        Task {
            do {
                playback = Playback(url: try await fetch(attachment))
            } catch {
                failure = String(localized: "打不开“\(attachment.name)”：\(TerminalSession.describe(error))")
            }
            loading = nil
        }
    }
}

/// A video's first frame with a play badge; tapping is handled by the gallery.
struct VideoTile: View {
    let attachment: Attachment
    var size: CGFloat = 96
    /// Gets a local copy of a clip that's only on the server (from history).
    var fetch: ((Attachment) async throws -> URL)?
    @State private var frame: CGImage?
    @CurrentTheme private var theme

    var body: some View {
        ZStack {
            theme.chrome.cardColor
            if let frame {
                Image(decorative: frame, scale: 1)
                    .resizable()
                    .scaledToFill()
                Image(systemName: "play.circle.fill")
                    .font(.system(size: size * 0.3))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.45))
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "play.rectangle")
                        .font(.system(size: size * 0.26))
                        .foregroundStyle(.tint)
                    Text(attachment.name)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 4)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: size * 0.14, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .task(id: attachment.id) {
            // A clip the agent pointed at is still on the computer: download it once for
            // the first frame, then the play tap finds it in Caches.
            // 天花板: 大文件取帧会先整包下载，需要时改成远端抽一帧。
            var url = attachment.localURL
            if url == nil, let fetch { url = try? await fetch(attachment) }
            guard let url else { return }
            let pixels = Int(size * 3)
            frame = await Task.detached {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: pixels, height: pixels)
                return try? await generator.image(at: .zero).image
            }.value
        }
    }
}

/// Full-screen playback for a local clip.
struct VideoSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer

    init(url: URL) {
        self.url = url
        _player = State(initialValue: AVPlayer(url: url))
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: player)
                .ignoresSafeArea()
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.5))
                    .padding(16)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
        .onAppear {
            #if os(iOS)
            // 视频播放器要压过静音拨片，和系统播放器一致。
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .moviePlayback)
            try? session.setActive(true)
            #endif
            player.play()
        }
        .onDisappear {
            player.pause()
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }
}

/// Images a tool returned, as a row of tiles; tapping opens one full size.
struct ToolImages: View {
    let images: [Data]
    @State private var thumbnails: [CGImage?] = []
    @State private var preview: URL?

    var body: some View {
        FlowLayout(spacing: 6, alignment: .leading) {
            ForEach(Array(thumbnails.enumerated()), id: \.offset) { index, image in
                if let image {
                    Button { open(index) } label: {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 220, maxHeight: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .conchQuickLook($preview)
        .task(id: images.map(\.count)) {
            let images = images
            // Decode off the main actor and keep the bitmap small: these are thumbnails.
            // Keep a same-length array (nil for failures) so tile index still maps to `images`.
            thumbnails = await Task.detached { images.map { Thumbnailer.make(from: $0, maxPixel: 520) } }.value
        }
    }

    private func open(_ index: Int) {
        guard images.indices.contains(index) else { return }
        let url = FileManager.default.temporaryDirectory.appending(path: "conch-tool-image-\(index)-\(images[index].hashValue).png")
        try? images[index].write(to: url)
        preview = url
    }
}

// MARK: - Composing

/// Attachments waiting to be sent, above the text field, each with a remove button.
struct PendingAttachments: View {
    @Binding var attachments: [Attachment]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    Group {
                        if attachment.category == .image {
                            AttachmentTile(attachment: attachment, size: 58)
                        } else {
                            AttachmentChip(attachment: attachment).frame(height: 58)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        Button {
                            withAnimation(.snappy(duration: 0.2)) { attachments.removeAll { $0.id == attachment.id } }
                            AttachmentStore.remove([attachment])
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 17))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.black.opacity(0.55))
                        }
                        .buttonStyle(.plain)
                        .offset(x: 5, y: -5)
                        .accessibilityLabel("移除 \(attachment.name)")
                    }
                }
            }
            .padding(.top, 6)
            .padding(.trailing, 6)
        }
    }
}

/// The "+" button: on iOS opens a modern attachment sheet (recent photos strip + camera first,
/// then files & videos); on macOS keeps a compact menu.
struct AttachButton: View {
    @Binding var attachments: [Attachment]
    @Binding var error: String?
    var size: CGFloat = 18
    @State private var choosingPhotos = false
    @State private var choosingVideos = false
    @State private var choosingFiles = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var videoItems: [PhotosPickerItem] = []
    #if os(iOS)
    @State private var showingSheet = false
    @State private var takingPhoto = false
    @State private var pendingAction: SheetAction?

    private enum SheetAction {
        case camera, allPhotos, files, videos
    }
    #endif

    var body: some View {
        #if os(iOS)
        Button { showingSheet = true } label: {
            plusGlyph
        }
        .buttonStyle(.plain)
        .help("添加照片、视频或文件")
        .sheet(isPresented: $showingSheet, onDismiss: runPendingAction) {
            ModernAttachSheet(
                hasPasteImage: Pasteboard.hasImage,
                onPickRecent: { picked in
                    attachments.append(contentsOf: picked)
                },
                onError: { message in
                    error = message
                },
                onPasteImage: {
                    pasteImage()
                },
                onCamera: {
                    pendingAction = .camera
                    showingSheet = false
                },
                onViewAllPhotos: {
                    pendingAction = .allPhotos
                    showingSheet = false
                },
                onAddFiles: {
                    pendingAction = .files
                    showingSheet = false
                },
                onAddVideos: {
                    pendingAction = .videos
                    showingSheet = false
                }
            )
            .presentationDetents([.height(Pasteboard.hasImage ? 356 : 308), .medium])
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(28)
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $photoItems, maxSelectionCount: 10, matching: .images)
        .photosPicker(isPresented: $choosingVideos, selection: $videoItems, maxSelectionCount: 4, matching: .videos)
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(urls) }
        }
        .onChange(of: photoItems) {
            let items = photoItems
            photoItems = []
            Task { await addPhotos(items) }
        }
        .onChange(of: videoItems) {
            let items = videoItems
            videoItems = []
            Task { await addVideos(items) }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { data in
                takingPhoto = false
                guard let data else { return }
                do {
                    attachments.append(try AttachmentStore.importImage(data, name: String(localized: "照片")))
                } catch {
                    self.error = error.localizedDescription
                }
            }
            .ignoresSafeArea()
        }
        #else
        Menu {
            Button { choosingPhotos = true } label: { Label("照片", systemImage: "photo.on.rectangle") }
            Button { choosingFiles = true } label: { Label("文件…", systemImage: "folder") }
            Button { choosingVideos = true } label: { Label("视频", systemImage: "play.circle") }
            if Pasteboard.hasImage {
                Button(action: pasteImage) { Label("粘贴图片", systemImage: "doc.on.clipboard") }
            }
        } label: {
            plusGlyph
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("添加照片或文件")
        .photosPicker(isPresented: $choosingPhotos, selection: $photoItems, maxSelectionCount: 10, matching: .images)
        .photosPicker(isPresented: $choosingVideos, selection: $videoItems, maxSelectionCount: 4, matching: .videos)
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(urls) }
        }
        .onChange(of: photoItems) {
            let items = photoItems
            photoItems = []
            Task { await addPhotos(items) }
        }
        .onChange(of: videoItems) {
            let items = videoItems
            videoItems = []
            Task { await addVideos(items) }
        }
        #endif
    }

    private var plusGlyph: some View {
        // A finger-sized target around a small glyph.
        Image(systemName: "plus.circle")
            .font(.system(size: size))
            .foregroundStyle(.secondary)
            .frame(width: size + 16, height: size + 16)
            .contentShape(Rectangle())
            .padding(-8)
    }

    #if os(iOS)
    private func runPendingAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .camera: takingPhoto = true
        case .allPhotos: choosingPhotos = true
        case .files: choosingFiles = true
        case .videos: choosingVideos = true
        }
    }
    #endif

    private func add(_ urls: [URL]) {
        for url in urls {
            do {
                attachments.append(try AttachmentStore.importFile(at: url))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        for (index, item) in items.enumerated() {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let name = String(localized: "照片") + (items.count > 1 ? "-\(index + 1)" : "")
                attachments.append(try AttachmentStore.importImage(data, name: name))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func addVideos(_ items: [PhotosPickerItem]) async {
        for item in items {
            do {
                guard let clip = try await item.loadTransferable(type: ImportedVideoFile.self) else { continue }
                defer { try? FileManager.default.removeItem(at: clip.url) }
                attachments.append(try AttachmentStore.importFile(at: clip.url))
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func pasteImage() {
        guard let data = Pasteboard.imageData else {
            error = String(localized: "剪贴板里的图片读不出来，可以存到相册后用“照片”添加。")
            return
        }
        do {
            attachments.append(try AttachmentStore.importImage(data, name: String(localized: "粘贴的图片")))
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Streams a picked video from PhotosPicker to a temporary file without buffering the whole movie in memory.
private struct ImportedVideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appending(path: "conch-video-\(UUID().uuidString.prefix(8)).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return ImportedVideoFile(url: dest)
        }
    }
}

#if os(iOS)
/// Modern bottom attachment sheet: recent photo strip with camera tile on top,
/// followed by a grouped action card (files, videos, clipboard).
private struct ModernAttachSheet: View {
    let hasPasteImage: Bool
    let onPickRecent: ([Attachment]) -> Void
    let onError: (String) -> Void
    let onPasteImage: () -> Void
    let onCamera: () -> Void
    let onViewAllPhotos: () -> Void
    let onAddFiles: () -> Void
    let onAddVideos: () -> Void

    @Environment(\.dismiss) private var dismiss
    @CurrentTheme private var theme
    @State private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var recentAssets: [PHAsset] = []
    @State private var selectedIDs: [String] = []
    @State private var importing = false

    private let tileSize: CGFloat = 92

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Top bar: 资源库  ...  查看全部 / 添加 (N)
            HStack {
                Text("资源库")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if !selectedIDs.isEmpty {
                    Button {
                        Task { await confirmSelection() }
                    } label: {
                        HStack(spacing: 5) {
                            if importing {
                                ProgressView().controlSize(.mini).tint(.white)
                            }
                            Text("添加 (\(selectedIDs.count))")
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.accentColor, in: Capsule())
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(importing)
                } else {
                    Button("查看全部", action: onViewAllPhotos)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)

            // Horizontal photo strip: camera first, then recent library thumbnails.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    if CameraPicker.isAvailable {
                        Button(action: onCamera) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(theme.chrome.cardColor)
                                Image(systemName: "camera")
                                    .font(.system(size: 26, weight: .regular))
                                    .foregroundStyle(.primary)
                            }
                            .frame(width: tileSize, height: tileSize)
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("拍照")
                    }

                    if authStatus == .authorized || authStatus == .limited {
                        ForEach(recentAssets, id: \.localIdentifier) { asset in
                            RecentPhotoTile(
                                asset: asset,
                                size: tileSize,
                                selectionOrder: selectedIDs.firstIndex(of: asset.localIdentifier).map { $0 + 1 }
                            ) {
                                toggleSelection(asset.localIdentifier)
                            }
                        }
                        if recentAssets.isEmpty {
                            Button(action: onViewAllPhotos) {
                                VStack(spacing: 6) {
                                    Image(systemName: "photo.on.rectangle")
                                        .font(.system(size: 22))
                                        .foregroundStyle(.secondary)
                                    Text("选择照片")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(width: tileSize, height: tileSize)
                                .background(theme.chrome.cardColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        Button {
                            if authStatus == .notDetermined {
                                Task { await requestLibraryAccess() }
                            } else if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "photo.stack")
                                    .font(.system(size: 22))
                                    .foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("预览最近照片")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text(authStatus == .notDetermined ? "允许访问相册以快速勾选" : "在系统设置中开启相册权限")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.horizontal, 14)
                            .frame(height: tileSize)
                            .background(theme.chrome.cardColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }

            // Grouped action rows card (matching iOS modern bottom sheet style).
            VStack(spacing: 0) {
                if hasPasteImage {
                    sheetRow(title: "粘贴图片", symbol: "doc.on.clipboard") {
                        onPasteImage()
                        dismiss()
                    }
                    Divider().padding(.leading, 52)
                }
                sheetRow(title: "添加文件", symbol: "paperclip", action: onAddFiles)
                Divider().padding(.leading, 52)
                sheetRow(title: "添加视频", symbol: "play.circle", action: onAddVideos)
            }
            .background(theme.chrome.cardColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            }
            .padding(.horizontal, 16)

            Spacer(minLength: 0)
        }
        .background(theme.chrome.canvasColor.ignoresSafeArea())
        .task {
            if authStatus == .notDetermined {
                await requestLibraryAccess()
            } else if authStatus == .authorized || authStatus == .limited {
                loadRecentAssets()
            }
        }
    }

    private func sheetRow(title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 18))
                    .foregroundStyle(.primary)
                    .frame(width: 24)
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func requestLibraryAccess() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authStatus = status
        if status == .authorized || status == .limited {
            loadRecentAssets()
        }
    }

    private func loadRecentAssets() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 24
        let result = PHAsset.fetchAssets(with: .image, options: options)
        var list: [PHAsset] = []
        list.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in
            list.append(asset)
        }
        recentAssets = list
    }

    private func toggleSelection(_ id: String) {
        if let idx = selectedIDs.firstIndex(of: id) {
            selectedIDs.remove(at: idx)
        } else if selectedIDs.count < 10 {
            selectedIDs.append(id)
        }
    }

    private func confirmSelection() async {
        guard !selectedIDs.isEmpty, !importing else { return }
        importing = true
        defer { importing = false }
        let lookup = Dictionary(uniqueKeysWithValues: recentAssets.map { ($0.localIdentifier, $0) })
        var imported: [Attachment] = []
        for (index, id) in selectedIDs.enumerated() {
            guard let asset = lookup[id] else { continue }
            do {
                guard let data = await Self.loadImageData(for: asset) else { continue }
                let name = String(localized: "照片") + (selectedIDs.count > 1 ? "-\(index + 1)" : "")
                imported.append(try AttachmentStore.importImage(data, name: name))
            } catch {
                onError(error.localizedDescription)
            }
        }
        if !imported.isEmpty {
            onPickRecent(imported)
        }
        dismiss()
    }

    private static func loadImageData(for asset: PHAsset) async -> Data? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            options.version = .current
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }
}

private struct RecentPhotoTile: View {
    let asset: PHAsset
    let size: CGFloat
    let selectionOrder: Int?
    let onTap: () -> Void

    @State private var thumbnail: UIImage?
    @CurrentTheme private var theme

    private var isSelected: Bool { selectionOrder != nil }

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        theme.chrome.cardColor
                    }
                }
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 2 : 0.5)
                }

                // Top-right circular selection badge (matches modern iOS library sheet).
                ZStack {
                    if let order = selectionOrder {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 24, height: 24)
                        Text(verbatim: "\(order)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                    } else {
                        Circle()
                            .fill(Color.black.opacity(0.22))
                            .frame(width: 24, height: 24)
                        Circle()
                            .strokeBorder(Color.white.opacity(0.9), lineWidth: 1.8)
                            .frame(width: 24, height: 24)
                    }
                }
                .padding(7)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: asset.localIdentifier) {
            let target = CGSize(width: size * 3, height: size * 3)
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(for: asset, targetSize: target, contentMode: .aspectFill, options: options) { image, _ in
                if let image {
                    Task { @MainActor in thumbnail = image }
                }
            }
        }
    }
}
#endif

#if os(iOS)
/// The system camera, returning the photo as JPEG (nil when cancelled).
struct CameraPicker: UIViewControllerRepresentable {
    let completion: (Data?) -> Void

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let completion: (Data?) -> Void

        init(completion: @escaping (Data?) -> Void) {
            self.completion = completion
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            // importImage scales and re-encodes it; high quality here avoids a double loss.
            completion((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.95))
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            completion(nil)
        }
    }
}
#endif

extension View {
    /// Accepts files and images dropped onto this view as attachments.
    func acceptsAttachmentDrops(_ attachments: Binding<[Attachment]>, failure: Binding<String?>) -> some View {
        dropDestination(for: URL.self) { urls, _ in
            var added = false
            for url in urls where url.isFileURL {
                do {
                    attachments.wrappedValue.append(try AttachmentStore.importFile(at: url))
                    added = true
                } catch {
                    failure.wrappedValue = error.localizedDescription
                }
            }
            return added
        }
    }
}

/// The system clipboard's image, on either platform.
enum Pasteboard {
    static var hasImage: Bool {
        #if os(iOS)
        UIPasteboard.general.hasImages
        #else
        NSPasteboard.general.canReadObject(forClasses: [NSImage.self], options: nil)
        #endif
    }

    static var imageData: Data? {
        #if os(iOS)
        let board = UIPasteboard.general
        return board.data(forPasteboardType: UTType.png.identifier)
            ?? board.data(forPasteboardType: UTType.jpeg.identifier)
            ?? board.image?.pngData()
        #else
        let board = NSPasteboard.general
        return board.data(forType: .png) ?? board.data(forType: .tiff)
        #endif
    }
}

// MARK: - Layout

/// Lays children out in rows, wrapping when the width runs out.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var alignment: HorizontalAlignment = .leading

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(for: bounds.width, subviews: subviews) {
            var x = alignment == .trailing ? bounds.maxX - row.width : bounds.minX
            for (slot, index) in row.indices.enumerated() {
                let size = row.sizes[slot]
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var sizes: [CGSize] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    /// 先按自然尺寸量；比可用宽度还宽的子视图改为按可用宽度重测，让长文本换行而不是溢出。
    private func fit(_ subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard maxWidth.isFinite, ideal.width > maxWidth else { return ideal }
        return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
    }

    private func rows(for maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = fit(subviews[index], maxWidth: maxWidth)
            if !row.indices.isEmpty, row.width + spacing + size.width > maxWidth {
                rows.append(row)
                row = Row()
            }
            row.width += (row.indices.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            row.sizes.append(size)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
