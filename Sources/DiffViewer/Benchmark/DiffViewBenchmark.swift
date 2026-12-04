import AppKit
import Git
import QuartzCore

/// Measures the diff view the way the diff-view spike did, so the numbers compare.
///
/// It opens a floating 1500 × 950 point window holding only the diff view, then measures the first frame,
/// the wait for visible text and colours, 600 frames each of slow and fast vertical scrolling and of a
/// horizontal fling, 40 random jumps, and memory. Frames are paced at 120 Hz by a main-queue timer, and
/// each frame's cost is main-thread busy time from a run-loop observer, so layout and the Core Animation
/// commit count. A frame over 8.3 ms misses the 120 Hz budget. Development only.
public enum DiffViewBenchmark {
  public static func run(document: DiffDocument, repository: Repository) async -> [String: Any] {
    var results: [String: Any] = [:]
    let lineRows = document.lineRowCount
    results["config"] = [
      "diffLines": lineRows, "rows": document.rows.count, "files": document.files.count,
      "fontSize": Double(DiffFont.current.size), "fontFamily": DiffFont.current.family ?? "system",
      "wrapsLines": LineWrapping.current,
    ]
    let memoryBefore = footprintMB()

    let window = NSWindow(
      contentRect: NSRect(x: 80, y: 80, width: 1500, height: 950), styleMask: [.titled, .closable, .resizable],
      backing: .buffered, defer: false)
    window.title = "Diff view benchmark"
    window.isReleasedWhenClosed = false
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.level = .floating

    // Data ready to first frame.
    let start = now()
    let model = DiffViewModel(document: document, repository: repository)
    // `-DiffFontSize 24` on the command line measures another size, and `-DiffWrapLines YES` wrapped lines,
    // without changing the saved settings.
    let scrollView = DiffScrollView(model: model, font: .current, wrapsLines: LineWrapping.current)
    let constructed = now() - start
    scrollView.frame = window.contentView!.bounds
    scrollView.autoresizingMask = [.width, .height]
    window.contentView!.addSubview(scrollView)
    window.orderFrontRegardless()
    frame(window)
    let firstFrame = now() - start
    let view = scrollView.diffView
    results["firstFrame"] = [
      "constructMs": round(constructed), "syncTotalMs": round(firstFrame), "rowUpdates": view.rowUpdates,
      "bitmapsDrawn": view.renderer.bitmapsDrawn,
    ]
    var memory: [String: Double] = ["beforeMB": round(memoryBefore), "afterFirstFrameMB": round(footprintMB())]

    let clock = FrameClock()
    // Text and colours for the first screen arrive asynchronously, then the rows redraw.
    let textStart = now()
    await model.settle()
    frame(window)
    results["visibleTextReadyMs"] = round(now() - textStart + firstFrame)
    // Rows on the first screen whose text is drawn with changed words marked.
    results["wordMarkedSidesOnFirstScreen"] = view.tiledRowViews.reduce(0) { total, row in
      total + DiffSide.allCases.filter { row.drawnTextKey($0)?.marks.isEmpty == false }.count
    }
    _ = await clock.next()

    // Vertical scrolling at two speeds, bouncing at the ends.
    for (label, step) in [("scrollSlow", CGFloat(24)), ("scrollFast", CGFloat(160))] {
      results[label] = await measureFrames(
        clock: clock, window: window, view: view, step: step,
        limit: { max(0, view.layout.height - scrollView.visibleArea.height) },
        apply: { scrollView.scroll(toVisibleTop: $0, forCommand: true) })
    }
    await model.settle()
    memory["afterScrollMB"] = round(footprintMB())

    // A horizontal fling across the widest line.
    scrollView.scroll(toVisibleTop: 0, forCommand: true)
    frame(window)
    results["horizontalFling"] = await measureFrames(
      clock: clock, window: window, view: view, step: 400, limit: { view.maximumHorizontalOffset },
      apply: { view.scrollHorizontally(to: $0) })

    memory["afterFlingMB"] = round(footprintMB())
    memory["afterFlingRowBitmapsMB"] = round(Double(view.tiledRowViews.reduce(0) { $0 + $1.bitmapBytes }) / 1_048_576)

    // Random jumps, as a scroller drag or go-to-line would make.
    var random = SystemRandomNumberGenerator()
    var jumps: [Double] = []
    for _ in 0..<40 {
      let row = Int.random(in: 0..<document.rows.count, using: &random)
      _ = await clock.next()
      _ = clock.takeBusy()
      scrollView.scroll(toVisibleTop: view.layout.scrollTarget(revealingAtTop: row), forCommand: true)
      frame(window)
      for _ in 0..<3 { _ = await clock.next() }
      jumps.append(clock.takeBusy())
    }
    results["jumpsBusy3FramesMs"] = stats(jumps)

    // Showing every hidden line of a collapsed row, as a click or Return does: building the new document,
    // laying it out, and drawing the frame.
    var expansions: [Double] = []
    var revealedRows = 0
    for _ in 0..<20 {
      let start = Int.random(in: 0..<model.document.rows.count, using: &random)
      guard let row = model.document.rows[start...].firstIndex(where: { $0.kind == .collapsed }) else { continue }
      scrollView.scroll(toVisibleTop: view.layout.scrollTarget(revealingAtTop: row), forCommand: true)
      frame(window)
      _ = await clock.next()
      let before = model.document.rows.count
      let began = now()
      model.expand(collapsedRow: row, .all)
      frame(window)
      expansions.append(now() - began)
      revealedRows += model.document.rows.count - before
    }
    results["expandAllMs"] = stats(expansions)
    results["expandedRows"] = revealedRows

    // Searching the whole diff, then scrolling with every match highlighted.
    for query in ["value", "e"] {
      let began = now()
      model.search(query)
      // Until the matches on screen arrive, less the pause that typing waits for, then until the hidden
      // lines are counted too.
      while model.isSearching { await Task.yield() }
      let label = query == "e" ? "searchManyMatches" : "search"
      results[label + "Ms"] = round(now() - began - 120)
      await model.searchTask?.value
      results[label + "HiddenCountedMs"] = round(now() - began - 120)
      results[label + "Matches"] = model.searchMatches.count
      scrollView.scroll(toVisibleTop: 0, forCommand: true)
      frame(window)
      results[label + "ScrollFast"] = await measureFrames(
        clock: clock, window: window, view: view, step: 160,
        limit: { max(0, view.layout.height - scrollView.visibleArea.height) },
        apply: { scrollView.scroll(toVisibleTop: $0, forCommand: true) })
    }
    // A document change with a search on, as a live refresh or a reveal makes: only the changed file is
    // searched again, both passes.
    model.search("value")
    while model.isSearching { await Task.yield() }
    await model.searchTask?.value
    var researches: [Double] = []
    for _ in 0..<10 {
      let start = Int.random(in: 0..<model.document.rows.count, using: &random)
      guard let row = model.document.rows[start...].firstIndex(where: { $0.kind == .collapsed }) else { continue }
      let began = now()
      model.expand(collapsedRow: row, .all)
      await model.searchTask?.value
      researches.append(now() - began)
    }
    results["searchAfterRevealMs"] = stats(researches)
    model.endSearch()

    // Switching layouts, as the toolbar does: the new document, the layout, and the frame that draws it.
    var switches: [Double] = []
    for _ in 0..<10 {
      _ = await clock.next()
      let began = now()
      model.setLayout(model.isUnified ? .sideBySide : .unified)
      frame(window)
      switches.append(now() - began)
    }
    results["switchLayoutMs"] = stats(switches)

    // Resizing the window, as a drag or the inspector opening does. With lines wrapping, every row's visual
    // lines are counted again: the rows near the viewport in the frame, the rest off the main actor.
    var resizes: [Double] = []
    var recounts: [Double] = []
    for index in 0..<10 {
      _ = await clock.next()
      let began = now()
      window.setContentSize(NSSize(width: index.isMultiple(of: 2) ? 1_100 : 1_500, height: 950))
      frame(window)
      resizes.append(now() - began)
      await view.wrapTask?.value
      recounts.append(now() - began)
    }
    results["resizeMs"] = stats(resizes)
    results["resizeCountedMs"] = stats(recounts)
    memory["endMB"] = round(footprintMB())
    // Where the memory is: bitmaps held by tiled rows, and lines held by the typesetting cache.
    memory["rowBitmapsMB"] = round(Double(view.tiledRowViews.reduce(0) { $0 + $1.bitmapBytes }) / 1_048_576)
    memory["tiledRows"] = Double(view.tiledRowViews.count)
    let typeset = view.renderer.typeset.size
    memory["typesetLines"] = Double(typeset.lines)
    memory["typesetMegaUnits"] = round(Double(typeset.units) / 1_000_000)
    memory["typesetVisualMegaUnits"] = round(Double(view.renderer.typeset.typesetVisualUnits) / 1_000_000)
    results["memory"] = memory
    window.close()
    return results
  }

