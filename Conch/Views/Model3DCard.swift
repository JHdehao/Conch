import SwiftUI
#if os(iOS)
import SceneKit
import UIKit
#endif

/// Native Conch inline 3D model visualization card.
/// Shared by Conch Assistant and all remote coding agents (Claude / Codex / Agy / Freehand).
/// Follows Conch's native light/dark theme with zero standalone export chrome.
struct InlineModel3DCard: View {
    enum Source {
        case localFile(URL)
        case remote(Attachment, download: (Attachment) async throws -> URL)
    }

    let source: Source
    var height: CGFloat = 230

    @Environment(\.colorScheme) private var colorScheme
    @State private var glbData: Data?
    @State private var title: String = ""
    @State private var subtitle: String = ""
    @State private var partCount: Int = 1
    @State private var error: String?
    @State private var loading = true
    @State private var resetToken = 0
    @State private var showingFullScreen = false

    init(fileURL: URL, height: CGFloat = 230) {
        self.source = .localFile(fileURL)
        self.height = height
    }

    init(attachment: Attachment, height: CGFloat = 230, download: @escaping (Attachment) async throws -> URL) {
        self.source = .remote(attachment, download: download)
        self.height = height
    }

    static func is3DFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "glb" || ext == "sculta" || ext == "forma"
    }

    var body: some View {
        #if os(iOS)
        ZStack {
            if let glbData {
                ConchScene3DView(
                    glbData: glbData,
                    colorScheme: colorScheme,
                    wireframe: false,
                    explode: 0,
                    resetToken: resetToken
                )
            } else if loading {
                VStack(spacing: 8) {
                    ProgressView()
                    Text(title.isEmpty ? "正在加载 3D 模型…" : "正在加载 \(title)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "cube.transparent")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(error ?? String(localized: "无法加载 3D 模型"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 1)
        )
        .overlay(alignment: .topTrailing) {
            if glbData != nil {
                HStack(spacing: 6) {
                    overlayButton(systemName: "arrow.counterclockwise", label: "复位视角") {
                        resetToken += 1
                    }
                    overlayButton(systemName: "arrow.up.left.and.arrow.down.right", label: "全屏查看") {
                        showingFullScreen = true
                    }
                }
                .padding(10)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !title.isEmpty || !subtitle.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "cube.fill")
                        .font(.caption2)
                        .foregroundStyle(.tint)
                    Text(title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(subtitle)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(10)
            }
        }
        .task(id: sourceKey) { await load() }
        .fullScreenCover(isPresented: $showingFullScreen) {
            if let glbData {
                Model3DFullScreenView(
                    glbData: glbData,
                    title: title,
                    subtitle: subtitle,
                    partCount: partCount
                )
            }
        }
        #else
        HStack(spacing: 8) {
            Image(systemName: "cube.fill")
                .foregroundStyle(.tint)
            Text(sourceName)
                .font(.callout.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        #endif
    }

    private var sourceKey: String {
        switch source {
        case .localFile(let url): url.path
        case .remote(let attachment, _): attachment.remotePath ?? attachment.id.uuidString
        }
    }

    private var sourceName: String {
        switch source {
        case .localFile(let url): url.lastPathComponent
        case .remote(let attachment, _): attachment.name
        }
    }

    #if os(iOS)
    private var cardBackground: Color {
        colorScheme == .dark ? Color(white: 0.11) : Color(white: 0.95)
    }

    private func overlayButton(systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func load() async {
        glbData = nil
        subtitle = ""
        partCount = 1
        loading = true
        error = nil
        title = sourceName
        do {
            let localURL: URL
            switch source {
            case .localFile(let url):
                localURL = url
            case .remote(let attachment, let download):
                localURL = try await download(attachment)
            }
            guard !Task.isCancelled else { return }
            let ext = localURL.pathExtension.lowercased()
            let data: Data
            if ext == "sculta" || ext == "forma" {
                data = try ScultaWorkspace.evaluateScultaFile(localURL)
            } else {
                data = try Data(contentsOf: localURL)
            }
            guard !Task.isCancelled else { return }
            if let stats = ScultaGLBLoader.geometryStats(data) {
                let x = ScultaModelStats.fmt(stats.size.x * 1000)
                let y = ScultaModelStats.fmt(stats.size.z * 1000)
                let z = ScultaModelStats.fmt(stats.size.y * 1000)
                subtitle = "\(x)×\(y)×\(z) mm"
                partCount = stats.partCount
            }
            glbData = data
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        if !Task.isCancelled { loading = false }
    }
    #endif
}

#if os(iOS)
/// Distraction-free full-screen 3D viewer launched from an inline chat card.
/// Follows Conch's theme; offers wireframe toggle, explode slider (for assemblies), and view reset only.
private struct Model3DFullScreenView: View {
    let glbData: Data
    let title: String
    let subtitle: String
    let partCount: Int

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var wireframe = false
    @State private var explode: Double = 0
    @State private var resetToken = 0

    var body: some View {
        ZStack {
            ConchScene3DView(
                glbData: glbData,
                colorScheme: colorScheme,
                wireframe: wireframe,
                explode: explode,
                resetToken: resetToken
            )
            .ignoresSafeArea()

            VStack {
                HStack(spacing: 10) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())

                    Spacer()

                    Button { wireframe.toggle() } label: {
                        Image(systemName: wireframe ? "square.grid.3x3.fill" : "cube")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(wireframe ? Color.accentColor : Color.primary)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("切换线框")

                    Button {
                        explode = 0
                        resetToken += 1
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复位视角")
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if partCount > 1 {
                    HStack(spacing: 10) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(value: $explode, in: 0...1)
                            .tint(.accentColor)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.horizontal, 28)
                    .padding(.bottom, 24)
                }
            }
        }
    }
}

/// Lightweight SceneKit viewport styled to match Conch's light/dark canvas.
private struct ConchScene3DView: UIViewRepresentable {
    let glbData: Data
    let colorScheme: ColorScheme
    let wireframe: Bool
    let explode: Double
    let resetToken: Int

    final class Coordinator {
        var loadedHash: Int = 0
        var failedHash: Int?
        var loadError: String?
        var lastResetToken: Int = 0
        var modelRoot: SCNNode?
        var cameraNode: SCNNode?
        var defaultCameraPosition = SCNVector3(1, 1, 1)
        var partBasePositions: [(node: SCNNode, base: SIMD3<Float>, dir: SIMD3<Float>)] = []
        var modelRadius: Float = 0.5
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.antialiasingMode = .multisampling4X
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.backgroundColor = backgroundColor(for: colorScheme)
        view.scene = makeBaseScene(coordinator: context.coordinator)
        loadModel(into: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        view.backgroundColor = backgroundColor(for: colorScheme)
        view.scene?.background.contents = backgroundColor(for: colorScheme)
        let hash = glbData.hashValue
        if context.coordinator.loadedHash != hash && context.coordinator.failedHash != hash {
            loadModel(into: view, coordinator: context.coordinator)
        }
        view.debugOptions = wireframe ? [.renderAsWireframe] : []
        applyExplode(explode, coordinator: context.coordinator)
        if context.coordinator.lastResetToken != resetToken {
            context.coordinator.lastResetToken = resetToken
            resetCamera(in: view, coordinator: context.coordinator)
        }
    }

    private func backgroundColor(for scheme: ColorScheme) -> UIColor {
        scheme == .dark ? UIColor(white: 0.11, alpha: 1) : UIColor(white: 0.95, alpha: 1)
    }

    private func makeBaseScene(coordinator: Coordinator) -> SCNScene {
        let scene = SCNScene()
        scene.background.contents = backgroundColor(for: colorScheme)

        let camera = SCNCamera()
        camera.automaticallyAdjustsZRange = true
        camera.fieldOfView = 36
        let camNode = SCNNode()
        camNode.camera = camera
        camNode.position = SCNVector3(1, 1, 1)
        camNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(camNode)
        coordinator.cameraNode = camNode

        // Balanced three-point studio lighting
        let key = SCNLight()
        key.type = .directional
        key.intensity = 950
        key.color = UIColor.white
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-Float.pi / 4, Float.pi / 4, 0)
        scene.rootNode.addChildNode(keyNode)

        let fill = SCNLight()
        fill.type = .directional
        fill.intensity = 450
        fill.color = UIColor(red: 0.88, green: 0.93, blue: 1.0, alpha: 1)
        let fillNode = SCNNode()
        fillNode.light = fill
        fillNode.eulerAngles = SCNVector3(-Float.pi / 6, -Float.pi * 3 / 4, 0)
        scene.rootNode.addChildNode(fillNode)

        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 320
        ambient.color = UIColor.white
        let ambNode = SCNNode()
        ambNode.light = ambient
        scene.rootNode.addChildNode(ambNode)

        return scene
    }

    private func loadModel(into view: SCNView, coordinator: Coordinator) {
        let hash = glbData.hashValue
        coordinator.modelRoot?.removeFromParentNode()
        coordinator.modelRoot = nil
        coordinator.partBasePositions.removeAll()
        guard let scene = view.scene else {
            coordinator.loadError = "场景未就绪"
            coordinator.failedHash = hash
            return
        }
        let loaded: SCNScene
        do {
            loaded = try ScultaGLBLoader.scene(from: glbData)
        } catch {
            coordinator.loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            coordinator.failedHash = hash
            return
        }
        coordinator.loadError = nil
        coordinator.failedHash = nil
        coordinator.loadedHash = hash

        let container = SCNNode()
        for child in loaded.rootNode.childNodes {
            container.addChildNode(child)
        }
        let (minV, maxV) = container.boundingBox
        let center = SIMD3<Float>(
            (minV.x + maxV.x) * 0.5,
            (minV.y + maxV.y) * 0.5,
            (minV.z + maxV.z) * 0.5
        )
        let extent = SIMD3<Float>(maxV.x - minV.x, maxV.y - minV.y, maxV.z - minV.z)
        let radius = max(simd_length(extent) * 0.5, 0.01)
        container.position = SCNVector3(-center.x, -center.y, -center.z)

        let pivot = SCNNode()
        pivot.addChildNode(container)
        scene.rootNode.addChildNode(pivot)
        coordinator.modelRoot = pivot
        coordinator.modelRadius = radius

        // Record child part centroids for optional assembly explode view.
        let topParts = container.childNodes
        if topParts.count > 1 {
            for part in topParts {
                let (pMin, pMax) = boundingBoxInContainer(part, container: container)
                let pCenter = SIMD3<Float>(
                    (pMin.x + pMax.x) * 0.5,
                    (pMin.y + pMax.y) * 0.5,
                    (pMin.z + pMax.z) * 0.5
                )
                let delta = pCenter - center
                let dir = simd_length(delta) > 0.0001 ? simd_normalize(delta) : SIMD3<Float>(0, 1, 0)
                let base = SIMD3<Float>(part.position.x, part.position.y, part.position.z)
                coordinator.partBasePositions.append((part, base, dir))
            }
        }

        let dist = radius * 2.55
        coordinator.defaultCameraPosition = SCNVector3(dist * 0.72, dist * 0.56, dist * 0.72)
        resetCamera(in: view, coordinator: coordinator)
    }

    /// 将节点的局部包围盒转换到容器的父坐标系，避免与节点自身 transform 混用。
    private func boundingBoxInContainer(_ node: SCNNode, container: SCNNode) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        let (localMin, localMax) = node.boundingBox
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = -lo
        for xi in 0...1 {
            let x = xi == 0 ? localMin.x : localMax.x
            for yi in 0...1 {
                let y = yi == 0 ? localMin.y : localMax.y
                for zi in 0...1 {
                    let z = zi == 0 ? localMin.z : localMax.z
                    let converted = container.convertPosition(SCNVector3(x, y, z), from: node)
                    let p = SIMD3<Float>(Float(converted.x), Float(converted.y), Float(converted.z))
                    lo = simd_min(lo, p)
                    hi = simd_max(hi, p)
                }
            }
        }
        return (lo, hi)
    }

    private func resetCamera(in view: SCNView, coordinator: Coordinator) {
        guard let cam = coordinator.cameraNode else { return }
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.25
        cam.position = coordinator.defaultCameraPosition
        cam.look(at: SCNVector3Zero)
        view.pointOfView = cam
        SCNTransaction.commit()
    }

    private func applyExplode(_ factor: Double, coordinator: Coordinator) {
        let f = Float(factor) * coordinator.modelRadius * 0.85
        for item in coordinator.partBasePositions {
            let p = item.base + item.dir * f
            item.node.position = SCNVector3(p.x, p.y, p.z)
        }
    }
}
#endif
