// Migrated from forma-ios (now Sculta; GPL-3.0-or-later).
#if os(iOS)
import SceneKit
import simd
import UIKit

enum ScultaGLBError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        if case let .invalid(message) = self { return message }
        return nil
    }
}

/// Minimal binary glTF (.glb) parser producing a SceneKit scene and exact geometry metrics.
enum ScultaGLBLoader {
    private struct GLTF: Decodable {
        struct Scene: Decodable { var nodes: [Int]? }
        struct Node: Decodable {
            var name: String?
            var mesh: Int?; var children: [Int]?
            var matrix: [Float]?; var translation: [Float]?
            var rotation: [Float]?; var scale: [Float]?
        }
        struct Mesh: Decodable { var primitives: [Primitive] }
        struct Primitive: Decodable {
            var attributes: [String: Int]; var indices: Int?; var material: Int?; var mode: Int?
        }
        struct Accessor: Decodable {
            var bufferView: Int?; var byteOffset: Int?; var componentType: Int
            var count: Int; var type: String; var normalized: Bool?
        }
        struct BufferView: Decodable {
            var buffer: Int; var byteOffset: Int?; var byteLength: Int; var byteStride: Int?
        }
        struct Material: Decodable {
            struct PBR: Decodable {
                var baseColorFactor: [Float]?; var metallicFactor: Float?; var roughnessFactor: Float?
            }
            var pbrMetallicRoughness: PBR?
        }
        var scenes: [Scene]?; var scene: Int?; var nodes: [Node]?
        var meshes: [Mesh]?; var materials: [Material]?
        var accessors: [Accessor]; var bufferViews: [BufferView]
    }

    struct GeometryStats {
        var triangles: Int
        /// Bounding box size in GLB Y-up coordinates (meters).
        var size: SIMD3<Double>
        var volume: Double
        var partCount: Int
    }

    private static func parse(_ data: Data) throws -> (GLTF, Data) {
        guard data.count > 20, data.starts(with: [0x67, 0x6C, 0x54, 0x46]) else {
            throw ScultaGLBError.invalid("不是有效的 GLB 文件")
        }
        var offset = 12
        var jsonData: Data?
        var binData: Data?
        while offset + 8 <= data.count {
            let len = Int(data.u32(offset))
            let type = data.u32(offset + 4)
            let start = offset + 8
            guard len >= 0, len <= data.count - start else { break }
            let chunk = data.subdata(in: start..<(start + len))
            if type == 0x4E4F_534A { jsonData = chunk }
            else if type == 0x004E_4942 { binData = chunk }
            offset = start + len
        }
        guard let jsonData, let binData else { throw ScultaGLBError.invalid("GLB 缺少 JSON/BIN 数据块") }
        return (try JSONDecoder().decode(GLTF.self, from: jsonData), binData)
    }

    static func geometryStats(_ data: Data) -> GeometryStats? {
        guard let (gltf, bin) = try? parse(data) else { return nil }
        var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        var tris = 0, vol = 0.0
        for mesh in gltf.meshes ?? [] {
            for p in mesh.primitives where p.mode == nil || p.mode == 4 {
                guard let pi = p.attributes["POSITION"],
                      let pos = try? floats(pi, components: 3, gltf: gltf, bin: bin) else { continue }
                let n = pos.count / 3
                let idx: [UInt32]
                if let idxAccessor = p.indices {
                    guard let parsed = try? indices(idxAccessor, gltf: gltf, bin: bin) else { continue }
                    idx = parsed
                } else {
                    guard n > 0, n <= Int(UInt32.max) else { continue }
                    idx = (0..<UInt32(n)).map { $0 }
                }
                func v(_ i: UInt32) -> SIMD3<Double> {
                    let k = Int(i) * 3
                    return SIMD3(Double(pos[k]), Double(pos[k + 1]), Double(pos[k + 2]))
                }
                for i in 0..<n {
                    let k = i * 3
                    let q = SIMD3<Double>(Double(pos[k]), Double(pos[k + 1]), Double(pos[k + 2]))
                    lo = pointwiseMin(lo, q); hi = pointwiseMax(hi, q)
                }
                var t = 0
                while t + 2 < idx.count {
                    let a = idx[t], b = idx[t + 1], c = idx[t + 2]
                    if Int(a) < n, Int(b) < n, Int(c) < n {
                        vol += simd_dot(v(a), simd_cross(v(b), v(c))) / 6
                        tris += 1
                    }
                    t += 3
                }
            }
        }
        guard tris > 0 else { return nil }
        let parts = max(1, (gltf.nodes ?? []).filter { $0.mesh != nil }.count)
        return GeometryStats(triangles: tris, size: hi - lo, volume: vol, partCount: parts)
    }

