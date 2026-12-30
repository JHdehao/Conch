import SwiftUI

/// A chat transcript's scroll view, shared by the assistant and AI coding.
/// - Opens at the latest message at once, instead of sliding down a long history.
/// - Follows new messages only while you're at the bottom; scroll up to read and it
///   stays put (a dot on the ↓ button says something new arrived).
/// - Faint jump buttons appear when they'd help: ↓ whenever you're away from the end,
///   ↑ for a moment while you scroll back far from the start. Long jumps fade out,
///   land, and fade back in rather than dragging through everything in between.
struct ChatScrollView<Tail: Equatable, Identity: Equatable, Content: View>: View {
    /// Changes when the transcript grows or its last row changes (streaming text too).
    let tail: Tail
    /// Changes when a different conversation is shown (or its history finishes loading).
    let identity: Identity
    /// True while a turn is in progress. Sending starts one, which brings the view back
    /// to the bottom to follow the reply, wherever it had been scrolled.
    let busy: Bool
    /// Search results: scrolls to a row on request. A new token is a new jump, even to
    /// the same row (next match and the one before are often the same text).
    var focus: ChatJump? = nil
    @ViewBuilder var content: Content

    @State private var position = ScrollPosition()
    @State private var metrics = Metrics()
    /// Whether new content should keep the view at the bottom. Only the user's own
    /// scrolling changes it, so content growing never unsticks it.
    @State private var following = true
    @State private var unseen = false
    @State private var showingTop = false
    @State private var userScrolling = false
    @State private var hideTop: Task<Void, Never>?
    @State private var scrollTask: Task<Void, Never>?
    /// A veil in the canvas color over the list during a long jump. The list itself
    /// stays visible underneath: a transparent lazy stack skips building the rows at
    /// the new spot and stays blank until the next scroll.
    @State private var veiled = false
    @CurrentTheme private var theme

    private static var topID: String { "chat-scroll-top" }
    private static var bottomID: String { "chat-scroll-bottom" }

    struct Metrics: Equatable {
        var fromTop: CGFloat = 0
        /// Negative while the list is pulled past its end (or overshot after content shrinks).
        var fromBottom: CGFloat = 0
        var viewport: CGFloat = 1
        var contentHeight: CGFloat = 0

