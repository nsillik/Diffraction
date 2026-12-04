import Git
import ReviewStore
import SwiftUI

/// What the changes since can be counted from: the review's rounds, and the branch's recent commits. The
/// banner's title and Review › Count Changes From both show it (issue #74).
struct ChangesSinceMenuItems: View {
  let model: ComparisonWindowModel

  var body: some View {
    if let since = model.changesSince, let review = model.review {
      Section("Rounds") {
        ForEach(review.rounds.reversed()) { round in
          item(.round(round))
            .disabled(round.snapshotTree == nil)
        }
      }
      Section("Commits") {
        ForEach(since.commits) { commit in
          item(.commit(commit))
        }
        // The chosen commit can be older than the ones listed, or off the branch, as after a rebase.
        if let commit = since.point.commit, !since.commits.contains(where: { $0.id == commit.id }) {
          item(.commit(commit), note: Self.note(since.standing))
        }
        Button("More…") { since.isEnteringRevision = true }
      }
    }
  }

  private static func note(_ standing: CommitStanding?) -> String {
    switch standing {
    case let .rewritten(new)?: ", rewritten as \(new.id.short)"
    case .notOnBranch?: ", not on the branch now"
    case .onBranch?, nil: ""
    }
  }

  /// A menu item with a checkmark when it is the point compared from.
  private func item(_ point: ChangesSincePoint, note: String = "") -> some View {
    Toggle(
      point.menuTitle() + note,
      isOn: Binding(
        get: { model.changesSince?.point.id == point.id }, set: { _ in model.changesSincePointChosen(point) }))
  }
}

/// Takes a revision to count the changes since from, for a commit the menu does not list.
struct ChangesSinceRevisionView: View {
  /// Compares from the revision, and returns why it cannot, if it cannot.
  let choose: (String) async -> String?
  let close: () -> Void

  @State private var revision = ""
  @State private var problem: String?
  @State private var checking: Task<Void, Never>?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Show Changes Since a Commit")
          .font(.headline)
        Text("Enter a commit, branch, or tag, such as a1b2c3d or HEAD~3.")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      TextField("Revision", text: $revision)
        .textFieldStyle(.roundedBorder)
        .onChange(of: revision) { problem = nil }
      if let problem {
        Label(problem, systemImage: "exclamationmark.triangle")
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) {
          // At once, since the check could finish while the sheet closes.
          checking?.cancel()
          close()
        }
        .keyboardShortcut(.cancelAction)
        Button("Show Changes") {
          checking = Task {
            let found = await choose(revision)
            guard !Task.isCancelled else { return }
            problem = found
            checking = nil
            if problem == nil { close() }
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(checking != nil || revision.allSatisfy(\.isWhitespace))
      }
    }
    .padding(20)
    .frame(width: 400)
  }
}
