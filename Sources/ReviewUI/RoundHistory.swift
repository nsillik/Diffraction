import ReviewStore
import SwiftUI

/// One round of a review, as the inspector lists it (see docs/agentic-features.md, "Changes since my review").
public struct RoundSummary: Identifiable, Hashable, Sendable {
  /// The round's number, 1 for the first send.
  public var number: Int
  public var sentAt: Date
  /// How the prompt reached the agent, such as "Pushed to fix-auth" or "Prompt copied".
  public var delivery: String
  /// Who picked the round up, and when, if an agent did.
  public var pickedUp: String?
  /// The number of comments sent in this round.
  public var commentCount: Int
  /// What the user should know about the round's snapshot, each a sentence.
  public var notes: [String]
  /// Whether the user approved the changes with this round. Its comments, if any, are the approval's notes.
  public var approved: Bool
  /// Whether the user marked the code reviewed with this round: a checkpoint that sent nothing (issue #63).
  public var checkpoint: Bool
  /// The round in the store, to tell its comments from others.
  public var roundID: RoundID?

  public init(
    number: Int, sentAt: Date, delivery: String, pickedUp: String? = nil, commentCount: Int = 0, notes: [String] = [],
    approved: Bool = false, checkpoint: Bool = false, roundID: RoundID? = nil
  ) {
    self.approved = approved
    self.checkpoint = checkpoint
    self.roundID = roundID
    self.number = number
    self.sentAt = sentAt
    self.delivery = delivery
    self.pickedUp = pickedUp
    self.commentCount = commentCount
    self.notes = notes
  }

  public var id: Int { number }
}

/// The inspector's list of rounds, newest first.
struct RoundRow: View {
  let round: RoundSummary

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack(alignment: .firstTextBaseline) {
        if round.checkpoint {
          Label("Round \(round.number), Checkpoint", systemImage: "flag")
            .font(.callout.weight(.semibold))
        } else if round.approved {
          Label("Round \(round.number), Approved", systemImage: "checkmark.seal")
            .font(.callout.weight(.semibold))
        } else {
          Text("Round \(round.number)")
            .font(.callout.weight(.semibold))
        }
        Spacer(minLength: 4)
        Text(round.sentAt, format: .dateTime.hour().minute())
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Text(details)
        .font(.caption)
        .foregroundStyle(.secondary)
      ForEach(round.notes, id: \.self) { note in
        Label(note, systemImage: "info.circle")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.vertical, 2)
    .accessibilityElement(children: .combine)
  }

  private var details: String {
    guard !round.checkpoint else { return "Checkpoint: you reviewed up to here and asked for nothing" }
    let comments =
      switch (round.commentCount, round.approved) {
      case (0, true): "No changes requested"
      case (_, true): "With a note"
      case (0, false): "No new comments"
      case (1, false): "1 new comment"
      default: "\(round.commentCount) new comments"
      }
    var parts = [comments, round.delivery]
    if let pickedUp = round.pickedUp { parts.append(pickedUp) }
    return parts.joined(separator: " · ")
  }
}
