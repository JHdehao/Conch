import Foundation

// OpenUI Lang 极简解析器 + 求值器（移植自 conch-rune `src/openui.rs`，保持同一子集）。
//
// 只覆盖 `openui-report` 技能约定的安全子集：
// - 语句：`name = expr` 与 `$binding = expr`（绑定默认值）
// - 表达式：字符串 / 数字 / 布尔 / null / 数组 / 对象 `{k: v}` / 变量引用 /
//   组件调用 `Col([...], 2)`（位置参数 + `key: value` 命名参数）/
//   `+`、`==`、`!=`、`<`、`>`、`<=`、`>=`、`&&`、`||`、`!`、一元 `-`、三元 `c ? a : b`
// - 不支持：@Each / @Set 等动作函数、成员访问 `.`、字符串插值（技能文档已禁止）
//
// 求值期会把 `$binding` 解析成当前值（`.binding` 保留绑定名，供 SegmentedControl 回写）。

indirect enum OpenUIExpr {
    case str(String)
    case num(Double)
    case bool(Bool)
    case null
    case array([OpenUIExpr])
    case object([(String, OpenUIExpr)])
    case call(String, [OpenUIArg])
    case variable(String)
    case binding(String)
    case unary(String, OpenUIExpr)
    case binary(String, OpenUIExpr, OpenUIExpr)
    case ternary(OpenUIExpr, OpenUIExpr, OpenUIExpr)
}

enum OpenUIArg {
    case pos(OpenUIExpr)
    case named(String, OpenUIExpr)
}

struct OpenUIProgram {
    /// (name, isBinding, expr)
    var assigns: [(name: String, isBinding: Bool, expr: OpenUIExpr)]
}

