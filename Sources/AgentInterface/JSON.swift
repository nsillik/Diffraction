import Foundation

/// A JSON value: the MCP server's messages and tool schemas, and the CLI's `--json` output.
public enum JSON: Sendable, Hashable, Codable {
  case null
  case bool(Bool)
  case int(Int64)
  case double(Double)
  case string(String)
  case array([JSON])
  case object([String: JSON])

  public init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int64.self) {
      self = .int(value)
    } else if let value = try? container.decode(Double.self) {
      self = .double(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([JSON].self) {
      self = .array(value)
    } else if let value = try? container.decode([String: JSON].self) {
      self = .object(value)
    } else {
      throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not JSON.")
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case let .bool(value): try container.encode(value)
    case let .int(value): try container.encode(value)
    case let .double(value): try container.encode(value)
    case let .string(value): try container.encode(value)
    case let .array(value): try container.encode(value)
    case let .object(value): try container.encode(value)
    }
  }

  public subscript(key: String) -> JSON? {
    if case let .object(object) = self { return object[key] }
    return nil
  }

  public var string: String? {
    if case let .string(value) = self { return value }
    return nil
  }

  public var bool: Bool? {
    if case let .bool(value) = self { return value }
    return nil
  }

  public var int: Int64? {
    switch self {
    case let .int(value): value
    case let .double(value) where value == value.rounded(): Int64(exactly: value)
    default: nil
    }
  }

  public var array: [JSON]? {
    if case let .array(value) = self { return value }
    return nil
  }

  public var object: [String: JSON]? {
    if case let .object(value) = self { return value }
    return nil
  }

  /// Encodes any Encodable value as JSON.
  public static func from(_ value: some Encodable) throws -> JSON {
    try JSONDecoder().decode(JSON.self, from: JSONEncoder().encode(value))
  }

  /// One line with sorted keys, safe for newline-delimited framing: JSON escapes every newline in strings.
  public func encodedLine() -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(self)) ?? Data("null".utf8)
  }

  public func prettyString() -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
    return String(decoding: (try? encoder.encode(self)) ?? Data(), as: UTF8.self)
  }

  /// This object with `other`'s keys added or replaced.
  public func merging(_ other: [String: JSON]) -> JSON {
    guard case var .object(object) = self else { return self }
    for (key, value) in other { object[key] = value }
    return .object(object)
  }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral
{
  public init(stringLiteral value: String) { self = .string(value) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(integerLiteral value: Int64) { self = .int(value) }
  public init(arrayLiteral elements: JSON...) { self = .array(elements) }
  public init(dictionaryLiteral elements: (String, JSON)...) {
    self = .object(Dictionary(elements, uniquingKeysWith: { $1 }))
  }
  public init(nilLiteral: ()) { self = .null }
}
