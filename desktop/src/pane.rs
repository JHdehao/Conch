//! 无限递归分屏布局树（PaneTree）：
//! 支持任意向右拆分（Horizontal）、向下拆分（Vertical）、原地替换会话与关闭合并，
//! 每个叶子窗格持有自己独立的 `TextEdit` 输入框。

use std::collections::HashMap;

use rune::TextEdit;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SplitAxis {
    /// 左右并排（向右拆分）
    Horizontal,
    /// 上下叠放（向下拆分）
    Vertical,
}

/// 分屏树的结构化快照（不含 `TextEdit`，用于前进/后退导航历史栈比较与恢复）。
#[derive(Debug, Clone, PartialEq)]
pub enum PaneSnapshot {
    Leaf {
        id: usize,
        conv_id: Option<String>,
    },
    Split {
        id: usize,
        axis: SplitAxis,
        ratio: f32,
        first: Box<PaneSnapshot>,
        second: Box<PaneSnapshot>,
    },
}

impl PaneSnapshot {
    pub fn remove_conv_refs(&mut self, target_conv: &str) {
        match self {
            PaneSnapshot::Leaf { conv_id, .. } => {
                if conv_id.as_deref() == Some(target_conv) {
                    *conv_id = None;
                }
            }
            PaneSnapshot::Split { first, second, .. } => {
                first.remove_conv_refs(target_conv);
                second.remove_conv_refs(target_conv);
            }
        }
    }
}

#[derive(Debug, Clone)]
pub enum PaneNode {
    Leaf {
        id: usize,
        conv_id: Option<String>,
        input: TextEdit,
    },
    Split {
        id: usize,
        axis: SplitAxis,
        /// 第一子节点占比（0.15..=0.85，默认 0.5）
        ratio: f32,
        first: Box<PaneNode>,
        second: Box<PaneNode>,
    },
}

impl PaneNode {
    pub fn leaf(id: usize, conv_id: Option<String>) -> Self {
        Self::Leaf {
            id,
            conv_id,
            input: TextEdit::new(""),
        }
    }

    pub fn leaf_count(&self) -> usize {
        match self {
            PaneNode::Leaf { .. } => 1,
            PaneNode::Split { first, second, .. } => first.leaf_count() + second.leaf_count(),
        }
    }

    pub fn first_leaf_id(&self) -> usize {
        match self {
            PaneNode::Leaf { id, .. } => *id,
            PaneNode::Split { first, .. } => first.first_leaf_id(),
        }
    }

    pub fn contains_pane(&self, target_id: usize) -> bool {
        match self {
            PaneNode::Leaf { id, .. } => *id == target_id,
            PaneNode::Split { first, second, .. } => {
                first.contains_pane(target_id) || second.contains_pane(target_id)
            }
        }
    }

    pub fn conv_of_pane(&self, target_id: usize) -> Option<&str> {
        match self {
            PaneNode::Leaf { id, conv_id, .. } if *id == target_id => conv_id.as_deref(),
            PaneNode::Leaf { .. } => None,
            PaneNode::Split { first, second, .. } => {
                first.conv_of_pane(target_id).or_else(|| second.conv_of_pane(target_id))
            }
        }
    }

    pub fn find_pane_with_conv(&self, target_conv: &str) -> Option<usize> {
        match self {
            PaneNode::Leaf { id, conv_id, .. } => {
                if conv_id.as_deref() == Some(target_conv) {
                    Some(*id)
                } else {
                    None
                }
            }
            PaneNode::Split { first, second, .. } => {
                first.find_pane_with_conv(target_conv).or_else(|| second.find_pane_with_conv(target_conv))
            }
        }
    }

    pub fn leaf_input_mut(&mut self, target_id: usize) -> Option<&mut TextEdit> {
        match self {
            PaneNode::Leaf { id, input, .. } if *id == target_id => Some(input),
            PaneNode::Leaf { .. } => None,
            PaneNode::Split { first, second, .. } => {
                first.leaf_input_mut(target_id).or_else(|| second.leaf_input_mut(target_id))
            }
        }
    }

    pub fn set_leaf_conv(&mut self, target_id: usize, new_conv: Option<String>) -> bool {
        match self {
            PaneNode::Leaf { id, conv_id, input } if *id == target_id => {
                *conv_id = new_conv;
                *input = TextEdit::new("");
                true
            }
            PaneNode::Leaf { .. } => false,
            PaneNode::Split { first, second, .. } => {
                first.set_leaf_conv(target_id, new_conv.clone()) || second.set_leaf_conv(target_id, new_conv)
            }
        }
    }

