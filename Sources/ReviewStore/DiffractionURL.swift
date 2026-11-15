import Foundation
import Git

/// A request to open a comparison in a window.
public struct DiffRequest: Hashable, Sendable {
  /// An absolute path inside the repository. The CLI always sends the top level.
  public var repositoryPath: String
  public var comparison: Comparison
  /// A one-time token from the CLI, showing that the user ran `diffraction` themselves (see ``Handoff``).
  public var handoffToken: String?

  public init(repositoryPath: String, comparison: Comparison = .workingTree, handoffToken: String? = nil) {
    self.repositoryPath = repositoryPath
    self.comparison = comparison
    self.handoffToken = handoffToken
  }
}

/// Where a `diffraction://` URL leads.
public enum DiffractionRoute: Hashable, Sendable {
  case diff(DiffRequest)
}

public enum DiffractionURLError: Error, Equatable, Sendable, LocalizedError {
  case wrongScheme(String?)
  case unknownRoute(String)
  case missingRepository
  case relativeRepositoryPath(String)
  case conflictingComparisons
  case invalidValue(parameter: String, value: String)
  case repeatedParameter(String)

  public var errorDescription: String? {
    switch self {
    case let .wrongScheme(scheme): "The link's scheme is \(scheme ?? "missing"), not diffraction."
    case let .unknownRoute(route): "Diffraction does not know how to open “\(route)” links."
    case .missingRepository: "The link does not name a repository."
    case let .relativeRepositoryPath(path): "The repository path in the link is not absolute: \(path)"
    case .conflictingComparisons: "The link asks for more than one of staged, rev, and pr."
    case let .invalidValue(parameter, value): "The link's \(parameter) value is not valid: \(value)"
    case let .repeatedParameter(parameter): "The link gives \(parameter) more than once."
    }
  }
}

/// Builds and parses `diffraction://` URLs (see docs/tech-stack.md, "URL scheme").
///
/// URLs only open and navigate. Any web page can invoke the scheme, so parsing is strict.
public enum DiffractionURL {
  public static let scheme = "diffraction"

  /// The query parameter that carries a CLI handoff token.
  static let handoffParameter = "handoff"

  public static func url(for request: DiffRequest) -> URL {
    var items: [(String, String)] = [("repo", request.repositoryPath)]
    switch request.comparison {
    case .workingTree: break
    case .staged: items.append(("staged", "1"))
    case let .revision(revision): items.append(("rev", revision))
    case let .pullRequest(number): items.append(("pr", String(number)))
    }
    if let token = request.handoffToken { items.append((handoffParameter, token)) }
    var components = URLComponents()
    components.scheme = scheme
    components.host = "diff"
    components.percentEncodedQuery = items.map { "\($0)=\(encode($1))" }.joined(separator: "&")
    // Every component is set from encoded ASCII, so this cannot fail.
    return components.url!
  }

  public static func parse(_ url: URL) throws(DiffractionURLError) -> DiffractionRoute {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      throw .unknownRoute(url.absoluteString)
    }
    guard components.scheme?.lowercased() == scheme else { throw .wrongScheme(components.scheme) }
    let route = (components.host ?? "").lowercased()
    guard route == "diff", components.path.isEmpty || components.path == "/" else {
      throw .unknownRoute(route + components.path)
    }

    var parameters: [String: String] = [:]
    for item in components.queryItems ?? [] {
      guard parameters[item.name] == nil else { throw .repeatedParameter(item.name) }
      parameters[item.name] = item.value ?? ""
    }

    guard let repository = parameters["repo"], !repository.isEmpty else { throw .missingRepository }
    guard repository.hasPrefix("/") else { throw .relativeRepositoryPath(repository) }
    guard !repository.contains("\0") else { throw .invalidValue(parameter: "repo", value: repository) }
    let repositoryPath = URL(fileURLWithPath: repository).standardizedFileURL.path

    let comparisonParameters = ["staged", "rev", "pr"].filter { parameters[$0] != nil }
    guard comparisonParameters.count <= 1 else { throw .conflictingComparisons }

    var comparison = Comparison.workingTree
    if let staged = parameters["staged"] {
      guard ["1", "true", "yes"].contains(staged.lowercased()) else {
        throw .invalidValue(parameter: "staged", value: staged)
      }
      comparison = .staged
    }
    if let revision = parameters["rev"] {
      // A leading dash would reach git as an option.
      guard isValidRevision(revision) else { throw .invalidValue(parameter: "rev", value: revision) }
      comparison = .revision(revision)
    }
    if let pullRequest = parameters["pr"] {
      guard let number = Int(pullRequest), number > 0 else { throw .invalidValue(parameter: "pr", value: pullRequest) }
      comparison = .pullRequest(number)
    }

    var token: String?
    if let value = parameters[handoffParameter] {
      guard Handoff.isWellFormedToken(value) else { throw .invalidValue(parameter: handoffParameter, value: value) }
      token = value
    }

    return .diff(DiffRequest(repositoryPath: repositoryPath, comparison: comparison, handoffToken: token))
  }

  static func isValidRevision(_ revision: String) -> Bool {
    !revision.isEmpty && !revision.hasPrefix("-")
      && !revision.unicodeScalars.contains { $0.properties.generalCategory == .control }
  }

  private static let unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")

  private static func encode(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
  }
}
