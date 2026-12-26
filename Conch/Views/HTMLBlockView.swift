import SwiftUI
import WebKit

/// 消息里整段裸 HTML 时，在气泡内用 WebView 直接渲染成页面，而不是当文本显示。
///
/// 页面跑在一个隔离的离线 WebView 里：不允许外链资源、不允许导航、不落盘（非持久数据仓），
/// 高度由页面自己测出来回传，气泡跟着长。超过 `maxHeight` 的页面改为气泡内滚动。
/// 点击右上角按钮可进入全屏交互预览（启用触摸手势）。
struct HTMLBlock: View {
    let html: String

    @ObserveHotReload var hotReload  // 热重载：换入新代码后重算 body（HotReload.swift）
    @State private var height: CGFloat
    @State private var showingFullScreen = false

    /// 再高的页面就在气泡内滚动，避免把对话顶出去。
    static let maxHeight: CGFloat = 2400

    init(html: String) {
        self.html = html
        // 含全屏视口单位或 Canvas/完整文档的页面，若初始给 1pt 会导致 100vh 塌缩与绝对定位重叠。
        let lower = html.lowercased()
        let viewportBased = lower.contains("100vh") || lower.contains("100dvh")
            || lower.contains("<canvas") || lower.contains("<!doctype") || lower.contains("<html")
        _height = State(initialValue: viewportBased ? 320 : 1)
    }

    var body: some View {
        HTMLWebView(html: html, height: $height, maxHeight: Self.maxHeight)
            .frame(height: min(max(height, 1), Self.maxHeight))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
            .overlay(alignment: .topTrailing) {
                Button {
                    showingFullScreen = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 28, height: 28)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("全屏查看")
                .padding(8)
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $showingFullScreen) {
                FullScreenHTMLSheet(title: "HTML 预览", content: .inlineHTML(html))
            }
            #else
            .sheet(isPresented: $showingFullScreen) {
                FullScreenHTMLSheet(title: "HTML 预览", content: .inlineHTML(html))
            }
            #endif
            .hotReloadable()
    }
}

/// 通过 `[[conch-html:/绝对路径.html]]` 指向的完整 HTML 页面卡片。
/// 通过 SFTP 按需拉取原文件（不占对话 token、不受 512 KB 限制），
/// 气泡内固定高度实时预览，轻点或点右上角进入全屏可交互 WebView（支持触摸拖动/缩放与外链 CDN/importmap）。
struct InlineHTMLCard: View {
    enum Source {
        case localFile(URL)
        case remote(Attachment, download: (Attachment) async throws -> URL)
    }

    let source: Source
    var height: CGFloat = 280

    @Environment(\.colorScheme) private var colorScheme
    @State private var localURL: URL?
    @State private var loading = true
    @State private var error: String?
    @State private var reloadToken = 0
    @State private var showingFullScreen = false

    init(fileURL: URL, height: CGFloat = 280) {
        self.source = .localFile(fileURL)
        self.height = height
    }

    init(attachment: Attachment, height: CGFloat = 280, download: @escaping (Attachment) async throws -> URL) {
        self.source = .remote(attachment, download: download)
        self.height = height
    }

