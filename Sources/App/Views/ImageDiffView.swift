import DiffViewer
import Git
import SwiftUI

/// One image file's diff, in place of the diff it belongs to (see docs/base-features.md, "Image diff").
///
/// A banner names the file and both sizes, and switches between the modes. The canvas below is content, with no
/// Liquid Glass, and extends under the sidebar and the inspector (see docs/ux.md, "Window layout").
struct ImageDiffView: View {
  @Bindable var model: ImageDiffModel
  let allowsComments: Bool
  let comment: () -> Void
  let close: () -> Void
  /// Fit and Actual Size, which reach the image on screen through the window. SwiftUI keeps a keyboard
  /// shortcut's first action, so an action that held this model would keep the first image's pair alive while
  /// later ones show.
  let fit: () -> Void
  let actualSize: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      banner
      Divider()
      ImageCanvasView(model: model)
        .backgroundExtensionEffect()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  /// The path and the controls on one row, and the sizes and what changed below them, across the banner's whole
  /// width, so they are not cut short in a narrow window.
  private var banner: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(alignment: .center, spacing: 12) {
        Text(model.path)
          .font(.headline)
          .lineLimit(1)
          .truncationMode(.head)
        controls
      }
      Text(details.text)
        .font(.callout)
        .foregroundStyle(.secondary)
        .lineLimit(2)
        .truncationMode(.middle)
        .fixedSize(horizontal: false, vertical: true)
        .help(details.help)
    }
    .controlSize(.small)
    .padding(.leading, 10)
    .padding(.trailing, 8)
    .padding(.vertical, 8)
    .background(.background)
    .accessibilityElement(children: .contain)
  }

  /// The sizes, then what changed, with the help for both.
  private var details: (text: String, help: String) {
    guard let summary else { return (sizes, sizes) }
    return (sizes + " \u{00B7} " + summary.text, sizes + "\n" + summary.help)
  }

  @ViewBuilder private var controls: some View {
    Spacer(minLength: 8)
    Picker("Mode", selection: $model.mode) {
      ForEach(ImageDiffModel.Mode.allCases) { mode in
        Text(mode.title).tag(mode)
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .fixedSize()
    .help(
      "Two-Up shows both images side by side; One-Up shows one at a time, in place; Difference shows changed pixels in red; Split shows old left of a divider and new right of it"
    )
    if model.mode == .oneUp {
      Button(model.oneUpSide == .old ? "Showing Old" : "Showing New") { model.toggleSide() }
        .disabled(model.file.old == nil || model.file.new == nil)
        .help("Switch between the old and new image, or press Space in the image")
    }
    Button("Fit", action: fit)
      .keyboardShortcut("9", modifiers: .command)
      .help("Fit the images to the view (\u{2318}9)")
    Button("Actual Size", action: actualSize)
      .keyboardShortcut("0", modifiers: [.command, .option])
      .help("Show the images at their size in points (\u{2325}\u{2318}0)")
    if allowsComments {
      Button("Comment", action: comment)
        .help("Comment on this image. Images take comments on the whole file.")
    }
    Button("Show All Changes", action: close)
      .keyboardShortcut(.cancelAction)
      .help("Go back to the diff (Esc)")
  }

  /// The file's status and both sides' sizes, such as "Modified · old 120 × 80 px → new 128 × 80 px, @2x".
  private var sizes: String {
    let status =
      switch (model.file.old, model.file.new) {
      case (nil, _): "Added"
      case (_, nil): "Deleted"
      default: "Modified"
      }
    let old = describe(model.old)
    let new = describe(model.new)
    var parts = [status]
    switch (model.file.old, model.file.new) {
    case (nil, _): parts.append(new)
    case (_, nil): parts.append(old)
    default: parts.append("old \(old) \u{2192} new \(new)")
    }
    if let image = model.new.image ?? model.old.image, image.scale > 1 { parts.append("@\(image.scale)x") }
    if let image = model.new.image ?? model.old.image, image.frameCount > 1 {
      parts.append("first of \(image.frameCount) frames")
    }
    return parts.joined(separator: " \u{00B7} ")
  }

  /// What changed, such as "3.2% of pixels changed, in 40 × 20 px at 12, 8", and the notes on how it was
  /// compared, for the help. None for an added or deleted image.
  private var summary: (text: String, help: String)? {
    guard model.file.old != nil, model.file.new != nil else { return nil }
    switch model.change {
    case .notCompared, .comparing:
      return model.old.image != nil && model.new.image != nil ? ("Comparing\u{2026}", "Comparing the images") : nil
    case let .failed(message):
      return (message, message)
    case let .compared(change):
      return Self.summary(of: change)
    }
  }

  static func summary(of change: ImageChange) -> (text: String, help: String) {
    var text: String
    if change.changedPixels == 0 {
      // At reduced size, a small change can be averaged away, so finding none does not mean there is none.
      text = change.isApproximate ? "No change found at reduced size" : "No pixels changed"
    } else {
      let percent = change.fraction * 100
      let share =
        percent < 0.1
        ? "\(change.changedPixels.formatted()) \(change.changedPixels == 1 ? "pixel" : "pixels") changed"
        : "\(percent.formatted(.number.precision(.fractionLength(percent < 10 ? 1 : 0))))% of pixels changed"
      text = share
      if let box = change.bounds {
        text += ", in \(Int(box.width)) \u{00D7} \(Int(box.height)) px at \(Int(box.minX)), \(Int(box.minY))"
      }
    }
    // Short notes for the line, and whole sentences for its help.
    var notes: [String] = []
    var explanations: [String] = []
    switch change.toleranceReason {
    case let .lossy(formats)?:
      notes.append("\(formats) noise ignored")
      explanations.append(
        "Re-encoding \(formats) adds noise, so differences of up to \(change.tolerance) levels a channel are ignored.")
    case .converted?:
      notes.append("colour rounding ignored")
      explanations.append(
        "The images are in different colour spaces, so differences of up to \(change.tolerance) levels from converting them are ignored.")
    case nil: break
    }
    if change.isApproximate, change.changedPixels > 0 { notes.append("compared at reduced size") }
    if change.roundsDeepLevels {
      notes.append("16-bit levels rounded")
      explanations.append("An image has 16 bits a channel, compared at about 11, so the smallest differences may not show.")
    }
    if !notes.isEmpty { text += " (" + notes.joined(separator: ", ") + ")" }
    let basis =
      change.isApproximate
      ? "The images are too large to compare at full size in memory, so they were compared at the reduced size they are shown at, aligned top left. A change of a few pixels or a few levels can be averaged away there, and the numbers are approximate."
      : "Every pixel is compared, with the images aligned top left. A pixel only one image covers has changed."
    let help = ([basis] + explanations).joined(separator: " ")
    return (text, help)
  }

  private func describe(_ side: ImageDiffModel.Side) -> String {
    switch side {
    case .loading: "loading"
    case .none: "none"
    case .failed: "not shown"
    case let .loaded(image): "\(Int(image.pixelSize.width)) \u{00D7} \(Int(image.pixelSize.height)) px"
    }
  }
}