  @MainActor
  private static func measureFrames(
    clock: FrameClock, window: NSWindow, view: DiffDocumentView, step: CGFloat, limit: () -> CGFloat,
    apply: (CGFloat) -> Void
  ) async -> [String: Any] {
    let frames = 600
    var busy: [Double] = []
    var position: CGFloat = 0
    var direction: CGFloat = 1
    let updatesBefore = view.rowUpdates
    let bitmapsBefore = view.renderer.bitmapsDrawn
    _ = await clock.next()
    _ = clock.takeBusy()
    for index in 0..<frames {
      _ = await clock.next()
      let spent = clock.takeBusy()
      if index > 0 { busy.append(spent) }
      let maximum = limit()
      position += direction * step
      if position >= maximum {
        position = maximum
        direction = -1
      }
      if position <= 0 {
        position = 0
        direction = 1
      }
      apply(position)
      frame(window)
    }
    _ = await clock.next()
    busy.append(clock.takeBusy())
    return [
      "pointsPerFrame": Double(step), "frames": busy.count, "busyMs": stats(busy),
      "framesOverBudget": busy.filter { $0 > 1000.0 / 120 }.count,
      "rowUpdatesPerFrame": round(Double(view.rowUpdates - updatesBefore) / Double(frames)),
      "bitmapsPerFrame": round(Double(view.renderer.bitmapsDrawn - bitmapsBefore) / Double(frames)),
    ]
  }

