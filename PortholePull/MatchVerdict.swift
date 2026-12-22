import Foundation

/// What a closer look at the few closest library items says about the picture on screen.
///
/// On a real library the right item scored 0.88 to 0.96 on its sharper copy, and the next
/// different picture was at least 0.4 behind. Wrong items reach 0.78 when the whole screen
/// is compared, because the bars around the picture match: several of them close together
/// mean that none is the right one, not that the person has to choose.
enum MatchVerdict: Equatable {
    /// The best item (or a copy of it) is the one on screen.
    case sure
    /// Shots so alike that only the person can tell, best first; or one that is likely.
    case ask([Int])
    case none

    /// Two pictures of the same scene agree at least this well.
    static let alike = 0.6
    /// The right item, whatever comes second (by the usual gap).
    static let certain = 0.85
    /// Close enough for a question between several, or to be sure with a wide lead.
    static let close = 0.80
    static let wideLead = 0.40
    /// One item far ahead of all others, but blurred, covered or drawn differently.
    static let likely = 0.70
    static let likelyLead = 0.30

    /// items: best first. roughLead: how far the best was ahead of the next different
    /// picture before the closer look, for when that one wasn't close enough to take part.
    static func judge(_ items: [(score: Double, pattern: PictureHash.Pattern)], roughLead: Double) -> MatchVerdict {
        guard let best = items.first else { return .none }
        let agree = items.map { PictureHash.similarity(best.pattern, $0.pattern) }
        let others = items.indices.dropFirst().filter { agree[$0] < PictureHash.copyMin }
        let gap = PictureHash.requiredGap(best.score)
        let lead = others.first.map { best.score - items[$0].score } ?? roughLead
        if lead >= gap {
            if best.score >= certain || (best.score >= close && lead >= wideLead) { return .sure }
            return best.score >= likely && lead >= likelyLead ? .ask([0]) : .none
        }
        guard best.score >= close else { return .none }
        let rivals = others.filter { best.score - items[$0].score < gap && agree[$0] >= alike }
        return rivals.isEmpty ? .none : .ask([0] + rivals.prefix(2))
    }
}
