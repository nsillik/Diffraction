import Foundation
import Git
import Testing

@testable import ReviewStore

/// The spike's swift-syntax clone, if the run names one.
private let reanchoringCorpus = ProcessInfo.processInfo.environment["DIFFRACTION_REANCHOR_CORPUS"]

/// The row-identity spike's synthetic re-anchoring cases, replayed against ``Reanchoring``.
///
/// The spike (`nsillik-tmp/spikes/row-identity`, `Sources/riq/Labelled.swift`) made each case from a real
/// swift-syntax file, a commented range, and one edit whose right outcome is known by construction. This
/// ports its generator unchanged, seeds included, so the same cases come back. It is opt-in, because it needs
/// the spike's swift-syntax clone:
///
///     TEST_RUNNER_DIFFRACTION_REANCHOR_CORPUS=…/row-identity/corpus/swift-syntax xcodebuild test …
///       -only-testing:ReviewStoreTests/ReanchoringCorpusTests
@Suite(.serialized, .enabled(if: reanchoringCorpus != nil, "Set DIFFRACTION_REANCHOR_CORPUS"))
struct ReanchoringCorpusTests {
  static var corpus: String? { reanchoringCorpus }

  /// The spike's development set: files at `c4872164993`, file seed 11, case seed 3.
  @Test func theDevelopmentSet() async throws {
    let tally = try await run(revision: "c4872164993225f1ad35cafb70aeae2c2917ac84", fileSeed: 11, caseSeed: 3)
    // The spike scored 571 right, 0 wrong anchors, and 29 wrongly outdated.
    #expect(tally.wrongAnchor == 0)
    #expect(tally.correct >= 560)
  }

  /// The spike's held-out set: files at `10810776a`, file seed 101, case seed 202.
  @Test func theHeldOutSet() async throws {
    let tally = try await run(revision: "10810776a", fileSeed: 101, caseSeed: 202)
    // The spike scored 567 right, 0 wrong anchors, and 33 wrongly outdated.
    #expect(tally.wrongAnchor == 0)
    #expect(tally.correct >= 555)
  }

  struct Tally: CustomStringConvertible {
    var correct = 0
    var wrongAnchor = 0
    var wronglyOutdated = 0
    var otherStatus = 0
    var byOperation: [String: [Verdict: Int]] = [:]

    var description: String {
      let rows = byOperation.keys.sorted().map { operation in
        let counts = byOperation[operation]!
        return "\(operation): \(counts[.correct] ?? 0) / \(counts[.wrongAnchor] ?? 0) / \(counts[.wronglyOutdated] ?? 0) / \(counts[.otherStatus] ?? 0)"
      }
      return "correct \(correct), wrong anchor \(wrongAnchor), wrongly outdated \(wronglyOutdated), other status \(otherStatus)\n"
        + rows.joined(separator: "\n")
    }
  }

  enum Verdict { case correct, wrongAnchor, wronglyOutdated, otherStatus }

  func run(revision: String, fileSeed: UInt64, caseSeed: UInt64) async throws -> Tally {
    let repository = try #require(Self.corpus)
    let files = try await Self.files(repository: repository, revision: revision, seed: fileSeed)
    let cases = Self.makeCases(files: files, perOperation: 25, seed: caseSeed)
    #expect(cases.count == 600)
    var tally = Tally()
    for item in cases {
      let verdict = Self.score(Self.anchor(item), item.expect)
      switch verdict {
      case .correct: tally.correct += 1
      case .wrongAnchor: tally.wrongAnchor += 1
      case .wronglyOutdated: tally.wronglyOutdated += 1
      case .otherStatus: tally.otherStatus += 1
      }
      tally.byOperation[item.operation, default: [:]][verdict, default: 0] += 1
    }
    print("Re-anchoring corpus at \(revision):\n\(tally)")
    return tally
  }

  // MARK: Re-anchoring a case as the app does

  struct Placed {
    var status: AnchorStatus
    var path: String?
    var lines: ClosedRange<Int>?
  }