    /// 递归定位目标叶子并将其拆分为 `Split(axis, old_leaf, new_leaf)`，支持无限嵌套拆分。
    pub fn split_leaf(
        &mut self,
        target_id: usize,
        axis: SplitAxis,
        new_split_id: usize,
        new_leaf_id: usize,
        new_conv: Option<String>,
    ) -> bool {
        match self {
            PaneNode::Leaf { id, .. } if *id == target_id => {
                let placeholder = PaneNode::leaf(0, None);
                let old_leaf = std::mem::replace(self, placeholder);
                *self = PaneNode::Split {
                    id: new_split_id,
                    axis,
                    ratio: 0.5,
                    first: Box::new(old_leaf),
                    second: Box::new(PaneNode::leaf(new_leaf_id, new_conv)),
                };
                true
            }
            PaneNode::Leaf { .. } => false,
            PaneNode::Split { first, second, .. } => {
                first.split_leaf(target_id, axis, new_split_id, new_leaf_id, new_conv.clone())
                    || second.split_leaf(target_id, axis, new_split_id, new_leaf_id, new_conv)
            }
        }
    }

    /// 关闭指定叶子窗格，其兄弟节点自动晋升替代父节点；若已是最后一个叶子则返回 `None`。
    pub fn close_leaf(self, target_id: usize) -> Option<PaneNode> {
        match self {
            PaneNode::Leaf { id, .. } => {
                if id == target_id {
                    None
                } else {
                    Some(self)
                }
            }
            PaneNode::Split { id, axis, ratio, first, second } => {
                if first.contains_pane(target_id) {
                    match first.close_leaf(target_id) {
                        Some(new_first) => Some(PaneNode::Split {
                            id,
                            axis,
                            ratio,
                            first: Box::new(new_first),
                            second,
                        }),
                        None => Some(*second),
                    }
                } else if second.contains_pane(target_id) {
                    match second.close_leaf(target_id) {
                        Some(new_second) => Some(PaneNode::Split {
                            id,
                            axis,
                            ratio,
                            first,
                            second: Box::new(new_second),
                        }),
                        None => Some(*first),
                    }
                } else {
                    Some(PaneNode::Split { id, axis, ratio, first, second })
                }
            }
        }
    }

    pub fn remove_conv_refs(&mut self, target_conv: &str) {
        match self {
            PaneNode::Leaf { conv_id, .. } => {
                if conv_id.as_deref() == Some(target_conv) {
                    *conv_id = None;
                }
            }
            PaneNode::Split { first, second, .. } => {
                first.remove_conv_refs(target_conv);
                second.remove_conv_refs(target_conv);
            }
        }
    }

    pub fn snapshot(&self) -> PaneSnapshot {
        match self {
            PaneNode::Leaf { id, conv_id, .. } => PaneSnapshot::Leaf {
                id: *id,
                conv_id: conv_id.clone(),
            },
            PaneNode::Split { id, axis, ratio, first, second } => PaneSnapshot::Split {
                id: *id,
                axis: *axis,
                ratio: *ratio,
                first: Box::new(first.snapshot()),
                second: Box::new(second.snapshot()),
            },
        }
    }

    pub fn collect_inputs(&self, out: &mut HashMap<usize, TextEdit>) {
        match self {
            PaneNode::Leaf { id, input, .. } => {
                out.insert(*id, input.clone());
            }
            PaneNode::Split { first, second, .. } => {
                first.collect_inputs(out);
                second.collect_inputs(out);
            }
        }
    }

    pub fn from_snapshot(snap: &PaneSnapshot, saved_inputs: &mut HashMap<usize, TextEdit>) -> Self {
        match snap {
            PaneSnapshot::Leaf { id, conv_id } => PaneNode::Leaf {
                id: *id,
                conv_id: conv_id.clone(),
                input: saved_inputs.remove(id).unwrap_or_else(|| TextEdit::new("")),
            },
            PaneSnapshot::Split { id, axis, ratio, first, second } => PaneNode::Split {
                id: *id,
                axis: *axis,
                ratio: *ratio,
                first: Box::new(Self::from_snapshot(first, saved_inputs)),
                second: Box::new(Self::from_snapshot(second, saved_inputs)),
            },
        }
    }

