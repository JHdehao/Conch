//! OpenUI Lang 极简解析器 + 求值器（供 conch-rune 原生渲染 agent 输出的生成式 UI）。
//!
//! 只覆盖 `openui-report` 技能里约定的安全子集：
//! - 语句：`name = expr`　与　`$binding = expr`（绑定默认值）
//! - 表达式：字符串 / 数字 / 布尔 / null / 数组 / 对象 `{k: v}` / 变量引用 /
//!   函数式组件调用 `Col([...], 2)`（支持位置参数与 `key: value` 命名参数）/
//!   `+`、`==`、`!=`、`<`、`>`、`<=`、`>=`、`&&`、`||`、`!`、一元 `-`、三元 `c ? a : b`
//! - 不支持：@Each / @Set 等动作函数、成员访问 `.`、字符串插值（技能文档已禁止）
//!
//! 求值期会把 `$binding` 解析成当前值（`Val::Binding` 保留绑定名，供 SegmentedControl 回写）。

use std::collections::HashMap;

#[derive(Debug, Clone, PartialEq)]
pub enum Expr {
    Str(String),
    Num(f64),
    Bool(bool),
    Null,
    Array(Vec<Expr>),
    Object(Vec<(String, Expr)>),
    Call { name: String, args: Vec<Arg> },
    Var(String),
    Binding(String),
    Unary(String, Box<Expr>),
    Binary(String, Box<Expr>, Box<Expr>),
    Ternary(Box<Expr>, Box<Expr>, Box<Expr>),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Arg {
    Pos(Expr),
    Named(String, Expr),
}

#[derive(Debug, Clone, Default)]
pub struct Program {
    pub assigns: Vec<(String, bool, Expr)>, // (name, is_binding, expr)
}

#[derive(Debug, Clone, PartialEq)]
pub enum Val {
    Str(String),
    Num(f64),
    Bool(bool),
    Null,
    Arr(Vec<Val>),
    Obj(Vec<(String, Val)>),
    Node(Node),
    /// 交互绑定：`name` 为绑定名（不含 `$`），`value` 为当前值
    Binding { name: String, value: Box<Val> },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Node {
    pub name: String,
    pub args: Vec<(Option<String>, Val)>,
}

impl Node {
    pub fn pos(&self, idx: usize) -> Option<&Val> {
        let mut i = 0usize;
        for (name, v) in &self.args {
            if name.is_none() {
                if i == idx {
                    return Some(v);
                }
                i += 1;
            }
        }
        None
    }
    pub fn named(&self, key: &str) -> Option<&Val> {
        self.args.iter().find(|(n, _)| n.as_deref() == Some(key)).map(|(_, v)| v)
    }
    /// 字段查找：优先命名参数，否则按位置参数序号。
    pub fn arg(&self, idx: usize, name: &str) -> Option<&Val> {
        self.named(name).or_else(|| self.pos(idx))
    }
    pub fn str_arg(&self, idx: usize, name: &str) -> Option<String> {
        self.arg(idx, name).map(|v| v.display())
    }
    pub fn num_arg(&self, idx: usize, name: &str) -> Option<f64> {
        self.arg(idx, name).and_then(|v| v.resolve().as_num())
    }
    pub fn bool_arg(&self, idx: usize, name: &str) -> Option<bool> {
        self.arg(idx, name).map(|v| v.resolve().truthy())
    }
    pub fn arr_arg(&self, idx: usize, name: &str) -> Vec<Val> {
        match self.arg(idx, name) {
            Some(v) => match v.resolve() {
                Val::Arr(items) => items,
                _ => Vec::new(),
            },
            None => Vec::new(),
        }
    }
}

impl Val {
    pub fn resolve(&self) -> Val {
        match self {
            Val::Binding { value, .. } => value.resolve(),
            other => other.clone(),
        }
    }
    pub fn as_num(&self) -> Option<f64> {
        match self.resolve() {
            Val::Num(n) => Some(n),
            Val::Str(s) => s.trim().parse::<f64>().ok(),
            Val::Bool(b) => Some(if b { 1.0 } else { 0.0 }),
            _ => None,
        }
    }
    pub fn truthy(&self) -> bool {
        match self.resolve() {
            Val::Bool(b) => b,
            Val::Null => false,
            Val::Num(n) => n != 0.0,
            Val::Str(s) => !s.is_empty(),
            Val::Arr(a) => !a.is_empty(),
            Val::Obj(o) => !o.is_empty(),
            Val::Node(_) => true,
            Val::Binding { .. } => false,
        }
    }
    pub fn display(&self) -> String {
        match self.resolve() {
            Val::Str(s) => s,
            Val::Num(n) => {
                if n.fract() == 0.0 && n.abs() < 1e15 {
                    format!("{}", n as i64)
                } else {
                    format!("{n}")
                }
            }
            Val::Bool(b) => if b { "true" } else { "false" }.to_string(),
            Val::Null => String::new(),
            Val::Arr(a) => a.iter().map(|v| v.display()).collect::<Vec<_>>().join(", "),
            Val::Obj(o) => o.iter().map(|(k, v)| format!("{k}: {}", v.display())).collect::<Vec<_>>().join(", "),
            Val::Node(n) => format!("[{}]", n.name),
            Val::Binding { .. } => String::new(),
        }
    }
}

// ───────────────────────────── 词法 ─────────────────────────────

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Ident(String),
    Binding(String),
    Str(String),
    Num(f64),
    Sym(String),
    Newline,
    Eof,
}

fn lex(src: &str) -> Result<Vec<Tok>, String> {
    let mut out = Vec::new();
    let chars: Vec<char> = src.chars().collect();
    let mut i = 0usize;
    let mut depth = 0i32;
    while i < chars.len() {
        let ch = chars[i];
        match ch {
            ' ' | '\t' | '\r' => i += 1,
            '\n' => {
                if depth <= 0 {
                    out.push(Tok::Newline);
                }
                i += 1;
            }
            '/' if i + 1 < chars.len() && chars[i + 1] == '/' => {
                while i < chars.len() && chars[i] != '\n' {
                    i += 1;
                }
            }
            '"' | '\'' => {
                let quote = ch;
                i += 1;
                let mut s = String::new();
                while i < chars.len() && chars[i] != quote {
                    if chars[i] == '\\' && i + 1 < chars.len() {
                        let esc = chars[i + 1];
                        match esc {
                            'n' => s.push('\n'),
                            't' => s.push('\t'),
                            'r' => s.push('\r'),
                            '\\' => s.push('\\'),
                            '"' => s.push('"'),
                            '\'' => s.push('\''),
                            other => {
                                s.push('\\');
                                s.push(other);
                            }
                        }
                        i += 2;
                    } else {
                        s.push(chars[i]);
                        i += 1;
                    }
                }
                if i >= chars.len() {
                    return Err("未闭合的字符串".into());
                }
                i += 1;
                out.push(Tok::Str(s));
            }
            '$' => {
                i += 1;
                let start = i;
                while i < chars.len() && (chars[i].is_alphanumeric() || chars[i] == '_') {
                    i += 1;
                }
                if start == i {
                    return Err("`$` 后缺少绑定名".into());
                }
                out.push(Tok::Binding(chars[start..i].iter().collect()));
            }
            c if c.is_ascii_digit() => {
                let start = i;
                while i < chars.len() && (chars[i].is_ascii_digit() || chars[i] == '.') {
                    i += 1;
                }
                let raw: String = chars[start..i].iter().collect();
                let n: f64 = raw.parse().map_err(|_| format!("非法数字: {raw}"))?;
                out.push(Tok::Num(n));
            }
            c if c.is_alphabetic() || c == '_' => {
                let start = i;
                while i < chars.len() && (chars[i].is_alphanumeric() || chars[i] == '_') {
                    i += 1;
                }
                out.push(Tok::Ident(chars[start..i].iter().collect()));
            }
            _ => {
                // 符号（尝试双字符）
                let two: String = chars[i..(i + 2).min(chars.len())].iter().collect();
                let sym = match two.as_str() {
                    "==" | "!=" | "<=" | ">=" | "&&" | "||" => {
                        i += 2;
                        two
                    }
                    _ => {
                        let one = ch.to_string();
                        match ch {
                            '(' | '[' | '{' => depth += 1,
                            ')' | ']' | '}' => depth -= 1,
                            _ => {}
                        }
                        i += 1;
                        one
                    }
                };
                if !matches!(
                    sym.as_str(),
                    "(" | ")" | "[" | "]" | "{" | "}" | "," | ":" | "=" | "?" | "+" | "-" | "*" | "/"
                        | "<" | ">" | "!" | ";" | "." | "==" | "!=" | "<=" | ">=" | "&&" | "||"
                ) {
                    return Err(format!("无法识别的字符: {sym}"));
                }
                out.push(Tok::Sym(sym));
            }
        }
    }
    out.push(Tok::Eof);
    Ok(out)
}

// ───────────────────────────── 语法 ─────────────────────────────

struct Parser {
    toks: Vec<Tok>,
    pos: usize,
    depth: usize,
}

impl Parser {
    fn enter(&mut self) -> Result<(), String> {
        self.depth += 1;
        if self.depth > MAX_DEPTH {
            return Err(format!("表达式嵌套过深（超过 {MAX_DEPTH} 层）"));
        }
        Ok(())
    }
    fn leave(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }
    fn peek(&self) -> &Tok {
        self.toks.get(self.pos).unwrap_or(&Tok::Eof)
    }
    fn next(&mut self) -> Tok {
        let t = self.peek().clone();
        if self.pos < self.toks.len() {
            self.pos += 1;
        }
        t
    }
    fn is_sym(&self, s: &str) -> bool {
        matches!(self.peek(), Tok::Sym(x) if x == s)
    }
    fn eat_sym(&mut self, s: &str) -> bool {
        if self.is_sym(s) {
            self.pos += 1;
            true
        } else {
            false
        }
    }
    fn expect_sym(&mut self, s: &str) -> Result<(), String> {
        if self.eat_sym(s) {
            Ok(())
        } else {
            Err(format!("期望 `{s}`，得到 {:?}", self.peek()))
        }
    }
    fn skip_newlines(&mut self) {
        loop {
            match self.peek() {
                Tok::Newline => self.pos += 1,
                Tok::Sym(s) if s == ";" => self.pos += 1,
                _ => break,
            }
        }
    }

