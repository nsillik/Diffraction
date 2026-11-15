import AppKit
import SwiftUI

/// The diff view for SwiftUI. It wraps ``DiffScrollView``, which does the work.
///
/// Place it so it extends under the toolbar, with `.ignoresSafeArea(edges: .top)`. The scroll view then
/// insets its content below the toolbar itself, and content scrolls under the toolbar with the system's
/// scroll edge effect.
public struct DiffView: NSViewRepresentable {
  let model: DiffViewModel

  public init(model: DiffViewModel) {
    self.model = model
  }

  public func makeNSView(context: Context) -> DiffScrollView {
    DiffScrollView(model: model)
  }

  public func updateNSView(_ view: DiffScrollView, context: Context) {
    view.setModel(model)
  }
}
