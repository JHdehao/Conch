//! 5 种代理（Claude / Codex / Agy / Freehand / Dsh）统一流式行解析器。
//!
//! 采用 `serde_json::Value` 宽松解析，兼容上游 CLI 字段演进与多端 attach 历史回放。

use serde_json::Value;

use crate::model::{AgentKind, DecisionOption};

#[allow(dead_code)]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParsedEvent {
    SessionId(String),
    UserEcho(String),
    ThinkingDelta(String),
    TextDelta(String),
    ToolUse { id: String, name: String, input: String },
    ToolResult { id: String, output: String, is_error: bool },
    Decision { id: String, title: String, detail: String, options: Vec<DecisionOption>, raw_context: String },
    DecisionResolved(String),
    Usage {
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_creation_tokens: u64,
        model_name: Option<String>,
    },
    TurnDone,
    Notice(String),
}

pub fn parse_line(kind: AgentKind, raw_line: &str) -> Vec<ParsedEvent> {
    let line = raw_line.trim_end_matches(['\r', '\n']);
    if line.is_empty() {
        return Vec::new();
    }
    if kind == AgentKind::Dsh {
        return vec![ParsedEvent::TextDelta(format!("{line}\n"))];
    }

    let Ok(v) = serde_json::from_str::<Value>(line) else {
        // 非 JSON 诊断行（例如 stderr 提示或纯文本回退）
        if !line.starts_with("@@") {
            return vec![ParsedEvent::TextDelta(format!("{line}\n"))];
        }
        return Vec::new();
    };

    match kind {
        AgentKind::Claude => parse_claude(&v),
        AgentKind::Codex => parse_codex(&v),
        AgentKind::Agy => parse_agy(&v),
        AgentKind::Freehand => parse_freehand(&v),
        AgentKind::Dsh => vec![ParsedEvent::TextDelta(format!("{line}\n"))],
    }
}

fn str_field<'a>(v: &'a Value, keys: &[&str]) -> Option<&'a str> {
    for k in keys {
        if let Some(s) = v.get(*k).and_then(Value::as_str).filter(|s| !s.is_empty()) {
            return Some(s);
        }
    }
    None
}

fn compact_json(v: &Value) -> String {
    if let Some(s) = v.as_str() {
        return s.chars().take(240).collect();
    }
    let s = v.to_string();
    s.chars().take(240).collect()
}

/// 从权限确认或提问事件中提取可一键点选的候选项（兼容 Claude AskUserQuestion / Codex / Agy 选项结构）。
fn extract_decision_options(container: Option<&Value>, fallback_approve_deny: bool) -> Vec<DecisionOption> {
    let mut out = Vec::new();
    if let Some(v) = container {
        let arr = v
            .get("options")
            .or_else(|| v.get("choices"))
            .or_else(|| v.pointer("/questions/0/options"))
            .or_else(|| v.pointer("/input/questions/0/options"))
            .and_then(Value::as_array);
        if let Some(items) = arr {
            for item in items.iter().take(6) {
                if let Some(s) = item.as_str().filter(|s| !s.trim().is_empty()) {
                    out.push(DecisionOption::choice(s.trim(), s.trim()));
                } else if let Some(lbl) = str_field(item, &["label", "name", "title", "text", "optionId"]) {
                    let reply = str_field(item, &["optionId", "value", "id", "label"]).unwrap_or(lbl);
                    let kind = str_field(item, &["kind"]).unwrap_or("");
                    let lower = lbl.to_ascii_lowercase();
                    // 必须先判拒绝（Disallow / Don't allow / Disapprove / 不允许），防止被后面的 allow/允许 子串误判。
                    if kind.starts_with("reject")
                        || kind.starts_with("deny")
                        || lower.contains("disallow")
                        || lower.contains("disapprove")
                        || lower.contains("don't allow")
                        || lower.contains("do not allow")
                        || lower.contains("deny")
                        || lower.contains("reject")
                        || lower.contains("不允许")
                        || lower.contains("不同意")
                        || lower.contains("拒绝")
                    {
                        out.push(DecisionOption {
                            label: lbl.to_string(),
                            reply: reply.to_string(),
                            kind: crate::model::DecisionOptionKind::Deny,
                        });
                    } else if kind.starts_with("allow")
                        || lower.contains("allow")
                        || lower.contains("approve")
                        || lower.contains("允许")
                        || lower.contains("同意")
                    {
                        out.push(DecisionOption {
                            label: lbl.to_string(),
                            reply: reply.to_string(),
                            kind: crate::model::DecisionOptionKind::Approve,
                        });
                    } else {
                        out.push(DecisionOption::choice(lbl, reply));
                    }
                }
            }
        }
    }
    if out.is_empty() && fallback_approve_deny {
        DecisionOption::default_approve_deny()
    } else {
        out
    }
}

