import Foundation

/// How wide the tabs are, all the same, and the row they lie in.
public struct TabRow: Equatable {
    public static let gap: CGFloat = 2
    public private(set) var width: CGFloat
    public let total: CGFloat

    public init(count: Int, room: CGFloat) {
        width = min(220, max(120, room / CGFloat(max(1, count)) - Self.gap))
        total = CGFloat(count) * (width + Self.gap)
    }

    /// Keeps a close button where that of tab `i` was: the next tab moves up, and when there is none the others grow to the same end.
    public mutating func close(_ i: Int, of count: Int) {
        if i == count - 1, count > 1 { width = (width + Self.gap) * CGFloat(count) / CGFloat(count - 1) - Self.gap }
    }
}