    static func isHTMLFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "html" || ext == "htm"
    }

    private var title: String {
        switch source {
        case .localFile(let url):
            return url.lastPathComponent
        case .remote(let attachment, _):
            return attachment.name
        }
    }

    private var taskID: String {
        switch source {
        case .localFile(let url):
            return "file:\(url.path)"
        case .remote(let attachment, _):
            return "remote:\(attachment.id.uuidString)"
        }
    }

    var body: some View {
        ZStack {
            if let localURL {
                InteractiveHTMLWebView(
                    content: .fileURL(localURL),
                    interactive: false,
                    allowNetwork: true,
                    reloadToken: reloadToken
                )
                // 轻点卡片任意区域进入全屏交互，避免卡片内手势和聊天列表滚动打架。
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { showingFullScreen = true }
            } else if loading {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载 \(title)…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "doc.richtext")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(error ?? "无法加载 HTML 页面")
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
        .background(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 1)
        )
        .overlay(alignment: .topTrailing) {
            if localURL != nil {
                HStack(spacing: 6) {
                    overlayButton(systemName: "arrow.clockwise", label: "刷新") {
                        Task { await refresh() }
                    }
                    overlayButton(systemName: "arrow.up.left.and.arrow.down.right", label: "全屏查看") {
                        showingFullScreen = true
                    }
                }
                .padding(10)
            }
        }
        .overlay(alignment: .bottomLeading) {
            HStack(spacing: 5) {
                Image(systemName: "globe")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
            .padding(10)
            .allowsHitTesting(false)
        }
        .task(id: taskID) { await load(forceRedownload: false) }
        #if os(iOS)
        .fullScreenCover(isPresented: $showingFullScreen) {
            if let localURL {
                FullScreenHTMLSheet(title: title, content: .fileURL(localURL)) {
                    await refresh()
                }
            }
        }
        #else
        .sheet(isPresented: $showingFullScreen) {
            if let localURL {
                FullScreenHTMLSheet(title: title, content: .fileURL(localURL)) {
                    await refresh()
                }
            }
        }
        #endif
    }

    private func overlayButton(systemName: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func refresh() async {
        await load(forceRedownload: true)
        reloadToken += 1
    }

    private func load(forceRedownload: Bool) async {
        loading = localURL == nil
        error = nil
        switch source {
        case .localFile(let url):
            if FileManager.default.fileExists(atPath: url.path) {
                localURL = url
            } else {
                error = "找不到文件：\(url.lastPathComponent)"
            }
        case .remote(let attachment, let download):
            if forceRedownload, let cached = localURL {
                try? FileManager.default.removeItem(at: cached)
            }
            do {
                let url = try await download(attachment)
                localURL = url
            } catch {
                self.error = error.localizedDescription
            }
        }
        loading = false
    }
}

/// 全屏可交互 HTML 预览弹层（同时服务 `InlineHTMLCard` 与裸 `HTMLBlock`）。
private struct FullScreenHTMLSheet: View {
    let title: String
    let content: InteractiveHTMLWebView.Content
    var onRefresh: (() async -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = 0

    var body: some View {
        NavigationStack {
            InteractiveHTMLWebView(
                content: content,
                interactive: true,
                allowNetwork: content.allowsNetwork,
                reloadToken: reloadToken
            )
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task {
                            await onRefresh?()
                            reloadToken += 1
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
                #else
                ToolbarItem(placement: .automatic) {
                    Button {
                        Task {
                            await onRefresh?()
                            reloadToken += 1
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
                #endif
            }
        }
    }
}

/// 通用 WebView：支持本地 `.html` 文件（可联网加载 CDN/importmap）和裸 HTML 字符串（离线沙箱），
/// 以及预览态（禁用手势让外层列表滚）与全屏态（开启完整触摸交互）。
#if os(macOS)
private struct InteractiveHTMLWebView: NSViewRepresentable {
    enum Content: Equatable {
        case fileURL(URL)
        case inlineHTML(String)

        var allowsNetwork: Bool {
            switch self {
            case .fileURL: return true
            case .inlineHTML: return false
            }
        }
    }

    let content: Content
    let interactive: Bool
    let allowNetwork: Bool
    let reloadToken: Int

    func makeCoordinator() -> InteractiveHTMLCoordinator { InteractiveHTMLCoordinator(allowNetwork: allowNetwork) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        context.coordinator.webView = webView
        context.coordinator.load(content, token: reloadToken)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.loadIfNeeded(content, token: reloadToken)
    }
}
#else
private struct InteractiveHTMLWebView: UIViewRepresentable {
    enum Content: Equatable {
        case fileURL(URL)
        case inlineHTML(String)

        var allowsNetwork: Bool {
            switch self {
            case .fileURL: return true
            case .inlineHTML: return false
            }
        }
    }

    let content: Content
    let interactive: Bool
    let allowNetwork: Bool
    let reloadToken: Int

    func makeCoordinator() -> InteractiveHTMLCoordinator { InteractiveHTMLCoordinator(allowNetwork: allowNetwork) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.allowsInlineMediaPlayback = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isUserInteractionEnabled = interactive
        webView.scrollView.isScrollEnabled = interactive
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        context.coordinator.webView = webView
        context.coordinator.load(content, token: reloadToken)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.isUserInteractionEnabled = interactive
        webView.scrollView.isScrollEnabled = interactive
        context.coordinator.loadIfNeeded(content, token: reloadToken)
    }
}
#endif

private final class InteractiveHTMLCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    let allowNetwork: Bool
    private var loadedContent: InteractiveHTMLWebView.Content?
    private var loadedToken: Int = -1
    weak var webView: WKWebView?

    init(allowNetwork: Bool) {
        self.allowNetwork = allowNetwork
    }

    func load(_ content: InteractiveHTMLWebView.Content, token: Int) {
        loadedContent = content
        loadedToken = token
        guard let webView else { return }
        switch content {
        case .fileURL(let url):
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        case .inlineHTML(let html):
            webView.loadHTMLString(HTMLWebView.Coordinator.prepare(html), baseURL: nil)
        }
    }

    func loadIfNeeded(_ content: InteractiveHTMLWebView.Content, token: Int) {
        guard content != loadedContent || token != loadedToken else { return }
        load(content, token: token)
    }

    @MainActor
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        if navigationAction.navigationType == .other {
            if url == nil || url?.scheme == "about" || url?.isFileURL == true {
                decisionHandler(.allow)
                return
            }
            if allowNetwork, navigationAction.targetFrame?.isMainFrame == false {
                decisionHandler(.allow)
                return
            }
        }
        decisionHandler(.cancel)
    }

    @MainActor
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }
}

private struct HTMLWebView {
    let html: String
    @Binding var height: CGFloat
    let maxHeight: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(height: $height, maxHeight: maxHeight) }

    fileprivate func makeWebView(coordinator: Coordinator) -> WKWebView {
        let controller = WKUserContentController()
        controller.add(WeakScriptHandler(coordinator), name: Coordinator.heightEvent)
        controller.addUserScript(WKUserScript(
            source: Coordinator.measureScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: configuration)
        #if os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        #else
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // 只读展示：默认不接手势，拖动/缩放手势留给外面的聊天列表。
        webView.isUserInteractionEnabled = false
        #endif
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator

        coordinator.webView = webView
        coordinator.load(html)
        return webView
    }
}

#if os(macOS)
extension HTMLWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
    func updateNSView(_ webView: WKWebView, context: Context) { context.coordinator.loadIfNeeded(html) }
}
#else
extension HTMLWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(coordinator: context.coordinator) }
    func updateUIView(_ webView: WKWebView, context: Context) { context.coordinator.loadIfNeeded(html) }
}
#endif

