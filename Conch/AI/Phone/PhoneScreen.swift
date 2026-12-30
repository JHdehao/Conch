import CoreGraphics
import Foundation

// MARK: - Finding controls by text

/// A control described by its text instead of a ref from an earlier read.
struct PhoneTarget {
    var text: String?
    var contains: String?
    var type: String?
    var index: Int?

    init?(_ value: JSONValue?) {
        guard let value else { return nil }
        func field(_ key: String) -> String? {
            value[key]?.string.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        if let string = value.string {
            text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            text = field("text")
            contains = field("contains")
            type = field("type")?.replacingOccurrences(of: "XCUIElementType", with: "")
            index = value["index"]?.int
        }
        if (text ?? "").isEmpty, contains == nil, type == nil { return nil }
    }

    var summary: String { text ?? contains ?? type ?? "" }

    func matches(_ element: PhoneElement) -> Bool {
        let texts = [element.label, element.name, element.value].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let text, !texts.contains(text) { return false }
        if let contains, !texts.contains(where: { $0.localizedCaseInsensitiveContains(contains) }) { return false }
        if let type, element.type.caseInsensitiveCompare(type) != .orderedSame { return false }
        return true
    }
}

/// App names to bundle ids: system apps and popular apps in China (from iPhone-use's
/// verified catalog), plus whatever phone_launch learned through home-screen search.
enum PhoneAppDirectory {
    private static let known: [(names: [String], bundle: String)] = [
        (["信息", "短信", "iMessage", "Messages"], "com.apple.MobileSMS"),
        (["电话", "Phone"], "com.apple.mobilephone"),
        (["通讯录", "联系人", "Contacts"], "com.apple.MobileAddressBook"),
        (["设置", "Settings"], "com.apple.Preferences"),
        (["相机", "Camera"], "com.apple.camera"),
        (["照片", "相册", "Photos"], "com.apple.mobileslideshow"),
        (["备忘录", "Notes"], "com.apple.mobilenotes"),
        (["日历", "Calendar"], "com.apple.mobilecal"),
        (["提醒事项", "Reminders"], "com.apple.reminders"),
        (["时钟", "闹钟", "Clock"], "com.apple.mobiletimer"),
        (["邮件", "Mail"], "com.apple.mobilemail"),
        (["Safari", "Safari 浏览器"], "com.apple.mobilesafari"),
        (["地图", "Maps"], "com.apple.Maps"),
        (["天气", "Weather"], "com.apple.weather"),
        (["App Store", "应用商店"], "com.apple.AppStore"),
        (["文件", "Files"], "com.apple.DocumentsApp"),
        (["计算器", "Calculator"], "com.apple.calculator"),
        (["钱包", "Wallet"], "com.apple.Passbook"),
        (["健康", "Health"], "com.apple.Health"),
        (["音乐", "Music"], "com.apple.Music"),
        (["快捷指令", "Shortcuts"], "com.apple.shortcuts"),
        (["查找", "Find My"], "com.apple.findmy"),
        (["家庭", "Home"], "com.apple.Home"),
        (["播客", "Podcasts"], "com.apple.podcasts"),
        (["图书", "Books"], "com.apple.iBooks"),
        (["翻译", "Translate"], "com.apple.Translate"),
        (["语音备忘录", "Voice Memos"], "com.apple.VoiceMemos"),
        (["FaceTime 通话", "FaceTime"], "com.apple.facetime"),
        (["视频", "Apple TV", "TV"], "com.apple.tv"),
        (["微信", "WeChat"], "com.tencent.xin"),
        (["支付宝", "Alipay"], "com.alipay.iphoneclient"),
        (["淘宝", "Taobao"], "com.taobao.taobao4iphone"),
        (["京东", "JD", "Jingdong"], "com.360buy.jdmobile"),
        (["拼多多", "Pinduoduo"], "com.xunmeng.pinduoduo"),
        (["小红书", "RED", "Xiaohongshu"], "com.xingin.discover"),
        (["抖音", "Douyin"], "com.ss.iphone.ugc.Aweme"),
        (["快手", "Kuaishou"], "com.jiangjia.gif"),
        (["哔哩哔哩", "bilibili", "B站"], "tv.danmaku.bilianime"),
        (["微博", "Weibo"], "com.sina.weibo"),
        (["QQ", "腾讯QQ"], "com.tencent.mqq"),
        (["QQ音乐", "QQ Music"], "com.tencent.QQMusic"),
        (["网易云音乐", "NetEase Cloud Music"], "com.netease.cloudmusic"),
        (["百度地图", "Baidu Maps"], "com.baidu.map"),
        (["高德地图", "Amap", "AutoNavi"], "com.autonavi.amap"),
        (["滴滴出行", "滴滴", "DiDi"], "com.xiaojukeji.didi"),
        (["美团", "Meituan"], "com.meituan.imeituan"),
        (["饿了么", "淘宝闪购", "Ele.me"], "me.ele.ios.eleme"),
        (["携程旅行", "携程", "Ctrip"], "ctrip.com"),
        (["飞猪", "飞猪旅行", "Fliggy"], "com.taobao.travel"),
        (["铁路12306", "12306"], "cn.12306.rails12306"),
        (["百度网盘", "Baidu Netdisk"], "com.baidu.netdisk"),
        (["腾讯会议", "Tencent Meeting"], "com.tencent.meeting"),
        (["钉钉", "DingTalk"], "com.laiwang.DingTalk"),
        (["飞书", "Feishu", "Lark"], "com.bytedance.ee.lark"),
        (["企业微信", "WeCom"], "com.tencent.ww"),
        (["招商银行", "招行", "CMB"], "com.cmbchina.MPBBank"),
        (["掌上生活", "招商银行信用卡"], "com.cmbchina.cmblife"),
        (["中国工商银行", "工行", "工商银行", "ICBC"], "com.icbc.iphoneclient"),
        (["中国建设银行", "建行", "建设银行", "CCB"], "com.ccb.ccbDemo"),
        (["中国农业银行", "农行", "农业银行", "ABC"], "com.bankabc.iphonerelease"),
        (["中国银行", "中行", "Bank of China", "BOC"], "com.boc.BOCMBCI"),
        (["雪球", "Xueqiu"], "com.xueqiu"),
        (["同花顺", "Tonghuashun"], "cn.com.10jqka.IHexin"),
        (["东方财富", "Eastmoney"], "com.eastmoney.iphone"),
        (["富途牛牛", "富途", "Futu"], "cn.futu.FutuTraderPhone"),
    ]
    private static let learnedKey = "phone.learnedApps"

