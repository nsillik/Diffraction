import AppKit
import SwiftUI

/// The diff view for SwiftUI. It wraps ``DiffScrollView``, which does the work.
///
/// Place it so it extends under the toolbar, with `.ignoresSafeArea(edges: .top)`. The scroll view then
/// insets its content below the toolbar itself, and content scrolls under the toolbar with the system's
/// scroll edge effect.
///
/// It draws in the font chosen in Settings, and wraps lines if the setting says so, and follows changes to
/// either in every open window at once.
public struct DiffView: NSViewRepresentable {
  let model: DiffViewModel
  @AppStorage(DiffFont.familyKey) private var family = ""
  @AppStorage(DiffFont.sizeKey) private var size = Double(DiffFont.defaultSize)
  @AppStorage(LineWrapping.key) private var wrapsLines = false

  public init(model: DiffViewModel) {
    self.model = model
  }

  public func makeNSView(context: Context) -> DiffScrollView {
    DiffScrollView(model: model, font: font, wrapsLines: wrapsLines)
  }

  private var font: DiffFont { DiffFont(family: family, size: CGFloat(size)) }

  public func updateNSView(_ view: DiffScrollView, context: Context) {
    view.setModel(model)
    view.font = font
    view.wrapsLines = wrapsLines
  }
}

/// The setting for wrapping long lines (issue #44): View › Wrap Lines, and Settings. Off by default.
public enum LineWrapping {
  /// Where the setting is kept in user defaults. Only views and menu commands write it.
  public static let key = "DiffWrapLines"

  /// The saved setting. `-DiffWrapLines YES` on the command line reads it without saving it.
  public static var current: Bool { UserDefaults.standard.bool(forKey: key) }
}
