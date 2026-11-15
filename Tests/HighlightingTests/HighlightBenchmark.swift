import Foundation
import Git
import Testing

@testable import Highlighting

/// Reproduces the Tree-sitter spike's headline measurements, so regressions show.
///
/// It runs only when `HIGHLIGHT_BENCHMARK_CORPUS` names the spike's corpus folder, which holds `files/` and
/// `changesets/`. Run it in Release, because Debug builds the grammars without optimisation:
///
///     TEST_RUNNER_HIGHLIGHT_BENCHMARK_CORPUS=<corpus> xcodebuild test -workspace Diffraction.xcworkspace \
///       -scheme Diffraction -configuration Release -destination 'platform=macOS,arch=arm64' \
///       -derivedDataPath build/DerivedData-release ENABLE_TESTABILITY=YES \
///       "-only-testing:HighlightingTests/HighlightBenchmark"
///
/// xcodebuild passes `TEST_RUNNER_` variables from its own environment to the tests, without the prefix.
///
/// It prints Markdown tables with the spike's figures beside them. It does not fail on time, because other
/// processes on the machine move the figures by two times or more. Process CPU time per run is printed too: it
/// stays flat as workers are added unless the workers contend with each other.
private let benchmarkCorpus = ProcessInfo.processInfo.environment["HIGHLIGHT_BENCHMARK_CORPUS"].map {
  URL(filePath: $0, directoryHint: .isDirectory)
}

@Suite(.serialized, .enabled(if: benchmarkCorpus != nil))
struct HighlightBenchmark {

  /// Single files, with the spike's median total in milliseconds (FINDINGS.md, "Parse and highlight one file").
  static let files: [(name: String, language: LanguageID, spikeMilliseconds: Double)] = [
    ("swift-M.swift", .swift, 15.4),
    ("swift-XL.swift", .swift, 108),
    ("ts-L.ts", .typescript, 78.6),
    ("ts-XL.ts", .typescript, 406),
    ("tsx-L.tsx", .tsx, 50.7),
    ("py-M.py", .python, 11.8),
    ("rs-M.rs", .rust, 27.3),
    ("go-XL.go", .go, 104),
    ("js-min.js", .javascript, 36.6),
    ("json-min.json", .json, 51.7),
    ("md-M.md", .markdown, 13.1),
    ("md-XL.md", .markdown, 404),
    ("c-L.c", .c, 26.7),
  ]

  @Test func singleFiles() throws {
    let corpus = try #require(benchmarkCorpus)
    var table = [
      "| File | Lines | KB | Median ms | Spike ms | Ratio | Runs |", "|---|---|---|---|---|---|---|",
    ]
    for file in HighlightBenchmark.files {
      let url = corpus.appending(path: "files/\(file.name)")
      guard let bytes = try? Data(contentsOf: url) else { continue }
      let text = FileContent(id: ObjectID(String(repeating: "0", count: 40)), decoding: Array(bytes))
      let support = try #require(LanguageRegistry.shared.support(for: file.language))
      let highlighter = Highlighter()
      var options = HighlightOptions()
      options.cpuLimit = nil
      var result = try highlighter.highlight(text, support: support, options: options)
      var times: [Double] = []
      for _ in 0..<5 {
        let elapsed = try ContinuousClock().measure {
          result = try highlighter.highlight(text, support: support, options: options)
        }
        times.append(elapsed.milliseconds)
      }
      let median = times.sorted()[times.count / 2]
      let ratio = median / file.spikeMilliseconds
      table.append(
        "| \(file.name) | \(text.lineCount) | \(bytes.count / 1024) | \(format(median)) | \(format(file.spikeMilliseconds)) "
          + "| \(format(ratio))× | \(result.runCount) |")
    }
    report("Single files, one thread, median of 5", table)
  }

