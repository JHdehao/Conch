import SwiftUI

/// Text people can select part of. SwiftUI's own selection on iOS only offers
/// "copy all", so on iPhone this is a read-only UITextView with the usual
/// handles; the Mac's SwiftUI selection already works by range.
struct SelectableText: View {
    let text: AttributedString
    var style: Font.TextStyle = .body
    var lineSpacing: CGFloat = 3
    /// 会话内查找：UITextView 那条路会把 SwiftUI 的底色丢掉，所以把输入带进来，
    /// 在 UIKit 属性层自己涂。
    var highlight: String? = nil

    init(_ text: AttributedString, style: Font.TextStyle = .body, lineSpacing: CGFloat = 3, highlight: String? = nil) {
        self.text = text
        self.style = style
        self.lineSpacing = lineSpacing
        self.highlight = highlight
    }

    init(plain: String, style: Font.TextStyle = .body, lineSpacing: CGFloat = 3, highlight: String? = nil) {
        self.init(AttributedString(plain), style: style, lineSpacing: lineSpacing, highlight: highlight)
    }

    var body: some View {
        #if os(iOS)
        SelectableTextView(text: text, style: style, lineSpacing: lineSpacing, highlight: highlight)
        #else
        Text(SearchHighlight.apply(highlight, to: text))
            .font(.system(style))
            .textSelection(.enabled)
            .lineSpacing(lineSpacing)
        #endif
    }
}

#if os(iOS)
private struct SelectableTextView: UIViewRepresentable {
    let text: AttributedString
    let style: Font.TextStyle
    let lineSpacing: CGFloat
    let highlight: String?

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.dataDetectorTypes = [.link]
        // 链接只保留强调色 + 下划线；不要系统给的那圈高亮/胶囊背景。
        view.linkTextAttributes = [
            .foregroundColor: UIColor.tintColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.delegate = context.coordinator
        return view
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UITextViewDelegate {
        struct RenderKey: Equatable {
            let text: AttributedString
            let style: Font.TextStyle
            let lineSpacing: CGFloat
            let highlight: String?
            let dynamicTypeSize: DynamicTypeSize
        }

        var cachedKey: RenderKey?
        var cachedRendered: NSAttributedString?
        var appliedKey: RenderKey?
        var cachedWidthBucket: Int?
        var cachedSize: CGSize?

        /// Web links open in the built-in browser instead of Safari.
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            let scheme = url.scheme?.lowercased() ?? ""
            guard ["http", "https", "mailto"].contains(scheme) else { return UIAction { _ in } }
            guard url.isWebLink else { return defaultAction }
            return UIAction { _ in NotificationCenter.default.post(name: .conchOpenLink, object: url) }
        }

        /// Adds "二维码" after Copy / Look Up: the selection as a QR code another device can scan.
        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard range.length > 0, let selected = textView.text.map({ ($0 as NSString).substring(with: range) }) else { return nil }
            let showQR = UIAction(title: String(localized: "二维码"), image: UIImage(systemName: "qrcode")) { [weak textView] _ in
                guard let textView else { return }
                QRCode.present(selected, from: textView)
            }
            return UIMenu(children: suggestedActions + [showQR])
        }
    }

    private func renderKey(for context: Context) -> Coordinator.RenderKey {
        Coordinator.RenderKey(
            text: text,
            style: style,
            lineSpacing: lineSpacing,
            highlight: highlight,
            dynamicTypeSize: context.environment.dynamicTypeSize
        )
    }

    private func renderedAttributedString(for key: Coordinator.RenderKey, coordinator: Coordinator) -> NSAttributedString {
        if coordinator.cachedKey == key, let cached = coordinator.cachedRendered {
            return cached
        }
        let rendered = render()
        coordinator.cachedKey = key
        coordinator.cachedRendered = rendered
        coordinator.cachedWidthBucket = nil
        coordinator.cachedSize = nil
        return rendered
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        let key = renderKey(for: context)
        if coordinator.appliedKey != key {
            let rendered = renderedAttributedString(for: key, coordinator: coordinator)
            view.attributedText = rendered
            coordinator.appliedKey = key
            view.invalidateIntrinsicContentSize()
        }
        view.tintColor = UIColor(Color.accentColor)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let coordinator = context.coordinator
        let key = renderKey(for: context)
        let widthBucket = Int((width * 2).rounded())
        if coordinator.cachedKey == key,
           coordinator.cachedWidthBucket == widthBucket,
           let cachedSize = coordinator.cachedSize {
            return cachedSize
        }
        let rendered = renderedAttributedString(for: key, coordinator: coordinator)
        if coordinator.appliedKey != key {
            uiView.attributedText = rendered
            coordinator.appliedKey = key
        }
        // Hug the text, so a short message makes a short bubble.
        let used = rendered.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let fittedWidth = min(width, ceil(used.width) + 1)
        let fitted = uiView.sizeThatFits(CGSize(width: fittedWidth, height: .greatestFiniteMagnitude))
        let result = CGSize(width: fittedWidth, height: ceil(fitted.height))
        coordinator.cachedWidthBucket = widthBucket
        coordinator.cachedSize = result
        return result
    }

    /// Markdown's inline styles (bold, italic, code, links) as UIKit attributes.
    private func render() -> NSAttributedString {
        let base = UIFont.preferredFont(forTextStyle: style.uiKit)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let result = NSMutableAttributedString()
        for run in text.runs {
            var font = base
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.label, .paragraphStyle: paragraph]
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    font = .monospacedSystemFont(ofSize: base.pointSize * 0.92, weight: .regular)
                    attributes[.backgroundColor] = UIColor.secondarySystemFill
                }
                var traits: UIFontDescriptor.SymbolicTraits = []
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                if !traits.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits)) {
                    font = UIFont(descriptor: descriptor, size: 0)
                }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            if let link = run.link {
                attributes[.link] = link
                // 也写进属性层，SwiftUI 那条路同样是一行下划线链接。
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            attributes[.font] = font
            append(String(text[run.range].characters), attributes: attributes, to: result)
        }
        return result
    }

    /// 把一段文字按查找词切开，命中的那几段自己配底色。
    private func append(_ piece: String, attributes: [NSAttributedString.Key: Any], to result: NSMutableAttributedString) {
        let needle = highlight?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !needle.isEmpty else {
            result.append(NSAttributedString(string: piece, attributes: attributes))
            return
        }
        var start = piece.startIndex
        while let range = piece.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: start..<piece.endIndex) {
            if start < range.lowerBound {
                result.append(NSAttributedString(string: String(piece[start..<range.lowerBound]), attributes: attributes))
            }
            var hit = attributes
            hit[.backgroundColor] = UIColor.systemYellow.withAlphaComponent(0.55)
            hit[.foregroundColor] = UIColor.black
            result.append(NSAttributedString(string: String(piece[range]), attributes: hit))
            start = range.upperBound
        }
        if start < piece.endIndex {
            result.append(NSAttributedString(string: String(piece[start...]), attributes: attributes))
        }
    }
}

private extension Font.TextStyle {
    var uiKit: UIFont.TextStyle {
        switch self {
        case .largeTitle: .largeTitle
        case .title: .title1
        case .title2: .title2
        case .title3: .title3
        case .headline: .headline
        case .subheadline: .subheadline
        case .callout: .callout
        case .footnote: .footnote
        case .caption: .caption1
        case .caption2: .caption2
        default: .body
        }
    }
}
#endif
