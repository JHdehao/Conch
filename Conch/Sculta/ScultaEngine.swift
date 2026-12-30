// Migrated from forma-ios (now Sculta; GPL-3.0-or-later).
#if os(iOS)
import Foundation
import UIKit

#if CONCH_HAS_SCULTA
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
#endif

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

private final class ScultaWorkerResult<T>: @unchecked Sendable {
    var value: Result<T, Error>?
}

/// Rust 核心依赖 thread_local 单例，所有 FFI 必须固定在同一个专属后台线程上串行执行。
private final class ScultaWorker: @unchecked Sendable {
    private let condition = NSCondition()
    private var tasks: [() -> Void] = []
    private var stopping = false
    private var thread: Thread?

    init() {
        let t = Thread { [weak self] in self?.loop() }
        t.name = "com.tj.conch.sculta-engine"
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    deinit { stop() }

    private func loop() {
        condition.lock()
        while true {
            while tasks.isEmpty && !stopping { condition.wait() }
            if stopping && tasks.isEmpty {
                condition.unlock()
                return
            }
            let task = tasks.removeFirst()
            condition.unlock()
            task()
            condition.lock()
        }
    }

    func run<T>(_ body: @escaping () throws -> T) throws -> T {
        if let t = thread, Thread.current === t {
            return try body()
        }
        let box = ScultaWorkerResult<T>()
        let semaphore = DispatchSemaphore(value: 0)
        condition.lock()
        if stopping {
            condition.unlock()
            throw ScultaError.message("Sculta 引擎线程已停止")
        }
        tasks.append {
            box.value = Result { try body() }
            semaphore.signal()
        }
        condition.signal()
        condition.unlock()
        semaphore.wait()
        guard let result = box.value else { throw ScultaError.message("Sculta 引擎调用未返回结果") }
        return try result.get()
    }

    func stop() {
        condition.lock()
        if !stopping {
            stopping = true
            condition.broadcast()
        }
        condition.unlock()
    }
}

/// 一个 eval 会话。所有 FFI 经专属后台线程串行执行。
final class ScultaEngine {
    private let id: UInt32
    private let worker: ScultaWorker
    private(set) var lastObservation: String = ""
    private(set) var lastObservationJSON: String = ""

    init() {
        let worker = ScultaWorker()
        self.worker = worker
        #if CONCH_HAS_SCULTA
        self.id = (try? worker.run { sculta_session_new() }) ?? 0
        #else
        self.id = 0
        #endif
    }

    deinit {
        #if CONCH_HAS_SCULTA
        let sessionID = id
        try? worker.run { sculta_session_free(sessionID) }
        #endif
        worker.stop()
    }

    /// 执行 Sculta-Pipe 脚本，返回人类可读的文本观察（或抛错）
    @discardableResult
    func eval(_ script: String, strict: Bool = true, resetFirst: Bool = false) throws -> String {
        #if CONCH_HAS_SCULTA
        let bytes = Array(script.utf8)
        let sessionID = id
        let raw: String = try worker.run {
            if resetFirst { _ = try? Self.txRaw(sessionID, "reset") }
            // 让脚本里的 `load("foo.glb")` 直接解析共享文件夹里的资产
            _ = FileManager.default.changeCurrentDirectoryPath(SharedFolder.url.path)
            let raw = bytes.withUnsafeBufferPointer { buf -> String in
                _ = sculta_session_eval(sessionID, buf.baseAddress, buf.count, 0, strict ? 1 : 0)
                return Self.consumeResult()
            }
            try Self.checkErr()
            return raw
        }
        lastObservationJSON = raw
        if let obs = decodeObservation(raw) {
            if !obs.ok { throw ScultaError.message(obs.text) }
            lastObservation = obs.text
            return obs.text
        }
        lastObservation = raw
        return raw
        #else
        throw ScultaError.message("Sculta 3D CAD engine is not bundled in this public build.")
        #endif
    }

    /// 导出网格：glb / obj / stl / 3mf / step / svg / png
    func export(format: String, part: String? = nil, size: UInt32 = 1024) throws -> Data {
        #if CONCH_HAS_SCULTA
        let ext = Array(format.lowercased().utf8)
        let p = Array((part ?? "").utf8)
        let sessionID = id
        return try worker.run {
            _ = sculta_session_export(sessionID, ext, ext.count, p, p.count, size)
            let n = Int(sculta_result_len())
            let ptr = sculta_result_ptr()
            let data = (n > 0 ? ptr.map { Data(bytes: $0, count: n) } : nil) ?? Data()
            try Self.checkErr()
            return data
        }
        #else
        throw ScultaError.message("Sculta 3D CAD engine is not bundled in this public build.")
        #endif
    }

    func inspect() throws -> String {
        #if CONCH_HAS_SCULTA
        let sessionID = id
        let raw: String = try worker.run {
            _ = sculta_session_inspect(sessionID)
            let raw = Self.consumeResult()
            try Self.checkErr()
            return raw
        }
        return decodeObservation(raw)?.text ?? raw
        #else
        throw ScultaError.message("Sculta 3D CAD engine is not bundled in this public build.")
        #endif
    }

    @discardableResult
    func tx(_ action: String, tag: String = "") throws -> String {
        #if CONCH_HAS_SCULTA
        let sessionID = id
        return try worker.run { try Self.txRaw(sessionID, action, tag: tag) }
        #else
        throw ScultaError.message("Sculta 3D CAD engine is not bundled in this public build.")
        #endif
    }

    func spec() -> String {
        #if CONCH_HAS_SCULTA
        (try? worker.run {
            _ = sculta_spec(0, 0)
            return Self.consumeResult()
        }) ?? ""
        #else
        "Sculta 3D CAD engine is not bundled in this public build."
        #endif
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
        #if CONCH_HAS_SCULTA
        let p = Array((part ?? "").utf8)
        let sessionID = id
        return try worker.run {
            _ = sculta_session_invariants(sessionID, p, p.count)
            let s = Self.consumeResult()
            try Self.checkErr()
            return s
        }
        #else
        throw ScultaError.message("Sculta 3D CAD engine is not bundled in this public build.")
        #endif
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

    #if CONCH_HAS_SCULTA
    private static func txRaw(_ id: UInt32, _ action: String, tag: String = "") throws -> String {
        let a = Array(action.utf8), t = Array(tag.utf8)
        let s: String = a.withUnsafeBufferPointer { ab in
            t.withUnsafeBufferPointer { tb in
                _ = sculta_session_tx(id, ab.baseAddress, ab.count, tb.baseAddress, tb.count)
                return consumeResult()
            }
        }
        try checkErr()
        return s
    }

    private static func consumeResult() -> String {
        let n = Int(sculta_result_len())
        guard n > 0, let p = sculta_result_ptr() else { return "" }
        return String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self)
    }

    private static func checkErr() throws {
        if sculta_result_is_err() != 0 { throw ScultaError.message(consumeResult()) }
    }
    #endif
}

#endif