  static func anchor(_ item: Case) -> Placed {
    // The comment's file now, following a rename by line similarity, as the diff does.
    var path = item.path
    var current = item.current[item.path]
    if current == nil {
      var best: (String, FileContent, Double)?
      for (candidate, content) in item.current where !item.previousPaths.contains(candidate) {
        let similarity = lineSimilarity(item.original, content)
        if similarity >= 0.5, similarity > (best?.2 ?? 0) { best = (candidate, content, similarity) }
      }
      if let best {
        path = best.0
        current = best.1
      }
    }
    let elsewhere = item.current.sorted { $0.key < $1.key }.map {
      Reanchoring.OtherFile(path: $0.key, current: $0.value, base: item.baseline[$0.key])
    }
    let anchor = Reanchoring.Context(original: item.original, current: current)
      .anchor(lines: item.start...item.end, elsewhere: elsewhere, path: current == nil ? nil : path)
    return Placed(status: anchor.status, path: anchor.status == .outdated ? nil : (anchor.path ?? path), lines: anchor.lines)
  }

  static func lineSimilarity(_ a: FileContent, _ b: FileContent) -> Double {
    var counts: [String: Int] = [:]
    for line in 1...max(1, a.lineCount) where a.lineCount > 0 { counts[a.line(line), default: 0] += 1 }
    var shared = 0
    for line in 1...max(1, b.lineCount) where b.lineCount > 0 {
      if let count = counts[b.line(line)], count > 0 {
        counts[b.line(line)] = count - 1
        shared += 1
      }
    }
    return Double(shared) / Double(max(a.lineCount, b.lineCount, 1))
  }

  /// The spike's scoring: an anchor must be where expected, and a changed one inside the expected region.
  static func score(_ placed: Placed, _ expect: Expect) -> Verdict {
    let expectsAnchor = expect.status != "outdated"
    let anchored = placed.status != .outdated
    if !expectsAnchor { return anchored ? .wrongAnchor : .correct }
    guard anchored, let lines = placed.lines else { return .wronglyOutdated }
    if placed.path != expect.path { return .wrongAnchor }
    let located: Bool
    if let low = expect.regionStart, let high = expect.regionEnd {
      located = lines.lowerBound >= low - 1 && lines.upperBound <= high + 1 && lines.lowerBound <= high
        && lines.upperBound >= low
    } else {
      located = lines.lowerBound == expect.start && lines.upperBound == expect.end
    }
    if !located { return .wrongAnchor }
    func kind(_ status: String) -> String { ["current", "whitespace"].contains(status) ? "intact" : status }
    let got = kind(placed.status.rawValue)
    let wanted = kind(expect.status)
    if got == wanted || (expect.regionStart != nil && ["changed", "moved"].contains(got) && ["changed", "moved"].contains(wanted)) {
      return .correct
    }
    return .otherStatus
  }

  // MARK: The spike's generator, ported

  struct Expect {
    var status: String
    var path: String?
    var start: Int
    var end: Int
    var regionStart: Int? = nil
    var regionEnd: Int? = nil
  }

  struct Case {
    var operation: String
    var path: String
    var start: Int
    var end: Int
    var original: FileContent
    var current: [String: FileContent]
    var previousPaths: Set<String>
    var baseline: [String: FileContent]
    var expect: Expect
  }

  struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(max(1, n))) }
    mutating func range(_ a: Int, _ b: Int) -> Int { a + int(b - a + 1) }
  }

  static func version(_ lines: [String], crlf: Bool = false) -> FileContent {
    let separator = crlf ? "\r\n" : "\n"
    let bytes = Array((lines.joined(separator: separator) + separator).utf8)
    return FileContent(id: GitHash.blobID(bytes), decoding: bytes)
  }

  static func lines(_ content: FileContent) -> [String] {
    (1...max(1, content.lineCount)).map { content.line($0) }
  }

  static func identifierCharacters(_ text: String) -> Int {
    text.utf8.count { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x5F || $0 >= 0x80 }
  }

  /// Renames one identifier of at least three characters, a realistic small edit.
  static func editLine(_ text: String, _ random: inout Random) -> String {
    var tokens: [Range<String.Index>] = []
    var index = text.startIndex
    while index < text.endIndex {
      if text[index].isLetter {
        let start = index
        while index < text.endIndex, text[index].isLetter || text[index].isNumber || text[index] == "_" {
          index = text.index(after: index)
        }
        if text.distance(from: start, to: index) >= 3 { tokens.append(start..<index) }
      } else {
        index = text.index(after: index)
      }
    }
    guard !tokens.isEmpty else { return text + " // edited" }
    let token = tokens[random.int(tokens.count)]
    var edited = text
    edited.replaceSubrange(token, with: String(text[token]) + "Renamed")
    return edited
  }

  static func files(repository: String, revision: String, seed: UInt64) async throws -> [(String, FileContent)] {
    let git = Git(
      executable: "/usr/bin/git", pathVariable: "/usr/bin:/bin",
      additionalEnvironment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"], lfsPointerFilter: nil)
    let listing = try await git.output(["ls-tree", "-r", "--name-only", revision], in: repository)
    let names = String(decoding: listing, as: UTF8.self).split(separator: "\n").map(String.init)
      .filter { $0.hasSuffix(".swift") && !$0.contains("generated") && $0.hasPrefix("Sources/") }
    var random = Random(state: seed)
    var files: [(String, FileContent)] = []
    var tries = 0
    while files.count < 60 && tries < 2000 {
      tries += 1
      let name = names[random.int(names.count)]
      if files.contains(where: { $0.0 == name }) { continue }
      let bytes = Array(try await git.output(["cat-file", "blob", "\(revision):\(name)"], in: repository))
      let content = FileContent(id: GitHash.blobID(bytes), decoding: bytes)
      if content.lineCount >= 150, content.lineCount <= 3000 { files.append((name, content)) }
    }
    return files
  }

  static func makeCases(files: [(String, FileContent)], perOperation: Int, seed: UInt64) -> [Case] {
    var random = Random(state: seed)
    var cases: [Case] = []
    let donors = files.map { lines($0.1) }
    let operations = [
      "insertAbove", "deleteAbove", "insertBelow", "insertInside", "editOneLine", "editSingle", "editAll", "splitLine",
      "deleteRange", "replaceUnrelated", "moveWithinFile", "moveToOtherFile", "renameFile", "renameAndEdit", "reindent",
      "crlf", "trailingWhitespace", "copyElsewhere", "deleteWithDuplicate", "lowSigDelete", "lowSigInsertAbove",
      "moveAndEdit", "revertAddedBlock", "manyEditsAbove",
    ]
    for operation in operations {
      var made = 0
      var attempts = 0
      while made < perOperation && attempts < perOperation * 50 {
        attempts += 1
        let fileIndex = random.int(files.count)
        let (path, original) = files[fileIndex]
        var text = lines(original)
        guard text.count >= 80 else { continue }
        let lowSig = operation.hasPrefix("lowSig")
        var length = lowSig ? 1 : random.range(1, 5)
        if ["insertInside", "editOneLine", "splitLine"].contains(operation) { length = random.range(2, 5) }
        if operation == "editSingle" { length = 1 }
        let start = random.range(30, text.count - 30 - length)
        let end = start + length - 1
        let block = Array(text[(start - 1)..<end])
        let blockSig = block.reduce(0) { $0 + identifierCharacters($1) }
        if lowSig {
          if identifierCharacters(text[start - 1]) >= 3 { continue }
        } else if blockSig < 24 || block.contains(where: { identifierCharacters($0) < 3 }) && operation == "editSingle" {
          continue
        }
        let blockText = block.map { $0.filter { !$0.isWhitespace } }
        func occurrences(_ m: [String]) -> Int {
          var count = 0
          let squeezed = m.map { $0.filter { !$0.isWhitespace } }
          if squeezed.count >= blockText.count {
            for index in 0...(squeezed.count - blockText.count)
            where Array(squeezed[index..<(index + blockText.count)]) == blockText {
              count += 1
            }
          }
          return count
        }
        if !lowSig && occurrences(text) != 1 { continue }
        let donor = donors[(fileIndex + 1 + random.int(files.count - 1)) % files.count]
        func donorLines(_ n: Int) -> [String] {
          let at = random.int(max(1, donor.count - n))
          return Array(donor[at..<min(donor.count, at + n)])
        }
        var stored = original
        var current: [String: FileContent] = [:]
        var currentPath = path
        var expect = Expect(status: "current", path: path, start: start, end: end)
        var baseline: [String: FileContent] = [:]
        let otherIndex = (fileIndex + 1 + random.int(files.count - 1)) % files.count
        switch operation {
        case "insertAbove":
          let k = random.range(1, 40)
          let at = random.range(1, start - 1)
          text.insert(contentsOf: donorLines(k), at: at - 1)
          expect = Expect(status: "current", path: path, start: start + k, end: end + k)
        case "deleteAbove":
          let k = random.range(1, min(20, start - 2))
          let at = random.range(1, start - k)
          text.removeSubrange((at - 1)..<(at - 1 + k))
          expect = Expect(status: "current", path: path, start: start - k, end: end - k)
        case "insertBelow":
          let at = random.range(end + 1, text.count)
          text.insert(contentsOf: donorLines(random.range(1, 30)), at: at - 1)
        case "insertInside":
          let inserted = donorLines(2)
          text.insert(contentsOf: inserted, at: start)
          expect = Expect(
            status: "changed", path: path, start: start, end: end + inserted.count, regionStart: start,
            regionEnd: end + inserted.count)
        case "editOneLine":
          let k = random.range(start, end)
          guard identifierCharacters(text[k - 1]) >= 3 else { continue }
          text[k - 1] = editLine(text[k - 1], &random)
          expect = Expect(status: "changed", path: path, start: start, end: end, regionStart: start, regionEnd: end)
        case "editSingle":
          guard identifierCharacters(text[start - 1]) >= 6 else { continue }
          text[start - 1] = editLine(text[start - 1], &random)
          expect = Expect(status: "changed", path: path, start: start, end: start, regionStart: start, regionEnd: start)
        case "editAll":
          for k in start...end where identifierCharacters(text[k - 1]) >= 3 { text[k - 1] = editLine(text[k - 1], &random) }
          expect = Expect(status: "changed", path: path, start: start, end: end, regionStart: start, regionEnd: end)
        case "splitLine":
          let k = random.range(start, end)
          let line = text[k - 1]
          let firstText = line.firstIndex(where: { $0 != " " }) ?? line.startIndex
          let spaces = line.indices.filter { line[$0] == " " && $0 > firstText }
          guard spaces.count >= 2 else { continue }
          let at = spaces[spaces.count / 2]
          text.replaceSubrange((k - 1)...(k - 1), with: [String(line[..<at]), "    " + String(line[line.index(after: at)...])])
          expect = Expect(status: "changed", path: path, start: start, end: end + 1, regionStart: start, regionEnd: end + 1)
        case "deleteRange", "revertAddedBlock":
          text.removeSubrange((start - 1)..<end)
          expect = Expect(status: "outdated", path: nil, start: 0, end: 0)
        case "replaceUnrelated":
          text.replaceSubrange((start - 1)..<end, with: donorLines(length))
          expect = Expect(status: "outdated", path: nil, start: 0, end: 0)
        case "moveWithinFile", "moveAndEdit":
          var cut = Array(text[(start - 1)..<end])
          text.removeSubrange((start - 1)..<end)
          var at: Int
          repeat { at = random.range(1, text.count) } while abs(at - start) < 30
          if operation == "moveAndEdit" {
            let k = random.int(cut.count)
            if identifierCharacters(cut[k]) >= 3 { cut[k] = editLine(cut[k], &random) } else { continue }
          }
          text.insert(contentsOf: cut, at: at - 1)
          expect =
            operation == "moveWithinFile"
            ? Expect(status: "moved", path: path, start: at, end: at + length - 1)
            : Expect(status: "moved", path: path, start: at, end: at + length - 1, regionStart: at, regionEnd: at + length - 1)
        case "moveToOtherFile":
          let cut = Array(text[(start - 1)..<end])
          text.removeSubrange((start - 1)..<end)
          let (otherPath, otherVersion) = files[otherIndex]
          guard otherPath != path else { continue }
          var other = lines(otherVersion)
          let at = random.range(1, other.count)
          other.insert(contentsOf: cut, at: at - 1)
          current[otherPath] = version(other)
          baseline[otherPath] = otherVersion
          expect = Expect(status: "moved", path: otherPath, start: at, end: at + length - 1)
        case "renameFile", "renameAndEdit":
          currentPath = path.replacingOccurrences(of: ".swift", with: "Renamed.swift")
          var k = 0
          if operation == "renameAndEdit" {
            k = 3
            text.insert(contentsOf: donorLines(3), at: 0)
            text[text.count - 5] = editLine(text[text.count - 5], &random)
          }
          expect = Expect(status: "current", path: currentPath, start: start + k, end: end + k)
        case "reindent":
          text = text.map { $0.isEmpty ? $0 : "    " + $0 }
          expect = Expect(status: "whitespace", path: path, start: start, end: end)
        case "crlf":
          current[path] = version(text, crlf: true)
          expect = Expect(status: "whitespace", path: path, start: start, end: end)
        case "trailingWhitespace":
          for k in stride(from: 0, to: text.count, by: 3) { text[k] += "  " }
          for k in start...end { text[k - 1] = text[k - 1].replacingOccurrences(of: "    ", with: "\t") }
          expect = Expect(status: "whitespace", path: path, start: start, end: end)
        case "copyElsewhere":
          let at = random.range(1, start - 10)
          text.insert(contentsOf: block, at: at - 1)
          expect = Expect(status: "current", path: path, start: start + length, end: end + length)
        case "deleteWithDuplicate":
          var withCopy = text
          let at = random.range(end + 10, withCopy.count)
          withCopy.insert(contentsOf: block, at: at - 1)
          stored = version(withCopy)
          withCopy.removeSubrange((start - 1)..<end)
          text = withCopy
          expect = Expect(status: "outdated", path: nil, start: 0, end: 0)
        case "lowSigDelete":
          text.remove(at: start - 1)
          expect = Expect(status: "outdated", path: nil, start: 0, end: 0)
        case "lowSigInsertAbove":
          let k = random.range(1, 20)
          text.insert(contentsOf: donorLines(k), at: random.range(0, start - 2))
          expect = Expect(status: "current", path: path, start: start + k, end: end + k)
        case "manyEditsAbove":
          var shift = 0
          for _ in 0..<4 {
            let at = random.range(1, start - 2 + shift)
            if random.int(2) == 0 {
              let inserted = donorLines(random.range(1, 6))
              text.insert(contentsOf: inserted, at: at - 1)
              shift += inserted.count
            } else if identifierCharacters(text[at - 1]) >= 3 {
              text[at - 1] = editLine(text[at - 1], &random)
            }
          }
          expect = Expect(status: "current", path: path, start: start + shift, end: end + shift)
        default:
          continue
        }
        if current[currentPath] == nil { current[currentPath] = version(text) }
        // Distractors: a few other real files are also in the diff.
        for k in 0..<6 {
          let (distractorPath, distractor) = files[(fileIndex + 7 + k * 5) % files.count]
          if distractorPath != path && current[distractorPath] == nil {
            current[distractorPath] = distractor
            baseline[distractorPath] = distractor
          }
        }
        if baseline[currentPath] == nil { baseline[currentPath] = original }
        var previousPaths = Set(current.keys)
        previousPaths.remove(currentPath)
        previousPaths.insert(path)
        if operation == "renameFile" || operation == "renameAndEdit" { previousPaths.remove(currentPath) }
        cases.append(
          Case(
            operation: operation, path: path, start: start, end: end, original: stored, current: current,
            previousPaths: previousPaths, baseline: baseline, expect: expect))
        made += 1
      }
    }
    return cases
  }
}
