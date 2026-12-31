import SwiftUI

// MARK: - GridScrollRestore

/// Brings a grid back to the offset it was left at, and keeps it there until
/// its layout settles.
///
/// A reopened window builds the grid before it has its final size. The first
/// request can be dropped, or land on another row once the columns reflow, and
/// the grid then drifts as the window appears. This checks where the grid really
/// is and asks again, and lets go once it has stayed put or the user scrolls.
struct GridScrollRestore: ViewModifier {
    private static let checkInterval: Duration = .milliseconds(16)
    /// Checks in a row on target before the layout counts as settled.
    private static let settledChecks = 12
    /// Gives up after about a second: the grid may now be too short to reach it.
    private static let maxChecks = 60

    @Binding var position: ScrollPosition
    /// The offset the grid was left at, measured as `scrollTo(y:)` takes it.
    let savedOffset: Double
    /// Where the grid is now, in the same measure. A binding because the restore
    /// outlives this value, and has to see the grid move.
    @Binding var currentOffset: CGFloat

    func body(content: Content) -> some View {
        content.task { await self.restore(to: CGFloat(self.savedOffset)) }
    }

    private func restore(to target: CGFloat) async {
        guard target > 0 else { return }
        var checksOnTarget = 0
        for check in 0 ..< Self.maxChecks where checksOnTarget < Self.settledChecks {
            if self.position.isPositionedByUser { return }
            if abs(self.currentOffset - target) < 1 {
                checksOnTarget += 1
            } else {
                checksOnTarget = 0
                // Asking twice for the same offset changes nothing and is
                // ignored, so every other request differs by a tenth of a point.
                self.position.scrollTo(y: target + (check.isMultiple(of: 2) ? 0 : 0.1))
            }
            do {
                try await Task.sleep(for: Self.checkInterval)
            } catch {
                return // The grid is going away.
            }
        }
    }
}