indirect enum OpenUIValue {
    case str(String)
    case num(Double)
    case bool(Bool)
    case null
    case arr([OpenUIValue])
    case obj([(String, OpenUIValue)])
    case node(OpenUINode)
    /// 交互绑定：`name` 为绑定名（不含 `$`），`value` 为当前值
    case binding(name: String, value: OpenUIValue)

    func resolve() -> OpenUIValue {
        var current = self
        var depth = 0
        while case .binding(_, let value) = current {
            depth += 1
            if depth > 64 { return .null }
            current = value
        }
        return current
    }

    func asNum() -> Double? {
        switch resolve() {
        case .num(let n): return n
        case .str(let s): return Double(s.trimmingCharacters(in: .whitespaces))
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }

    func truthy() -> Bool {
        switch resolve() {
        case .bool(let b): return b
        case .null: return false
        case .num(let n): return n != 0
        case .str(let s): return !s.isEmpty
        case .arr(let a): return !a.isEmpty
        case .obj(let o): return !o.isEmpty
        case .node: return true
        case .binding: return false
        }
    }

    func display() -> String {
        switch resolve() {
        case .str(let s): return s
        case .num(let n):
            if n.truncatingRemainder(dividingBy: 1) == 0 && abs(n) < 1e15 { return String(Int(n)) }
            return String(n)
        case .bool(let b): return b ? "true" : "false"
        case .null: return ""
        case .arr(let a): return a.map { $0.display() }.joined(separator: ", ")
        case .obj(let o): return o.map { "\($0.0): \($0.1.display())" }.joined(separator: ", ")
        case .node(let n): return "[\(n.name)]"
        case .binding: return ""
        }
    }
}

struct OpenUINode {
    let name: String
    let args: [(name: String?, value: OpenUIValue)]

    func pos(_ idx: Int) -> OpenUIValue? {
        var i = 0
        for (name, v) in args where name == nil {
            if i == idx { return v }
            i += 1
        }
        return nil
    }

    func named(_ key: String) -> OpenUIValue? {
        args.first(where: { $0.name == key })?.value
    }

    /// 字段查找：优先命名参数，否则按位置参数序号。
    func arg(_ idx: Int, _ name: String) -> OpenUIValue? {
        named(name) ?? pos(idx)
    }

    func strArg(_ idx: Int, _ name: String) -> String? {
        arg(idx, name)?.display()
    }

    func numArg(_ idx: Int, _ name: String) -> Double? {
        arg(idx, name)?.resolve().asNum()
    }

    func boolArg(_ idx: Int, _ name: String) -> Bool? {
        arg(idx, name)?.resolve().truthy()
    }

    func arrArg(_ idx: Int, _ name: String) -> [OpenUIValue] {
        guard let v = arg(idx, name), case .arr(let items) = v.resolve() else { return [] }
        return items
    }
}

// ───────────────────────────── 词法 ─────────────────────────────

private struct OpenUIParseError: Error {
    let message: String
}

private enum OpenUITok: Equatable {
    case ident(String)
    case binding(String)
    case str(String)
    case num(Double)
    case sym(String)
    case newline
    case eof
}

private func openUIIsIdentChar(_ c: Character) -> Bool {
    c.isLetter || c.isNumber || c == "_"
}

private func openUILex(_ src: String) throws -> [OpenUITok] {
    var out: [OpenUITok] = []
    let chars = Array(src)
    var i = 0
    var depth = 0
    let allowed: Set<String> = [
        "(", ")", "[", "]", "{", "}", ",", ":", "=", "?", "+", "-", "*", "/",
        "<", ">", "!", ";", ".", "==", "!=", "<=", ">=", "&&", "||",
    ]
    while i < chars.count {
        let ch = chars[i]
        if ch == " " || ch == "\t" || ch == "\r" {
            i += 1
            continue
        }
        if ch == "\n" {
            if depth <= 0 { out.append(.newline) }
            i += 1
            continue
        }
        if ch == "/", i + 1 < chars.count, chars[i + 1] == "/" {
            while i < chars.count && chars[i] != "\n" { i += 1 }
            continue
        }
        if ch == "\"" || ch == "'" {
            let quote = ch
            i += 1
            var s = ""
            while i < chars.count && chars[i] != quote {
                if chars[i] == "\\", i + 1 < chars.count {
                    let esc = chars[i + 1]
                    switch esc {
                    case "n": s.append("\n")
                    case "t": s.append("\t")
                    case "r": s.append("\r")
                    case "\\": s.append("\\")
                    case "\"": s.append("\"")
                    case "'": s.append("'")
                    default:
                        s.append("\\")
                        s.append(esc)
                    }
                    i += 2
                } else {
                    s.append(chars[i])
                    i += 1
                }
            }
            if i >= chars.count { throw OpenUIParseError(message: "未闭合的字符串") }
            i += 1
            out.append(.str(s))
            continue
        }
        if ch == "$" {
            i += 1
            let start = i
            while i < chars.count && openUIIsIdentChar(chars[i]) { i += 1 }
            if start == i { throw OpenUIParseError(message: "`$` 后缺少绑定名") }
            out.append(.binding(String(chars[start..<i])))
            continue
        }
        if ch.isASCII && ch.isNumber {
            let start = i
            while i < chars.count && chars[i].isASCII && (chars[i].isNumber || chars[i] == ".") { i += 1 }
            let raw = String(chars[start..<i])
            guard let n = Double(raw) else { throw OpenUIParseError(message: "非法数字: \(raw)") }
            out.append(.num(n))
            continue
        }
        if ch.isLetter || ch == "_" {
            let start = i
            while i < chars.count && openUIIsIdentChar(chars[i]) { i += 1 }
            out.append(.ident(String(chars[start..<i])))
            continue
        }
        // 符号（尝试双字符）
        let two = i + 1 < chars.count ? String([chars[i], chars[i + 1]]) : String(ch)
        var sym: String
        if ["==", "!=", "<=", ">=", "&&", "||"].contains(two) {
            sym = two
            i += 2
        } else {
            sym = String(ch)
            switch ch {
            case "(", "[", "{": depth += 1
            case ")", "]", "}": depth -= 1
            default: break
            }
            i += 1
        }
        if !allowed.contains(sym) { throw OpenUIParseError(message: "无法识别的字符: \(sym)") }
        out.append(.sym(sym))
    }
    out.append(.eof)
    return out
}

// ───────────────────────────── 语法 ─────────────────────────────

private struct OpenUIParser {
    var toks: [OpenUITok]
    var pos = 0
    var depth = 0
    /// 表达式递归深度上限：模型文本里的深层嵌套括号/调用/一元运算符不能打爆栈。
    static let maxDepth = 64

    mutating func enter() throws {
        depth += 1
        if depth > Self.maxDepth { throw OpenUIParseError(message: "表达式嵌套过深（超过 \(Self.maxDepth) 层）") }
    }

    mutating func leave() { depth -= 1 }

    func peek() -> OpenUITok { pos < toks.count ? toks[pos] : .eof }

    @discardableResult
    mutating func next() -> OpenUITok {
        let t = peek()
        if pos < toks.count { pos += 1 }
        return t
    }

    func isSym(_ s: String) -> Bool {
        if case .sym(let x) = peek(), x == s { return true }
        return false
    }

    mutating func eatSym(_ s: String) -> Bool {
        if isSym(s) {
            pos += 1
            return true
        }
        return false
    }

    mutating func expectSym(_ s: String) throws {
        if !eatSym(s) { throw OpenUIParseError(message: "期望 `\(s)`，得到 \(peek())") }
    }

    mutating func skipNewlines() {
        while true {
            switch peek() {
            case .newline: pos += 1
            case .sym(let s) where s == ";": pos += 1
            default: return
            }
        }
    }

    mutating func parseProgram() throws -> OpenUIProgram {
        var assigns: [(name: String, isBinding: Bool, expr: OpenUIExpr)] = []
        while true {
            skipNewlines()
            switch peek() {
            case .eof:
                return OpenUIProgram(assigns: assigns)
            case .ident(let name), .binding(let name):
                let tok = next()
                let isBinding: Bool
                if case .binding = tok { isBinding = true } else { isBinding = false }
                try expectSym("=")
                let e = try expr()
                assigns.append((name: name, isBinding: isBinding, expr: e))
                // 语句结束：换行 / 分号 / EOF
                switch peek() {
                case .newline, .eof: break
                case .sym(let s) where s == ";": pos += 1
                default: throw OpenUIParseError(message: "语句结尾多余内容: \(peek())")
                }
            default:
                throw OpenUIParseError(message: "无法解析的语句起始: \(peek())")
            }
        }
    }

    mutating func expr() throws -> OpenUIExpr {
        try enter(); defer { leave() }
        return try ternary()
    }

    mutating func ternary() throws -> OpenUIExpr {
        let cond = try binary(0)
        if eatSym("?") {
            let a = try expr()
            try expectSym(":")
            let b = try expr()
            return .ternary(cond, a, b)
        }
        return cond
    }

    mutating func binary(_ minPrec: Int) throws -> OpenUIExpr {
        try enter(); defer { leave() }
        var lhs = try unary()
        var opCount = 0
        while true {
            guard case .sym(let s) = peek() else { break }
            let prec: Int
            switch s {
            case "||": prec = 1
            case "&&": prec = 2
            case "==", "!=": prec = 3
            case "<", ">", "<=", ">=": prec = 4
            case "+", "-": prec = 5
            case "*", "/": prec = 6
            default: prec = -1
            }
            if prec < minPrec { break }
            opCount += 1
            if opCount > Self.maxDepth {
                throw OpenUIParseError(message: "表达式运算符过多（超过 \(Self.maxDepth) 个）")
            }
            let op = s
            _ = next()
            let rhs = try binary(prec + 1)
            lhs = .binary(op, lhs, rhs)
        }
        return lhs
    }

    mutating func unary() throws -> OpenUIExpr {
        if isSym("!") || isSym("-") {
            if case .sym(let op) = next() {
                try enter(); defer { leave() }
                let e = try unary()
                return .unary(op, e)
            }
        }
        return try primary()
    }

    mutating func primary() throws -> OpenUIExpr {
        switch next() {
        case .str(let s): return .str(s)
        case .num(let n): return .num(n)
        case .binding(let name): return .binding(name)
        case .ident(let name):
            switch name {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null": return .null
            default: break
            }
            if eatSym("(") {
                var args: [OpenUIArg] = []
                while !eatSym(")") {
                    // 命名参数：Ident ':' expr（避开三元 `? a : b` 的冒号）
                    var named: String? = nil
                    if case .ident(let k) = peek(), pos + 1 < toks.count, toks[pos + 1] == .sym(":") {
                        let third: OpenUITok = pos + 2 < toks.count ? toks[pos + 2] : .eof
                        if third != .sym(":") {
                            named = k
                            pos += 2
                        }
                    }
                    let e = try expr()
                    if let named { args.append(.named(named, e)) } else { args.append(.pos(e)) }
                    if eatSym(",") { continue }
                    try expectSym(")")
                    break
                }
                return .call(name, args)
            }
            return .variable(name)
        case .sym(let s) where s == "(":
            let e = try expr()
            try expectSym(")")
            return e
        case .sym(let s) where s == "[":
            var items: [OpenUIExpr] = []
            while !eatSym("]") {
                items.append(try expr())
                if eatSym(",") { continue }
                try expectSym("]")
                break
            }
            return .array(items)
        case .sym(let s) where s == "{":
            var fields: [(String, OpenUIExpr)] = []
            while !eatSym("}") {
                let key: String
                switch next() {
                case .ident(let k), .str(let k): key = k
                default: throw OpenUIParseError(message: "对象字段名非法: \(peek())")
                }
                try expectSym(":")
                let v = try expr()
                fields.append((key, v))
                if eatSym(",") { continue }
                try expectSym("}")
                break
            }
            return .object(fields)
        default:
            throw OpenUIParseError(message: "无法解析的表达式: \(peek())")
        }
    }
}

private final class OpenUIProgramBox {
    let program: OpenUIProgram?
    init(_ program: OpenUIProgram?) { self.program = program }
}

/// 解析结果按源码缓存：MarkdownText / OpenUIBlock 的 body 每次重算，不能每次都重新 lex+parse。
private let openUIProgramCache: NSCache<NSString, OpenUIProgramBox> = {
    let c = NSCache<NSString, OpenUIProgramBox>()
    c.countLimit = 128
    return c
}()

func parseOpenUI(_ src: String) -> OpenUIProgram? {
    let cacheable = src.utf8.count <= 131_072
    let key = cacheable ? (src as NSString) : nil
    if let key, let cached = openUIProgramCache.object(forKey: key) { return cached.program }
    var program: OpenUIProgram?
    if let toks = try? openUILex(src) {
        var p = OpenUIParser(toks: toks)
        program = try? p.parseProgram()
    }
    if let key { openUIProgramCache.setObject(OpenUIProgramBox(program), forKey: key) }
    return program
}

// ───────────────────────────── 求值 ─────────────────────────────

private func openUIOrder(_ op: String, _ ord: ComparisonResult) -> Bool {
    switch op {
    case "<": return ord == .orderedAscending
    case ">": return ord == .orderedDescending
    case "<=": return ord != .orderedDescending
    default: return ord != .orderedAscending
    }
}

private final class OpenUIEval {
    let assigns: [String: OpenUIExpr]
    let defaults: [String: OpenUIExpr]
    let overrides: [String: String]
    var memo: [String: OpenUIValue] = [:]
    var visiting: Set<String> = []
    var steps = 0
    static let maxDepth = 64
    static let maxEvalSteps = 5000

    init(assigns: [String: OpenUIExpr], defaults: [String: OpenUIExpr], overrides: [String: String]) {
        self.assigns = assigns
        self.defaults = defaults
        self.overrides = overrides
    }

    func eval(_ e: OpenUIExpr, _ depth: Int = 0) -> OpenUIValue {
        steps += 1
        if steps > Self.maxEvalSteps || depth > Self.maxDepth { return .null }
        switch e {
        case .str(let s): return .str(s)
        case .num(let n): return .num(n)
        case .bool(let b): return .bool(b)
        case .null: return .null
        case .array(let items): return .arr(items.map { eval($0, depth + 1) })
        case .object(let fields): return .obj(fields.map { ($0.0, eval($0.1, depth + 1)) })
        case .variable(let name):
            if let v = memo[name] { return v }
            guard let expr = assigns[name] else { return .null }
            if !visiting.insert(name).inserted { return .null } // 循环引用兜底
            let v = eval(expr, depth + 1)
            visiting.remove(name)
            memo[name] = v
            return v
        case .binding(let name):
            let value: OpenUIValue
            if let s = overrides[name] {
                value = .str(s)
            } else if let def = defaults[name] {
                value = eval(def, depth + 1)
            } else {
                value = .null
            }
            return .binding(name: name, value: value)
        case .call(let name, let args):
            var out: [(name: String?, value: OpenUIValue)] = []
            out.reserveCapacity(args.count)
            for a in args {
                switch a {
                case .pos(let x): out.append((nil, eval(x, depth + 1)))
                case .named(let k, let x): out.append((k, eval(x, depth + 1)))
                }
            }
            return .node(OpenUINode(name: name, args: out))
        case .unary(let op, let x):
            let v = eval(x, depth + 1).resolve()
            switch op {
            case "!": return .bool(!v.truthy())
            case "-": return .num(-(v.asNum() ?? 0))
            default: return .null
            }
        case .binary(let op, let l, let r):
            let lv = eval(l, depth + 1).resolve()
            let rv = eval(r, depth + 1).resolve()
            switch op {
            case "&&": return lv.truthy() ? rv : lv
            case "||": return lv.truthy() ? lv : rv
            case "+":
                if case .num(let a) = lv, case .num(let b) = rv { return .num(a + b) }
                if case .arr(let a) = lv, case .arr(let b) = rv { return .arr(a + b) }
                return .str(lv.display() + rv.display())
            case "-", "*", "/":
                let a = lv.asNum() ?? 0
                let b = rv.asNum() ?? 0
                if op == "-" { return .num(a - b) }
                if op == "*" { return .num(a * b) }
                return .num(b == 0 ? 0 : a / b)
            case "==", "!=":
                let eq: Bool
                if case .num(let a) = lv, case .num(let b) = rv {
                    eq = abs(a - b) < 1e-9
                } else {
                    eq = lv.display() == rv.display()
                }
                return .bool(op == "==" ? eq : !eq)
            case "<", ">", "<=", ">=":
                if case .num(let a) = lv, case .num(let b) = rv {
                    if a.isNaN || b.isNaN { return .bool(false) }
                    let ord: ComparisonResult = a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
                    return .bool(openUIOrder(op, ord))
                }
                let sa = lv.display()
                let sb = rv.display()
                let ord: ComparisonResult = sa == sb ? .orderedSame : (sa < sb ? .orderedAscending : .orderedDescending)
                return .bool(openUIOrder(op, ord))
            default:
                return .null
            }
        case .ternary(let c, let a, let b):
            return eval(c, depth + 1).truthy() ? eval(a, depth + 1) : eval(b, depth + 1)
        }
    }
}

/// 对程序求值，返回界面根节点（`root = ...` 的结果）。
func evalOpenUIRoot(_ program: OpenUIProgram, overrides: [String: String]) -> OpenUINode? {
    var assigns: [String: OpenUIExpr] = [:]
    var defaults: [String: OpenUIExpr] = [:]
    for (name, isBinding, expr) in program.assigns {
        if isBinding { defaults[name] = expr } else { assigns[name] = expr }
    }
    let rootName: String
    if assigns["root"] != nil {
        rootName = "root"
    } else if let last = program.assigns.last(where: { !$0.isBinding }) {
        rootName = last.name
    } else {
        return nil
    }
    guard let expr = assigns[rootName] else { return nil }
    let ev = OpenUIEval(assigns: assigns, defaults: defaults, overrides: overrides)
    if case .node(let n) = ev.eval(expr) { return n }
    return nil
}