    static func scene(from data: Data) throws -> SCNScene {
        let (gltf, binData) = try parse(data)
        let root = SCNScene()

        func material(_ index: Int?) -> SCNMaterial {
            let m = SCNMaterial()
            let pbr: GLTF.Material.PBR? = index.flatMap { i in
                guard i >= 0, let mats = gltf.materials, i < mats.count else { return nil }
                return mats[i].pbrMetallicRoughness
            }
            let rawBase = pbr?.baseColorFactor ?? [0.48, 0.58, 0.70, 1]
            let base = rawBase.count >= 3 ? rawBase : [0.48, 0.58, 0.70, 1]
            m.lightingModel = .physicallyBased
            m.diffuse.contents = UIColor(red: CGFloat(base[0]), green: CGFloat(base[1]),
                                         blue: CGFloat(base[2]), alpha: CGFloat(base.count > 3 ? base[3] : 1))
            m.metalness.contents = pbr?.metallicFactor ?? 0.3
            m.roughness.contents = pbr?.roughnessFactor ?? 0.42
            m.isDoubleSided = true
            return m
        }

        func buildNode(_ index: Int, visited: inout Set<Int>, depth: Int = 0) throws -> SCNNode {
            guard depth <= 512 else { throw ScultaGLBError.invalid("节点层级过深") }
            guard let nodes = gltf.nodes, index >= 0, index < nodes.count else {
                throw ScultaGLBError.invalid("节点索引越界")
            }
            guard visited.insert(index).inserted else {
                return SCNNode()
            }
            let n = nodes[index]
            let node = SCNNode()
            node.name = n.name
            if let m = n.matrix, m.count == 16 {
                var mat = SCNMatrix4Identity
                mat.m11 = m[0]; mat.m12 = m[1]; mat.m13 = m[2]; mat.m14 = m[3]
                mat.m21 = m[4]; mat.m22 = m[5]; mat.m23 = m[6]; mat.m24 = m[7]
                mat.m31 = m[8]; mat.m32 = m[9]; mat.m33 = m[10]; mat.m34 = m[11]
                mat.m41 = m[12]; mat.m42 = m[13]; mat.m43 = m[14]; mat.m44 = m[15]
                node.transform = mat
            } else {
                if let t = n.translation, t.count == 3 { node.position = SCNVector3(t[0], t[1], t[2]) }
                if let r = n.rotation, r.count == 4 { node.orientation = SCNQuaternion(r[0], r[1], r[2], r[3]) }
                if let s = n.scale, s.count == 3 { node.scale = SCNVector3(s[0], s[1], s[2]) }
            }
            if let meshIndex = n.mesh, meshIndex >= 0, let meshes = gltf.meshes, meshIndex < meshes.count {
                for p in meshes[meshIndex].primitives where p.mode == nil || p.mode == 4 {
                    let geo = try geometry(for: p, gltf: gltf, bin: binData)
                    geo.materials = [material(p.material)]
                    node.addChildNode(SCNNode(geometry: geo))
                }
            }
            if let children = n.children {
                for c in children where c >= 0 {
                    guard let nodes = gltf.nodes, c < nodes.count, !visited.contains(c) else { continue }
                    node.addChildNode(try buildNode(c, visited: &visited, depth: depth + 1))
                }
            }
            return node
        }

        var visited = Set<Int>()
        let scenes = gltf.scenes ?? []
        let sceneIndex = gltf.scene ?? 0
        if sceneIndex >= 0, sceneIndex < scenes.count {
            let sceneDef = scenes[sceneIndex]
            let nodes = gltf.nodes ?? []
            for i in sceneDef.nodes ?? [] where i >= 0 && i < nodes.count && !visited.contains(i) {
                root.rootNode.addChildNode(try buildNode(i, visited: &visited))
            }
        } else if let nodes = gltf.nodes, !nodes.isEmpty {
            root.rootNode.addChildNode(try buildNode(0, visited: &visited))
        }
        return root
    }

    private static func floats(_ accessorIndex: Int, components: Int, gltf: GLTF, bin: Data) throws -> [Float] {
        guard accessorIndex >= 0, accessorIndex < gltf.accessors.count else {
            throw ScultaGLBError.invalid("accessor 索引越界")
        }
        let a = gltf.accessors[accessorIndex]
        guard a.componentType == 5126 else { throw ScultaGLBError.invalid("属性类型不是 float") }
        guard a.count >= 0, components > 0, a.count <= bin.count else { throw ScultaGLBError.invalid("顶点数量非法") }
        let (view, base) = try layout(a, gltf: gltf)
        let stride = view.byteStride ?? components * 4
        guard stride >= 0 else { throw ScultaGLBError.invalid("byteStride 非法") }
        try validateRange(base: base, count: a.count, stride: stride, elementSize: components * 4, limit: bin.count)
        var out = [Float]()
        out.reserveCapacity(a.count * components)
        for i in 0..<a.count {
            let o = base + i * stride
            for c in 0..<components { out.append(bin.f32(o + c * 4)) }
        }
        return out
    }

