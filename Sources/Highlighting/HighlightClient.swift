import Dependencies
import Foundation
import Git

/// A language the highlighter knows, such as `swift` or `typescript`.
public struct LanguageID: Hashable, Sendable, CustomStringConvertible {
  public var rawValue: String

  public init(_ rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String { rawValue }
}

/// Identifies a highlight result: the same bytes in the same language always colour the same.
///
/// The language is part of the key because one blob can appear under two names, such as a rename from
/// `notes.txt` to `notes.md`.
public struct HighlightKey: Hashable, Sendable {
  public var content: ObjectID
  /// Nil when no grammar matches, which yields plain text.
  public var language: LanguageID?

  public init(content: ObjectID, language: LanguageID?) {
    self.content = content
    self.language = language
  }
}

/// A file version to highlight.
public struct HighlightRequest: Sendable {
  public var key: HighlightKey
  public var content: FileContent

  public init(content: FileContent, language: LanguageID?) {
    self.key = HighlightKey(content: content.id, language: language)
    self.content = content
  }
}

/// A finished highlight. Every request gets exactly one, even when it could not be coloured.
public struct HighlightResult: Sendable {
  public var key: HighlightKey
  /// Plain when ``outcome`` is not ``Outcome/highlighted``.
  public var text: HighlightedText
  public var outcome: Outcome

  public init(key: HighlightKey, text: HighlightedText, outcome: Outcome) {
    self.key = key
    self.text = text
    self.outcome = outcome
  }

  public enum Outcome: Hashable, Sendable {
    case highlighted
    /// No grammar for the language, or no language.
    case unsupportedLanguage
    /// The file took longer than the time limit.
    case timedOut
  }
}

/// Highlights file versions off the main actor. The seam between the highlighter and the diff viewer.
///
/// The live value arrives with the Tree-sitter work in milestone 1. Previews get ``preview``, which colours
/// a few token kinds by pattern so the view can be built first. Tests must set what they use.
public struct HighlightClient: Sendable {
  /// The language for a path, then the first line for a shebang.
  public var language: @Sendable (_ path: String, _ firstLine: String?) -> LanguageID?
  /// Highlights requests, given in priority order, and yields one result for each in completion order.
  /// Cancelling the iterating task cancels the work that has not finished.
  public var highlight: @Sendable (_ requests: [HighlightRequest]) -> AsyncStream<HighlightResult>

  public init(
    language: @escaping @Sendable (_ path: String, _ firstLine: String?) -> LanguageID?,
    highlight: @escaping @Sendable (_ requests: [HighlightRequest]) -> AsyncStream<HighlightResult>
  ) {
    self.language = language
    self.highlight = highlight
  }
}

extension HighlightClient: DependencyKey {
  public static var liveValue: HighlightClient { unimplementedClient }
  public static var previewValue: HighlightClient { .preview }
  public static var testValue: HighlightClient { unimplementedClient }

  private static var unimplementedClient: HighlightClient {
    HighlightClient(
      language: unimplemented("HighlightClient.language", placeholder: nil),
      highlight: unimplemented("HighlightClient.highlight", placeholder: AsyncStream { $0.finish() })
    )
  }

  /// Colours comments, strings, numbers, keywords, and capitalised names by pattern. Not a parser.
  public static var preview: HighlightClient {
    HighlightClient(
      language: { path, _ in PreviewHighlighter.language(path: path) },
      highlight: { requests in
        AsyncStream { continuation in
          for request in requests {
            continuation.yield(PreviewHighlighter.highlight(request))
          }
          continuation.finish()
        }
      }
    )
  }
}

extension DependencyValues {
  public var highlighter: HighlightClient {
    get { self[HighlightClient.self] }
    set { self[HighlightClient.self] = newValue }
  }
}