  @MainActor
  private static func frame(_ window: NSWindow) {
    window.contentView?.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    CATransaction.flush()
  }

  private static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }

  private static func round(_ value: Double) -> Double { (value * 100).rounded() / 100 }

  private static func stats(_ values: [Double]) -> [String: Double] {
    guard !values.isEmpty else { return [:] }
    let sorted = values.sorted()
    func percentile(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
    return [
      "p50": round(percentile(0.5)), "p95": round(percentile(0.95)), "p99": round(percentile(0.99)),
      "max": round(sorted.last!), "mean": round(values.reduce(0, +) / Double(values.count)),
    ]
  }

  /// The process's physical footprint, which includes layer backing stores, in megabytes.
  static func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
  }
}

/// Paces frames at 120 Hz on the main queue and sums main-thread busy time between them.
@MainActor
private final class FrameClock {
  private var continuation: CheckedContinuation<Void, Never>?
  private var timer: DispatchSourceTimer?
  private var observer: CFRunLoopObserver?
  private var busy: Double = 0
  private var woke: Double = 0

  init() {
    let observer = CFRunLoopObserverCreateWithHandler(
      nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
    ) { [weak self] _, activity in
      MainActor.assumeIsolated {
        guard let self else { return }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e6
        if activity == .afterWaiting {
          self.woke = now
        } else if self.woke > 0 {
          self.busy += now - self.woke
        }
      }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    self.observer = observer
    let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
    timer.schedule(deadline: .now(), repeating: .nanoseconds(8_333_333), leeway: .nanoseconds(0))
    timer.setEventHandler { [weak self] in
      MainActor.assumeIsolated {
        guard let self, let continuation = self.continuation else { return }
        self.continuation = nil
        continuation.resume()
      }
    }
    timer.resume()
    self.timer = timer
  }

  isolated deinit {
    timer?.cancel()
    if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
  }

  func next() async {
    await withCheckedContinuation { continuation = $0 }
  }

  func takeBusy() -> Double {
    defer { busy = 0 }
    return busy
  }
}