    fn program(&mut self) -> Result<Program, String> {
        let mut prog = Program::default();
        loop {
            self.skip_newlines();
            match self.peek() {
                Tok::Eof => break,
                Tok::Ident(_) | Tok::Binding(_) => {
                    let (name, is_binding) = match self.next() {
                        Tok::Ident(n) => (n, false),
                        Tok::Binding(n) => (n, true),
                        _ => unreachable!(),
                    };
                    self.expect_sym("=")?;
                    let expr = self.expr()?;
                    prog.assigns.push((name, is_binding, expr));
                    // 语句结束：换行 / 分号 / EOF
                    match self.peek() {
                        Tok::Newline | Tok::Eof => {}
                        Tok::Sym(s) if s == ";" => {
                            self.pos += 1;
                        }
                        other => return Err(format!("语句结尾多余内容: {other:?}")),
                    }
                }
                other => return Err(format!("无法解析的语句起始: {other:?}")),
            }
        }
        Ok(prog)
    }

    fn expr(&mut self) -> Result<Expr, String> {
        self.enter()?;
        let res = self.ternary();
        self.leave();
        res
    }
    fn ternary(&mut self) -> Result<Expr, String> {
        let cond = self.binary(0)?;
        if self.eat_sym("?") {
            let a = self.expr()?;
            self.expect_sym(":")?;
            let b = self.expr()?;
            return Ok(Expr::Ternary(Box::new(cond), Box::new(a), Box::new(b)));
        }
        Ok(cond)
    }
    fn binary(&mut self, min_prec: u8) -> Result<Expr, String> {
        let mut lhs = self.unary()?;
        loop {
            let (op, prec) = match self.peek() {
                Tok::Sym(s) => match s.as_str() {
                    "||" => ("||", 1),
                    "&&" => ("&&", 2),
                    "==" | "!=" => (s.as_str(), 3),
                    "<" | ">" | "<=" | ">=" => (s.as_str(), 4),
                    "+" | "-" => (s.as_str(), 5),
                    "*" | "/" => (s.as_str(), 6),
                    _ => break,
                },
                _ => break,
            };
            if prec < min_prec {
                break;
            }
            let op = op.to_string();
            self.next();
            let rhs = self.binary(prec + 1)?;
            lhs = Expr::Binary(op, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }
    fn unary(&mut self) -> Result<Expr, String> {
        if self.is_sym("!") || self.is_sym("-") {
            if let Tok::Sym(op) = self.next() {
                self.enter()?;
                let e = self.unary();
                self.leave();
                return Ok(Expr::Unary(op, Box::new(e?)));
            }
        }
        self.primary()
    }
    fn primary(&mut self) -> Result<Expr, String> {
        match self.next() {
            Tok::Str(s) => Ok(Expr::Str(s)),
            Tok::Num(n) => Ok(Expr::Num(n)),
            Tok::Binding(name) => Ok(Expr::Binding(name)),
            Tok::Ident(name) => match name.as_str() {
                "true" => Ok(Expr::Bool(true)),
                "false" => Ok(Expr::Bool(false)),
                "null" => Ok(Expr::Null),
                _ => {
                    if self.eat_sym("(") {
                        let mut args = Vec::new();
                        while !self.eat_sym(")") {
                            // 命名参数：Ident ':' expr
                            let named = if let Tok::Ident(k) = self.peek().clone() {
                                if matches!(self.toks.get(self.pos + 1), Some(Tok::Sym(s)) if s == ":") && !matches!(self.toks.get(self.pos + 2), Some(Tok::Sym(s2)) if s2 == ":") {
                                    self.pos += 2;
                                    Some(k)
                                } else {
                                    None
                                }
                            } else {
                                None
                            };
                            let e = self.expr()?;
                            match named {
                                Some(k) => args.push(Arg::Named(k, e)),
                                None => args.push(Arg::Pos(e)),
                            }
                            if self.eat_sym(",") {
                                continue;
                            }
                            self.expect_sym(")")?;
                            break;
                        }
                        Ok(Expr::Call { name, args })
                    } else {
                        Ok(Expr::Var(name))
                    }
                }
            },
            Tok::Sym(s) if s == "(" => {
                let e = self.expr()?;
                self.expect_sym(")")?;
                Ok(e)
            }
            Tok::Sym(s) if s == "[" => {
                let mut items = Vec::new();
                while !self.eat_sym("]") {
                    items.push(self.expr()?);
                    if self.eat_sym(",") {
                        continue;
                    }
                    self.expect_sym("]")?;
                    break;
                }
                Ok(Expr::Array(items))
            }
            Tok::Sym(s) if s == "{" => {
                let mut fields = Vec::new();
                while !self.eat_sym("}") {
                    let key = match self.next() {
                        Tok::Ident(k) | Tok::Str(k) => k,
                        other => return Err(format!("对象字段名非法: {other:?}")),
                    };
                    self.expect_sym(":")?;
                    let v = self.expr()?;
                    fields.push((key, v));
                    if self.eat_sym(",") {
                        continue;
                    }
                    self.expect_sym("}")?;
                    break;
                }
                Ok(Expr::Object(fields))
            }
            other => Err(format!("无法解析的表达式: {other:?}")),
        }
    }
}

pub fn parse(src: &str) -> Result<Program, String> {
    let toks = lex(src)?;
    let mut p = Parser { toks, pos: 0, depth: 0 };
    p.program()
}

// ───────────────────────────── 求值 ─────────────────────────────

struct Eval<'a> {
    assigns: HashMap<&'a str, &'a Expr>,
    defaults: HashMap<&'a str, &'a Expr>,
    /// 交互覆盖值（绑定名，不含 `$`）
    overrides: &'a HashMap<String, String>,
    memo: HashMap<String, Val>,
    visiting: Vec<String>,
}

const MAX_DEPTH: usize = 64;

impl<'a> Eval<'a> {
    fn expr(&mut self, e: &'a Expr, depth: usize) -> Val {
        if depth > MAX_DEPTH {
            return Val::Null;
        }
        match e {
            Expr::Str(s) => Val::Str(s.clone()),
            Expr::Num(n) => Val::Num(*n),
            Expr::Bool(b) => Val::Bool(*b),
            Expr::Null => Val::Null,
            Expr::Array(items) => Val::Arr(items.iter().map(|x| self.expr(x, depth + 1)).collect()),
            Expr::Object(fields) => Val::Obj(
                fields.iter().map(|(k, v)| (k.clone(), self.expr(v, depth + 1))).collect(),
            ),
            Expr::Var(name) => {
                if let Some(v) = self.memo.get(name) {
                    return v.clone();
                }
                let Some(expr) = self.assigns.get(name.as_str()).copied() else {
                    return Val::Null;
                };
                if self.visiting.iter().any(|n| n == name) {
                    return Val::Null; // 循环引用兜底
                }
                self.visiting.push(name.clone());
                let v = self.expr(expr, depth + 1);
                self.visiting.pop();
                self.memo.insert(name.clone(), v.clone());
                v
            }
            Expr::Binding(name) => {
                let default_val = self.defaults.get(name.as_str()).copied().map(|def| self.expr(def, depth + 1));
                let value = if let Some(s) = self.overrides.get(name) {
                    // 按绑定默认值的原始类型还原 override，避免布尔/数值绑定被强转成字符串导致语义失效。
                    match default_val {
                        Some(Val::Bool(_)) => match s.trim().to_ascii_lowercase().as_str() {
                            "true" | "1" => Val::Bool(true),
                            "false" | "0" => Val::Bool(false),
                            _ => Val::Str(s.clone()),
                        },
                        Some(Val::Num(_)) => s
                            .trim()
                            .parse::<f64>()
                            .map(Val::Num)
                            .unwrap_or_else(|_| Val::Str(s.clone())),
                        _ => Val::Str(s.clone()),
                    }
                } else {
                    default_val.unwrap_or(Val::Null)
                };
                Val::Binding { name: name.clone(), value: Box::new(value) }
            }
            Expr::Call { name, args } => {
                let mut out = Vec::with_capacity(args.len());
                for a in args {
                    match a {
                        Arg::Pos(x) => out.push((None, self.expr(x, depth + 1))),
                        Arg::Named(k, x) => out.push((Some(k.clone()), self.expr(x, depth + 1))),
                    }
                }
                Val::Node(Node { name: name.clone(), args: out })
            }
            Expr::Unary(op, x) => {
                let v = self.expr(x, depth + 1).resolve();
                match op.as_str() {
                    "!" => Val::Bool(!v.truthy()),
                    "-" => Val::Num(-v.as_num().unwrap_or(0.0)),
                    _ => Val::Null,
                }
            }
            Expr::Binary(op, l, r) => {
                let lv = self.expr(l, depth + 1).resolve();
                let rv = self.expr(r, depth + 1).resolve();
                match op.as_str() {
                    "&&" => {
                        if lv.truthy() {
                            rv
                        } else {
                            lv
                        }
                    }
                    "||" => {
                        if lv.truthy() {
                            lv
                        } else {
                            rv
                        }
                    }
                    "+" => match (&lv, &rv) {
                        (Val::Num(a), Val::Num(b)) => Val::Num(a + b),
                        (Val::Arr(a), Val::Arr(b)) => {
                            let mut v = a.clone();
                            v.extend(b.iter().cloned());
                            Val::Arr(v)
                        }
                        _ => Val::Str(format!("{}{}", lv.display(), rv.display())),
                    },
                    "-" | "*" | "/" => {
                        let a = lv.as_num().unwrap_or(0.0);
                        let b = rv.as_num().unwrap_or(0.0);
                        Val::Num(match op.as_str() {
                            "-" => a - b,
                            "*" => a * b,
                            _ => if b == 0.0 { 0.0 } else { a / b },
                        })
                    }
                    "==" | "!=" => {
                        let eq = match (&lv, &rv) {
                            (Val::Num(a), Val::Num(b)) => (a - b).abs() < 1e-9,
                            _ => lv.display() == rv.display(),
                        };
                        Val::Bool(if op == "==" { eq } else { !eq })
                    }
                    "<" | ">" | "<=" | ">=" => {
                        let ord = match (&lv, &rv) {
                            (Val::Num(a), Val::Num(b)) => a.partial_cmp(b),
                            _ => lv.display().partial_cmp(&rv.display()),
                        };
                        use std::cmp::Ordering::*;
                        let res = match (op.as_str(), ord) {
                            (_, None) => false,
                            (op, Some(o)) => match op {
                                "<" => o == Less,
                                ">" => o == Greater,
                                "<=" => o != Greater,
                                _ => o != Less,
                            },
                        };
                        Val::Bool(res)
                    }
                    _ => Val::Null,
                }
            }
            Expr::Ternary(c, a, b) => {
                if self.expr(c, depth + 1).truthy() {
                    self.expr(a, depth + 1)
                } else {
                    self.expr(b, depth + 1)
                }
            }
        }
    }
}

/// 对程序求值，返回界面根节点（`root = ...` 的结果）。
/// `overrides` 的键是「消息前缀::绑定名」形式，由调用方按前缀过滤后传入。
pub fn eval_root(program: &Program, overrides: &HashMap<String, String>) -> Option<Node> {
    let mut assigns: HashMap<&str, &Expr> = HashMap::new();
    let mut defaults: HashMap<&str, &Expr> = HashMap::new();
    for (name, is_binding, expr) in &program.assigns {
        if *is_binding {
            defaults.insert(name.as_str(), expr);
        } else {
            assigns.insert(name.as_str(), expr);
        }
    }
    let root_name = if assigns.contains_key("root") {
        "root"
    } else {
        // 没有 root：取最后一个非绑定赋值
        let last = program.assigns.iter().rev().find(|(_, b, _)| !*b).map(|(n, _, _)| n.as_str());
        last?
    };
    let expr = assigns.get(root_name).copied()?;
    let mut ev = Eval {
        assigns,
        defaults,
        overrides,
        memo: HashMap::new(),
        visiting: Vec::new(),
    };
    match ev.expr(expr, 0) {
        Val::Node(n) => Some(n),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn eval(src: &str) -> Node {
        let prog = parse(src).expect("parse");
        eval_root(&prog, &HashMap::new()).expect("node")
    }

    #[test]
    fn parse_basic_program() {
        let src = r#"
root = Col([head, table, chart], 10)
head = Title("Q4 报告", "xl")
table = Table(["项", "值"], [["延迟", 12], ["吞吐", 99]])
chart = Chart("bar", [{name: "A", v: 3}, {name: "B", v: 5}], "name", ["v"])
"#;
        let n = eval(src);
        assert_eq!(n.name, "Col");
        assert_eq!(n.num_arg(1, "gap"), Some(10.0));
        let kids = n.arr_arg(0, "children");
        assert_eq!(kids.len(), 3);
    }

    #[test]
    fn binding_and_ternary() {
        let src = r#"
root = Col([SegmentedControl($kind, ["A", "B"]), Text($kind == "A" ? "是 A" : "不是 A", "sm")])
$kind = "A"
"#;
        let prog = parse(src).unwrap();
        let n = eval_root(&prog, &HashMap::new()).unwrap();
        let kids = n.arr_arg(0, "children");
        let Some(Val::Node(seg)) = kids.first() else { panic!("seg") };
        assert!(matches!(seg.arg(0, "value"), Some(Val::Binding { name, .. }) if name == "kind"));
        let Some(Val::Node(txt)) = kids.get(1) else { panic!("txt") };
        assert_eq!(txt.str_arg(0, "text").as_deref(), Some("是 A"));

        let mut ov = HashMap::new();
        ov.insert("kind".to_string(), "B".to_string());
        let n2 = eval_root(&prog, &ov).unwrap();
        let n2_kids = n2.arr_arg(0, "children");
        let Some(Val::Node(txt2)) = n2_kids.get(1) else { panic!("txt2") };
        assert_eq!(txt2.str_arg(0, "text").as_deref(), Some("不是 A"));
    }

    #[test]
    fn string_concat_and_named_args() {
        let src = r#"
root = Badge("Day " + 1, color: "info")
"#;
        let n = eval(src);
        assert_eq!(n.str_arg(0, "text").as_deref(), Some("Day 1"));
        assert_eq!(n.str_arg(1, "color").as_deref(), Some("info"));
    }

    #[test]
    fn multiline_array_ok() {
        let src = "root = Table(\n [\"a\", \"b\"],\n [\n  [1, 2],\n  [3, 4]\n ]\n)\n";
        let n = eval(src);
        assert_eq!(n.name, "Table");
        assert_eq!(n.arr_arg(1, "rows").len(), 2);
    }

    #[test]
    fn cycle_is_safe() {
        let src = "root = Col([a])\na = Col([root])";
        let prog = parse(src).unwrap();
        let _ = eval_root(&prog, &HashMap::new());
    }

    #[test]
    fn deeply_nested_parens_hits_depth_limit_safely() {
        let open = "(".repeat(200);
        let close = ")".repeat(200);
        let src = format!("root = Text({open}\"x\"{close})");
        assert!(parse(&src).is_err());
    }

    #[test]
    fn overrides_preserve_bool_and_num_types() {
        let src = r#"
root = Col([
    Text($flag ? "ON" : "OFF"),
    Text($count > 5 ? "BIG" : "SMALL"),
])
$flag = true
$count = 10
"#;
        let prog = parse(src).unwrap();
        let mut ov = HashMap::new();
        ov.insert("flag".into(), "false".into());
        ov.insert("count".into(), "2".into());
        let n = eval_root(&prog, &ov).unwrap();
        let kids = n.arr_arg(0, "children");
        let Some(Val::Node(t0)) = kids.first() else { panic!("t0") };
        let Some(Val::Node(t1)) = kids.get(1) else { panic!("t1") };
        assert_eq!(t0.str_arg(0, "text").as_deref(), Some("OFF"));
        assert_eq!(t1.str_arg(0, "text").as_deref(), Some("SMALL"));
    }
}