    pub fn prune_missing_convs(&mut self, is_valid: &impl Fn(&str) -> bool) {
        match self {
            PaneNode::Leaf { conv_id, .. } => {
                if let Some(cid) = conv_id.as_deref() {
                    if !is_valid(cid) {
                        *conv_id = None;
                    }
                }
            }
            PaneNode::Split { first, second, .. } => {
                first.prune_missing_convs(is_valid);
                second.prune_missing_convs(is_valid);
            }
        }
    }

    /// 返回给定会话数量对应的自动并行网格描述（供舰队编排条直观预览）。
    pub fn auto_grid_label(count: usize) -> String {
        match count {
            0 => String::new(),
            1 => "单窗格".into(),
            2 => "1×2 左右并行".into(),
            3 => "2+1 三窗格".into(),
            4 => "2×2 四宫格".into(),
            5 => "3+2 五窗格".into(),
            6 => "3×2 六宫格".into(),
            n => {
                let cols = (n as f32).sqrt().ceil() as usize;
                let rows = n.div_ceil(cols);
                format!("{cols}×{rows} ({n} 窗格)")
            }
        }
    }

    /// 按均衡行列矩阵将多个会话自动排布为递归分屏树（1→单格，2→左右，3→上2下1，4→2×2，5→上3下2，6→3×2…），
    /// 并尽量保留对应会话原有的输入框草稿。
    pub fn auto_grid(
        conv_ids: &[String],
        alloc_id: &mut impl FnMut() -> usize,
        saved_by_conv: &mut HashMap<String, TextEdit>,
    ) -> (Self, usize) {
        if conv_ids.is_empty() {
            let id = alloc_id();
            return (PaneNode::leaf(id, None), id);
        }
        let cols = (conv_ids.len() as f32).sqrt().ceil() as usize;
        let rows_count = conv_ids.len().div_ceil(cols);
        let base_per_row = conv_ids.len() / rows_count;
        let extra = conv_ids.len() % rows_count;

        let mut row_nodes: Vec<PaneNode> = Vec::with_capacity(rows_count);
        let mut first_leaf_id = 0usize;
        let mut cursor = 0usize;

        for r in 0..rows_count {
            let take = base_per_row + usize::from(r < extra);
            let slice = &conv_ids[cursor..cursor + take];
            cursor += take;
            let leaves: Vec<PaneNode> = slice
                .iter()
                .map(|cid| {
                    let lid = alloc_id();
                    if first_leaf_id == 0 {
                        first_leaf_id = lid;
                    }
                    PaneNode::Leaf {
                        id: lid,
                        conv_id: Some(cid.clone()),
                        input: saved_by_conv.remove(cid).unwrap_or_else(|| TextEdit::new("")),
                    }
                })
                .collect();
            row_nodes.push(Self::join_balanced(leaves, SplitAxis::Horizontal, alloc_id));
        }

        let root = Self::join_balanced(row_nodes, SplitAxis::Vertical, alloc_id);
        (root, first_leaf_id)
    }

    fn join_balanced(
        mut nodes: Vec<PaneNode>,
        axis: SplitAxis,
        alloc_id: &mut impl FnMut() -> usize,
    ) -> PaneNode {
        debug_assert!(!nodes.is_empty());
        if nodes.len() == 1 {
            return nodes.pop().unwrap();
        }
        let mid = nodes.len().div_ceil(2);
        let right = nodes.split_off(mid);
        let first = Self::join_balanced(nodes, axis, alloc_id);
        let second = Self::join_balanced(right, axis, alloc_id);
        PaneNode::Split {
            id: alloc_id(),
            axis,
            ratio: 0.5,
            first: Box::new(first),
            second: Box::new(second),
        }
    }

    /// 调整指定分割节点的切分比例（范围 0.15..=0.85），用于拖拽分割线自由排布。
    pub fn set_split_ratio(&mut self, split_id: usize, new_ratio: f32) -> bool {
        match self {
            PaneNode::Leaf { .. } => false,
            PaneNode::Split { id, ratio, first, second, .. } => {
                if *id == split_id {
                    *ratio = new_ratio.clamp(0.15, 0.85);
                    true
                } else {
                    first.set_split_ratio(split_id, new_ratio) || second.set_split_ratio(split_id, new_ratio)
                }
            }
        }
    }

