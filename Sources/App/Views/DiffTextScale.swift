import DiffViewer
import ReviewUI
import SwiftUI

extension View {
  /// Comment threads and composers in this view draw their text at the diff's size, and follow it as it
  /// changes (see docs/ux.md, "Text size").
  func followsDiffTextSize() -> some View {
    modifier(DiffTextScale())
  }
}

private struct DiffTextScale: ViewModifier {
  @AppStorage(DiffFont.sizeKey) private var size = Double(DiffFont.defaultSize)

  func body(content: Content) -> some View {
    content.environment(\.commentTextScale, DiffFont(size: CGFloat(size)).scale)
  }
}