/// 对于需要保留完整 JSON 结构的步骤类工具（`update_steps` / `TodoWrite` / `update_plan`），放宽截断上限。
fn compact_tool_input(name: &str, v: &Value) -> String {
    let lower = name.to_ascii_lowercase();
    if lower.contains("step") || lower.contains("todo") || lower.contains("plan") {
        let s = if let Some(s) = v.as_str() { s.to_string() } else { v.to_string() };
        return s.chars().take(2048).collect();
    }
    compact_json(v)
}

fn extract_usage_event(usage: &Value, model: Option<&str>) -> Option<ParsedEvent> {
    let u = |keys: &[&str]| -> u64 {
        for k in keys {
            if let Some(n) = usage.get(*k).and_then(Value::as_u64) {
                return n;
            }
        }
        0
    };
    let input_tokens = u(&["input_tokens", "inputTokens", "prompt_tokens", "promptTokens"]);
    let output_tokens = u(&["output_tokens", "outputTokens", "completion_tokens", "completionTokens"]);
    let cache_read_tokens = u(&[
        "cache_read_input_tokens",
        "cached_input_tokens",
        "cacheReadInputTokens",
        "cached_tokens",
    ]);
    let cache_creation_tokens = u(&["cache_creation_input_tokens", "cacheCreationInputTokens"]);
    if input_tokens == 0 && output_tokens == 0 && cache_read_tokens == 0 && cache_creation_tokens == 0 {
        return None;
    }
    Some(ParsedEvent::Usage {
        input_tokens,
        output_tokens,
        cache_read_tokens,
        cache_creation_tokens,
        model_name: model.map(ToOwned::to_owned),
    })
}