private extension HTMLWebView {
}

/// 高度回传的目标；持有弱引用，避免 script handler 与 web view 互相拖住。
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var coordinator: HTMLWebView.Coordinator?

    init(_ coordinator: HTMLWebView.Coordinator) {
        self.coordinator = coordinator
    }

    @MainActor
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        coordinator?.receive(height: message.body)
    }
}

extension HTMLWebView {
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        static let heightEvent = "conchHTMLHeight"

        /// 页面内的高度上报脚本：首次渲染、字体落定和后续尺寸变化都会报一次。
        static var measureScript: String {
            """
            (function () {
              if (window.__conchMeasure) return;
              window.__conchMeasure = true;
              var last = -1, timer = 0;
              function report() {
                var h = 0;
                if (document.body) h = Math.max(h, document.body.scrollHeight);
                if (document.documentElement) h = Math.max(h, document.documentElement.scrollHeight);
                if (h === last) return;
                last = h;
                try { window.webkit.messageHandlers.\(heightEvent).postMessage(h); } catch (e) {}
              }
              function schedule() {
                clearTimeout(timer);
                timer = setTimeout(report, 80);
              }
              report();
              window.addEventListener('load', report);
              document.addEventListener('DOMContentLoaded', schedule);
              try { new ResizeObserver(schedule).observe(document.documentElement); } catch (e) {}
              try {
                new MutationObserver(schedule).observe(document.documentElement,
                  { subtree: true, childList: true, characterData: true, attributes: true });
              } catch (e) {}
              setTimeout(report, 120); setTimeout(report, 400); setTimeout(report, 1200);
            })();
            """
        }

