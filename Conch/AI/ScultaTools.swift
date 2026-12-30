#if os(iOS)
import Foundation

/// Exposes the in-process Rust Sculta parametric CAD engine to the Conch assistant.
@MainActor
final class ScultaToolbox {
    private let deliverFile: (String) -> Void

    init(deliverFile: @escaping (String) -> Void) {
        self.deliverFile = deliverFile
    }

    static let names: Set<String> = ["sculta_eval", "sculta_render", "sculta_tx", "sculta_docs", "sculta_export"]
    /// engine.export 支持的格式 + Sculta 源码脚本（exportData 内处理），显式白名单防止路径穿越。
    static let exportFormats: Set<String> = ["sculta", "forma", "glb", "obj", "stl", "3mf", "step", "svg", "png"]

    static func activityLabel(for call: ToolCall) -> String? {
        switch call.name {
        case "sculta_eval": return String(localized: "生成 3D 模型")
        case "sculta_render": return String(localized: "渲染 3D 四视图")
        case "sculta_tx": return String(localized: "操作 3D 场景快照")
        case "sculta_docs": return String(localized: "查阅 Sculta 语法文档")
        case "sculta_export": return String(localized: "导出 3D 模型")
        default: return nil
        }
    }

    static let specs: [ToolSpec] = [
        ToolSpec(
            name: "sculta_eval",
            description: "执行 Sculta-Pipe 参数化 3D CAD 脚本，并在聊天流中直接内联渲染可交互 3D 模型预览。规则：单位为米、Z 向上；必须把成品赋给具名变量（最后一行具名变量为最终模型，否则 parts=0）；穿孔刀具加长避免共面；布尔并集留微重叠；先 bevel 再 shell；g>=1 属正常通孔/把手。调用前不确定原语语法可先查 sculta_docs。",
            schema: [
                "type": "object",
                "properties": [
                    "script": ["type": "string", "description": "完整的 Sculta-Pipe 脚本代码"],
                    "strict": ["type": "boolean", "description": "是否启用严格检查，默认 true"],
                    "reset": ["type": "boolean", "description": "执行前是否重置场景，默认 true"],
                ],
                "required": ["script"],
            ]
        ),
        ToolSpec(
            name: "sculta_render",
            description: "渲染当前 Sculta 3D 模型的四视图 PNG（正/右/顶/ISO）并回传图像供视觉自审。建模完成后务必调用它检查形状、比例、开孔与悬浮问题。",
            schema: [
                "type": "object",
                "properties": [
                    "size": ["type": "integer", "description": "图片边长像素，默认 512（可选 512 或 768）"],
                ],
            ]
        ),
        ToolSpec(
            name: "sculta_tx",
            description: "操作 Sculta 建模会话事务：snapshot（保存快照）/ rollback（回滚到快照）/ reset（清空场景）。",
            schema: [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["snapshot", "rollback", "reset"]],
                    "tag": ["type": "string", "description": "可选快照标签"],
                ],
                "required": ["action"],
            ]
        ),
        ToolSpec(
            name: "sculta_docs",
            description: "查询 Sculta-Pipe 语法手册或特定主题文档（如 primitives / booleans / transforms / materials / export）。",
            schema: [
                "type": "object",
                "properties": [
                    "topic": ["type": "string", "description": "主题名；留空返回完整速查规范"],
                ],
            ]
        ),
        ToolSpec(
            name: "sculta_export",
            description: "将当前 Sculta 模型导出为 sculta / glb / stl / step / svg / png 保存到共享文件夹并交给用户。",
            schema: [
                "type": "object",
                "properties": [
                    "format": ["type": "string", "enum": ["sculta", "glb", "stl", "step", "svg", "png"], "description": "导出格式，默认 glb"],
                    "filename": ["type": "string", "description": "不含扩展名的文件名，如 flange"],
                ],
            ]
        ),
    ]

    func call(_ call: ToolCall) -> ToolOutput {
        let ws = ScultaWorkspace.shared
        let input = call.input
        switch call.name {
        case "sculta_eval":
            let script = input["script"]?.string ?? ""
            guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return ToolOutput(callID: call.id, content: "script 不能为空。", isError: true)
            }
            let strict = input["strict"]?.bool ?? true
            let reset = input["reset"]?.bool ?? true
            do {
                let result = try ws.evalFromAssistant(script, strict: strict, resetFirst: reset)
                if ws.stats?.parts == 0 {
                    return ToolOutput(callID: call.id, content: "脚本执行完毕但 parts=0：请务必将最终几何体赋给具名变量（例如 `part = ...`）。\n\(result.observation)", isError: true)
                }
                // Deliver inline interactive 3D preview card directly into the chat stream.
                deliverFile("Sculta/previews/" + result.previewURL.lastPathComponent)
                let summary = ws.stats.map { "尺寸 \($0.sizeMM) mm · 体积 \($0.volumeText) · \($0.triangles) 三角面 · 水密 \($0.watertight ? "是" : "否")" } ?? ""
                return ToolOutput(callID: call.id, content: [summary, result.observation].filter { !$0.isEmpty }.joined(separator: "\n"), isError: false)
            } catch {
                return ToolOutput(callID: call.id, content: ScultaWorkspace.cleanError(error.localizedDescription), isError: true)
            }

        case "sculta_render":
            let size = UInt32(max(256, min(1024, input["size"]?.int ?? 512)))
            do {
                let png = try ws.renderFourViewPNG(size: size)
                let summary = ws.stats.map { "四视图已渲染（\($0.sizeMM) mm，\($0.triangles) 三角面）。请仔细检查四视图中的结构、开孔与比例。" } ?? "四视图已渲染。"
                return ToolOutput(
                    callID: call.id,
                    content: summary,
                    isError: false,
                    images: [ToolImage(mediaType: "image/png", base64: png.base64EncodedString())]
                )
            } catch {
                return ToolOutput(callID: call.id, content: "渲染失败：\(error.localizedDescription)", isError: true)
            }

        case "sculta_tx":
            let action = input["action"]?.string ?? "snapshot"
            let tag = input["tag"]?.string ?? ""
            do {
                let res = try ws.txAction(action, tag: tag)
                return ToolOutput(callID: call.id, content: res.isEmpty ? "已执行 \(action)。" : res, isError: false)
            } catch {
                return ToolOutput(callID: call.id, content: error.localizedDescription, isError: true)
            }

        case "sculta_docs":
            let doc = ws.specDocs(topic: input["topic"]?.string)
            return ToolOutput(callID: call.id, content: String(doc.prefix(12_000)), isError: false)

        case "sculta_export":
            let fmt = (input["format"]?.string ?? "glb").lowercased()
            guard Self.exportFormats.contains(fmt) else {
                return ToolOutput(callID: call.id, content: "不支持的导出格式：\(fmt)。可用格式：\(Self.exportFormats.sorted().joined(separator: ", "))", isError: true)
            }
            let rawName = input["filename"]?.string ?? "sculta-model"
            let cleaned = rawName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\0", with: "")
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: "\\", with: "-")
                .replacingOccurrences(of: "..", with: "-")
            let safeBase = String(cleaned.drop(while: { $0 == "." }))
            guard !safeBase.isEmpty else {
                return ToolOutput(callID: call.id, content: "文件名不合法：\(rawName)", isError: true)
            }
            let relName = "Sculta/\(safeBase).\(fmt)"
            let folder = SharedFolder.url.appending(path: "Sculta", directoryHint: .isDirectory).standardizedFileURL
            let dest = folder.appending(path: "\(safeBase).\(fmt)").standardizedFileURL
            let folderPrefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
            guard dest.path.hasPrefix(folderPrefix),
                  dest.deletingLastPathComponent().standardizedFileURL.path == folder.path,
                  SharedFolder.contains(dest) else {
                return ToolOutput(callID: call.id, content: "文件名不合法：\(rawName)", isError: true)
            }
            do {
                let data = try ws.exportData(format: fmt)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: dest, options: .atomic)
                deliverFile(SharedFolder.chatPrefix + relName)
                return ToolOutput(callID: call.id, content: "已导出至共享文件夹：\(relName)（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))）。", isError: false)
            } catch {
                return ToolOutput(callID: call.id, content: "导出失败：\(error.localizedDescription)", isError: true)
            }

        default:
            return ToolOutput(callID: call.id, content: "未知 Sculta 工具：\(call.name)", isError: true)
        }
    }
}
#endif
