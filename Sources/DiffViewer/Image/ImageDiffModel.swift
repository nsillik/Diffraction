import Dependencies
import Foundation
import Git
import Observation
import OSLog

nonisolated private let logger = Logger(subsystem: "dev.diffraction.Diffraction", category: "image-diff")

/// One image file's two sides, and how they are compared on screen (see docs/base-features.md, "Image diff").
///
/// It loads and decodes both sides off the main actor when made, and again when the file's versions change.
/// It holds one decoded pair at a time, so memory is bounded by two downsampled images.
@MainActor
@Observable
public final class ImageDiffModel {
  /// How the two sides are shown.
  nonisolated public enum Mode: String, CaseIterable, Identifiable, Sendable {
    /// Side by side, with zoom and pan synced.
    case twoUp
    /// One at a time, in place, switched with the toggle.
    case oneUp

    public var id: Self { self }

    public var title: String {
      switch self {
      case .twoUp: "Two-Up"
      case .oneUp: "One-Up"
      }
    }
  }

  /// One side as it stands.
  nonisolated public enum Side: Equatable, Sendable {
    case loading
    case loaded(DecodedImage)
    /// The file has no such side: it was added or deleted.
    case none
    case failed(String)

    public static func == (lhs: Side, rhs: Side) -> Bool {
      switch (lhs, rhs) {
      case (.loading, .loading), (.none, .none): true
      case let (.loaded(a), .loaded(b)): a.image === b.image
      case let (.failed(a), .failed(b)): a == b
      default: false
      }
    }

    public var image: DecodedImage? {
      if case let .loaded(image) = self { image } else { nil }
    }
  }

  public private(set) var file: DiffFile
  public private(set) var old: Side = .loading
  public private(set) var new: Side = .loading
  public var mode: Mode = .twoUp
  /// The side One-Up shows.
  public var oneUpSide: DiffSide = .new
  /// Increases to ask the canvas to fit the images to the view, or to show them at their actual size.
  public private(set) var fitRequest = 0
  public private(set) var actualSizeRequest = 0

  @ObservationIgnored private var comparison: ResolvedComparison
  @ObservationIgnored private var repository: Repository
  @ObservationIgnored private var loading: Task<Void, Never>?
  @ObservationIgnored @Dependency(\.diff) private var diffClient

  public init(file: DiffFile, comparison: ResolvedComparison, repository: Repository) {
    self.file = file
    self.comparison = comparison
    self.repository = repository
    // An added image has no old side and a deleted one no new side, so One-Up shows the side there is.
    if file.new == nil { oneUpSide = .old }
    load()
  }

  isolated deinit {
    loading?.cancel()
  }

  public var path: String { file.path }

  /// Shows a newer version of the file, such as after a refresh. Sides whose blob is the same are kept.
  public func update(file: DiffFile, comparison: ResolvedComparison, repository: Repository) {
    let changed = file.old?.blob != self.file.old?.blob || file.new?.blob != self.file.new?.blob
    self.file = file
    self.comparison = comparison
    self.repository = repository
    if changed { load() }
  }

  /// Switches One-Up to the other side, where there is one.
  public func toggleSide() {
    let other: DiffSide = oneUpSide == .old ? .new : .old
    guard file.side(other) != nil else { return }
    oneUpSide = other
  }

  public func fitTapped() { fitRequest += 1 }
  public func actualSizeTapped() { actualSizeRequest += 1 }

  /// Waits for both sides to load. For tests.
  public func settle() async {
    await loading?.value
  }

  private func load() {
    loading?.cancel()
    old = file.old?.blob == nil ? .none : .loading
    new = file.new?.blob == nil ? .none : .loading
    let client = diffClient
    let (file, comparison, repository) = (file, comparison, repository)
    loading = Task { [weak self] in
      async let oldSide = Self.side(.old, of: file, comparison: comparison, repository: repository, client: client)
      async let newSide = Self.side(.new, of: file, comparison: comparison, repository: repository, client: client)
      let (old, new) = await (oldSide, newSide)
      guard !Task.isCancelled, let self else { return }
      self.old = old
      self.new = new
    }
  }

  /// Loads and decodes one side, off the main actor.
  @concurrent
  nonisolated private static func side(
    _ side: DiffSide, of file: DiffFile, comparison: ResolvedComparison, repository: Repository, client: DiffClient
  ) async -> Side {
    guard let sideFile = file.side(side), sideFile.blob != nil else { return .none }
    let format = ImageFormat(path: sideFile.path) ?? file.imageFormat ?? .png
    do {
      let data = try await client.imageBytes(repository, ContentRequest(comparison: comparison, file: file, side: side))
      let image = try await ImageDecoder.decode(data, format: format, scale: ImageFormat.scale(of: sideFile.path))
      return .loaded(image)
    } catch is CancellationError {
      return .loading
    } catch {
      logger.error("Could not show \(sideFile.path, privacy: .public) (\(side == .old ? "old" : "new")): \(error.localizedDescription, privacy: .public)")
      return .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
    }
  }
}
