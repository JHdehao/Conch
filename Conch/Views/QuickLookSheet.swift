import QuickLook
import SwiftUI

/// 全屏预览一个本地文件。
///
/// iOS 上不用 `.quickLookPreview(_:)`：它关闭后不清空绑定，输入法开着时键盘一升起、
/// 列表重建就会拿旧 URL 再弹一次，图片关不掉。改由 fullScreenCover 管呈现，关闭即清空状态。
extension View {
    func conchQuickLook(_ url: Binding<URL?>) -> some View {
        #if os(iOS)
        fullScreenCover(item: Binding(
            get: { url.wrappedValue.map(PreviewItem.init) },
            set: { url.wrappedValue = $0?.url }
        )) { item in
            QuickLookSheet(url: item.url)
        }
        #else
        quickLookPreview(url)
        #endif
    }
}

#if os(iOS)
private struct PreviewItem: Identifiable {
    let url: URL
    var id: URL { url }
}

/// QuickLook 自带的 Done 在 fullScreenCover 里关不掉 cover，所以自己叠一个关闭按钮；
/// 系统的关闭回调（下滑/退出全屏）也接到同一个 dismiss 上。
private struct QuickLookSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            QuickLookController(url: url, onDismiss: { dismiss() })
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.5))
                    // 点击区域放大到 44pt 以上，别让 30pt 的图标成为唯一命中区。
                    .padding(16)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
            // 布局留在安全区内（cover 不再整体 ignoresSafeArea），距离刘海/灵动岛再让出 8pt。
            .padding(.top, 8)
            .padding(.trailing, 4)
        }
        .background(Color.black.ignoresSafeArea())
    }
}

private struct QuickLookController: UIViewControllerRepresentable {
    let url: URL
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        // 单击大图关闭；双击留给 QuickLook 自己缩放，所以单击等双击失败再关。
        let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        single.cancelsTouchesInView = false
        single.delegate = context.coordinator
        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap))
        double.numberOfTapsRequired = 2
        double.cancelsTouchesInView = false
        double.delegate = context.coordinator
        single.require(toFail: double)
        controller.view.addGestureRecognizer(double)
        controller.view.addGestureRecognizer(single)
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url, onDismiss: onDismiss) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate, UIGestureRecognizerDelegate {
        let url: URL
        let onDismiss: () -> Void

        init(url: URL, onDismiss: @escaping () -> Void) {
            self.url = url
            self.onDismiss = onDismiss
        }

        @objc func handleTap() { onDismiss() }

        @objc func handleDoubleTap() {}

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }

        func previewControllerWillDismiss(_ controller: QLPreviewController) {
            onDismiss()
        }
    }
}
#endif