    /// 查询指定分割节点当前的切分比例。
    pub fn split_ratio(&self, split_id: usize) -> Option<f32> {
        match self {
            PaneNode::Leaf { .. } => None,
            PaneNode::Split { id, ratio, first, second, .. } => {
                if *id == split_id {
                    Some(*ratio)
                } else {
                    first.split_ratio(split_id).or_else(|| second.split_ratio(split_id))
                }
            }
        }
    }

    /// 互换两个叶子窗格所承载的会话与草稿，用于自由调整窗格位置。
    pub fn swap_leaves(&mut self, a: usize, b: usize) -> bool {
        if a == b || !self.contains_pane(a) || !self.contains_pane(b) {
            return false;
        }
        let take = |target: usize, node: &mut PaneNode| -> Option<(Option<String>, TextEdit)> {
            fn inner(target: usize, node: &mut PaneNode) -> Option<(Option<String>, TextEdit)> {
                match node {
                    PaneNode::Leaf { id, conv_id, input } if *id == target => {
                        Some((conv_id.take(), std::mem::replace(input, TextEdit::new(""))))
                    }
                    PaneNode::Leaf { .. } => None,
                    PaneNode::Split { first, second, .. } => inner(target, first).or_else(|| inner(target, second)),
                }
            }
            inner(target, node)
        };
        let put = |target: usize, val: (Option<String>, TextEdit), node: &mut PaneNode| {
            fn inner(target: usize, val: (Option<String>, TextEdit), node: &mut PaneNode) -> Option<(Option<String>, TextEdit)> {
                match node {
                    PaneNode::Leaf { id, conv_id, input } if *id == target => {
                        *conv_id = val.0;
                        *input = val.1;
                        None
                    }
                    PaneNode::Leaf { .. } => Some(val),
                    PaneNode::Split { first, second, .. } => match inner(target, val, first) {
                        None => None,
                        Some(v) => inner(target, v, second),
                    },
                }
            }
            let _ = inner(target, val, node);
        };
        let Some(va) = take(a, self) else { return false };
        let Some(vb) = take(b, self) else {
            put(a, va, self);
            return false;
        };
        put(a, vb, self);
        put(b, va, self);
        true
    }

    /// 列出树中所有叶子窗格的 `(pane_id, conv_id)`，保持从左到右、从上到下的阅读顺序。
    pub fn collect_leaves(&self, out: &mut Vec<(usize, Option<String>)>) {
        match self {
            PaneNode::Leaf { id, conv_id, .. } => out.push((*id, conv_id.clone())),
            PaneNode::Split { first, second, .. } => {
                first.collect_leaves(out);
                second.collect_leaves(out);
            }
        }
    }

    /// 指挥官主从舰桥排布：左侧固定 38% 宽度放置总控指挥官，右侧 62% 自动按均衡网格铺开全部 Worker 窗格。
    pub fn commander_bridge(
        commander_conv_id: &str,
        worker_conv_ids: &[String],
        alloc_id: &mut impl FnMut() -> usize,
        saved_by_conv: &mut HashMap<String, TextEdit>,
    ) -> (Self, usize) {
        let cmd_leaf_id = alloc_id();
        let cmd_leaf = PaneNode::Leaf {
            id: cmd_leaf_id,
            conv_id: Some(commander_conv_id.to_string()),
            input: saved_by_conv
                .remove(commander_conv_id)
                .unwrap_or_else(|| TextEdit::new("")),
        };
        if worker_conv_ids.is_empty() {
            return (cmd_leaf, cmd_leaf_id);
        }
        let (workers_root, _first_worker) = Self::auto_grid(worker_conv_ids, alloc_id, saved_by_conv);
        let root = PaneNode::Split {
            id: alloc_id(),
            axis: SplitAxis::Horizontal,
            ratio: 0.38,
            first: Box::new(cmd_leaf),
            second: Box::new(workers_root),
        };
        (root, cmd_leaf_id)
    }

