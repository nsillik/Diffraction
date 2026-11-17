import Foundation
import SQLiteData

/// A list of paths stored as one compact JSON array, such as `["a.swift","b/c.txt"]`.
///
/// StructuredQueries' own JSON representation pretty-prints in debug builds, so the stored text would
/// differ between builds. This always writes the compact form, and reads either.
public struct PathList: QueryBindable, Hashable, Sendable {
  public var queryOutput: [String]

  public init(queryOutput: [String]) {
    self.queryOutput = queryOutput
  }

  public var queryBinding: QueryBinding {
    do {
      return .text(String(decoding: try JSONEncoder().encode(queryOutput), as: UTF8.self))
    } catch {
      return .invalid(error)
    }
  }

  public init(decoder: inout some QueryDecoder) throws {
    let text = try String(decoder: &decoder)
    queryOutput = try JSONDecoder().decode([String].self, from: Data(text.utf8))
  }
}
