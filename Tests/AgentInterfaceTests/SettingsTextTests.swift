import Foundation
import Testing

@testable import AgentInterface

/// Inserting allow-list entries into a settings file's own text.
@Suite struct SettingsTextTests {
  func add(_ text: String) throws -> String {
    try SettingsText.addingAllowEntries(["A", "B"], to: text, path: "settings.json")
  }

  @Test func anEmptyFileGetsAWholeObject() throws {
    #expect(try add("") == "{\n  \"permissions\": {\n    \"allow\": [\n      \"A\",\n      \"B\"\n    ]\n  }\n}\n")
  }

  @Test func aMultilineListGrowsInItsOwnLayout() throws {
    let text = "{\n    \"x\": 0.1,\n    \"permissions\": {\n        \"allow\": [\n            \"Z\"\n        ]\n    }\n}\n"
    #expect(
      try add(text)
        == "{\n    \"x\": 0.1,\n    \"permissions\": {\n        \"allow\": [\n            \"Z\",\n            \"A\",\n            \"B\"\n        ]\n    }\n}\n")
  }

  @Test func anInlineListStaysInline() throws {
    #expect(try add(#"{"permissions": {"allow": ["Z"]}, "y": 1e3}"#) == #"{"permissions": {"allow": ["Z", "A", "B"]}, "y": 1e3}"#)
  }

  @Test func anEmptyListIsFilled() throws {
    let text = "{\n  \"permissions\": {\n    \"allow\": []\n  }\n}"
    #expect(try add(text) == "{\n  \"permissions\": {\n    \"allow\": [\n      \"A\",\n      \"B\"\n    ]\n  }\n}")
  }

  @Test func permissionsWithoutAllowGainIt() throws {
    let text = "{\n  \"permissions\": {\n    \"deny\": [\"C\"]\n  }\n}"
    #expect(
      try add(text) == "{\n  \"permissions\": {\n    \"allow\": [\n      \"A\",\n      \"B\"\n    ],\n    \"deny\": [\"C\"]\n  }\n}")
    #expect(try add(#"{"permissions": {}}"#).contains(#""allow": ["#))
  }

  @Test func aFileWithoutPermissionsGainsThem() throws {
    let text = "{\n  \"model\": \"opus\",\n  \"n\": 0.10\n}\n"
    let edited = try add(text)
    #expect(edited.hasPrefix("{\n  \"permissions\": {\n    \"allow\": [\n      \"A\",\n      \"B\"\n    ]\n  },\n  \"model\""))
    #expect(edited.hasSuffix("\"n\": 0.10\n}\n"))
    #expect(try add("{}").contains("\"permissions\""))
  }

  @Test func otherBytesAreUntouched() throws {
    let text = #"{"b": 2, "a": {"allow": [1]}, "permissions": {"allow": ["Z"], "ask": [0.1]}, "z": "é\""}"#
    let edited = try add(text)
    #expect(edited.replacingOccurrences(of: #", "A", "B""#, with: "") == text)
  }

  @Test(arguments: ["[1]", "{\"a\": }", "{\"a\": 1} trailing", "nope"])
  func malformedJSONIsRefused(text: String) {
    #expect(throws: SetupError.self) { try add(text) }
  }
}