    pub fn collect_inputs_by_conv(&self, out: &mut HashMap<String, TextEdit>) {
        match self {
            PaneNode::Leaf { conv_id, input, .. } => {
                if let Some(cid) = conv_id {
                    if !input.text.is_empty() {
                        out.insert(cid.clone(), input.clone());
                    }
                }
            }
            PaneNode::Split { first, second, .. } => {
                first.collect_inputs_by_conv(out);
                second.collect_inputs_by_conv(out);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recursive_split_and_close_preserve_tree_integrity() {
        let mut root = PaneNode::leaf(1, Some("c1".into()));
        assert_eq!(root.leaf_count(), 1);

        assert!(root.split_leaf(1, SplitAxis::Horizontal, 2, 3, Some("c2".into())));
        assert_eq!(root.leaf_count(), 2);

        assert!(root.split_leaf(3, SplitAxis::Vertical, 4, 5, Some("c3".into())));
        assert_eq!(root.leaf_count(), 3);
        assert_eq!(root.find_pane_with_conv("c3"), Some(5));

        root = root.close_leaf(3).unwrap();
        assert_eq!(root.leaf_count(), 2);
        assert_eq!(root.conv_of_pane(5), Some("c3"));

        root = root.close_leaf(1).unwrap();
        assert_eq!(root.leaf_count(), 1);
        assert!(root.close_leaf(5).is_none());
    }

    #[test]
    fn snapshot_roundtrip_preserves_inputs_and_prunes_closed_convs() {
        let mut root = PaneNode::leaf(1, Some("c1".into()));
        assert!(root.split_leaf(1, SplitAxis::Horizontal, 2, 3, Some("c2".into())));
        *root.leaf_input_mut(1).unwrap() = TextEdit::new("draft-1");

        let snap = root.snapshot();
        let mut saved = HashMap::new();
        root.collect_inputs(&mut saved);

        let mut restored = PaneNode::from_snapshot(&snap, &mut saved);
        assert_eq!(restored.snapshot(), snap);
        assert_eq!(restored.leaf_input_mut(1).unwrap().text, "draft-1");
        assert_eq!(restored.leaf_input_mut(3).unwrap().text, "");

        restored.prune_missing_convs(&|cid| cid == "c1");
        assert_eq!(restored.conv_of_pane(1), Some("c1"));
        assert_eq!(restored.conv_of_pane(3), None);
    }

    #[test]
    fn auto_grid_layouts_all_selected_conversations_and_keeps_drafts() {
        for n in 1..=6 {
            let ids: Vec<String> = (1..=n).map(|i| format!("c{i}")).collect();
            let mut next_id = 10usize;
            let mut alloc = || {
                let id = next_id;
                next_id += 1;
                id
            };
            let mut drafts = HashMap::new();
            drafts.insert("c1".into(), TextEdit::new("hello-c1"));
            let (mut root, focus) = PaneNode::auto_grid(&ids, &mut alloc, &mut drafts);
            assert_eq!(root.leaf_count(), n);
            assert!(root.contains_pane(focus));
            assert_eq!(root.conv_of_pane(focus), Some("c1"));
            assert_eq!(root.leaf_input_mut(focus).unwrap().text, "hello-c1");
            for cid in &ids {
                assert!(root.find_pane_with_conv(cid).is_some(), "missing {cid} in {n}-pane grid");
            }
        }
    }

    #[test]
    fn split_ratio_swap_and_commander_bridge_work() {
        let mut next_id = 100usize;
        let mut alloc = || {
            let id = next_id;
            next_id += 1;
            id
        };
        let mut drafts = HashMap::new();
        drafts.insert("cmd".into(), TextEdit::new("boss"));
        let workers = vec!["w1".into(), "w2".into(), "w3".into()];
        let (mut root, cmd_pane) = PaneNode::commander_bridge("cmd", &workers, &mut alloc, &mut drafts);
        assert_eq!(root.leaf_count(), 4);
        assert_eq!(root.conv_of_pane(cmd_pane), Some("cmd"));
        assert_eq!(root.leaf_input_mut(cmd_pane).unwrap().text, "boss");
        if let PaneNode::Split { id, ratio, .. } = &root {
            assert!((*ratio - 0.38).abs() < 0.01);
            let sid = *id;
            assert!(root.set_split_ratio(sid, 0.55));
            assert!((root.split_ratio(sid).unwrap() - 0.55).abs() < 0.001);
            // 超界自动限幅
            assert!(root.set_split_ratio(sid, 0.99));
            assert!((root.split_ratio(sid).unwrap() - 0.85).abs() < 0.001);
        } else {
            panic!("expected split root");
        }
        let w1_pane = root.find_pane_with_conv("w1").unwrap();
        assert!(root.swap_leaves(cmd_pane, w1_pane));
        assert_eq!(root.conv_of_pane(cmd_pane), Some("w1"));
        assert_eq!(root.conv_of_pane(w1_pane), Some("cmd"));
    }
}