    private static func indices(_ accessorIndex: Int, gltf: GLTF, bin: Data) throws -> [UInt32] {
        guard accessorIndex >= 0, accessorIndex < gltf.accessors.count else {
            throw ScultaGLBError.invalid("accessor 索引越界")
        }
        let a = gltf.accessors[accessorIndex]
        let width: Int
        switch a.componentType {
        case 5125: width = 4
        case 5121: width = 1
        case 5123: width = 2
        default: throw ScultaGLBError.invalid("索引 componentType 非法")
        }
        guard a.count >= 0, a.count <= bin.count else { throw ScultaGLBError.invalid("索引数量非法") }
        let (view, base) = try layout(a, gltf: gltf)
        let stride = view.byteStride ?? width
        guard stride >= 0 else { throw ScultaGLBError.invalid("byteStride 非法") }
        try validateRange(base: base, count: a.count, stride: stride, elementSize: width, limit: bin.count)
        var out = [UInt32]()
        out.reserveCapacity(a.count)
        for i in 0..<a.count {
            let o = base + i * stride
            switch width {
            case 4: out.append(bin.u32(o))
            case 1: out.append(UInt32(bin[bin.startIndex + o]))
            default: out.append(UInt32(bin.u16(o)))
            }
        }
        return out
    }

    private static func validateRange(base: Int, count: Int, stride: Int, elementSize: Int, limit: Int) throws {
        guard base >= 0, count >= 0, stride >= 0, elementSize > 0 else {
            throw ScultaGLBError.invalid("数据范围非法")
        }
        guard count > 0 else { return }
        let (delta, o1) = (count - 1).multipliedReportingOverflow(by: stride)
        let (lastBase, o2) = base.addingReportingOverflow(delta)
        let (end, o3) = lastBase.addingReportingOverflow(elementSize)
        guard !o1, !o2, !o3, lastBase >= 0, end >= 0, end <= limit else {
            throw ScultaGLBError.invalid("顶点数据越界")
        }
    }

    private static func geometry(for p: GLTF.Primitive, gltf: GLTF, bin: Data) throws -> SCNGeometry {
        guard let posIndex = p.attributes["POSITION"] else { throw ScultaGLBError.invalid("缺少 POSITION 属性") }
        let positions = try floats(posIndex, components: 3, gltf: gltf, bin: bin)
        let vertexCount = positions.count / 3
        guard vertexCount > 0 else { throw ScultaGLBError.invalid("无有效顶点") }
        let normals = try p.attributes["NORMAL"].map { try floats($0, components: 3, gltf: gltf, bin: bin) }
        var sources: [SCNGeometrySource] = [SCNGeometrySource(vertices: stride3(positions))]
        if let normals, normals.count == positions.count {
            sources.append(SCNGeometrySource(normals: stride3(normals)))
        }
        var rawIndices: [UInt32]
        if let indexAccessor = p.indices {
            rawIndices = try indices(indexAccessor, gltf: gltf, bin: bin)
        } else {
            guard vertexCount <= Int(UInt32.max) else { throw ScultaGLBError.invalid("顶点数量过大") }
            rawIndices = (0..<UInt32(vertexCount)).map { $0 }
        }
        var indexList: [UInt32] = []
        indexList.reserveCapacity(rawIndices.count)
        var t = 0
        while t + 2 < rawIndices.count {
            let a = rawIndices[t], b = rawIndices[t + 1], c = rawIndices[t + 2]
            if Int(a) < vertexCount, Int(b) < vertexCount, Int(c) < vertexCount {
                indexList.append(a); indexList.append(b); indexList.append(c)
            }
            t += 3
        }
        guard !indexList.isEmpty else { throw ScultaGLBError.invalid("索引数据越界或为空") }
        let element = SCNGeometryElement(indices: indexList, primitiveType: .triangles)
        return SCNGeometry(sources: sources, elements: [element])
    }

    private static func layout(_ a: GLTF.Accessor, gltf: GLTF) throws -> (GLTF.BufferView, Int) {
        guard let vi = a.bufferView, vi >= 0, vi < gltf.bufferViews.count else {
            throw ScultaGLBError.invalid("缺少 bufferView")
        }
        let view = gltf.bufferViews[vi]
        let viewOffset = view.byteOffset ?? 0
        let accessorOffset = a.byteOffset ?? 0
        guard viewOffset >= 0, accessorOffset >= 0, view.byteLength >= 0,
              (view.byteStride ?? 0) >= 0 else {
            throw ScultaGLBError.invalid("bufferView 偏移非法")
        }
        let (base, overflow) = viewOffset.addingReportingOverflow(accessorOffset)
        guard !overflow else { throw ScultaGLBError.invalid("偏移溢出") }
        return (view, base)
    }

    private static func stride3(_ flat: [Float]) -> [SCNVector3] {
        var out: [SCNVector3] = []
        out.reserveCapacity(flat.count / 3)
        var i = 0
        while i + 2 < flat.count { out.append(SCNVector3(flat[i], flat[i + 1], flat[i + 2])); i += 3 }
        return out
    }
}

private extension Data {
    func u32(_ o: Int) -> UInt32 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }.littleEndian
    }
    func u16(_ o: Int) -> UInt16 {
        withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt16.self) }.littleEndian
    }
    func f32(_ o: Int) -> Float {
        Float(bitPattern: u32(o))
    }
}
#endif
