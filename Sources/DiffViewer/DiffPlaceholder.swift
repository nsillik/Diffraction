import SwiftUI

/// Stands in for the diff view until milestone 1 builds the custom row-based view.
public struct DiffPlaceholder: View {
  let fileCount: Int

  public init(fileCount: Int) {
    self.fileCount = fileCount
  }

  public var body: some View {
    ContentUnavailableView(
      "Diff View",
      systemImage: "doc.text.magnifyingglass",
      description: Text(description)
    )
  }

  private var description: String {
    let files = fileCount == 1 ? "1 changed file" : "\(fileCount) changed files"
    return "The diff of \(files) appears here in a later milestone."
  }
}
