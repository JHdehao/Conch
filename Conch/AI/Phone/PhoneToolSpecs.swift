import Foundation

extension PhoneToolbox {
    static let names: Set<String> = Set(specs.map(\.name))

    static let specs: [ToolSpec] = {
        let observe: JSONValue = ["type": "string", "enum": ["tree", "screenshot", "both", "none"], "description": "动作后返回：tree(默认)/screenshot/both/none"]
        let target: JSONValue = [
            "type": "object",
            "description": "按文字找控件（可简写为字符串等同 text）：text 精确、contains 包含、type 类型、index 序号(0起)",
            "properties": ["text": ["type": "string"], "contains": ["type": "string"], "type": ["type": "string"], "index": ["type": "integer"]],
        ]
        let direction: JSONValue = ["type": "string", "enum": ["down", "up", "left", "right"], "description": "down 向下看(上划)/up/left/right"]
        return [
            ToolSpec(name: "phone_status", description: "检查能否操控这台 iPhone（WDA 状态）与当前前台 App。控屏前先调用。", schema: [
                "type": "object", "properties": [:],
            ]),
            ToolSpec(name: "phone_start_wda", description: "在本机启动 WebDriverAgent（无需电脑）。配好后平时会自动拉起、闲置 5 分钟自动停；首次配置（传 pairing_file / ddi）或排障时手动调用。需小火箭 Conch 回环节点（WireGuard 10.8.0.0/24 → 127.0.0.1:51821）与后台保活。", schema: [
                "type": "object",
                "properties": [
                    "pairing_file": ["type": "string", "description": "共享文件夹内 rppairing.plist 路径（导入后记住）"],
                    "pairing_name": ["type": "string", "description": "配对电脑名，默认 conch-omarchy"],
                    "bundle_id": ["type": "string", "description": "WDA bundle id，默认自动探测"],
                    "address": ["type": "string", "description": "指定地址（如 10.8.0.1），默认自动探测"],
                    "ddi": ["type": "string", "description": "开发者磁盘镜像 https 前缀或共享目录（导入后记住）"],
                ],
            ]),
            ToolSpec(name: "phone_observe", description: "读取这台 iPhone 当前屏幕（任何 App、主屏幕、系统界面都行）。tree 返回带编号的控件，如 n5 Button \"发送\"；screenshot 返回截图给你看。优先用 tree，控件读不出、需要看画面或按坐标点时再用 screenshot。只找某个控件时用 phone_find 更省。", schema: [
                "type": "object",
                "properties": [
                    "mode": ["type": "string", "enum": ["tree", "screenshot", "both"], "description": "默认 tree"],
                    "max_elements": ["type": "integer", "description": "最多返回多少个控件，默认 150，最多 400"],
                    "frames": ["type": "boolean", "description": "每个控件后面附上位置和大小（@x,y 宽×高，单位点），要判断布局（左右、上下、谁挨着谁）时打开"],
                ],
            ]),
            ToolSpec(name: "phone_find", description: "按文字在屏幕上找控件，返回编号、位置，以及是否被弹窗或键盘挡住。给 scroll 时当前屏没有就朝那个方向翻页接着找（翻不动就停）。比读整屏省，也适合确认某个东西在不在。", schema: [
                "type": "object",
                "properties": [
                    "target": target,
                    "scroll": direction,
                    "max_swipes": ["type": "integer", "description": "最多翻几次，默认 5，最多 15"],
                ],
                "required": ["target"],
            ]),
            ToolSpec(name: "phone_wait", description: "等某个控件出现；gone=true 时等它消失（加载圈、“发送中”、“正在连接”）。最多等 timeout 秒（默认 8，最多 30），到了就返回屏幕。出现只说明界面到了，不等于事情办成。", schema: [
                "type": "object",
                "properties": [
                    "target": target,
                    "gone": ["type": "boolean", "description": "等它消失，默认 false"],
                    "timeout": ["type": "number", "description": "最多等几秒，默认 8"],
                    "observe": observe,
                ],
                "required": ["target"],
            ]),
            ToolSpec(name: "phone_tap", description: "点击这台 iPhone 屏幕上的控件：ref（phone_observe 的编号）、target（按文字找，有好几个会列出来让你挑，被弹窗或键盘挡住会拒绝）、或 x、y（最近一张截图上的像素坐标）。target 加 scroll 时会先翻页把它找出来再点。hold 长按（呼出菜单、拖动前），double 双击。会发送、付款、删除、提交、授权的点击把 risky 设为 true，会按权限模式请用户确认。密码、验证码、Face ID 交给用户。", schema: [
                "type": "object",
                "properties": [
                    "ref": ["type": "string", "description": "控件编号，如 n12"],
                    "target": target,
                    "scroll": direction,
                    "x": ["type": "number", "description": "截图上的横坐标（像素）"],
                    "y": ["type": "number", "description": "截图上的纵坐标（像素）"],
                    "hold": ["type": "number", "description": "长按几秒（0.3–5），不填就是普通点击"],
                    "double": ["type": "boolean", "description": "双击"],
                    "risky": ["type": "boolean", "description": "这次点击会发送、付款、删除、提交或授权时为 true"],
                    "reason": ["type": "string", "description": "需要用户确认时显示的说明，一句话"],
                    "observe": observe,
                ],
            ]),
            ToolSpec(name: "phone_swipe", description: "在这台 iPhone 上滑动。scroll 翻页：down 看下面的内容（手指上划），up 看上面，left / right 横向翻；amount 控制幅度。也可以用 from/to 坐标（最近一张截图上的像素）拖动。翻完屏幕没变会提示（多半到头了）。", schema: [
                "type": "object",
                "properties": [
                    "scroll": direction,
                    "amount": ["type": "string", "enum": ["page", "half", "small"], "description": "翻多少：page 大半屏（默认），half 四分之一屏，small 一点点"],
                    "from_x": ["type": "number"], "from_y": ["type": "number"],
                    "to_x": ["type": "number"], "to_y": ["type": "number"],
                    "observe": observe,
                ],
            ]),
            ToolSpec(name: "phone_type", description: "在这台 iPhone 的输入框里输入文字（支持中文，长文自动分段输完）。给 ref 或 target 会先点那个输入框；都不给就输入到当前有光标的输入框。clear 先清空；verify 输完读回来核对；submit=true 输入后按回车（相当于发送 / 搜索，会按权限模式请用户确认）。单行输入框里不能带换行（换行等于回车）。不能输入密码。", schema: [
                "type": "object",
                "properties": [
                    "text": ["type": "string"],
                    "ref": ["type": "string", "description": "输入框的控件编号"],
                    "target": target,
                    "clear": ["type": "boolean", "description": "先清空原内容，默认 false"],
                    "verify": ["type": "boolean", "description": "输完读回输入框核对；不一致时不会提交"],
                    "submit": ["type": "boolean", "description": "输入后按回车，默认 false"],
                    "observe": observe,
                ],
                "required": ["text"],
            ]),
            ToolSpec(name: "phone_press", description: "按这台 iPhone 的按键：home 回主屏幕，volumeup / volumedown 调音量，lock 锁屏，unlock 点亮屏幕（有锁屏密码时停在输入密码界面，交给用户）。", schema: [
                "type": "object",
                "properties": [
                    "button": ["type": "string", "enum": ["home", "volumeup", "volumedown", "lock", "unlock"]],
                    "observe": observe,
                ],
                "required": ["button"],
            ]),
            ToolSpec(name: "phone_launch", description: "打开这台 iPhone 上的 App（已在后台的会切到前台），并确认它真的到了前台。app 填名字就行（微信、信息 / 短信、设置、支付宝、相机…），认不出的名字会用主屏幕搜索打开，并记住以后直接用；也可以给 bundle_id。", schema: [
                "type": "object",
                "properties": [
                    "app": ["type": "string", "description": "App 名字"],
                    "bundle_id": ["type": "string", "description": "如 com.apple.MobileSMS；知道就填，比名字快"],
                    "observe": observe,
                ],
            ]),
            ToolSpec(name: "phone_alert", description: "处理系统弹窗（权限请求、系统提示框）：read 读出弹窗文字和按钮，accept 点确认那一侧，dismiss 点取消那一侧，或用 button 指定按钮文字。点确认 / 指定按钮会按权限模式请用户确认。App 自己画的弹窗用 phone_tap。", schema: [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["read", "accept", "dismiss"], "description": "默认 read；给了 button 就点那个按钮"],
                    "button": ["type": "string", "description": "按钮文字，如“允许”“不允许”“好”"],
                    "observe": observe,
                ],
            ]),
            ToolSpec(name: "phone_collect", description: "把长列表、聊天记录、短信对话边翻边读全，按屏幕顺序拼接（按前后两页的重叠拼，真正重复的消息也会保留，不会被去重吞掉）。direction=down 往下读（默认，普通列表）；up 往上读更早的内容（聊天和短信从最新往前翻，结果仍按从早到晚排列）。sides=true 给气泡标 ◀ 对方 / ▶ 自己（聊天、短信时打开）。到头、看到 until 指定的控件、够 max_items 条或读满 max_pages 页就停。", schema: [
                "type": "object",
                "properties": [
                    "direction": ["type": "string", "enum": ["down", "up"]],
                    "sides": ["type": "boolean", "description": "标出左右气泡（对方 / 自己）"],
                    "max_pages": ["type": "integer", "description": "最多翻几页，默认 8，最多 30"],
                    "max_items": ["type": "integer", "description": "最多收几条，默认 500"],
                    "until": target,
                    "row_type": ["type": "string", "description": "只收这种控件，如 Cell；不填收所有文字"],
                ],
            ]),
            ToolSpec(name: "phone_batch", description: "一次连续执行多步手机操作，省掉每步的来回。每步是一个对象：do 为 tap / type / swipe / press / launch / wait / alert / pause，其余字段和对应工具相同（pause 用 seconds）。批量里按文字用 target 找控件，别用编号——前面的步骤会让编号过期。某步出错或用户拒绝就停下，报告做到第几步；按回车提交后，除非下一步是 wait / pause，也会停下让你先看结果。需要确认的步骤照样请用户确认。最后返回屏幕。", schema: [
                "type": "object",
                "properties": [
                    "steps": ["type": "array", "items": ["type": "object"], "description": "如 [{\"do\":\"launch\",\"app\":\"设置\"},{\"do\":\"tap\",\"target\":\"通用\"},{\"do\":\"wait\",\"target\":\"关于本机\"}]"],
                    "observe": observe,
                ],
                "required": ["steps"],
            ]),
        ]
    }()

    func activityLabel(for call: ToolCall) -> String? {
        guard Self.names.contains(call.name) else { return nil }
        let input = call.input
        let what = String((PhoneTarget(input["target"])?.summary ?? input["ref"]?.string.flatMap { element($0)?.text } ?? "").prefix(20))
        switch call.name {
        case "phone_status": return String(localized: "检查手机操控")
        case "phone_start_wda": return String(localized: "启动 WebDriverAgent")
        case "phone_observe": return String(localized: "看手机屏幕")
        case "phone_find": return String(localized: "在手机上找“\(what)”")
        case "phone_wait": return String(localized: "等手机上的“\(what)”")
        case "phone_tap": return what.isEmpty ? String(localized: "点手机屏幕") : String(localized: "在手机上点“\(what)”")
        case "phone_swipe": return String(localized: "滑动手机屏幕")
        case "phone_type": return String(localized: "在手机上输入：\(input["text"]?.string?.prefix(30) ?? "")")
        case "phone_press":
            switch input["button"]?.string {
            case "home": return String(localized: "回到主屏幕")
            case "lock": return String(localized: "锁定手机")
            case "unlock": return String(localized: "点亮手机屏幕")
            default: return String(localized: "按手机音量键")
            }
        case "phone_launch": return String(localized: "在手机上打开 \(input["app"]?.string ?? input["bundle_id"]?.string ?? "")")
        case "phone_alert": return String(localized: "处理手机上的弹窗")
        case "phone_collect": return String(localized: "翻读手机上的列表")
        default: return String(localized: "在手机上连续操作 \(input["steps"]?.array?.count ?? 0) 步")
        }
    }

}