    static func bundle(for name: String) -> String? {
        let key = normalized(name)
        guard !key.isEmpty else { return nil }
        if key == "conch" { return Bundle.main.bundleIdentifier }
        if let learned = (UserDefaults.standard.dictionary(forKey: learnedKey) as? [String: String])?[key] { return learned }
        return known.first { $0.names.contains { normalized($0) == key } }?.bundle
    }

    static func remember(_ name: String, _ bundle: String) {
        var learned = UserDefaults.standard.dictionary(forKey: learnedKey) as? [String: String] ?? [:]
        learned[normalized(name)] = bundle
        UserDefaults.standard.set(learned, forKey: learnedKey)
    }

    private static func normalized(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace }
    }
}


// MARK: - Screen source

/// One control on screen. Refs ("n12") number every on-screen control in tree order,
/// including the ones the tree listing leaves out, so a target can find them too.
struct PhoneElement {
    let id: Int
    let type: String
    let label: String
    let name: String
    let value: String
    let enabled: Bool
    let selected: Bool
    let frame: CGRect
    /// Has text of its own worth listing (not a repeat of an enclosing control's).
    let shows: Bool
    /// In a navigation bar, tab bar, toolbar or the keyboard: fixed around the content.
    let chrome: Bool

    var ref: String { "n\(id + 1)" }
    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    var text: String { label.isEmpty ? (name.isEmpty ? value : name) : label }
    var content: String { value.isEmpty || value == text ? text : "\(text) · \(value.prefix(200))" }
    var position: String { "@\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))×\(Int(frame.height))" }

    /// `Button "发送"`, plus the value and state when they add something.
    var line: String {
        var line = type
        if !text.isEmpty { line += " \"\(text)\"" }
        if !value.isEmpty, value != text { line += " = \"\(value.prefix(200))\"" }
        if selected { line += "（已选中）" }
        if !enabled { line += "（不可用）" }
        return line
    }
}

/// Parses WebDriverAgent's XML page source into the controls on screen.
final class PhoneScreenSource: NSObject, XMLParserDelegate {
    private(set) var nodes: [PhoneElement] = []
    private(set) var app: String?
    private(set) var viewport = CGSize(width: 390, height: 844)
    /// An alert or action sheet; nothing outside it can be tapped.
    private(set) var modal: PhoneElement?
    private(set) var keyboard: CGRect?
    /// Per open tag: the text it shows (so children repeating it are skipped), and whether it is in the status bar or other chrome.
    private var stack: [(text: String, statusBar: Bool, chrome: Bool)] = []

