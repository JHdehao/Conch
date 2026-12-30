import Foundation
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif
#if os(iOS) && canImport(ConchWDA)
import ConchWDA
#endif

/// Lets the assistant operate this iPhone itself: other apps, the home screen,
/// system screens. It talks to WebDriverAgent running on the same phone at
/// 127.0.0.1:8100, so nothing goes through a computer or the network. Conch can also
/// start WebDriverAgent itself (phone_start_wda) through the phone's own RemotePairing
/// service, with a pairing file made once over USB.
@MainActor
final class PhoneToolbox {
    private let confirm: (ConfirmationRequest) async -> Bool
    private let wda = WebDriverAgent()
    /// The latest screen read; refs ("n12") point into its nodes.
    private var screen: PhoneScreenSource?
    /// Screen size in points, from the latest read.
    private var viewport: CGSize?
    /// Image pixels per point of the latest screenshot; coordinates the model reads off it divide by this.
    private var screenshotScale: Double?
    /// What the screen showed before the last swipe, to tell whether it moved.
    private var beforeSwipe: [String]?
    /// Recent use keeps Conch running while WebDriverAgent has another app in front.
    static var lastUse = Date.distantPast
    /// Set once WebDriverAgent has answered on this phone (however it was started).
    private static let seenKey = "phone.wdaSeen"

    /// Whether this phone is set up for the phone tools: a pairing file to start
    /// WebDriverAgent with, or WebDriverAgent seen running. Until then the model only
    /// gets phone_status and phone_start_wda, and nothing is ever started on its own.
    static var isSetUp: Bool { WDALauncher.hasPairing || UserDefaults.standard.bool(forKey: seenKey) }
    static let setupNames: Set<String> = ["phone_status", "phone_start_wda"]

    init(confirm: @escaping (ConfirmationRequest) async -> Bool) {
        self.confirm = confirm
        #if os(iOS)
        BackgroundKeeper.shared.register { Date.now.timeIntervalSince(PhoneToolbox.lastUse) < 180 || WDALauncher.isRunning }
        #endif
    }

    struct ToolError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// The user said no to a confirmation: nothing more happens, and a batch stops there.
    private struct Declined: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    func execute(_ name: String, _ input: JSONValue) async throws -> (text: String, images: [ToolImage]) {
        Self.lastUse = .now
        defer { Self.lastUse = .now }
        do {
            switch name {
            case "phone_status": return (try await status(), [])
            case "phone_start_wda": return (try await WDALauncher.start(input), [])
            case "phone_observe":
                return try await observe(mode: input["mode"]?.string ?? "tree", limit: input["max_elements"]?.int ?? 150, frames: input["frames"]?.bool ?? false)
            case "phone_batch":
                try await ensureRunning()
                return try await batch(input)
            default:
                try await ensureRunning()
                let done = try await act(name, input)
                // Finding, collecting and reading a popup are answers in themselves.
                let quiet = name == "phone_find" || name == "phone_collect" || (name == "phone_alert" && input["action"]?.string ?? "read" == "read" && input["button"] == nil)
                return try await after(input, done: done, mode: quiet ? "none" : "tree")
            }
        } catch let declined as Declined {
            return (declined.message, [])
        }
    }

    /// One action, without the screen read that follows it (batch steps skip that read).
    private func act(_ name: String, _ input: JSONValue) async throws -> String {
        switch name {
        case "phone_find": return try await find(input)
        case "phone_wait": return try await wait(input)
        case "phone_tap": return try await tap(input)
        case "phone_swipe": return try await swipe(input)
        case "phone_type": return try await type(input)
        case "phone_press": return try await press(input)
        case "phone_launch": return try await launch(input)
        case "phone_alert": return try await alert(input)
        case "phone_collect": return try await collect(input)
        default: throw ToolError("未知工具 \(name)")
        }
    }

    /// Starts WebDriverAgent when a phone action needs it and it isn't up.
    private func ensureRunning() async throws {
        if await WDALauncher.ready() {
            UserDefaults.standard.set(true, forKey: Self.seenKey)
            return
        }
        #if os(iOS) && canImport(ConchWDA)
        try await WDALauncher.startOnDemand()
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        #else
        throw ToolError("连不上 WebDriverAgent（127.0.0.1:8100）")
        #endif
    }

    // MARK: Reading

