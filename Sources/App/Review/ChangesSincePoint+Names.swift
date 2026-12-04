import Foundation
import Git
import ReviewStore

/// How the window names what the changes since are counted from (issue #74).
extension ChangesSincePoint {
  /// Within a sentence: "round 9", or "a1b2c3d4".
  var name: String {
    switch self {
    case let .round(round): "round \(round.number)"
    case let .commit(commit): commit.id.short
    }
  }

  /// In a title: "Round 9", or "a1b2c3d4".
  var titleName: String {
    switch self {
    case let .round(round): "Round \(round.number)"
    case let .commit(commit): commit.id.short
    }
  }

  /// The banner's title: "Changes since round 9, sent at 1:14 PM", or "Changes since a1b2c3d4, Fix the list header".
  func bannerTitle(now: Date = Date()) -> String {
    switch self {
    case let .round(round):
      // A checkpoint was not sent: the user marked the code reviewed (issue #63).
      let kind = round.checkpoint ? "marked reviewed" : round.approved ? "approved" : "sent"
      return "Changes since round \(round.number), \(kind) \(Self.time(round.sentAt, now: now))"
    case let .commit(commit):
      return "Changes since \(commit.id.short)" + (commit.subject.isEmpty ? "" : ", \(commit.subject)")
    }
  }

  /// The menu item: "Round 9, Sent at 1:14 PM", or "a1b2c3d4  Fix the list header, 2 hours ago".
  func menuTitle(now: Date = Date()) -> String {
    switch self {
    case let .round(round):
      let kind = round.checkpoint ? "Reviewed" : round.approved ? "Approved" : "Sent"
      let recorded = round.snapshotTree == nil ? ", diff not recorded" : ""
      return "Round \(round.number), \(kind) \(Self.time(round.sentAt, now: now))\(recorded)"
    case let .commit(commit):
      let subject = commit.subject.count > 60 ? commit.subject.prefix(59) + "…" : commit.subject[...]
      let age = Date.RelativeFormatStyle(presentation: .named).format(commit.date)
      return "\(commit.id.short)  \(subject.isEmpty ? "" : "\(subject), ")\(age)"
    }
  }

  /// "at 1:14 PM" today, and "on Dec 1 at 1:14 PM" before.
  private static func time(_ date: Date, now: Date) -> String {
    let time = date.formatted(.dateTime.hour().minute())
    guard !Calendar.current.isDate(date, inSameDayAs: now) else { return "at \(time)" }
    return "on \(date.formatted(.dateTime.month(.abbreviated).day())) at \(time)"
  }
}