        var isScrollable: Bool { contentHeight > viewport + 1 }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Anchors at both ends: jumping to a view lands exactly, where jumping to an
                // offset would trust the estimated heights of rows never laid out.
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.topID)
                    content
                    Color.clear.frame(height: 1).id(Self.bottomID)
                }
            }
            .overlay {
                theme.chrome.canvasColor
                    .opacity(veiled ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .scrollPosition($position)
            // With an exact-height VStack, native bottom anchoring starts at the exact bottom
            // and keeps it anchored atomically across keyboard / composer / card resizes.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onScrollGeometryChange(for: Metrics.self) { geometry in
                // Use visibleRect directly so nav-bar top insets and keyboard/safe-area insets
                // never skew offset arithmetic or push the scroll position past the real bottom.
                let visible = max(geometry.visibleRect.height, 1)
                let contentH = geometry.contentSize.height
                let fromTop = max(geometry.visibleRect.minY, 0)
                let fromBottom = contentH - geometry.visibleRect.maxY
                return Metrics(fromTop: fromTop,
                               fromBottom: fromBottom,
                               viewport: visible,
                               contentHeight: contentH)
            } action: { old, new in
                metrics = new
                if userScrolling {
                    // 用户拖拽/惯性滚动期间立刻按当前位置更新跟随状态，不等 .idle。
                    following = !new.isScrollable || new.fromBottom < 60
                } else {
                    // Content shrank (activity row collapsed, working indicator disappeared) leaving
                    // visibleRect past the real end of content: snap back using edge anchors.
                    if new.fromBottom < -1, new.fromTop > 1 {
                        position.scrollTo(edge: new.isScrollable ? .bottom : .top)
                    } else if following, new.isScrollable,
                              old.contentHeight > 0, new.contentHeight > old.contentHeight + 1,
                              new.fromBottom > 1 {
                        position.scrollTo(edge: .bottom)
                    }
                }
                if new.fromBottom < 24 { unseen = false }
                // Heading back up through a long history: offer the way to the start.
                if userScrolling, new.fromTop < old.fromTop - 1, new.fromTop > new.viewport * 2 { reveal() }
            }
            .onScrollPhaseChange { old, phase in
                userScrolling = phase == .interacting || phase == .decelerating
                if phase == .interacting {
                    following = false
                } else if phase == .idle, old == .interacting || old == .decelerating {
                    following = !metrics.isScrollable || metrics.fromBottom < 60
                }
            }
            .onChange(of: busy) {
                guard busy else { return }
                cancelScrollTask()
                following = true
                unseen = false
                if metrics.isScrollable || metrics.fromBottom > 1 {
                    position.scrollTo(edge: .bottom)
                }
            }
            .onChange(of: tail) {
                if following {
                    if !metrics.isScrollable, metrics.fromBottom <= 1 {
                        if metrics.fromTop > 1 { position.scrollTo(edge: .top) }
                        return
                    }
                    cancelScrollTask()
                    // Single non-conflicting scroll source: edge anchor via ScrollPosition avoids
                    // overlapping ScrollViewProxy animations colliding with size-change anchoring.
                    position.scrollTo(edge: .bottom)
                } else {
                    unseen = true
                }
            }
            .onChange(of: focus) { _, jump in
                guard let jump else { return }
                cancelScrollTask()
                following = false
                unseen = false
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(jump.id, anchor: .center) }
            }
            .onChange(of: identity) {
                cancelScrollTask()
                following = true
                unseen = false
                Task { await land(.bottom, proxy) }
            }
            .task {
                await land(.bottom, proxy)
            }
            .overlay(alignment: .bottomTrailing) { jumpButtons(proxy) }
            .animation(.snappy(duration: 0.25), value: showsBottom)
            .animation(.snappy(duration: 0.25), value: showingTop)
        }
    }

    private var showsBottom: Bool { !following && metrics.fromBottom > metrics.viewport * 0.6 }

    /// Two fixed slots, ↑ above ↓, so one appearing never moves the other under a finger.
    private func jumpButtons(_ proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 10) {
            JumpButton(symbol: "chevron.up", dot: false, help: String(localized: "回到最前面")) { jump(to: .top, proxy) }
                .visible(showingTop && metrics.fromTop > metrics.viewport)
            JumpButton(symbol: "chevron.down", dot: unseen, help: String(localized: "回到最新")) { jump(to: .bottom, proxy) }
                .visible(showsBottom)
        }
        .padding(.trailing, 14)
        .padding(.bottom, 12)
    }

    /// ↑ shows while scrolling back up, far from the start, and fades a few seconds
    /// after the scrolling stops.
    private func reveal() {
        showingTop = true
        hideTop?.cancel()
        hideTop = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            showingTop = false
        }
    }

    private func cancelScrollTask() {
        scrollTask?.cancel()
        scrollTask = nil
        if veiled {
            withAnimation(.easeOut(duration: 0.22)) { veiled = false }
        }
    }

    private func jump(to edge: Edge, _ proxy: ScrollViewProxy) {
        cancelScrollTask()
        let distance = edge == .top ? metrics.fromTop : metrics.fromBottom
        following = edge == .bottom
        if edge == .bottom { unseen = false }
        if edge == .top { showingTop = false }
        // Near: a real scroll. Far: fade, land, fade in — scrolling past hundreds of
        // rows would build every one of them on the way and take a while to settle.
        guard distance > metrics.viewport * 2.5 else {
            withAnimation(.smooth(duration: 0.35)) {
                proxy.scrollTo(edge == .top ? Self.topID : Self.bottomID, anchor: edge == .top ? .top : .bottom)
            }
            return
        }
        scrollTask = Task {
            withAnimation(.easeIn(duration: 0.1)) { veiled = true }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard !Task.isCancelled else { return }
            await land(edge, proxy)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) { veiled = false }
            scrollTask = nil
        }
    }

    /// Puts the list exactly at one end. Rows near the landing spot get their real
    /// heights only once laid out, so check and go again until it holds.
    private func land(_ edge: Edge, _ proxy: ScrollViewProxy) async {
        guard !Task.isCancelled else { return }
        // A list that just appeared hasn't reported its geometry yet; wait for real viewport.
        for _ in 0..<15 where metrics.viewport <= 1 {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard !Task.isCancelled else { return }
        guard metrics.isScrollable else {
            if metrics.fromTop > 1 { position.scrollTo(edge: .top) }
            return
        }
        for _ in 0..<5 {
            guard !Task.isCancelled else { return }
            proxy.scrollTo(edge == .top ? Self.topID : Self.bottomID, anchor: edge == .top ? .top : .bottom)
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled else { return }
            if !metrics.isScrollable { return }
            let off = edge == .top ? metrics.fromTop : metrics.fromBottom
            if abs(off) < 2 { break }
        }
        guard !Task.isCancelled else { return }
        if metrics.isScrollable {
            let off = edge == .top ? metrics.fromTop : metrics.fromBottom
            if abs(off) >= 2 {
                position.scrollTo(edge: edge)
            }
        }
    }
}

private extension View {
    /// Shown or hidden in place, keeping its slot.
    func visible(_ shown: Bool) -> some View {
        opacity(shown ? 1 : 0)
            .scaleEffect(shown ? 1 : 0.6)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
    }
}

/// A small, quiet round button over the transcript.
private struct JumpButton: View {
    let symbol: String
    let dot: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(PressableStyle())
        .modifier(GlassCapsule())
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        .overlay(alignment: .topTrailing) {
            if dot {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 9, height: 9)
                    .offset(x: 1, y: -1)
            }
        }
        .help(help)
        .accessibilityLabel(help)
    }
}


/// A request to scroll the transcript to a row (in-conversation search).
struct ChatJump: Equatable {
    var id: String
    var token: Int
}
