import Foundation
import UniformTypeIdentifiers

/// Media the agent points at in its reply:
/// - `[[conch-video:/path/clip.mp4]]` → playable video card
/// - `[[conch-audio:/path/track.mp3]]` → playable audio card
/// - `[[conch-image:/path/pic.png]]` or Markdown `![alt](/path/pic.png)` / `![alt](file:///path/pic.png)` → image card
/// - `[[conch-3d:/path/model.glb]]` or `[[conch-sculta:/path/part.sculta]]` (legacy `conch-forma`) → interactive inline 3D card
/// - `[[conch-html:/path/page.html]]` → interactive inline HTML card (SFTP on demand, fullscreen interactive)
/// - `[[conch-doc:/path/report.pdf]]` / `[[conch-file:/path/deck.pptx]]` → inline document card (QuickLook thumbnail, tap for fullscreen preview)
/// Each card stays inline where it was written; files remain on the computer and are
/// downloaded on demand over SFTP (and cached locally).
enum AgentMedia {
    enum Segment {
        case text(String)
        case video(Attachment)
        case audio(Attachment)
        case image(Attachment)
        case model3D(Attachment)
        case html(Attachment)
        case document(Attachment)
    }

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff"
    ]

    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "ogg", "opus", "caf"
    ]

    // Matches `[[conch-video:...]]`, `[[conch-audio:...]]`, `[[conch-image:...]]`, `[[conch-3d:...]]`, `[[conch-sculta:...]]` (legacy `conch-forma`), `[[conch-html:...]]`, `[[conch-doc:...]]` / `[[conch-file:...]]`,
    // or Markdown local images `![...](/...)` / `![...](file:///...)`.
    private static let marker = #/\[\[conch-(video|audio|image|3d|sculta|forma|html|doc|file):([^\]]+)\]\]|!\[[^\]]*\]\(((?:file://)?/[^)\n]+)\)/#

    static func segments(_ text: String) -> [Segment] {
        let excluded = codeRanges(in: text)
        var result: [Segment] = []
        var cursor = text.startIndex
        for match in text.matches(of: marker) {
            if excluded.contains(where: { $0.overlaps(match.range) }) {
                continue
            }
            let before = String(text[cursor..<match.range.lowerBound])
            if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.append(.text(before))
            }
            if let kind = match.1, let rawPath = match.2 {
                let path = normalizeLocalPath(String(rawPath))
                if isValidRemotePath(path) {
                    if kind == "video" {
                        result.append(.video(videoAttachment(for: path)))
                    } else if kind == "audio" {
                        result.append(.audio(audioAttachment(for: path)))
                    } else if kind == "3d" || kind == "sculta" || kind == "forma" {
                        result.append(.model3D(model3DAttachment(for: path)))
                    } else if kind == "html" {
                        result.append(.html(htmlAttachment(for: path)))
                    } else if kind == "doc" || kind == "file" {
                        result.append(.document(documentAttachment(for: path)))
                    } else if let img = imageAttachment(for: path, allowUnknownExtension: true) {
                        result.append(.image(img))
                    }
                }
            } else if let mdPath = match.3 {
                let path = normalizeLocalPath(String(mdPath))
                if let img = imageAttachment(for: path, allowUnknownExtension: false) {
                    result.append(.image(img))
                } else {
                    // Not a local image file: preserve original text.
                    result.append(.text(String(text[match.range])))
                }
            }
            cursor = match.range.upperBound
        }
        let tail = String(text[cursor...])
        if !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.append(.text(tail))
        }
        return result
    }

    /// 找出围栏代码块（```）与行内反引号（`...`）区间，避免把文档/示例里的语法标记误解析成媒体卡片。
    private static func codeRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var i = text.startIndex
        let end = text.endIndex

        func isLineStart(_ idx: String.Index) -> Bool {
            var p = idx
            while p > text.startIndex {
                let prev = text.index(before: p)
                let ch = text[prev]
                if ch == "\n" { return true }
                if ch != " " && ch != "\t" { return false }
                p = prev
            }
            return true
        }

        while i < end {
            guard text[i] == "`" else {
                i = text.index(after: i)
                continue
            }
            let openStart = i
            var ticks = 0
            while i < end && text[i] == "`" {
                ticks += 1
                i = text.index(after: i)
            }

            // 围栏代码块：行首 3 个及以上反引号。
            if ticks >= 3 && isLineStart(openStart) {
                var lineStart = i
                // 跳过开围栏所在行
                while lineStart < end && text[lineStart] != "\n" {
                    lineStart = text.index(after: lineStart)
                }
                if lineStart < end { lineStart = text.index(after: lineStart) }
                var closeEnd = end
                while lineStart < end {
                    var p = lineStart
                    while p < end && (text[p] == " " || text[p] == "\t") {
                        p = text.index(after: p)
                    }
                    var closeTicks = 0
                    while p < end && text[p] == "`" {
                        closeTicks += 1
                        p = text.index(after: p)
                    }
                    var rest = p
                    while rest < end && (text[rest] == " " || text[rest] == "\t" || text[rest] == "\r") {
                        rest = text.index(after: rest)
                    }
                    if closeTicks >= ticks && (rest == end || text[rest] == "\n") {
                        closeEnd = rest < end ? text.index(after: rest) : end
                        break
                    }
                    // 跳到下一行
                    while lineStart < end && text[lineStart] != "\n" {
                        lineStart = text.index(after: lineStart)
                    }
                    if lineStart < end { lineStart = text.index(after: lineStart) }
                }
                ranges.append(openStart..<closeEnd)
                i = closeEnd
                continue
            }

            // 行内代码：寻找相同数量的闭合反引号（不跨空行，避免孤立反引号吞掉后文）。
            var scan = i
            var foundEnd: String.Index?
            while scan < end {
                if text[scan] == "\n" {
                    let next = text.index(after: scan)
                    if next < end && text[next] == "\n" { break }
                    scan = next
                    continue
                }
                if text[scan] == "`" {
                    var count = 0
                    while scan < end && text[scan] == "`" {
                        count += 1
                        scan = text.index(after: scan)
                    }
                    if count == ticks {
                        foundEnd = scan
                        break
                    }
                    continue
                }
                scan = text.index(after: scan)
            }
            if let foundEnd {
                ranges.append(openStart..<foundEnd)
                i = foundEnd
            }
        }
        return ranges
    }

    static func normalizeLocalPath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("file://"), let url = URL(string: path), url.isFileURL {
            path = url.path
        } else if path.hasPrefix("file://") {
            path = String(path.dropFirst("file://".count))
            if let decoded = path.removingPercentEncoding { path = decoded }
        }
        // Strip optional markdown line/anchor suffixes like `#L1` or `?v=1`.
        if let hash = path.firstIndex(of: "#") { path = String(path[..<hash]) }
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        return path
    }

    /// 合法远端路径：绝对路径、无控制字符、无 `..` 路径段。
    static func isValidRemotePath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        for scalar in path.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return false
        }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext)
    }

    static func imageAttachment(for rawPath: String, allowUnknownExtension: Bool = false) -> Attachment? {
        let path = normalizeLocalPath(rawPath)
        guard isValidRemotePath(path) else { return nil }
        let ext = (path as NSString).pathExtension.lowercased()
        let isImg = imageExtensions.contains(ext)
        guard isImg || allowUnknownExtension else { return nil }
        let name = (path as NSString).lastPathComponent
        let type = UTType(filenameExtension: ext).flatMap { $0.conforms(to: .image) ? $0 : nil } ?? .png
        return Attachment(id: stableUUID(for: path), name: name.isEmpty ? "image.png" : name, typeIdentifier: type.identifier, byteCount: 0, remotePath: path)
    }

    private static func videoAttachment(for path: String) -> Attachment {
        let name = (path as NSString).lastPathComponent
        let type = UTType(filenameExtension: (name as NSString).pathExtension) ?? .mpeg4Movie
        return Attachment(id: stableUUID(for: path), name: name, typeIdentifier: type.identifier, byteCount: 0, remotePath: path)
    }

    private static func audioAttachment(for path: String) -> Attachment {
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let type = audioExtensions.contains(ext)
            ? (UTType(filenameExtension: ext).flatMap { $0.conforms(to: .audio) ? $0 : nil } ?? .mp3)
            : .mp3
        return Attachment(id: stableUUID(for: path), name: name.isEmpty ? "audio.mp3" : name, typeIdentifier: type.identifier, byteCount: 0, remotePath: path)
    }

    private static func model3DAttachment(for path: String) -> Attachment {
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext) ?? .data
        return Attachment(id: stableUUID(for: path), name: name.isEmpty ? "model.glb" : name, typeIdentifier: type.identifier, byteCount: 0, remotePath: path)
    }

    private static func htmlAttachment(for path: String) -> Attachment {
        let name = (path as NSString).lastPathComponent
        return Attachment(id: stableUUID(for: path), name: name.isEmpty ? "page.html" : name, typeIdentifier: UTType.html.identifier, byteCount: 0, remotePath: path)
    }

    /// 常见文档扩展名到 UTType 的显式映射（保证 `mediaType` 识别出正确 MIME；未知扩展名回退 `application/octet-stream`）。
    private static let documentUTTypes: [String: UTType] = [
        "pdf": .pdf,
        "doc": UTType("com.microsoft.word.doc") ?? .data,
        "docx": UTType("org.openxmlformats.wordprocessingml.document") ?? UTType(filenameExtension: "docx") ?? .data,
        "ppt": UTType("com.microsoft.powerpoint.ppt") ?? .data,
        "pptx": UTType("org.openxmlformats.presentationml.presentation") ?? UTType(filenameExtension: "pptx") ?? .data,
        "xls": UTType("com.microsoft.excel.xls") ?? .data,
        "xlsx": UTType("org.openxmlformats.spreadsheetml.sheet") ?? UTType(filenameExtension: "xlsx") ?? .data
    ]

    private static func documentAttachment(for path: String) -> Attachment {
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let type = documentUTTypes[ext] ?? UTType(filenameExtension: ext) ?? .data
        return Attachment(id: stableUUID(for: path), name: name.isEmpty ? "document.pdf" : name, typeIdentifier: type.identifier, byteCount: 0, remotePath: path)
    }

    /// Deterministic UUID from remote path so SwiftUI streaming updates don't recreate tiles and re-download.
    private static func stableUUID(for path: String) -> UUID {
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in path.utf8 {
            h1 ^= UInt64(byte)
            h1 &*= 0x100000001b3
            h2 = (h2 &<< 5) &+ h2 &+ UInt64(byte)
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: h1.bigEndian) { bytes.replaceSubrange(0..<8, with: $0) }
        withUnsafeBytes(of: h2.bigEndian) { bytes.replaceSubrange(8..<16, with: $0) }
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
