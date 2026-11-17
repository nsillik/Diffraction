import Foundation

/// Generated files and lockfiles, which a diff collapses to their counts (see docs/base-features.md,
/// "Navigation and search").
///
/// A file is generated if `.gitattributes` marks it `linguist-generated`, or if it has a lockfile's name and
/// the attribute does not say otherwise. The attribute only hides a diff behind a click: the file stays in
/// the sidebar, counts as changed, and keeps its comments, so a repository's own `.gitattributes` cannot hide
/// a change.
public enum GeneratedFiles {
  /// Lockfiles and other files tools write, by name.
  public static let names: Set<String> = [
    "package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock",
    "Package.resolved", "Podfile.lock", "Cartfile.resolved",
    "Gemfile.lock", "Cargo.lock", "composer.lock", "poetry.lock", "Pipfile.lock", "uv.lock", "pdm.lock",
    "go.sum", "flake.lock", "mix.lock", "pubspec.lock", "packages.lock.json", "gradle.lockfile",
    "deno.lock", "Package.swift.lock",
  ]

  public static func hasLockfileName(_ path: String) -> Bool {
    names.contains((path as NSString).lastPathComponent)
  }
}

extension Git {
  /// Paths per `check-attr` call are bounded by bytes, well under the system's argument limit. Starting
  /// git costs most of a call, so most loads need one.
  static let attributeQueryBytes = 128 << 10

  /// The paths among these that are generated: marked `linguist-generated`, or named like a lockfile and
  /// not marked `-linguist-generated`. As few `check-attr` calls as the byte bound allows, which write nothing.
  func generatedPaths(_ paths: [String], in repository: Repository) async -> Set<String> {
    var generated = Set<String>()
    var decided = Set<String>()
    var chunks: [[String]] = [[]]
    var bytes = 0
    for path in paths {
      let size = path.utf8.count + 1
      if bytes + size > Git.attributeQueryBytes, !chunks[chunks.count - 1].isEmpty {
        chunks.append([])
        bytes = 0
      }
      chunks[chunks.count - 1].append(path)
      bytes += size
    }
    for chunk in chunks where !chunk.isEmpty {
      guard let output = try? await run(["check-attr", "-z", "linguist-generated", "--"] + chunk, in: repository),
        output.status == 0
      else { continue }
      // Triples of path, attribute, value.
      let fields = Git.nullSeparated(output.standardOutput)
      for index in stride(from: 0, to: fields.count - 2, by: 3) {
        switch fields[index + 2] {
        case "set", "true":
          generated.insert(fields[index])
          decided.insert(fields[index])
        case "unset", "false":
          decided.insert(fields[index])
        default:
          continue
        }
      }
    }
    for path in paths where !decided.contains(path) && GeneratedFiles.hasLockfileName(path) { generated.insert(path) }
    return generated
  }
}