    private func status() async throws -> String {
        let status: [String: Any]?
        do {
            status = try await wda.get("/status") as? [String: Any]
        } catch {
            #if os(iOS) && canImport(ConchWDA)
            let last = WDALauncher.lastMessage.map { "\n上次启动的结果：\($0)" } ?? ""
            guard WDALauncher.hasPairing else {
                return "WebDriverAgent 没在运行，这台手机也还没设置手机操控（没有远程配对文件），所以不会自动启动。要用的话按 phone_start_wda 的说明设置一次。" + last
            }
            return "WebDriverAgent 现在没在运行（不用时会自动关掉，屏幕上就不会一直挂着「Automation Running」）。直接用 phone_ 工具操作就行，会自动启动，第一下要等十几秒。" + last
            #else
            throw error
            #endif
        }
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        let ready = status?["ready"] as? Bool ?? false
        let runner = status?["runner"] as? String
        wda.isConchRunner = (runner == "ConchRunner")
        let runnerName = wda.isConchRunner == true ? "ConchRunner（轻量极速版）" : "WebDriverAgent"
        let app = try? await activeApp()
        var lines = [ready ? "\(runnerName) 在运行，可以操控这台 iPhone。" : "\(runnerName) 有响应但还没就绪，稍等再试。"]
        if let app { lines.append("前台 App：\(app)") }
        #if os(iOS)
        if !BackgroundKeeper.shared.isEnabled {
            lines.append("注意：Conch 的后台保活没开。操控别的 App 时 Conch 会进后台，约 30 秒后被 iOS 暂停，长任务会中断；可以请用户在设置里打开后台保活。")
        }
        #endif
        return lines.joined(separator: "\n")
    }

