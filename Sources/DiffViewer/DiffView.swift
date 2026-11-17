import AppKit
import SwiftUI

/// The diff view for SwiftUI. It wraps ``DiffScrollView``, which does the work.
///
/// Place it so it extends under the toolbar, with `.ignoresSafeArea(edges: .top)`. The scroll view then
/// insets its content below the toolbar itself, and content scrolls under the toolbar with the system's
/// scroll edge effect.
///
/// It draws in the font chosen in Settings, and follows changes to it in every open window at once.
public struct DiffView: NSViewRepresentable {
  let model: DiffViewModel
  @AppStorage(DiffFont.familyKey) private var family = ""
  @AppStorage(DiffFont.sizeKey) private var size = Double(DiffFont.defaultSize)

  public init(model: DiffViewModel) {
    self.model = model
  }

  public func makeNSView(context: Context) -> DiffScrollView {
    DiffScrollView(model: model, font: font)
  }

  private var font: DiffFont { DiffFont(family: family, size: CGFloat(size)) }

  public func updateNSView(_ view: DiffScrollView, context: Context) {
    view.setModel(model)
    view.font = font
  }
}