        private let height: Binding<CGFloat>
        private let maxHeight: CGFloat
        private var loadedHTML: String?
        private var flushTask: DispatchWorkItem?

        weak var webView: WKWebView?

        init(height: Binding<CGFloat>, maxHeight: CGFloat) {
            self.height = height
            self.maxHeight = maxHeight
        }

        func load(_ html: String) {
            loadedHTML = html
            webView?.loadHTMLString(Self.prepare(html), baseURL: nil)
        }

        func loadIfNeeded(_ html: String) {
            guard html != loadedHTML else { return }
            load(html)
        }

        // MARK: 高度

        func receive(height body: Any) {
            guard let value = (body as? NSNumber)?.doubleValue else { return }
            let raw = CGFloat(value)
            // 页面里的动画会连续改尺寸：攒一小会儿再统一应用，别每帧都重排聊天。
            flushTask?.cancel()
            let task = DispatchWorkItem { [weak self] in self?.apply(raw) }
            flushTask = task
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: task)
        }

        private func apply(_ raw: CGFloat) {
            let clamped = min(max(raw.rounded(.up), 1), maxHeight)
            #if os(iOS)
            // 超高页面改为气泡内滚动，那时才允许页面自己接手势。
            let tall = raw > maxHeight + 1
            webView?.scrollView.isScrollEnabled = tall
            webView?.isUserInteractionEnabled = tall
            #endif
            guard abs(clamped - height.wrappedValue) > 0.5 else { return }
            height.wrappedValue = clamped
        }

        // MARK: 沙箱

        /// 只放行最初的 loadHTMLString（about:blank）；链接、重定向、window.open 一律拦下。
        @MainActor
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url
            if navigationAction.navigationType == .other,
               url == nil || url?.scheme == "about" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        @MainActor
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            nil
        }

        /// 给页面补上 CSP、视口和透明背景：外链资源与网络请求全部禁用，
        /// 内联样式和内联脚本（图表、动画）保留。
        static func prepare(_ html: String) -> String {
            let head = """
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data: blob:; media-src data: blob:; style-src 'unsafe-inline'; font-src data:; script-src 'unsafe-inline'; connect-src 'none'; form-action 'none'; base-uri 'none'">
            <style>:root{color-scheme:light dark;-webkit-text-size-adjust:100%}html,body{margin:0;background:transparent}</style>
            """
            if let headTag = html.range(of: "<head", options: .caseInsensitive),
               let openEnd = html[headTag.lowerBound...].firstIndex(of: ">") {
                let insertAt = html.index(after: openEnd)
                return String(html[..<insertAt]) + head + String(html[insertAt...])
            }
            if let htmlTag = html.range(of: "<html", options: .caseInsensitive),
               let openEnd = html[htmlTag.lowerBound...].firstIndex(of: ">") {
                let insertAt = html.index(after: openEnd)
                return String(html[..<insertAt]) + "<head>" + head + "</head>" + String(html[insertAt...])
            }
            return head + html
        }
    }
}
