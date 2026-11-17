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

  public init(
    number: Int, sentAt: Date, delivery: String, pickedUp: String? = nil, commentCount: Int = 0, notes: [String] = []
  ) {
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
        Text("Round \(round.number)")
          .font(.callout.weight(.semibold))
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
    let comments =
      switch round.commentCount {
      case 0: "No new comments"
      case 1: "1 new comment"
      default: "\(round.commentCount) new comments"
      }
    var parts = [comments, round.delivery]
    if let pickedUp = round.pickedUp { parts.append(pickedUp) }
    return parts.joined(separator: " · ")
  }
}
