import CoreGraphics
import Testing

@testable import DiffViewer
@testable import Diffraction

/// The image diff's line on what changed (see docs/ux.md, "Image diff").
@MainActor
@Suite struct ImageSummaryTests {
  static let mask = CGContext(
    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!

  static func change(
    changed: Int, of compared: Int, bounds: CGRect? = nil, tolerance: Int = 0,
    reason: ImageChange.ToleranceReason? = nil, approximate: Bool = false, deep: Bool = false
  ) -> ImageChange {
    ImageChange(
      changedPixels: changed, comparedPixels: compared, bounds: bounds, tolerance: tolerance, toleranceReason: reason,
      isApproximate: approximate, roundsDeepLevels: deep, highlight: mask, pixelSize: CGSize(width: 300, height: 200))
  }

  @Test func theSummarySaysHowMuchAndWhere() {
    #expect(ImageDiffView.summary(of: Self.change(changed: 0, of: 60_000)).text == "No pixels changed")
    #expect(
      ImageDiffView.summary(of: Self.change(changed: 6, of: 60_000, bounds: CGRect(x: 150, y: 100, width: 3, height: 2))).text
        == "6 pixels changed, in 3 \u{00D7} 2 px at 150, 100")
    #expect(
      ImageDiffView.summary(of: Self.change(changed: 1, of: 60_000, bounds: CGRect(x: 0, y: 0, width: 1, height: 1))).text
        == "1 pixel changed, in 1 \u{00D7} 1 px at 0, 0")
    #expect(
      ImageDiffView.summary(of: Self.change(changed: 1_920, of: 60_000, bounds: CGRect(x: 0, y: 0, width: 300, height: 200))).text
        == "3.2% of pixels changed, in 300 \u{00D7} 200 px at 0, 0")
    #expect(
      ImageDiffView.summary(of: Self.change(changed: 30_000, of: 60_000, bounds: CGRect(x: 0, y: 0, width: 300, height: 200))).text
        == "50% of pixels changed, in 300 \u{00D7} 200 px at 0, 0")
  }

  /// How it was compared shows in short on the line, and in full in its help.
  @Test func theSummaryNotesHowItCompared() {
    let summary = ImageDiffView.summary(
      of: Self.change(changed: 2, of: 100, tolerance: 3, reason: .lossy("JPEG"), approximate: true, deep: true))
    #expect(summary.text == "2.0% of pixels changed (JPEG noise ignored, compared at reduced size, 16-bit levels rounded)")
    #expect(summary.help.contains("Re-encoding JPEG adds noise, so differences of up to 3 levels a channel are ignored."))
    #expect(summary.help.contains("approximate"))
    #expect(ImageDiffView.summary(of: Self.change(changed: 0, of: 100, tolerance: 3, reason: .lossy("HEIC"))).text
      == "No pixels changed (HEIC noise ignored)")
    #expect(ImageDiffView.summary(of: Self.change(changed: 0, of: 100, tolerance: 3, reason: .converted)).text
      == "No pixels changed (colour rounding ignored)")
  }

  /// At reduced size a small change can be averaged away, so finding none is not said to mean none changed, and
  /// the help does not say every pixel was compared.
  @Test func findingNothingAtReducedSizeIsNotNoChange() {
    let summary = ImageDiffView.summary(of: Self.change(changed: 0, of: 100, approximate: true))
    #expect(summary.text == "No change found at reduced size")
    #expect(!summary.help.contains("Every pixel is compared"))
    #expect(summary.help.contains("averaged away"))
  }
}
