// Migrated from forma-ios (now Sculta; GPL-3.0-or-later).
#if os(iOS)
import Foundation
import simd

/// Exact geometry & engine metrics for a Sculta model.
struct ScultaModelStats: Equatable {
    var parts = 0
    var evalMs: Double?
    var triangles = 0
    var watertight = true
    /// Dimensions in meters (Z-up).
    var size = SIMD3<Double>(0, 0, 0)
    /// Volume in cubic meters.
    var volume: Double = 0
    var raw = ""

    var sizeMM: String {
        let f = { (v: Double) in Self.fmt(v * 1000) }
        return "\(f(size.x)) × \(f(size.y)) × \(f(size.z))"
    }

    var volumeText: String {
        let cm3 = volume * 1e6
        if cm3 >= 1000 { return Self.fmt(cm3 / 1000) + " L" }
        return Self.fmt(cm3) + " cm³"
    }

    static func fmt(_ v: Double) -> String {
        if v >= 100 { return String(format: "%.0f", v) }
        if v >= 10 { return String(format: "%.1f", v).replacingOccurrences(of: ".0", with: "") }
        return String(format: "%.2f", v).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
    }

    static func make(observation: String, glb: Data?) -> ScultaModelStats {
        var st = ScultaModelStats(raw: observation)
        st.evalMs = observation.firstCapture(#"\[([\d.]+)ms\]"#).flatMap(Double.init)
        st.parts = observation.firstCapture(#"parts=(\d+)"#).flatMap(Int.init) ?? 0
        st.watertight = !observation.split(separator: "\n")
            .contains { $0.contains("WT=") && !$0.contains("WT=ok") }
        if let glb, let g = ScultaGLBLoader.geometryStats(glb) {
            st.triangles = g.triangles
            // GLB is Y-up; convert back to Sculta Z-up.
            st.size = SIMD3(g.size.x, g.size.z, g.size.y)
            st.volume = abs(g.volume)
        }
        return st
    }
}

private extension String {
    func firstCapture(_ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: self) else { return nil }
        return String(self[r])
    }
}

/// Headless in-process Sculta CAD kernel session shared by Conch Assistant and inline 3D cards.
/// No standalone UI, theme, or project library—everything integrates natively into Conch chats.
@MainActor
final class ScultaWorkspace {
    static let shared = ScultaWorkspace()

    private let engine = ScultaEngine()
    private(set) var script: String = ""
    private(set) var glb: Data?
    private(set) var stats: ScultaModelStats?
    private(set) var revision: Int

    private static var previewsDirectory: URL {
        let dir = URL.applicationSupportDirectory
            .appendingPathComponent("Sculta", isDirectory: true)
            .appendingPathComponent("previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var previewsDir: URL { Self.previewsDirectory }

    init() {
        let dir = Self.previewsDirectory
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let maxRevision = existing.compactMap { name -> Int? in
            guard name.hasSuffix(".glb") else { return nil }
            let stem = String(name.dropLast(4))
            guard let range = stem.range(of: "-r", options: .backwards),
                  let n = Int(stem[range.upperBound...]) else { return nil }
            return n
        }.max() ?? -1
        revision = maxRevision + 1
    }

    /// Evaluates a Sculta-Pipe script from Conch Assistant, writes a cached `.glb` preview file,
    /// and returns the observation plus the preview file URL for inline 3D chat rendering.
    func evalFromAssistant(_ code: String, strict: Bool = true, resetFirst: Bool = true) throws -> (observation: String, previewURL: URL) {
        let obs = try engine.eval(code, strict: strict, resetFirst: resetFirst)
        let glbData = try engine.export(format: "glb")
        let newStats = ScultaModelStats.make(observation: engine.lastObservation, glb: glbData)
        script = code
        glb = glbData
        stats = newStats
        revision += 1

        let baseName = code.firstCapture(#"^\s*([A-Za-z_]\w*)\s*="#) ?? "model"
        let safeName = baseName.replacingOccurrences(of: "/", with: "-")
        let previewURL = previewsDir.appendingPathComponent("\(safeName)-r\(revision).glb")
        try glbData.write(to: previewURL, options: .atomic)
        pruneOldPreviews(keeping: 24)
        return (obs, previewURL)
    }

    /// Evaluates a standalone `.sculta`/`.forma` script file in an isolated engine instance (so inspecting
    /// a remote agent's `.sculta` file never clobbers the assistant's active CAD session).
    static func evaluateScultaFile(_ url: URL) throws -> Data {
        let code = try String(contentsOf: url, encoding: .utf8)
        let scratch = ScultaEngine()
        _ = try scratch.eval(code, strict: false, resetFirst: true)
        return try scratch.export(format: "glb")
    }

    func renderFourViewPNG(size: UInt32 = 512) throws -> Data {
        try engine.export(format: "png", size: size)
    }

    func exportData(format: String, part: String? = nil, size: UInt32 = 1024) throws -> Data {
        if format.lowercased() == "sculta" || format.lowercased() == "forma" {
            return Data(script.utf8)
        }
        return try engine.export(format: format, part: part, size: size)
    }

    func txAction(_ action: String, tag: String = "") throws -> String {
        try engine.tx(action, tag: tag)
    }

    func specDocs(topic: String?) -> String {
        if let topic, !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ScultaEngine.specTopic(topic)
        }
        return engine.spec()
    }

    static func cleanError(_ s: String) -> String {
        s.replacingOccurrences(of: "ERR: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func pruneOldPreviews(keeping maxCount: Int) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: previewsDir, includingPropertiesForKeys: [.contentModificationDateKey]
        ), urls.count > maxCount else { return }
        let sorted = urls.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for stale in sorted.dropFirst(maxCount) {
            try? FileManager.default.removeItem(at: stale)
        }
    }
}
#endif
