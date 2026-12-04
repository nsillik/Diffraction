import AppKit
import Git
import Observation
import SwiftUI

/// A view placed among the diff's rows, such as a comment thread or a comment being written.
///
/// The diff view leaves space for it below the row it belongs to, and never recycles its view, so its
/// focus, text, and selection survive scrolling and live refresh (see docs/tech-stack.md, "Inline threads").
public struct InlineAttachment: Identifiable, Hashable, Sendable {
  public var id: String
  public var placement: Placement
  /// Where a file placement's file is if the diff does not list its path, or a rename from it. The changes since a
  /// round list a file renamed before that round under its new path only.
  public var renamedPath: String?

  public init(id: String, placement: Placement, renamedPath: String? = nil) {
    self.id = id
    self.placement = placement
    self.renamedPath = renamedPath
  }

  public enum Placement: Hashable, Sendable {
    /// Above the first file, for the review as a whole.
    case top
    /// Below a file's header.
    case file(path: String)
    /// Below the row that shows a line on one side. A line hidden in a collapsed region uses that row.
    case line(path: String, side: DiffSide, line: Int)
  }
}

/// Makes the views for a model's attachments. The window supplies it.
@MainActor
public protocol InlineAttachmentProvider: AnyObject {
  func makeView(for attachment: InlineAttachment, width: CGFloat) -> any InlineAttachmentView
}

/// A view the diff view can place among its rows. It reports its height as its content changes.
@MainActor
public protocol InlineAttachmentView: NSView {
  var height: CGFloat { get }
  var onHeightChange: ((CGFloat) -> Void)? { get set }
  func setWidth(_ width: CGFloat)
}

/// What a diff lets the reader comment on (see docs/ux.md, "Adding a comment").
public enum CommentPolicy: Equatable, Sendable {
  /// Lines on either side, files, and the review.
  case everything
  /// Lines on the new side, files, and the review, as in the changes since a round, whose new side is the
  /// review's. The old side of an unchanged line is the same text, so a comment there goes to its new side. A
  /// removed line cannot take one, for `removedLineReason`. Nor can the files in `unavailableFiles`, by path,
  /// each for its reason, such as a file back at the review's base, which the review cannot place.
  case newSide(removedLineReason: String, unavailableFiles: [String: String] = [:])
  /// No comments, for `reason`, as in a commit's diff.
  case nothing(reason: String)
}

/// What the reader asked to comment on: a line range on one side, a whole file, or the review.
public struct CommentRequest: Hashable, Sendable {
  public enum Target: Hashable, Sendable {
    case review
    case file(path: String)
    case lines(path: String, side: DiffSide, lines: ClosedRange<Int>)
  }

  public var target: Target
  /// The document's file, for line and file comments.
  public var fileIndex: Int?

  public init(target: Target, fileIndex: Int?) {
    self.target = target
    self.fileIndex = fileIndex
  }
}

// MARK: - Hosting SwiftUI

/// Hosts SwiftUI content among the diff's rows, with the workarounds the threads spike found necessary
/// (docs/tech-stack.md, "Inline threads"). Plain hosting moves rows a frame before SwiftUI draws.
///
/// 1. The height SwiftUI reports is applied from inside the hosting view's layout pass, when SwiftUI also
///    places its content, so rows below move in the same frame as the content.
/// 2. The content is pinned to the top, because `NSHostingView` centres smaller content for a pass.
/// 3. A hosting view resized during its own layout lays out again in the same pass.
/// 4. `safeAreaRegions` is empty, or every hosting view lays out on every scroll frame.
/// 5. No Auto Layout: the content has a fixed width and its ideal height, read once synchronously at first.
///
/// These rely on observed, undocumented timing of `NSHostingView`. AppKit views are the fallback.
public final class HostedAttachmentView: NSView, InlineAttachmentView {
  public private(set) var height: CGFloat = 0
  public var onHeightChange: ((CGFloat) -> Void)?
  /// The label VoiceOver reads, worked out when asked, so it follows the attachment as it changes.
  public var accessibilityLabelProvider: (() -> String)?
  private let hosting: AttachmentHostingView
  private let width: AttachmentWidth
  private var pendingHeight: CGFloat?

  public init<Content: View>(width: CGFloat, content: Content) {
    let box = AttachmentWidth(value: width)
    self.width = box
    hosting = AttachmentHostingView(rootView: AttachmentRoot(width: box, content: AnyView(content), onHeight: nil))
    super.init(frame: NSRect(x: 0, y: 0, width: width, height: 1))
    wantsLayer = true
    hosting.sizingOptions = []
    hosting.safeAreaRegions = []
    hosting.translatesAutoresizingMaskIntoConstraints = true
    hosting.frame = bounds
    addSubview(hosting)
    // A group, so VoiceOver reads the thread as one place among the rows, with the provider's label.
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    hosting.rootView = AttachmentRoot(
      width: box, content: AnyView(content),
      onHeight: { [weak self] height in
        guard let self else { return }
        // Inside the hosting view's layout, SwiftUI draws this geometry now, so rows move now. Otherwise the
        // height waits for that layout.
        if self.hosting.isInLayout {
          self.apply(height: height)
        } else {
          self.pendingHeight = height
          self.hosting.needsLayout = true
        }
      })
    hosting.onDidLayout = { [weak self] in
      guard let self, let height = self.pendingHeight else { return }
      self.pendingHeight = nil
      self.apply(height: height)
    }
    // The first height, synchronously, so the rows below are placed correctly from the start.
    apply(height: hosting.fittingSize.height, notify: false)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override public var isFlipped: Bool { true }

  override public func accessibilityLabel() -> String? {
    accessibilityLabelProvider?() ?? super.accessibilityLabel()
  }

  public func setWidth(_ newWidth: CGFloat) {
    guard abs(newWidth - width.value) > 0.5 else { return }
    width.value = newWidth
    setFrameSize(NSSize(width: newWidth, height: height))
    hosting.frame = bounds
  }

  private func apply(height newHeight: CGFloat, notify: Bool = true) {
    let newHeight = ceil(newHeight)
    guard abs(newHeight - height) > 0.25 else { return }
    height = newHeight
    setFrameSize(NSSize(width: width.value, height: newHeight))
    hosting.frame = bounds
    if notify { onHeightChange?(newHeight) }
  }
}

@MainActor
@Observable
final class AttachmentWidth {
  var value: CGFloat
  init(value: CGFloat) { self.value = value }
}

struct AttachmentRoot: View {
  let width: AttachmentWidth
  let content: AnyView
  let onHeight: ((CGFloat) -> Void)?

  var body: some View {
    content
      .frame(width: width.value, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
      .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight?($0) }
      // NSHostingView centres smaller content in its bounds. Pinned to the top, it never shifts for a pass.
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
}

final class AttachmentHostingView: NSHostingView<AttachmentRoot> {
  var onDidLayout: (() -> Void)?
  private(set) var isInLayout = false

  override func layout() {
    isInLayout = true
    let before = bounds.size
    super.layout()
    // Resized by the owner during this pass: lay out again, so SwiftUI places content for the new size now.
    if bounds.size != before { super.layout() }
    isInLayout = false
    onDidLayout?()
  }
}