fn parse_claude(v: &Value) -> Vec<ParsedEvent> {
    let mut out = Vec::new();
    if let Some(sid) = str_field(v, &["session_id", "sessionId"]) {
        out.push(ParsedEvent::SessionId(sid.into()));
    }
    let typ = v.get("type").and_then(Value::as_str).unwrap_or("");
    match typ {
        "stream_event" => {
            if let Some(ev) = v.get("event") {
                if let Some(usage) = ev.pointer("/message/usage").or_else(|| ev.get("usage")) {
                    let model = ev.pointer("/message/model").and_then(Value::as_str);
                    if let Some(ue) = extract_usage_event(usage, model) {
                        out.push(ue);
                    }
                }
                if let Some(delta) = ev.get("delta") {
                    match delta.get("type").and_then(Value::as_str).unwrap_or("") {
                        "text_delta" => {
                            if let Some(t) = delta.get("text").and_then(Value::as_str) {
                                out.push(ParsedEvent::TextDelta(t.into()));
                            }
                        }
                        "thinking_delta" => {
                            if let Some(t) = delta.get("thinking").and_then(Value::as_str) {
                                out.push(ParsedEvent::ThinkingDelta(t.into()));
                            }
                        }
                        _ => {}
                    }
                }
                if ev.get("type").and_then(Value::as_str) == Some("content_block_start") {
                    if let Some(cb) = ev.get("content_block") {
                        if cb.get("type").and_then(Value::as_str) == Some("tool_use") {
                            let id = cb.get("id").and_then(Value::as_str).unwrap_or("").to_string();
                            let name = cb.get("name").and_then(Value::as_str).unwrap_or("tool").to_string();
                            out.push(ParsedEvent::ToolUse { id, name, input: String::new() });
                        }
                    }
                }
            }
        }
        "assistant" => {
            if let Some(usage) = v.pointer("/message/usage") {
                let model = v.pointer("/message/model").and_then(Value::as_str);
                if let Some(ue) = extract_usage_event(usage, model) {
                    out.push(ue);
                }
            }
            if let Some(blocks) = v.pointer("/message/content").and_then(Value::as_array) {
                for b in blocks {
                    match b.get("type").and_then(Value::as_str).unwrap_or("") {
                        "tool_use" => {
                            let id = b.get("id").and_then(Value::as_str).unwrap_or("").to_string();
                            let name = b.get("name").and_then(Value::as_str).unwrap_or("tool").to_string();
                            let input = b.get("input").map(|iv| compact_tool_input(&name, iv)).unwrap_or_default();
                            out.push(ParsedEvent::ToolUse { id, name, input });
                        }
                        "text" => {
                            if let Some(t) = b.get("text").and_then(Value::as_str) {
                                // 如果前面未通过 stream_event 推送，也能在非 partial 模式下显示
                                if v.get("from_replay").is_some() {
                                    out.push(ParsedEvent::TextDelta(t.into()));
                                }
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        "user" => {
            if let Some(blocks) = v.pointer("/message/content").and_then(Value::as_array) {
                for b in blocks {
                    if b.get("type").and_then(Value::as_str) == Some("tool_result") {
                        let id = b.get("tool_use_id").and_then(Value::as_str).unwrap_or("").to_string();
                        let is_error = b.get("is_error").and_then(Value::as_bool).unwrap_or(false);
                        let content = b.get("content").map(compact_json).unwrap_or_default();
                        out.push(ParsedEvent::ToolResult { id, output: content, is_error });
                    }
                }
            }
        }
        "control_request" => {
            let id = v.get("request_id").and_then(Value::as_str).unwrap_or("req").to_string();
            let tool = v.pointer("/request/tool_name").and_then(Value::as_str).unwrap_or("权限确认");
            let input_val = v.pointer("/request/input").cloned().unwrap_or_else(|| serde_json::json!({}));
            let detail = compact_json(&input_val);
            let is_question = tool == "AskUserQuestion";
            let options = extract_decision_options(v.get("request"), !is_question);
            let title = if is_question {
                input_val
                    .pointer("/questions/0/question")
                    .and_then(Value::as_str)
                    .unwrap_or("Claude 向你提问")
                    .to_string()
            } else {
                format!("请求执行 {tool}")
            };
            let raw_context = serde_json::json!({
                "tool_name": tool,
                "input": input_val,
                "question": input_val.pointer("/questions/0/question").and_then(Value::as_str).unwrap_or(""),
            })
            .to_string();
            out.push(ParsedEvent::Decision {
                id,
                title,
                detail,
                options,
                raw_context,
            });
        }
        "control_cancel_request" => {
            if let Some(rid) = v.get("request_id").and_then(Value::as_str) {
                out.push(ParsedEvent::DecisionResolved(rid.to_string()));
            }
        }
        "result" => {
            if let Some(usage) = v.get("usage") {
                let model = v.get("model").and_then(Value::as_str);
                if let Some(ue) = extract_usage_event(usage, model) {
                    out.push(ue);
                }
            }
            out.push(ParsedEvent::TurnDone);
        }
        _ => {}
    }
    out
}

fn parse_codex(v: &Value) -> Vec<ParsedEvent> {
    let mut out = Vec::new();
    if let Some(sid) = str_field(v, &["thread_id", "threadId", "session_id", "sessionId"]) {
        out.push(ParsedEvent::SessionId(sid.into()));
    }
    let typ = v.get("type").and_then(Value::as_str).unwrap_or("");
    let method = v.get("method").and_then(Value::as_str).unwrap_or("");

    // codex exec --json 事件
    match typ {
        "thread.started" => {
            if let Some(tid) = str_field(v, &["thread_id"]) {
                out.push(ParsedEvent::SessionId(tid.into()));
            }
        }
        "item.started" | "item.updated" | "item.completed" => {
            if let Some(item) = v.get("item") {
                let itype = item.get("type").and_then(Value::as_str).unwrap_or("");
                let iid = item.get("id").and_then(Value::as_str).unwrap_or("").to_string();
                match itype {
                    "agent_message" | "message" => {
                        if typ == "item.completed" {
                            if let Some(t) = str_field(item, &["text"]) {
                                out.push(ParsedEvent::TextDelta(format!("{t}\n")));
                            }
                        }
                    }
                    "reasoning" => {
                        if typ == "item.completed" {
                            if let Some(t) = str_field(item, &["text"]) {
                                out.push(ParsedEvent::ThinkingDelta(format!("{t}\n")));
                            }
                        }
                    }
                    "command_execution" | "mcp_tool_call" | "file_change" => {
                        let cmd = str_field(item, &["command", "tool", "name"]).unwrap_or(itype).to_string();
                        if typ == "item.started" {
                            out.push(ParsedEvent::ToolUse { id: iid, name: itype.into(), input: cmd });
                        } else if typ == "item.completed" {
                            let agg = str_field(item, &["aggregated_output", "output", "status"]).unwrap_or("ok").to_string();
                            let failed = item.get("exit_code").and_then(Value::as_i64).unwrap_or(0) != 0;
                            out.push(ParsedEvent::ToolResult { id: iid, output: agg.chars().take(240).collect(), is_error: failed });
                        }
                    }
                    _ => {}
                }
            }
        }
        "turn.completed" => {
            if let Some(usage) = v.get("usage") {
                if let Some(ue) = extract_usage_event(usage, v.get("model").and_then(Value::as_str)) {
                    out.push(ue);
                }
            }
            out.push(ParsedEvent::TurnDone);
        }
        "error" => {
            if let Some(m) = str_field(v, &["message", "error"]) {
                out.push(ParsedEvent::Notice(format!("Codex 错误：{m}")));
            }
        }
        _ => {}
    }

    // codex app-server JSON-RPC 事件（兼容手机 Conch 发起的 run）
    if !method.is_empty() {
        if method.contains("agentMessage/delta") || method.contains("textDelta") {
            if let Some(t) = v.pointer("/params/delta").and_then(Value::as_str) {
                out.push(ParsedEvent::TextDelta(t.into()));
            }
        } else if method.contains("reasoning") && method.contains("delta") {
            if let Some(t) = v.pointer("/params/delta").and_then(Value::as_str) {
                out.push(ParsedEvent::ThinkingDelta(t.into()));
            }
        } else if method.ends_with("/requestApproval") || method.ends_with("/requestUserInput") {
            let id = v.get("id").map(|x| x.to_string()).unwrap_or_else(|| "codex-req".into());
            let params = v.get("params");
            let detail = params.map(compact_json).unwrap_or_default();
            let is_question = method.ends_with("/requestUserInput");
            let options = extract_decision_options(params, !is_question);
            let title = if is_question {
                params
                    .and_then(|p| p.pointer("/questions/0/question"))
                    .and_then(Value::as_str)
                    .unwrap_or("Codex 向你提问")
                    .to_string()
            } else {
                "Codex 等待确认".to_string()
            };
            let raw_context = serde_json::json!({
                "method": method,
                "question_id": params.and_then(|p| p.pointer("/questions/0/id")).and_then(Value::as_str).unwrap_or(""),
            })
            .to_string();
            out.push(ParsedEvent::Decision { id, title, detail, options, raw_context });
        } else if method == "turn/completed" {
            out.push(ParsedEvent::TurnDone);
        }
    }
    out
}

fn parse_agy(v: &Value) -> Vec<ParsedEvent> {
    let mut out = Vec::new();
    if let Some(sid) = str_field(v, &["sessionId", "session_id", "conversationId"]) {
        out.push(ParsedEvent::SessionId(sid.into()));
    }
    // 兼容 agy -p --output-format stream-json 与 agy acp --stdio JSON-RPC
    let method = v.get("method").and_then(Value::as_str).unwrap_or("");
    if method == "session/update" {
        if let Some(upd) = v.pointer("/params/update") {
            match upd.get("sessionUpdate").and_then(Value::as_str).unwrap_or("") {
                "agent_message_chunk" => {
                    if let Some(t) = upd.pointer("/content/text").and_then(Value::as_str) {
                        out.push(ParsedEvent::TextDelta(t.into()));
                    }
                }
                "agent_thought_chunk" => {
                    if let Some(t) = upd.pointer("/content/text").and_then(Value::as_str) {
                        out.push(ParsedEvent::ThinkingDelta(t.into()));
                    }
                }
                "tool_call" => {
                    let id = upd.get("toolCallId").and_then(Value::as_str).unwrap_or("").to_string();
                    let name = upd.get("title").and_then(Value::as_str).unwrap_or("tool").to_string();
                    let input = upd.get("rawInput").map(|iv| compact_tool_input(&name, iv)).unwrap_or_default();
                    out.push(ParsedEvent::ToolUse { id, name, input });
                }
                "tool_call_update" => {
                    let id = upd.get("toolCallId").and_then(Value::as_str).unwrap_or("").to_string();
                    let st = upd.get("status").and_then(Value::as_str).unwrap_or("");
                    if st == "completed" || st == "failed" {
                        let out_txt = upd.get("rawOutput").map(compact_json).unwrap_or_else(|| st.into());
                        out.push(ParsedEvent::ToolResult { id, output: out_txt, is_error: st == "failed" });
                    }
                }
                _ => {}
            }
        }
        return out;
    }
    if method == "session/request_permission" {
        let id = v.get("id").map(|x| x.to_string()).unwrap_or_else(|| "agy-req".into());
        let title = v.pointer("/params/toolCall/title").and_then(Value::as_str).unwrap_or("Antigravity 权限确认").to_string();
        let detail = v.pointer("/params/toolCall/rawInput").map(compact_json).unwrap_or_default();
        let options = extract_decision_options(v.get("params"), true);
        let raw_context = v.get("params").map(|p| p.to_string()).unwrap_or_default();
        out.push(ParsedEvent::Decision { id, title, detail, options, raw_context });
        return out;
    }
    if v.pointer("/result/stopReason").is_some() {
        out.push(ParsedEvent::TurnDone);
        return out;
    }
    // 回退到 Claude 风格 stream-json
    let mut fallback = parse_claude(v);
    out.append(&mut fallback);
    out
}

fn parse_freehand(v: &Value) -> Vec<ParsedEvent> {
    let mut out = Vec::new();
    let typ = v.get("type").and_then(Value::as_str).unwrap_or("");
    match typ {
        "session" => {
            if let Some(sid) = str_field(v, &["id", "session_id"]) {
                out.push(ParsedEvent::SessionId(sid.into()));
            }
        }
        "text" | "text_delta" | "assistant_delta" => {
            if let Some(t) = str_field(v, &["text", "delta", "content"]) {
                out.push(ParsedEvent::TextDelta(t.into()));
            }
        }
        "reasoning" | "reasoning_delta" | "thinking" | "thinking_delta" => {
            if let Some(t) = str_field(v, &["delta", "thinking", "reasoning", "text"]) {
                out.push(ParsedEvent::ThinkingDelta(t.into()));
            }
        }
        "model_call" | "conch_meta" => {}
        "retry" => {
            let reason = str_field(v, &["error", "reason"]).unwrap_or("");
            let msg = if reason.is_empty() {
                "请求出错，正在重试…".into()
            } else {
                format!("请求出错，正在重试：{}", reason.chars().take(120).collect::<String>())
            };
            out.push(ParsedEvent::Notice(msg));
        }
        "compaction_start" => out.push(ParsedEvent::Notice("正在压缩上下文…".into())),
        "compaction" => out.push(ParsedEvent::Notice("已压缩上下文".into())),
        "compaction_failed" => out.push(ParsedEvent::Notice("上下文压缩失败".into())),
        "tool_start" | "tool_use" | "tool_call" => {
            let id = str_field(v, &["id", "tool_call_id"]).unwrap_or("").to_string();
            let name = str_field(v, &["name", "tool"]).unwrap_or("tool").to_string();
            let input = v
                .get("input")
                .or_else(|| v.get("args"))
                .map(|iv| compact_tool_input(&name, iv))
                .unwrap_or_default();
            out.push(ParsedEvent::ToolUse { id, name, input });
        }
        "tool_end" | "tool_result" => {
            let id = str_field(v, &["id", "tool_call_id"]).unwrap_or("").to_string();
            let output = v.get("output").or_else(|| v.get("result")).map(compact_json).unwrap_or_default();
            let is_error = v.get("is_error").and_then(Value::as_bool).unwrap_or(false);
            out.push(ParsedEvent::ToolResult { id, output, is_error });
        }
        "done" | "turn_end" | "result" => {
            if let Some(t) = str_field(v, &["text", "result"]) {
                out.push(ParsedEvent::TextDelta(t.into()));
            }
            out.push(ParsedEvent::TurnDone);
        }
        "error" => {
            if let Some(m) = str_field(v, &["error", "message"]) {
                out.push(ParsedEvent::Notice(format!("Freehand 错误：{m}")));
            }
        }
        _ => {
            if let Some(t) = str_field(v, &["delta", "text"]) {
                out.push(ParsedEvent::TextDelta(t.into()));
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_claude_delta_and_decision() {
        let evs = parse_line(
            AgentKind::Claude,
            r#"{"type":"stream_event","session_id":"s1","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"你好"}}}"#,
        );
        assert!(evs.contains(&ParsedEvent::SessionId("s1".into())));
        assert!(evs.contains(&ParsedEvent::TextDelta("你好".into())));

        let dec = parse_line(
            AgentKind::Claude,
            r#"{"type":"control_request","request_id":"r1","request":{"tool_name":"Bash","input":{"command":"ls"}}}"#,
        );
        assert!(matches!(dec.first(), Some(ParsedEvent::Decision { id, .. }) if id == "r1"));
    }

    #[test]
    fn parses_codex_agy_freehand_and_dsh() {
        let c = parse_line(
            AgentKind::Codex,
            r#"{"type":"item.completed","item":{"id":"i1","type":"agent_message","text":"完成"}}"#,
        );
        assert!(c.contains(&ParsedEvent::TextDelta("完成\n".into())));

        let a = parse_line(
            AgentKind::Agy,
            r#"{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"text":"ok"}}}}"#,
        );
        assert_eq!(a, vec![ParsedEvent::TextDelta("ok".into())]);

        let f = parse_line(AgentKind::Freehand, r#"{"type":"session","id":"fh-9"}"#);
        assert_eq!(f, vec![ParsedEvent::SessionId("fh-9".into())]);
        let fr = parse_line(AgentKind::Freehand, r#"{"type":"reasoning","delta":"think step"}"#);
        assert_eq!(fr, vec![ParsedEvent::ThinkingDelta("think step".into())]);

        let d = parse_line(AgentKind::Dsh, "hello dsh");
        assert_eq!(d, vec![ParsedEvent::TextDelta("hello dsh\n".into())]);
    }

    #[test]
    fn decision_options_classify_disallow_as_deny_not_approve() {
        let evs = parse_line(
            AgentKind::Agy,
            r#"{"id":"req-9","method":"session/request_permission","params":{"toolCall":{"title":"Run rm"},"options":[{"optionId":"opt-no","name":"Disallow"},{"optionId":"opt-cn","name":"不允许"},{"optionId":"opt-yes","name":"Allow once"}]}}"#,
        );
        let Some(ParsedEvent::Decision { options, .. }) = evs.first() else {
            panic!("expected Decision event: {evs:?}");
        };
        assert_eq!(options[0].kind, crate::model::DecisionOptionKind::Deny);
        assert_eq!(options[1].kind, crate::model::DecisionOptionKind::Deny);
        assert_eq!(options[2].kind, crate::model::DecisionOptionKind::Approve);
    }
}
