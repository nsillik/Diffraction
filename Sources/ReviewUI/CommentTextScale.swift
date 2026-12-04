import SwiftUI

extension EnvironmentValues {
  /// How much larger than standard comment threads and the composer draw their text: the diff's text size
  /// over its standard 12 points. The window sets it, so threads follow the diff's size (see docs/ux.md,
  /// "Text size").
  @Entry public var commentTextScale: CGFloat = 1

  /// The space in and between a thread's messages, at the comment text's size.
  var commentSpacing: CommentSpacing { CommentSpacing(scale: commentTextScale) }
}

/// The padding of comment threads and the composer. It scales with the text, so large text is not cramped.
struct CommentSpacing: Equatable {
  var scale: CGFloat

  /// From the thread's sides to everything in it, so the header, messages, error, and composer line up.
  /// It stops growing at 22 points, so very large text keeps its width in the inspector.
  var horizontal: CGFloat { min(scaled(14), 22) }
  /// Above and below the messages, and around the fields.
  var vertical: CGFloat { scaled(12) }
  /// Above and below the header, which is all a collapsed thread shows.
  var header: CGFloat { scaled(8) }
  /// The room the header's title keeps before its badges go below it.
  var headerTitle: CGFloat { scaled(110) }
  /// The room the end of a thread's location needs in its header.
  var headerLocation: CGFloat { scaled(36) }
  /// Between one message and the next.
  var betweenMessages: CGFloat { scaled(16) }
  /// Between a message's author and its text.
  var belowAuthor: CGFloat { scaled(6) }

  private func scaled(_ points: CGFloat) -> CGFloat { (points * scale).rounded() }
}

extension View {
  /// A system font of `size` points at the standard text size, scaled with the diff's text.
  func commentFont(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
    modifier(CommentFont(size: size, weight: weight, design: design))
  }

  /// A symbol in a column `width` points wide at the standard size. Larger text scales both, and the
  /// standard size leaves the symbol as it was.
  func commentSymbol(width: CGFloat) -> some View {
    modifier(CommentSymbol(width: width))
  }

  /// Small controls at the standard size, and regular ones once the text is half as large again, so buttons
  /// keep up with the text around them.
  func commentControlSize() -> some View {
    modifier(CommentControlSize())
  }
}

private struct CommentFont: ViewModifier {
  let size: CGFloat
  let weight: Font.Weight
  let design: Font.Design
  @Environment(\.commentTextScale) private var scale

  func body(content: Content) -> some View {
    content.font(.system(size: (size * scale).rounded(), weight: weight, design: design))
  }
}

private struct CommentSymbol: ViewModifier {
  let width: CGFloat
  @Environment(\.commentTextScale) private var scale

  func body(content: Content) -> some View {
    if scale == 1 {
      content.frame(width: width)
    } else {
      content.font(.system(size: (13 * scale).rounded())).frame(width: (width * scale).rounded())
    }
  }
}

private struct CommentControlSize: ViewModifier {
  @Environment(\.commentTextScale) private var scale

  func body(content: Content) -> some View {
    content.controlSize(scale >= 1.5 ? .regular : .small)
  }
}
