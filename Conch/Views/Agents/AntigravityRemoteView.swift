import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#endif

/// 持久化 Antigravity 官方 Remote Control 的 WebView 实例，
/// 在 Conch 内切走再返回时保持登录态与当前会话页面，不重复刷新。
@MainActor
final class AntigravityRemoteStore {
    static let shared = AntigravityRemoteStore()
    static let homeURL = URL(string: "https://antigravity.google.com")!

    let page = BrowserPage()
    private var hasLoaded = false

    private init() {
        #if os(iOS)
        let bg = UIColor(red: 0.055, green: 0.055, blue: 0.063, alpha: 1)
        page.webView.isOpaque = false
        page.webView.backgroundColor = bg
        page.webView.scrollView.backgroundColor = bg
        #endif
    }

    func loadIfNeeded() {
        guard !hasLoaded || page.isBlank else { return }
        hasLoaded = true
        page.load(Self.homeURL)
    }

    func goHome() {
        hasLoaded = true
        page.load(Self.homeURL)
    }
}

/// 沉浸全屏 Antigravity 官方 Remote Control 容器：
/// 隐藏原生导航栏与底栏，网页顶栏直接紧贴状态栏，右下侧边缘提供可拖动的半透明极简悬浮菜单。
struct AntigravityRemoteView: View {
    @ObserveHotReload var hotReload
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var handleOffsetY: CGFloat = 0
    @GestureState private var dragDeltaY: CGFloat = 0

    private let store = AntigravityRemoteStore.shared
    private var page: BrowserPage { store.page }
    private static let backdrop = Color(red: 0.055, green: 0.055, blue: 0.063)

    var body: some View {
        ZStack(alignment: .top) {
            Self.backdrop.ignoresSafeArea()

            WebViewHost(webView: page.webView)
                .ignoresSafeArea(.container, edges: .bottom)

            if page.isLoading {
                ProgressView(value: page.progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .scaleEffect(x: 1, y: 0.5, anchor: .top)
            }
        }
        .overlay(alignment: .top) {
            if let problem = page.problem {
                ProblemBanner(message: problem) { page.reload() }
                    .padding(10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay {
            if let dialog = page.dialog {
                DialogCard(dialog: dialog, host: page.url?.host() ?? "") { accept, text in
                    page.answerDialog(accept: accept, text: text)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.18))
                .transition(.opacity)
            }
        }
        .overlay(alignment: .trailing) {
            floatingHandle
                .offset(y: handleOffsetY + dragDeltaY)
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .updating($dragDeltaY) { value, state, _ in
                            state = value.translation.height
                        }
                        .onEnded { value in
                            handleOffsetY = min(max(handleOffsetY + value.translation.height, -220), 220)
                        }
                )
                .padding(.trailing, 8)
        }
        .animation(.snappy(duration: 0.25), value: page.dialog?.id)
        .animation(.snappy(duration: 0.25), value: page.problem)
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .preferredColorScheme(.dark)
        #endif
        .onAppear {
            store.loadIfNeeded()
        }
        .hotReloadable()
    }

    /// 贴边半透明极简悬浮菜单（不占用顶栏高度、不遮挡网页顶部控件与底部输入框，可上下拖动）。
    private var floatingHandle: some View {
        Menu {
            Button { dismiss() } label: {
                Label("返回 Conch", systemImage: "chevron.backward")
            }

            Divider()

            Button { page.reloadOrStop() } label: {
                Label(page.isLoading ? "停止" : "刷新", systemImage: page.isLoading ? "xmark" : "arrow.clockwise")
            }

            Button { page.goBack() } label: {
                Label("后退", systemImage: "arrow.left")
            }
            .disabled(!page.canGoBack)

            Button { store.goHome() } label: {
                Label("回到 Remote Control 主页", systemImage: "house")
            }

            Divider()

            Button {
                openURL(page.url ?? AntigravityRemoteStore.homeURL)
            } label: {
                Label("在浏览器中打开", systemImage: "safari")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 34, height: 34)
                .background(.ultraThinMaterial, in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.18), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
        }
        .opacity(0.6)
        .accessibilityLabel("Antigravity 远程菜单")
    }
}

/// 弹窗形态的 Antigravity Remote Control（从会话冲突横幅或顶栏菜单呼出，关闭即回原对话）。
struct AntigravityRemoteSheet: View {
    var body: some View {
        AntigravityRemoteView()
            #if os(iOS)
            .interactiveDismissDisabled()
            #endif
    }
}
