import SwiftUI

/// A thread's header: its title first, then its badges, then its controls at the trailing edge.
///
/// It is one line where that leaves the title room to be read. In a narrower place, such as the inspector or
/// with large text, the badges go below the title and take as many lines as they need, so none is squeezed.
struct ThreadHeaderLayout: Layout {
  /// The width the title keeps before the badges leave its line, unless it is shorter.
  var titleWidth: CGFloat
  /// The room the end of the title's location needs to be read. Without it, the controls leave the title's line.
  var locationWidth: CGFloat
  static let spacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
    let oneLine = ideal.reduce(0, +) + Self.spacing * CGFloat(max(0, subviews.count - 1))
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? oneLine
    let placed = place(subviews, width: width)
    return CGSize(width: width, height: placed.map(\.frame.maxY).max() ?? 0)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    for (index, item) in place(subviews, width: bounds.width).enumerated() {
      subviews[index].place(
        at: CGPoint(x: bounds.minX + item.frame.minX, y: bounds.minY + item.frame.minY),
        proposal: ProposedViewSize(width: item.width, height: nil))
    }
  }

  /// Each subview's frame, and the width it is offered.
  private func place(_ subviews: Subviews, width: CGFloat) -> [(frame: CGRect, width: CGFloat)] {
    var widths = subviews.map { min(width, $0.sizeThatFits(.unspecified).width) }
    let controls = subviews.count - 1
    let arranged = Self.rows(
      width: width, title: min(widths[0], titleWidth),
      narrowestTitle: min(widths[0], subviews[0].sizeThatFits(.zero).width + locationWidth),
      badges: Array(widths[1..<controls]), controls: widths[controls],
      narrowControls: min(width, subviews[controls].sizeThatFits(.zero).width))
    widths[controls] = arranged.controls
    var result = subviews.map { _ in (frame: CGRect.zero, width: CGFloat(0)) }
    var y: CGFloat = 0
    for row in arranged.rows {
      if row.contains(0) {
        let rest = row.dropFirst().reduce(0) { $0 + widths[$1] + Self.spacing }
        widths[0] = max(0, min(widths[0], width - rest))
      }
      let sizes = row.map { subviews[$0].sizeThatFits(ProposedViewSize(width: widths[$0], height: nil)) }
      let height = sizes.map(\.height).max() ?? 0
      var x: CGFloat = 0
      for (index, size) in zip(row, sizes) {
        if index == controls { x = max(x, width - size.width) }
        result[index] = (CGRect(origin: CGPoint(x: x, y: y + (height - size.height) / 2), size: size), widths[index])
        x += size.width + Self.spacing
      }
      y += height + Self.spacing
    }
    return result
  }

  /// Which items share each line, and the controls' width. Item 0 is the title, the last is the controls, and
  /// the rest are badges. The controls give up what they can, such as a collapsed thread's message count, only
  /// where they would not fit whole.
  static func rows(
    width: CGFloat, title: CGFloat, narrowestTitle: CGFloat, badges: [CGFloat], controls: CGFloat,
    narrowControls: CGFloat
  ) -> (rows: [[Int]], controls: CGFloat) {
    let last = badges.count + 1
    let choices = [controls, narrowControls]
    if let fits = choices.first(where: { badges.reduce(title + spacing + $0) { $0 + spacing + $1 } <= width }) {
      return ([Array(0...last)], fits)
    }

    var lines: [[Int]] = []
    var used = CGFloat.infinity
    for (index, badge) in badges.enumerated() {
      if used + spacing + badge <= width {
        lines[lines.count - 1].append(index + 1)
        used += spacing + badge
      } else {
        lines.append([index + 1])
        used = badge
      }
    }
    // The controls stay beside the title if it can still be read, and otherwise follow the badges.
    if let fits = choices.first(where: { narrowestTitle + spacing + $0 <= width }) {
      return ([[0, last]] + lines, fits)
    }
    if let fits = choices.first(where: { used + spacing + $0 <= width }) {
      lines[lines.count - 1].append(last)
      return ([[0]] + lines, fits)
    }
    return ([[0]] + lines + [[last]], choices.first { $0 <= width } ?? narrowControls)
  }
}
