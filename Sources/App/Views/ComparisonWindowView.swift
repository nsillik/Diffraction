import DiffViewer
import Git
import SwiftUI

struct ComparisonWindowView: View {
  @Bindable var model: ComparisonWindowModel

  var body: some View {
    NavigationSplitView {
      SidebarView(
        model: model.sidebar, content: model.content,
        selection: Binding(get: { model.selectedFilePath }, set: { model.sidebarFileSelected($0) })
      )
      .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 420)
    } detail: {
      DiffDetailView(model: model)
    }
    .inspector(isPresented: $model.isInspectorPresented) {
      InspectorPlaceholderView()
        .inspectorColumnWidth(min: 220, ideal: 280, max: 400)
    }
    .navigationTitle(model.title)
    .navigationSubtitle(model.subtitle)
    .toolbar {
      ToolbarItemGroup(placement: .principal) {
        Button {
          model.diff?.previousChange()
        } label: {
          Label("Previous Change", systemImage: "chevron.up")
        }
        .help("Go to the previous change")
        .disabled(model.diff?.canGoToPreviousChange != true)
        Button {
          model.diff?.nextChange()
        } label: {
          Label("Next Change", systemImage: "chevron.down")
        }
        .help("Go to the next change")
        .disabled(model.diff?.canGoToNextChange != true)
      }
      ToolbarItem(placement: .primaryAction) {
        Button {
          Task { await model.reloadButtonTapped() }
        } label: {
          Label("Reload", systemImage: "arrow.clockwise")
        }
        .help("Reload the diff")
      }
      ToolbarItem(placement: .primaryAction) {
        Button {
          model.inspectorButtonTapped()
        } label: {
          Label(model.isInspectorPresented ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing")
        }
        .help(model.isInspectorPresented ? "Hide the inspector" : "Show the inspector")
      }
    }
    .task { await model.task() }
  }
}

struct SidebarView: View {
  let model: SidebarModel
  let content: ComparisonWindowModel.Content
  @Binding var selection: String?

  var body: some View {
    List(selection: $selection) {
      ForEach(model.groups) { group in
        Section(model.title(for: group)) {
          ForEach(group.files) { file in
            FileRow(file: file)
          }
        }
      }
    }
    .overlay {
      if content == .loaded && model.files.isEmpty {
        ContentUnavailableView("No Changes", systemImage: "checkmark.circle", description: Text("The working tree matches HEAD."))
      }
    }
    .safeAreaInset(edge: .bottom) {
      if content == .loaded && !model.files.isEmpty {
        Text(model.summary)
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
      }
    }
  }
}

struct FileRow: View {
  let file: ChangedFile

  var body: some View {
    HStack(spacing: 6) {
      Text(file.status.code)
        .font(.caption.monospaced().weight(.semibold))
        .foregroundStyle(.secondary)
        .frame(width: 14)
        .accessibilityLabel(file.status.accessibilityName)
      VStack(alignment: .leading, spacing: 1) {
        Text((file.path as NSString).lastPathComponent)
          .lineLimit(1)
          .truncationMode(.middle)
        if let detail = file.status.detail {
          Text(detail)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
      }
      Spacer(minLength: 0)
      if file.status == .untracked {
        Text("Untracked")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 5)
          .padding(.vertical, 1)
          .background(.quaternary, in: Capsule())
      }
    }
    .help(file.path)
  }
}

extension ChangedFile.Status {
  var accessibilityName: String {
    switch self {
    case .added: "Added"
    case .modified: "Modified"
    case .deleted: "Deleted"
    case .renamed: "Renamed"
    case .copied: "Copied"
    case .typeChanged: "Type changed"
    case .unmerged: "Unmerged"
    case .untracked: "Added, untracked"
    }
  }

  var detail: String? {
    switch self {
    case let .renamed(from, _): "from \(from)"
    case let .copied(from, _): "copied from \(from)"
    default: nil
    }
  }
}

/// The diff, or what stands in for it while loading or after a failure.
struct DiffDetailView: View {
  let model: ComparisonWindowModel

  var body: some View {
    switch model.content {
    case .loading:
      ProgressView("Loading Diff…")
        .controlSize(.small)
    case .loaded:
      if let diff = model.diff, !diff.document.files.isEmpty {
        // The diff runs under the toolbar, which insets it and draws the scroll edge effect.
        DiffView(model: diff)
          .ignoresSafeArea(edges: .top)
      } else {
        ContentUnavailableView(
          "No Changes", systemImage: "checkmark.circle", description: Text("Both sides of this comparison match."))
      }
    case .unsupported:
      ContentUnavailableView(
        "Not Yet Supported",
        systemImage: "clock",
        description: Text("Diffraction cannot show this comparison yet. It arrives in a later milestone.")
      )
    case let .failed(message):
      ContentUnavailableView {
        Label("Could Not Load the Diff", systemImage: "exclamationmark.triangle")
      } description: {
        Text(message)
      } actions: {
        Button("Try Again") {
          Task { await model.reloadButtonTapped() }
        }
      }
    }
  }
}

struct InspectorPlaceholderView: View {
  var body: some View {
    ContentUnavailableView(
      "No Review",
      systemImage: "text.bubble",
      description: Text("Review threads appear here in a later milestone.")
    )
  }
}
