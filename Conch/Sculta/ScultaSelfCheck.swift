// DEBUG-only launch hook: `dvt launch <bundle> --sculta-selfcheck` runs one Sculta eval
// on a real device and writes the result to Documents/sculta-selfcheck.txt, so the
// engine (a Rust static library) can be verified over USB without touching the UI.
// Not compiled into Release builds.
#if DEBUG && os(iOS) && CONCH_SCULTA
import Foundation

@MainActor
enum ScultaSelfCheck {
    static let argument = "--sculta-selfcheck"

    static func scheduleIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains(argument) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            run()
        }
    }

    private static func run() {
        let out = SharedFolder.url.appending(path: "sculta-selfcheck.txt")
        var lines: [String] = []
        lines.append("time=\(ISO8601DateFormatter().string(from: .now))")
        lines.append("app=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?") build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?")")

        let script = """
        units("mm")
        bracket = box(40, 20, 6) | bevel(1.5) | cut(cyl(3, 20, at=[(-12, 0, 0), (12, 0, 0)]))
        """
        lines.append("script.lines=\(script.split(separator: "\n").count)")

        let scratch = ScultaEngine()
        do {
            let start = Date()
            let obs = try scratch.eval(script, strict: true, resetFirst: true)
            lines.append("eval.ok=true")
            lines.append("eval.ms=\(Int(Date().timeIntervalSince(start) * 1000))")
            lines.append("observation=\(obs.replacingOccurrences(of: "\n", with: " | "))")

            for fmt in ["glb", "step", "3mf", "stl", "obj", "svg", "png"] {
                do {
                    let data = try scratch.export(format: fmt, size: 256)
                    lines.append("export.\(fmt)=\(data.count)")
                } catch {
                    lines.append("export.\(fmt)=ERR \(error.localizedDescription)")
                }
            }
            let inv = try scratch.invariants(part: "bracket")
            lines.append("invariants=\(inv.replacingOccurrences(of: "\n", with: " | "))")
            let spec = scratch.spec()
            lines.append("spec.bytes=\(spec.utf8.count)")
        } catch {
            lines.append("eval.ok=false")
            lines.append("error=\(error.localizedDescription)")
        }
        lines.append("done=true")

        try? lines.joined(separator: "\n").appending("\n").write(to: out, atomically: true, encoding: .utf8)
    }
}
#endif