    /// What the content shows and where, to tell whether a scroll moved anything.
    var signature: [String] { nodes.filter { $0.shows && !$0.chrome }.map { "\($0.text)@\(Int($0.frame.minY))" } }

    init(xml: String) {
        super.init()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = self
        parser.parse()
    }

    /// Builds a ScreenSource directly from ConchRunner's `/conch/snap` JSON payload.
    init(conchSnap value: [String: Any]) {
        super.init()
        if let bundle = value["bundleId"] as? String, !bundle.isEmpty, !bundle.hasPrefix("local.pid.") {
            app = bundle
        }
        if let w = value["width"] as? Double, let h = value["height"] as? Double, w > 0, h > 0 {
            viewport = CGSize(width: w, height: h)
        } else if let w = value["width"] as? Int, let h = value["height"] as? Int, w > 0, h > 0 {
            viewport = CGSize(width: Double(w), height: Double(h))
        }
        let screenRect = CGRect(origin: .zero, size: viewport)
        let rawNodes = value["nodes"] as? [[String: Any]] ?? []
        for item in rawNodes {
            let type = (item["type"] as? String ?? "Other").replacingOccurrences(of: "XCUIElementType", with: "")
            let x = (item["x"] as? Double) ?? Double(item["x"] as? Int ?? 0)
            let y = (item["y"] as? Double) ?? Double(item["y"] as? Int ?? 0)
            let w = (item["w"] as? Double) ?? Double(item["w"] as? Int ?? 0)
            let h = (item["h"] as? Double) ?? Double(item["h"] as? Int ?? 0)
            let frame = CGRect(x: x, y: y, width: w, height: h)
            if type == "Keyboard", frame.height > 0 { keyboard = frame }
            guard frame.width > 0, frame.height > 0, frame.intersects(screenRect),
                  !["Application", "Window", "StatusBar"].contains(type) else { continue }
            let label = item["label"] as? String ?? ""
            let name = item["name"] as? String ?? ""
            let val = item["value"] as? String ?? ""
            let enabled = item["enabled"] as? Bool ?? true
            let text = label.isEmpty ? (name.isEmpty ? val : name) : label
            let popup = type == "Alert" || type == "Sheet"
            let chrome = ["NavigationBar", "TabBar", "Toolbar", "Keyboard"].contains(type)
            let element = PhoneElement(
                id: nodes.count, type: type, label: label, name: name, value: val,
                enabled: enabled, selected: false, frame: frame,
                shows: !text.isEmpty || popup, chrome: chrome
            )
            nodes.append(element)
            if popup, modal == nil { modal = element }
        }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let type = (attributeDict["type"] ?? elementName).replacingOccurrences(of: "XCUIElementType", with: "")
        let frame = CGRect(x: Double(attributeDict["x"] ?? "") ?? 0, y: Double(attributeDict["y"] ?? "") ?? 0, width: Double(attributeDict["width"] ?? "") ?? 0, height: Double(attributeDict["height"] ?? "") ?? 0)
        if type == "Application", stack.isEmpty {
            app = attributeDict["bundleId"].flatMap { $0.isEmpty || $0.hasPrefix("local.pid.") ? nil : $0 }
            if frame.width > 0, frame.height > 0 { viewport = frame.size }
        }
        let inStatusBar = (stack.last?.statusBar ?? false) || type == "StatusBar"
        let chrome = (stack.last?.chrome ?? false) || ["NavigationBar", "TabBar", "Toolbar", "Keyboard"].contains(type)
        if type == "Keyboard", frame.height > 0 { keyboard = frame }
        let label = attributeDict["label"] ?? "", title = attributeDict["name"] ?? "", value = attributeDict["value"] ?? ""
        let text = label.isEmpty ? (title.isEmpty ? value : title) : label
        let repeatsParent = !text.isEmpty && stack.contains { $0.text == text }
        let onScreen = frame.width > 0 && frame.height > 0 && frame.intersects(CGRect(origin: .zero, size: viewport))
        let popup = type == "Alert" || type == "Sheet"
        if onScreen, !inStatusBar, !["Application", "Window"].contains(type) {
            let element = PhoneElement(
                id: nodes.count, type: type, label: label, name: title, value: value,
                enabled: attributeDict["enabled"] != "false", selected: (attributeDict["traits"] ?? "").contains("Selected"), frame: frame,
                shows: (!text.isEmpty || popup) && !repeatsParent, chrome: chrome
            )
            nodes.append(element)
            if popup, modal == nil { modal = element }
        }
        stack.append((text, inStatusBar, chrome))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
}