    private func observe(mode: String, limit: Int, frames: Bool) async throws -> (text: String, images: [ToolImage]) {
        let clampedLimit = min(max(limit, 1), 400)
        // Fast path: ConchRunner's /conch/snap returns active app, viewport, visible nodes JSON,
        // and JPEG screenshot in a single HTTP round-trip (no XML parsing, no extra requests).
        if mode == "both", await wda.detectConchRunner(),
           let snap = try? await wda.get("/conch/snap") as? [String: Any] {
            let source = PhoneScreenSource(conchSnap: snap)
            screen = source
            viewport = source.viewport
            var parts = [formatTree(source, limit: clampedLimit, frames: frames)]
            var images: [ToolImage] = []
            if let encoded = snap["jpeg"] as? String, !encoded.isEmpty,
               let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) {
                let shot = try processScreenshot(data)
                images.append(shot.image)
                parts.append(shot.text)
            }
            return (parts.joined(separator: "\n\n"), images)
        }
        var parts: [String] = []
        var images: [ToolImage] = []
        if mode == "tree" || mode == "both" {
            parts.append(try await readTree(limit: clampedLimit, frames: frames))
        }
        if mode == "screenshot" || mode == "both" {
            let shot = try await screenshot()
            images.append(shot.image)
            parts.append(shot.text)
        }
        return (parts.joined(separator: "\n\n"), images)
    }

    /// Reads the screen once; refs then point into this read.
    @discardableResult
    private func refresh() async throws -> PhoneScreenSource {
        guard let xml = try await wda.session("GET", "/source?format=xml&excluded_attributes=visible,accessible") as? String else {
            throw ToolError("WebDriverAgent 返回的屏幕内容不是 XML")
        }
        let source = PhoneScreenSource(xml: xml)
        screen = source
        viewport = source.viewport
        return source
    }

    private func readTree(limit: Int, frames: Bool) async throws -> String {
        let source = try await refresh()
        return formatTree(source, limit: limit, frames: frames)
    }

    private func formatTree(_ source: PhoneScreenSource, limit: Int, frames: Bool) -> String {
        var lines = ["前台 App：\(source.app ?? "未知") · 屏幕 \(Int(source.viewport.width))×\(Int(source.viewport.height)) 点"]
        let shown = source.nodes.filter(\.shows)
        lines += shown.prefix(limit).map { describe($0, frames: frames) }
        if shown.isEmpty {
            lines.append("（没读到控件：可能锁屏、在加载，或是游戏 / 画布这类自绘界面。用 phone_observe mode=screenshot 看画面。）")
        } else if shown.count > limit {
            lines.append("（还有 \(shown.count - limit) 个控件没列出，可加大 max_elements，或用 phone_find 按文字找）")
        }
        if let modal = source.modal {
            lines.append("（有弹窗 \(modal.ref)：弹窗外的控件现在点不到，先处理它，系统弹窗可用 phone_alert。）")
        }
        if source.keyboard != nil { lines.append("（键盘开着，被它盖住的控件点不到。）") }
        return lines.joined(separator: "\n")
    }

    private func describe(_ element: PhoneElement, frames: Bool) -> String {
        "\(element.ref) \(element.line)" + (frames ? " \(element.position)" : "")
    }

    func element(_ ref: String) -> PhoneElement? {
        guard let screen, ref.hasPrefix("n"), let number = Int(ref.dropFirst()), screen.nodes.indices.contains(number - 1) else { return nil }
        return screen.nodes[number - 1]
    }

    private func screenshot() async throws -> (text: String, image: ToolImage) {
        guard let encoded = try await wda.get("/screenshot") as? String,
              let raw = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)
        else { throw ToolError("截图失败：WebDriverAgent 没返回图片") }
        return try processScreenshot(raw)
    }

    private func processScreenshot(_ raw: Data) throws -> (text: String, image: ToolImage) {
        guard let source = CGImageSourceCreateWithData(raw as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Double, let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Double
        else { throw ToolError("截图失败：WebDriverAgent 没返回图片") }
        let points = CGSize(width: pixelWidth / Self.screenScale, height: pixelHeight / Self.screenScale)
        viewport = points
        // Keep the long edge within what models take in one piece.
        let scale = min(2, 1568 / max(points.width, points.height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(points.width, points.height) * scale),
        ]
        let output = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ToolError("截图失败：无法缩放图片") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ToolError("截图失败：无法编码图片") }
        screenshotScale = Double(image.width) / points.width
        let text = "截图附在后面（\(image.width)×\(image.height) 像素）。按位置点击时，x、y 直接填这张图上的像素坐标。"
        return (text, ToolImage(mediaType: "image/jpeg", base64: (output as Data).base64EncodedString()))
    }

    private static var screenScale: Double {
        #if os(iOS)
        Double(UIScreen.main.scale)
        #else
        3
        #endif
    }

    private func activeApp() async throws -> String? {
        (try await wda.get("/wda/activeAppInfo") as? [String: Any])?["bundleId"] as? String
    }

    // MARK: Finding

    /// The one control a target means on this screen. Nested matches (a cell and its own
    /// label) share a touch point, so the innermost is taken; separate matches are listed
    /// for the model to pick from instead of guessing.
    private func resolve(_ target: PhoneTarget, in source: PhoneScreenSource) throws -> PhoneElement {
        var found = source.nodes.filter(target.matches)
        guard !found.isEmpty else {
            throw ToolError("屏幕上没有“\(target.summary)”。它可能在屏幕外（加 scroll 边翻边找），或写法不同（用 phone_observe 看实际文字）。没有操作。")
        }
        if let index = target.index {
            guard found.indices.contains(index) else { throw ToolError("“\(target.summary)”只有 \(found.count) 个，index \(index) 超出了。没有操作。") }
            return try reachable(found[index], in: source)
        }
        if found.count > 1, let modal = source.modal {
            let inside = found.filter { modal.frame.insetBy(dx: -1, dy: -1).contains($0.center) }
            if !inside.isEmpty { found = inside }
        }
        if found.count > 1 {
            let ordered = found.sorted { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            if zip(ordered, ordered.dropFirst()).allSatisfy({ $1.frame.insetBy(dx: -1, dy: -1).contains($0.frame) }) { found = [ordered[0]] }
        }
        guard found.count == 1 else {
            let list = found.prefix(10).map { describe($0, frames: true) }.joined(separator: "\n")
            throw ToolError("“\(target.summary)”有 \(found.count) 个，不确定是哪个，没有操作。用编号（ref）或 target.index（从 0 数）指定：\n\(list)")
        }
        return try reachable(found[0], in: source)
    }

    /// Refuses a control something covers (a popup, the keyboard) or that is greyed out.
    private func reachable(_ element: PhoneElement, in source: PhoneScreenSource) throws -> PhoneElement {
        if let reason = blocked(element, in: source) {
            throw ToolError("“\(element.text)”\(reason)，没有操作。" + (source.modal != nil ? "先处理弹窗（phone_alert，或点弹窗里的按钮）。" : "先收起键盘，或把它翻到键盘上方。"))
        }
        guard element.enabled else { throw ToolError("“\(element.text)”现在不可用（灰色），没有操作。") }
        return element
    }

    private func blocked(_ element: PhoneElement, in source: PhoneScreenSource) -> String? {
        if let modal = source.modal, !modal.frame.insetBy(dx: -1, dy: -1).contains(element.center) { return "被弹窗 \(modal.ref) 挡住了" }
        if let keyboard = source.keyboard, keyboard.contains(element.center), !element.chrome { return "被键盘挡住了" }
        return nil
    }

    /// Matches on this screen, scrolling toward `direction` up to `budget` times while
    /// there are none and the screen still moves.
    private func search(_ target: PhoneTarget, direction: String?, budget: Int) async throws -> (found: [PhoneElement], source: PhoneScreenSource, swipes: Int, stuck: Bool) {
        var source = try await refresh()
        var swipes = 0, stuck = false
        while true {
            let found = source.nodes.filter(target.matches)
            guard found.isEmpty, let direction, swipes < budget, !stuck else { return (found, source, swipes, stuck) }
            let before = source.signature
            try await scroll(direction, amount: "page")
            try await Task.sleep(for: .milliseconds(450))
            swipes += 1
            source = try await refresh()
            stuck = source.signature == before
        }
    }

    private func find(_ input: JSONValue) async throws -> String {
        guard let target = PhoneTarget(input["target"]) else { throw ToolError("要给 target，如 {\"text\": \"发送\"}") }
        let direction = input["scroll"]?.string
        let result = try await search(target, direction: direction, budget: direction == nil ? 0 : min(max(input["max_swipes"]?.int ?? 5, 0), 15))
        let scrolled = result.swipes > 0 ? "（往\(Self.directionName(direction))翻了 \(result.swipes) 次）" : ""
        guard !result.found.isEmpty else {
            return "没找到“\(target.summary)”\(scrolled)\(result.stuck ? "，已经翻到头了" : "")。确认写法对不对（phone_observe 看实际文字），或换个方向找。"
        }
        var lines = ["找到 \(result.found.count) 个“\(target.summary)”\(scrolled)："]
        for element in result.found.prefix(20) {
            lines.append(describe(element, frames: true) + (blocked(element, in: result.source).map { "（\($0)）" } ?? ""))
        }
        if result.found.count > 20 { lines.append("（还有 \(result.found.count - 20) 个）") }
        return lines.joined(separator: "\n")
    }

    private func wait(_ input: JSONValue) async throws -> String {
        guard let target = PhoneTarget(input["target"]) else { throw ToolError("要给 target，如 {\"text\": \"发送成功\"}") }
        let gone = input["gone"]?.bool ?? false
        let timeout = min(max(input["timeout"]?.number ?? 8, 0.5), 30)
        let deadline = Date.now.addingTimeInterval(timeout)
        repeat {
            let present = try await refresh().nodes.contains(where: target.matches)
            if present != gone {
                return gone ? "“\(target.summary)”已经消失。" : "“\(target.summary)”出现了（界面到了不等于事情办成，结果要自己看）。"
            }
            try await Task.sleep(for: .milliseconds(400))
        } while Date.now < deadline
        throw ToolError("等了 \(Int(timeout)) 秒，“\(target.summary)”\(gone ? "还在" : "没有出现")。用 phone_observe 看看实际情况（可能有弹窗、要登录或还在加载），别直接重复上一步。")
    }

    // MARK: Acting

    /// Where an action lands: a ref, a target (scrolled into view when asked), or screenshot coordinates.
    private func location(_ input: JSONValue) async throws -> (point: CGPoint, name: String) {
        if let ref = input["ref"]?.string {
            guard let source = screen, let element = element(ref) else { throw ToolError("没有控件 \(ref)：先用 phone_observe 重新读取屏幕，或改用 target 按文字找") }
            guard element.shows else {
                throw ToolError("控件 \(ref) 没有显示在界面上（可能是重复或隐藏的控件），没有操作。先用 phone_observe 重新看屏幕。")
            }
            let checked = try reachable(element, in: source)
            return (checked.center, checked.text)
        }
        if let target = PhoneTarget(input["target"]) {
            let direction = input["scroll"]?.string
            var source = try await search(target, direction: direction, budget: direction == nil ? 0 : 8).source
            // Only the keyboard in the way: put it away rather than refuse.
            if let keyboard = source.keyboard, source.modal == nil,
               source.nodes.contains(where: { target.matches($0) && !$0.chrome && keyboard.contains($0.center) }) {
                do {
                    try await wda.session("POST", "/wda/keyboard/dismiss", [:])
                    try await Task.sleep(for: .milliseconds(400))
                    source = try await refresh()
                } catch {}
            }
            let element = try resolve(target, in: source)
            return (element.center, element.text)
        }
        if let x = input["x"]?.number, let y = input["y"]?.number { return (try point(x, y), "") }
        throw ToolError("要给 ref、target，或截图上的 x、y")
    }

    private func tap(_ input: JSONValue) async throws -> String {
        let (point, name) = try await location(input)
        let risky = input["risky"]?.bool ?? false || BrowserToolbox.isRisky(name)
        let approved = await confirm(ConfirmationRequest(
            title: name.isEmpty ? String(localized: "在手机上点击这个位置？") : String(localized: "在手机上点击“\(name)”？"),
            detail: input["reason"]?.string ?? "",
            code: name.isEmpty ? "(\(Int(point.x)), \(Int(point.y)))" : nil,
            isDestructive: risky
        ))
        guard approved else { throw Declined("用户拒绝了这次点击，没有操作。") }
        let verb: String
        if let hold = input["hold"]?.number {
            try await wda.session("POST", "/wda/touchAndHold", ["x": point.x, "y": point.y, "duration": min(max(hold, 0.3), 5)])
            verb = "长按"
        } else if input["double"]?.bool == true {
            try await wda.session("POST", "/wda/doubleTap", ["x": point.x, "y": point.y])
            verb = "双击"
        } else {
            try await wda.session("POST", "/wda/tap", ["x": point.x, "y": point.y])
            verb = "点击"
        }
        return "已\(verb)" + (name.isEmpty ? "（\(Int(point.x)), \(Int(point.y))）。" : "“\(name)”。")
    }

    private func swipe(_ input: JSONValue) async throws -> String {
        if let direction = input["scroll"]?.string {
            guard ["down", "up", "left", "right"].contains(direction) else { throw ToolError("scroll 只能是 down、up、left、right") }
            beforeSwipe = screen?.signature
            try await scroll(direction, amount: input["amount"]?.string ?? "page")
            return "已往\(Self.directionName(direction))翻。"
        }
        guard let fx = input["from_x"]?.number, let fy = input["from_y"]?.number, let tx = input["to_x"]?.number, let ty = input["to_y"]?.number else {
            throw ToolError("要给 scroll，或者 from_x/from_y/to_x/to_y")
        }
        let (from, to) = (try point(fx, fy), try point(tx, ty))
        try await wda.session("POST", "/wda/dragfromtoforduration", ["fromX": from.x, "fromY": from.y, "toX": to.x, "toY": to.y, "duration": 0.1])
        return "已滑动。"
    }

    /// Scrolls the content: down shows what is further down (the finger moves up).
    /// Gentle drags stop dead instead of flinging, so consecutive pages overlap.
    private func scroll(_ direction: String, amount: String, gentle: Bool = false) async throws {
        let size = try await currentViewport()
        let (w, h) = (size.width, size.height)
        let travel = switch amount {
        case "half": 0.25
        case "small": 0.12
        default: 0.45
        }
        let (from, to): (CGPoint, CGPoint) = switch direction {
        case "up": (CGPoint(x: w / 2, y: h * (0.5 - travel / 2)), CGPoint(x: w / 2, y: h * (0.5 + travel / 2)))
        case "left": (CGPoint(x: w * (0.5 - travel * 0.7), y: h / 2), CGPoint(x: w * (0.5 + travel * 0.7), y: h / 2))
        case "right": (CGPoint(x: w * (0.5 + travel * 0.7), y: h / 2), CGPoint(x: w * (0.5 - travel * 0.7), y: h / 2))
        default: (CGPoint(x: w / 2, y: h * (0.5 + travel / 2)), CGPoint(x: w / 2, y: h * (0.5 - travel / 2)))
        }
        if gentle {
            do {
                try await wda.session("POST", "/wda/pressAndDragWithVelocity", [
                    "fromX": from.x, "fromY": from.y, "toX": to.x, "toY": to.y, "pressDuration": 0.05, "holdDuration": 0.3, "velocity": 600,
                ])
                return
            } catch {}
        }
        try await wda.session("POST", "/wda/dragfromtoforduration", ["fromX": from.x, "fromY": from.y, "toX": to.x, "toY": to.y, "duration": 0.1])
    }

    private static func directionName(_ direction: String?) -> String {
        switch direction {
        case "up": "上"
        case "left": "左"
        case "right": "右"
        default: "下"
        }
    }

    private func type(_ input: JSONValue) async throws -> String {
        guard let text = input["text"]?.string, !text.isEmpty else { throw ToolError("text 不能为空") }
        if input["ref"] != nil || input["target"] != nil {
            let (point, name) = try await location(input)
            var target: PhoneElement?
            if let ref = input["ref"]?.string {
                target = element(ref)
            } else if let wanted = PhoneTarget(input["target"]), let source = screen {
                target = try? resolve(wanted, in: source)
            }
            let inputTypes: Set<String> = ["TextField", "TextView", "SearchField", "SecureTextField"]
            if target.map({ !inputTypes.contains($0.type) }) ?? true {
                let label = target?.text ?? name
                let risky = input["risky"]?.bool ?? false || BrowserToolbox.isRisky(label)
                let approved = await confirm(ConfirmationRequest(
                    title: label.isEmpty ? String(localized: "在手机上点击这个位置？") : String(localized: "在手机上点击“\(label)”？"),
                    detail: input["reason"]?.string ?? "",
                    code: label.isEmpty ? "(\(Int(point.x)), \(Int(point.y)))" : nil,
                    isDestructive: risky
                ))
                guard approved else { throw Declined("用户拒绝了这次点击，没有操作。") }
            }
            try await wda.session("POST", "/wda/tap", ["x": point.x, "y": point.y])
            try await Task.sleep(for: .milliseconds(500))
        }
        guard let focused = try? await wda.session("GET", "/element/active") as? [String: Any],
              let id = (focused["element-6066-11e4-a52e-4f735466cecf"] ?? focused["ELEMENT"]) as? String
        else { throw ToolError("没有输入框获得光标，什么也没输入。先点一下输入框（phone_tap），或在 phone_type 里给 ref / target。") }
        let path = "/element/\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)"
        let kind = try await wda.session("GET", path + "/attribute/type") as? String ?? ""
        if kind == "XCUIElementTypeSecureTextField" { throw ToolError("这是密码框，请用户自己输入") }
        if text.contains(where: \.isNewline), kind != "XCUIElementTypeTextView" {
            throw ToolError("这是单行输入框，文字里的换行会被当成回车（可能直接发送或搜索），什么也没输入。去掉换行；要提交用 submit=true。")
        }
        let clear = input["clear"]?.bool == true
        if clear { try await wda.session("POST", path + "/clear", [:]) }
        // Long text goes in pieces so no single request runs into WebDriverAgent's timeout.
        let characters = Array(text)
        var typed = 0
        while typed < characters.count {
            let piece = String(characters[typed..<min(typed + 200, characters.count)])
            do {
                try await wda.session("POST", "/wda/keys", ["value": [piece], "frequency": 30], timeout: 15 + Double(piece.count) / 10)
            } catch {
                throw ToolError("输入到第 \(typed) 个字时出错：\(error.localizedDescription)。前面的已经在输入框里了：先读一下输入框，只补剩下的，别整段重输。")
            }
            typed += piece.count
        }
        var done = "已输入 \(text.count) 个字。"
        let submit = input["submit"]?.bool == true
        if input["verify"]?.bool == true {
            let actual = try await wda.session("GET", path + "/attribute/value") as? String ?? ""
            let same = clear ? actual == text : actual.contains(text)
            done += same ? "读回核对一致。" : "读回核对不一致，输入框里现在是“\(actual.prefix(200))”。"
            if !same, submit { throw ToolError(done + "因为不一致，没有提交。") }
        }
        if submit {
            let approved = await confirm(ConfirmationRequest(
                title: String(localized: "在手机上按回车提交？"),
                detail: String(text.prefix(200)),
                code: nil,
                isDestructive: true
            ))
            guard approved else { throw Declined(done + "用户没有同意提交，内容留在输入框里。") }
            try await wda.session("POST", "/wda/keys", ["value": ["\n"]])
            done += "已按回车，请看结果确认是否真的提交成功，不要自动重复提交。"
        }
        return done
    }

    private func press(_ input: JSONValue) async throws -> String {
        switch input["button"]?.string {
        case "home": try await wda.post("/wda/homescreen")
        case "lock": try await wda.post("/wda/lock")
        case "unlock": try await wda.post("/wda/unlock")
        case let name? where ["volumeup", "volumedown"].contains(name): try await wda.session("POST", "/wda/pressButton", ["name": name])
        default: throw ToolError("button 只能是 home、volumeup、volumedown、lock、unlock")
        }
        return "已按键。"
    }

    private func launch(_ input: JSONValue) async throws -> String {
        let name = input["app"]?.string?.trimmingCharacters(in: .whitespaces) ?? ""
        var bundle = input["bundle_id"]?.string ?? PhoneAppDirectory.bundle(for: name)
        guard bundle != nil || !name.isEmpty else { throw ToolError("要给 app（名字）或 bundle_id") }
        if let id = bundle, id.range(of: #"^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)+$"#, options: .regularExpression) == nil {
            throw ToolError("bundle_id 格式不对")
        }
        let shown = name.isEmpty ? bundle ?? "" : name
        if let id = bundle {
            do {
                try await wda.session("POST", "/wda/apps/activate", ["bundleId": id], timeout: 45)
            } catch where !name.isEmpty {
                bundle = nil
            }
        }
        guard let expected = bundle else {
            _ = try await openFromSearch(name)
            return "已用主屏幕搜索打开“\(name)”，确认在前台（已记住，下次直接打开）。"
        }
        var front: String?
        for _ in 0..<12 {
            front = try? await activeApp()
            if front == expected { return "已打开 \(shown)，确认在前台。" }
            try await Task.sleep(for: .milliseconds(500))
        }
        return "已请求打开 \(shown)，但 6 秒后前台是 \(front ?? "未知")：可能在加载、要登录或有弹窗。看一下屏幕再继续，别重复打开。"
    }

    /// Opens an app by its name through home-screen search, and remembers its bundle id.
    private func openFromSearch(_ name: String) async throws -> String {
        try await wda.post("/wda/homescreen")
        try await Task.sleep(for: .milliseconds(700))
        let home = try await refresh()
        if let button = home.nodes.first(where: { ["搜索", "Search"].contains($0.label) && $0.frame.minY > home.viewport.height / 2 }) {
            try await wda.session("POST", "/wda/tap", ["x": button.center.x, "y": button.center.y])
        } else {
            let (w, h) = (home.viewport.width, home.viewport.height)
            try await wda.session("POST", "/wda/dragfromtoforduration", ["fromX": w / 2, "fromY": h * 0.3, "toX": w / 2, "toY": h * 0.6, "duration": 0.1])
        }
        try await Task.sleep(for: .milliseconds(900))
        try await wda.session("POST", "/wda/keys", ["value": [name], "frequency": 30], timeout: 20)
        try await Task.sleep(for: .milliseconds(1200))
        let results = try await refresh().nodes.filter { !$0.chrome && !["SearchField", "TextField"].contains($0.type) }
        guard let hit = results.first(where: { $0.label.caseInsensitiveCompare(name) == .orderedSame })
            ?? results.first(where: { $0.label.localizedCaseInsensitiveContains(name) && $0.frame.height < 120 })
        else { throw ToolError("主屏幕搜索“\(name)”没找到这个 App（可能没装，或名字不同）。用 phone_observe 看看搜索结果。") }
        try await wda.session("POST", "/wda/tap", ["x": hit.center.x, "y": hit.center.y])
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(500))
            if let front = try? await activeApp(), front != "com.apple.springboard" {
                PhoneAppDirectory.remember(name, front)
                return front
            }
        }
        throw ToolError("点了搜索结果“\(hit.text)”，但没有 App 到前台。用 phone_observe 看看现在的屏幕。")
    }

    private func alert(_ input: JSONValue) async throws -> String {
        let button = input["button"]?.string
        if input["action"] != nil {
            guard let provided = input["action"]?.string, ["read", "accept", "dismiss"].contains(provided) else {
                throw ToolError("action 只能是 read、accept、dismiss")
            }
        }
        let action = input["action"]?.string ?? (button == nil ? "read" : "accept")
        guard let text = try? await wda.session("GET", "/alert/text") as? String else {
            return "现在没有系统弹窗。App 自己画的弹窗用 phone_observe 读、phone_tap 点。"
        }
        let buttons = (try? await wda.session("GET", "/wda/alert/buttons") as? [String]) ?? []
        let summary = "弹窗：“\(text.prefix(400))”，按钮：" + buttons.map { "“\($0)”" }.joined(separator: "、")
        if action == "read", button == nil { return summary }
        if let button, !buttons.isEmpty, !buttons.contains(button) { throw ToolError("弹窗里没有“\(button)”。\(summary)") }
        let label = button ?? (action == "dismiss" ? buttons.first : buttons.last) ?? (action == "dismiss" ? "取消" : "确认")
        if button != nil || action == "accept" {
            let approved = await confirm(ConfirmationRequest(
                title: String(localized: "在手机弹窗上点“\(label)”？"),
                detail: String(text.prefix(300)),
                code: nil,
                isDestructive: true
            ))
            guard approved else { throw Declined("用户没有同意点“\(label)”，弹窗还在。") }
        }
        var body: [String: Any] = [:]
        if let button { body["name"] = button }
        try await wda.session("POST", action == "dismiss" && button == nil ? "/alert/dismiss" : "/alert/accept", body)
        return "已在弹窗上点“\(label)”。"
    }

    // MARK: Long lists

    private func collect(_ input: JSONValue) async throws -> String {
        let direction = input["direction"]?.string == "up" ? "up" : "down"
        let pages = min(max(input["max_pages"]?.int ?? 8, 1), 30)
        let limit = min(max(input["max_items"]?.int ?? 500, 10), 3000)
        let rowType = input["row_type"]?.string.map { $0.replacingOccurrences(of: "XCUIElementType", with: "") }
        let sides = input["sides"]?.bool ?? false
        let until = PhoneTarget(input["until"])
        var items: [String] = []
        var previous: [String]?
        var read = 0, gaps = 0
        var stop = "读满 \(pages) 页"
        var source = try await refresh()
        while true {
            let page = rows(source, type: rowType, sides: sides)
            if page == previous { stop = "翻不动了，已经到头"; break }
            read += 1
            gaps += merge(page, into: &items, direction: direction) ? 0 : 1
            previous = page
            if let until, source.nodes.contains(where: until.matches) { stop = "看到了“\(until.summary)”"; break }
            if items.count >= limit { stop = "够 \(limit) 条了"; break }
            if read >= pages { break }
            try await scroll(direction, amount: "page", gentle: true)
            try await Task.sleep(for: .milliseconds(500))
            source = try await refresh()
        }
        var lines = ["读了 \(read) 页，共 \(items.count) 条（\(stop)）" + (direction == "up" ? "，按从早到晚排列" : "") + "："]
        lines += items.prefix(limit)
        if gaps > 0 { lines.append("（有 \(gaps) 处前后两页对不上，中间可能漏了内容；可以用 phone_swipe amount=half 慢慢翻着看。）") }
        if stop.hasPrefix("读满") || stop.hasPrefix("够") { lines.append("（还没到头；要继续就再调用一次，从当前位置接着读。）") }
        return lines.joined(separator: "\n")
    }

    /// One page's content in reading order, without bars and keyboard.
    private func rows(_ source: PhoneScreenSource, type: String?, sides: Bool) -> [String] {
        let width = source.viewport.width
        return source.nodes
            .filter { element in
                element.shows && !element.chrome && element.id != source.modal?.id
                    && (type.map { element.type.caseInsensitiveCompare($0) == .orderedSame } ?? true)
            }
            .sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
            .map { element in
                guard sides, element.frame.width < width * 0.8 else { return element.content }
                // Chat bubbles hug one edge: theirs the left, mine the right.
                if element.frame.minX < width * 0.15, element.frame.maxX < width * 0.85 { return "◀ " + element.content }
                if element.frame.maxX > width * 0.85, element.frame.minX > width * 0.15 { return "▶ " + element.content }
                return element.content
            }
    }

    /// Joins a page onto what was read so far at their longest overlap, so rows that
    /// really repeat (the same reply twice) stay. False when the pages don't overlap.
    private func merge(_ page: [String], into items: inout [String], direction: String) -> Bool {
        guard !items.isEmpty else { items = page; return true }
        let longest = min(items.count, page.count)
        if direction == "down" {
            let overlap = (0...longest).reversed().first { items.suffix($0).elementsEqual(page.prefix($0)) } ?? 0
            items += page.dropFirst(overlap)
            return overlap > 0
        }
        let overlap = (0...longest).reversed().first { page.suffix($0).elementsEqual(items.prefix($0)) } ?? 0
        items = Array(page.dropLast(overlap)) + items
        return overlap > 0
    }

    // MARK: Batches

    private func batch(_ input: JSONValue) async throws -> (text: String, images: [ToolImage]) {
        let tools = ["tap": "phone_tap", "type": "phone_type", "swipe": "phone_swipe", "press": "phone_press",
                     "launch": "phone_launch", "wait": "phone_wait", "alert": "phone_alert"]
        guard let steps = input["steps"]?.array, !steps.isEmpty else { throw ToolError("steps 至少要有 1 步") }
        // Check every step before doing anything, so a typo can't leave a half-done batch.
        for (index, step) in steps.enumerated() {
            guard let op = step["do"]?.string, op == "pause" || tools[op] != nil else {
                throw ToolError("第 \(index + 1) 步的 do 不对，只能是 \((tools.keys.sorted() + ["pause"]).joined(separator: "、"))。什么都没执行。")
            }
        }
        var report: [String] = []
        var stopped: String?
        for (index, step) in steps.enumerated() {
            let op = step["do"]?.string ?? ""
            do {
                if op == "pause" {
                    let seconds = min(max(step["seconds"]?.number ?? 1, 0.1), 10)
                    try await Task.sleep(for: .seconds(seconds))
                    report.append("\(index + 1). 等了 \(String(format: "%g", seconds)) 秒")
                    continue
                }
                let done = try await act(tools[op]!, step)
                report.append("\(index + 1). \(done)")
            } catch let declined as Declined {
                stopped = "\(index + 1). \(declined.message)"
            } catch {
                stopped = "\(index + 1). 出错：\(error.localizedDescription)"
            }
            if let reason = stopped {
                let left = steps.count - index - 1
                report.append(reason + (left > 0 ? "\n后面 \(left) 步没有执行；前面完成的步骤不要重复。" : ""))
                break
            }
            if op == "type", step["submit"]?.bool == true, index + 1 < steps.count, !["wait", "pause"].contains(steps[index + 1]["do"]?.string ?? "") {
                report.append("已提交，先停在这里：看结果确认提交成功后再做后面 \(steps.count - index - 1) 步。")
                stopped = "submit"
                break
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        if stopped == nil { report.append("全部 \(steps.count) 步完成。") }
        return try await after(input, done: report.joined(separator: "\n"))
    }

    /// What the screen looks like once the action has had a moment to land.
    private func after(_ input: JSONValue, done: String, mode defaultMode: String = "tree") async throws -> (text: String, images: [ToolImage]) {
        let mode = input["observe"]?.string ?? defaultMode
        let swiped = beforeSwipe
        beforeSwipe = nil
        guard mode != "none" else { return (done, []) }
        try await Task.sleep(for: .milliseconds(700))
        let result = try await observe(mode: mode, limit: 150, frames: false)
        let unmoved = swiped != nil && mode != "screenshot" && screen?.signature == swiped ? "屏幕内容没有变化，多半已经翻到头了。" : ""
        return (done + unmoved + "\n\n" + result.text, result.images)
    }

    /// A point on screen from coordinates read off the latest screenshot.
    private func point(_ x: Double, _ y: Double) throws -> CGPoint {
        guard let scale = screenshotScale, let viewport else { throw ToolError("还没有截图：先用 phone_observe mode=screenshot，再按图上的像素坐标操作") }
        let point = CGPoint(x: x / scale, y: y / scale)
        guard (0..<viewport.width).contains(point.x), (0..<viewport.height).contains(point.y) else {
            throw ToolError("坐标超出了截图范围")
        }
        return point
    }

    private func currentViewport() async throws -> CGSize {
        if let viewport { return viewport }
        let size = try await wda.session("GET", "/window/size") as? [String: Any]
        guard let width = size?["width"] as? Double, let height = size?["height"] as? Double else { throw ToolError("读不到屏幕尺寸") }
        viewport = CGSize(width: width, height: height)
        return CGSize(width: width, height: height)
    }
}