  /// Both versions of every changed file with a language, through the pool, with one worker and with one per
  /// performance core. Figures are the spike's medians from FINDINGS.md, "Changeset throughput".
  @Test(arguments: [("swift-syntax", 50, 527.3, 61.3), ("ruff", 500, 1463.8, 186.5)])
  func changeset(name: String, fileCount: Int, spikeOneWorker: Double, spikeAllWorkers: Double) async throws {
    let corpus = try #require(benchmarkCorpus)
    let folder = corpus.appending(path: "changesets/\(name)")
    let manifest = try String(contentsOf: folder.appending(path: "manifest.tsv"), encoding: .utf8)
    var requests: [HighlightRequest] = []
    var lines = 0
    var files = 0
    for path in manifest.split(separator: "\n").map(String.init) where files < fileCount {
      guard let language = LanguageDetection.language(path: path, firstLine: nil) else { continue }
      var sides: [HighlightRequest] = []
      for side in ["old", "new"] {
        guard let data = try? Data(contentsOf: folder.appending(path: "\(side)/\(path)")) else { continue }
        let id = ObjectID("\(side)\(files)".padding(toLength: 40, withPad: "0", startingAt: 0))
        let content = FileContent(id: id, decoding: Array(data))
        lines += content.lineCount
        sides.append(HighlightRequest(content: content, language: language))
      }
      guard !sides.isEmpty else { continue }
      requests += sides
      files += 1
    }

    var table = [
      "| Workers | Median ms | Spike ms | Ratio | CPU s per run | Outcomes |", "|---|---|---|---|---|---|",
    ]
    let widths = [(1, spikeOneWorker), (4, nil), (8, nil), (HighlightPool.defaultWidth, spikeAllWorkers)]
    for (width, spike) in widths {
      var times: [Double] = []
      var outcomes: [HighlightResult.Outcome: Int] = [:]
      let cpuBefore = processCPUSeconds()
      for _ in 0..<3 {
        outcomes = [:]
        let elapsed = await ContinuousClock().measure {
          for await result in HighlightPool.run(requests, width: width) { outcomes[result.outcome, default: 0] += 1 }
        }
        times.append(elapsed.milliseconds)
      }
      let cpu = (processCPUSeconds() - cpuBefore) / 3
      let median = times.sorted()[1]
      let summary = outcomes.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", ")
      let spikeText = spike.map(format) ?? "–"
      let ratio = spike.map { format(median / $0) + "×" } ?? "–"
      table.append(
        "| \(width) | \(format(median)) | \(spikeText) | \(ratio) | \(String(format: "%.2f", cpu)) | \(summary) |")
      #expect(outcomes[.highlighted] == requests.count)
    }
    report("Changeset \(name): \(files) files, \(requests.count) versions, \(lines) lines", table)
  }

  @Test func lineLookup() throws {
    let corpus = try #require(benchmarkCorpus)
    let data = try Data(contentsOf: corpus.appending(path: "files/ts-XL.ts"))
    let text = try highlight(String(decoding: data, as: UTF8.self), .typescript)
    var total = 0
    let rounds = 20
    let elapsed = ContinuousClock().measure {
      for _ in 0..<rounds {
        for line in 1...text.lineCount { total &+= text.runs(line: line).count }
      }
    }
    let nanoseconds = elapsed.milliseconds * 1_000_000 / Double(rounds * text.lineCount)
    report("Line lookup, ts-XL.ts", ["| ns per line | Spike ns | Runs counted |", "|---|---|---|",
      "| \(format(nanoseconds)) | 7.4 | \(total) |"])
  }

  /// User and system CPU time of this process so far. Flat across worker counts means no contention.
  private func processCPUSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
  }

  private func report(_ title: String, _ lines: [String]) {
    print("\n### \(title)\n\n" + lines.joined(separator: "\n") + "\n")
  }

  private func format(_ value: Double) -> String {
    value >= 100 ? String(format: "%.0f", value) : String(format: "%.1f", value)
  }
}

extension Duration {
  var milliseconds: Double {
    Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
  }
}
