// Sculta CAD engine bridge (GPL-3.0-or-later; optional engine gated by CONCH_SCULTA).
#if os(iOS) && CONCH_SCULTA
import Foundation
import UIKit

// sculta-core 的 C ABI（crates/sculta-wasm/src/lib.rs，#[no_mangle] extern "C"）
@_silgen_name("sculta_alloc") private func sculta_alloc(_ len: Int) -> UnsafeMutablePointer<UInt8>?
@_silgen_name("sculta_dealloc") private func sculta_dealloc(_ ptr: UnsafeMutablePointer<UInt8>?, _ len: Int)
@_silgen_name("sculta_result_ptr") private func sculta_result_ptr() -> UnsafePointer<UInt8>?
@_silgen_name("sculta_result_len") private func sculta_result_len() -> UInt32
@_silgen_name("sculta_result_is_err") private func sculta_result_is_err() -> UInt32
@_silgen_name("sculta_spec") private func sculta_spec(_ dialect: UInt32, _ gbnf: UInt32) -> UInt32
@_silgen_name("sculta_session_new") private func sculta_session_new() -> UInt32
@_silgen_name("sculta_session_free") private func sculta_session_free(_ id: UInt32)
@_silgen_name("sculta_session_eval") private func sculta_session_eval(
    _ id: UInt32, _ code: UnsafePointer<UInt8>?, _ len: Int, _ dialect: UInt32, _ strict: UInt32) -> UInt32
@_silgen_name("sculta_session_inspect") private func sculta_session_inspect(_ id: UInt32) -> UInt32
@_silgen_name("sculta_session_tx") private func sculta_session_tx(
    _ id: UInt32, _ action: UnsafePointer<UInt8>?, _ actionLen: Int,
    _ tag: UnsafePointer<UInt8>?, _ tagLen: Int) -> UInt32
@_silgen_name("sculta_session_export") private func sculta_session_export(
    _ id: UInt32, _ ext: UnsafePointer<UInt8>?, _ extLen: Int,
    _ part: UnsafePointer<UInt8>?, _ partLen: Int, _ size: UInt32) -> UInt32
@_silgen_name("sculta_session_invariants") private func sculta_session_invariants(
    _ id: UInt32, _ part: UnsafePointer<UInt8>?, _ partLen: Int) -> UInt32

enum ScultaError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(m) = self { return m }; return nil }
}

struct ScultaObservation: Decodable {
    var ok: Bool
    var elapsed_ms: Double?
    var diff: String?
    var warnings: [String]?
    var text: String
}

/// 一个 eval 会话。引擎内部是 thread_local 单例，所以固定在同一线程（主线程）调用。
final class ScultaEngine {
    private let id: UInt32
    private(set) var lastObservation: String = ""
    private(set) var lastObservationJSON: String = ""

    init() { id = sculta_session_new() }
    deinit { sculta_session_free(id) }

    /// 执行 Sculta-Pipe 脚本，返回人类可读的文本观察（或抛错）
    @discardableResult
    func eval(_ script: String, strict: Bool = true, resetFirst: Bool = false) throws -> String {
        if resetFirst { _ = try? tx("reset") }
        // 让脚本里的 `load("foo.glb")` 直接解析共享文件夹里的资产
        _ = FileManager.default.changeCurrentDirectoryPath(SharedFolder.url.path)
        let bytes = Array(script.utf8)
        let raw: String = bytes.withUnsafeBufferPointer { buf in
            _ = sculta_session_eval(id, buf.baseAddress, buf.count, 0, strict ? 1 : 0)
            return consumeResult()
        }
        try checkErr()
        lastObservationJSON = raw
        if let obs = decodeObservation(raw) {
            if !obs.ok { throw ScultaError.message(obs.text) }
            lastObservation = obs.text
            return obs.text
        }
        lastObservation = raw
        return raw
    }

    /// 导出网格：glb / obj / stl / 3mf / step / svg / png
    func export(format: String, part: String? = nil, size: UInt32 = 1024) throws -> Data {
        let ext = Array(format.lowercased().utf8)
        let p = Array((part ?? "").utf8)
        let data: Data = ext.withUnsafeBufferPointer { e in
            p.withUnsafeBufferPointer { pb in
                _ = sculta_session_export(id, e.baseAddress, e.count, pb.baseAddress, pb.count, size)
                let n = Int(sculta_result_len())
                let ptr = sculta_result_ptr()
                return ptr.map { Data(bytes: $0, count: n) } ?? Data()
            }
        }
        try checkErr()
        return data
    }

    func inspect() throws -> String {
        _ = sculta_session_inspect(id)
        let raw = consumeResult(); try checkErr()
        return decodeObservation(raw)?.text ?? raw
    }

    @discardableResult
    func tx(_ action: String, tag: String = "") throws -> String {
        let a = Array(action.utf8), t = Array(tag.utf8)
        let s: String = a.withUnsafeBufferPointer { ab in
            t.withUnsafeBufferPointer { tb in
                _ = sculta_session_tx(id, ab.baseAddress, ab.count, tb.baseAddress, tb.count)
                return consumeResult()
            }
        }
        try checkErr(); return s
    }

    func spec() -> String {
        _ = sculta_spec(0, 0)
        return consumeResult()
    }

