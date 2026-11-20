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

  var body: some View {
    VStack(spacing: 0) {
      banner
      Divider()
      ImageCanvasView(model: model)
        .backgroundExtensionEffect()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private var banner: some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 3) {
        Text(model.path)
          .font(.headline)
          .lineLimit(1)
          .truncationMode(.head)
        Text(sizes)
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
          .help(sizes)
      }
      Spacer(minLength: 8)
      Picker("Mode", selection: $model.mode) {
        ForEach(ImageDiffModel.Mode.allCases) { mode in
          Text(mode.title).tag(mode)
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .help("Two-Up shows both images side by side; One-Up shows one at a time, in place")
      if model.mode == .oneUp {
        Button(model.oneUpSide == .old ? "Showing Old" : "Showing New") { model.toggleSide() }
          .disabled(model.file.old == nil || model.file.new == nil)
          .help("Switch between the old and new image, or press Space in the image")
      }
      Button("Fit") { model.fitTapped() }
        .keyboardShortcut("9", modifiers: .command)
        .help("Fit the images to the view (\u{2318}9)")
      Button("Actual Size") { model.actualSizeTapped() }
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
    .controlSize(.small)
    .padding(.leading, 10)
    .padding(.trailing, 8)
    .padding(.vertical, 8)
    .background(.background)
    .accessibilityElement(children: .contain)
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

  private func describe(_ side: ImageDiffModel.Side) -> String {
    switch side {
    case .loading: "loading"
    case .none: "none"
    case .failed: "not shown"
    case let .loaded(image): "\(Int(image.pixelSize.width)) \u{00D7} \(Int(image.pixelSize.height)) px"
    }
  }
}
