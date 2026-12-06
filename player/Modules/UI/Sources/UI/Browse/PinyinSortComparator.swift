import Foundation
import Persistence

/// A to Z order for library lists that holds Chinese titles and names.
///
/// The Finder-style sort orders Chinese by code point unless the Mac's
/// language is Chinese, which leaves every Chinese name in one block after
/// Z. This one files a Chinese name under the initial of its pinyin, among
/// the Latin names (阿杜 next to Adele, 周杰伦 next to Zappa), and orders by
/// pinyin within a letter. Numbers still compare as numbers, and case and
/// width are ignored, as before.
struct PinyinSortComparator: SortComparator, Hashable, Sendable {
    var order: SortOrder = .forward

    func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let result = ChineseText.compareForSorting(lhs, rhs)
        guard self.order == .reverse else { return result }
        switch result {
        case .orderedAscending:
            return .orderedDescending

        case .orderedDescending:
            return .orderedAscending

        case .orderedSame:
            return .orderedSame
        }
    }
}

extension SortComparator where Self == PinyinSortComparator {
    /// The A to Z order for title, artist, album, genre and composer columns.
    static var pinyin: PinyinSortComparator {
        PinyinSortComparator()
    }
}

extension String {
    /// `PinyinSortComparator`'s order, for the lists that sort with a closure.
    func pinyinCompare(_ other: String) -> ComparisonResult {
        ChineseText.compareForSorting(self, other)
    }
}