    /// Tier-1 进阶语法按需加载（与 sculta-lang/src/lib.rs spec_topic 对齐）
    static func specTopic(_ topic: String) -> String {
        switch topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "deform":
            return """
            Sculta-Pipe // 变形与加厚：
            - `solidify(t, offset=-1.0, open_top=false)` — 沿顶点法线加厚（适合曲面/凹面壳体）
            - `deform("bend"|"twist"|"taper", axis=x|y|z, angle=45, factor=0.5, subdivs=0)` — 自动细分并弯曲/扭转/锥化
            - `deform("curve", path=[(x,y,z),...], axis=x|y|z)` — 沿 3D 曲线弯曲（可接 bezier()/nurbs()）
            - `deform("lattice", corners=[8个Vec3点])` — 三线性 FFD 晶格变形
            """
        case "curves":
            return """
            Sculta-Pipe // 曲线与带孔拉伸：
            - `bezier([(x,y,z),...], segs=24)` → 返回 3D 路径，用于 tube() / sweep() / deform("curve")
            - `nurbs([(x,y,z),...], degree=3, segs=32, weights=)` → NURBS 3D 路径
            - `extrude2d(outer, z0, z1, holes=[[(x,y),...], ...])` → 一步生成带内孔水密拉伸（免布尔）
            - `sweep(profile2d, path3d, scale_end=1.0, twist=0.0, closed=false)` → 沿 3D 路径变截面/扭转扫掠
            """
        case "uv", "normals":
            return """
            Sculta-Pipe // 法线与减面：
            - `smooth(angle=35, weighted=true)` / `flat()` — 自动平滑法线
            - `unwrap(angle=45, margin=0.01)` — LSCM UV 展开
            - `decimate(ratio=0.5, faces=)` — 保水密 QEM 网格简化
            """
        case "remesh":
            return """
            Sculta-Pipe // 重网格与半空间剖切：
            - `remesh(voxel_size=0.08)` — Surface Nets 体素重网格（修复复杂几何）
            - `bisect(normal=(0,0,1), offset=0.0, clear_inner=false)` — 精确平面剖切并封口
            """
        case "scene":
            return "Sculta-Pipe // 场景提示：单文件多零件时，最终导出/渲染默认取最后一个赋值的变量；若需装配多个零件共同导出，最后一步用 `asm = part_a | add(part_b)` 合为一处。"
        default:
            return "未知主题 '\(topic)'，可选：deform, curves, uv, remesh, scene"
        }
    }

    func invariants(part: String? = nil) throws -> String {
        let p = Array((part ?? "").utf8)
        let s: String = p.withUnsafeBufferPointer { pb in
            _ = sculta_session_invariants(id, pb.baseAddress, pb.count)
            return consumeResult()
        }
        try checkErr(); return s
    }

    /// 渲染四视图或裁出单象限特写视图（front / right / top / iso），供 VLM 视觉自审。
    func renderViewPNG(view: String = "quad", size: UInt32 = 768) throws -> Data {
        let normalized = view.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let clampedSize = max(384, min(size, 1024))
        if normalized == "quad" || normalized.isEmpty {
            return try export(format: "png", size: clampedSize)
        }
        // 单视角特写：先用 1536 渲染四视图再裁出 768×768 单视角，细节提升 4 倍
        let full = try export(format: "png", size: 1536)
        guard let img = UIImage(data: full), let cg = img.cgImage else { return full }
        let halfW = cg.width / 2
        let halfH = cg.height / 2
        let rect: CGRect
        switch normalized {
        case "front", "f": rect = CGRect(x: 0, y: 0, width: halfW, height: halfH)
        case "right", "r": rect = CGRect(x: halfW, y: 0, width: halfW, height: halfH)
        case "top", "t": rect = CGRect(x: 0, y: halfH, width: halfW, height: halfH)
        case "iso": rect = CGRect(x: halfW, y: halfH, width: halfW, height: halfH)
        default: return try export(format: "png", size: clampedSize)
        }
        guard let cropped = cg.cropping(to: rect),
              let out = UIImage(cgImage: cropped).pngData() else {
            return full
        }
        return out
    }

    private func decodeObservation(_ raw: String) -> ScultaObservation? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ScultaObservation.self, from: data)
    }

    private func consumeResult() -> String {
        let n = Int(sculta_result_len())
        guard n > 0, let p = sculta_result_ptr() else { return "" }
        return String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self)
    }

    private func checkErr() throws {
        if sculta_result_is_err() != 0 { throw ScultaError.message(consumeResult()) }
    }
}

#elseif os(iOS)
import Foundation

enum ScultaError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(m) = self { return m }; return nil }
}

final class ScultaEngine {
    private(set) var lastObservation: String = ""
    private(set) var lastObservationJSON: String = ""

    private static let unavailable = ScultaError.message("此开源构建未包含 Sculta 参数化 CAD 内核。")

    @discardableResult
    func eval(_ script: String, strict: Bool = true, resetFirst: Bool = false) throws -> String {
        throw Self.unavailable
    }

    func export(format: String, part: String? = nil, size: UInt32 = 1024) throws -> Data {
        throw Self.unavailable
    }

    func inspect() throws -> String { throw Self.unavailable }

    @discardableResult
    func tx(_ action: String, tag: String = "") throws -> String { throw Self.unavailable }

    func spec() -> String { "此开源构建未包含 Sculta CAD 内核。" }

    static func specTopic(_ topic: String) -> String { "此开源构建未包含 Sculta CAD 内核。" }

    func invariants(part: String? = nil) throws -> String { throw Self.unavailable }

    func renderViewPNG(view: String = "quad", size: UInt32 = 768) throws -> Data { throw Self.unavailable }
}
#endif
