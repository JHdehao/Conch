import SwiftUI

/// 会话内查找：把命中的文字涂上底色。跳过去之后一眼就能看到在哪，
/// 不用在长段回复里再找一遍。
enum SearchHighlight {
    /// 底色压成半透明，深浅色主题下都能看清；配黑字保证对比。
    static let color = Color.yellow.opacity(0.55)

    static func apply(_ query: String?, to text: AttributedString) -> AttributedString {
        guard let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        var out = text
        let chars = out.characters
        let string = String(chars)
        var searchStart = string.startIndex
        while let range = string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<string.endIndex) {
            let lower = string.distance(from: string.startIndex, to: range.lowerBound)
            let upper = string.distance(from: string.startIndex, to: range.upperBound)
            if let lo = chars.index(chars.startIndex, offsetBy: lower, limitedBy: chars.endIndex),
               let hi = chars.index(chars.startIndex, offsetBy: upper, limitedBy: chars.endIndex) {
                out[lo..<hi].backgroundColor = color
                out[lo..<hi].foregroundColor = .black
            }
            searchStart = range.upperBound
            if searchStart >= string.endIndex { break }
        }
        return out
    }

    static func apply(_ query: String?, to text: String) -> AttributedString {
        apply(query, to: AttributedString(text))
    }
}
