import CoreGraphics
import Foundation
import Git
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import DiffViewer

/// Comparing an image's two sides pixel by pixel (see docs/tech-stack.md, "Image diff").
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ImageComparisonTests {
  /// An opaque PNG, `width` by `height`, whose pixel at x, y from the top left is `pixel(x, y)` as 8-bit RGB.
  static func png(
    _ width: Int, _ height: Int, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
    pixel: (Int, Int) -> (UInt8, UInt8, UInt8) = { _, _ in (255, 128, 0) }
  ) -> Data {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
    for y in 0..<height {
      for x in 0..<width {
        let (r, g, b) = pixel(x, y)
        let offset = y * width * 4 + x * 4
        bytes[offset] = r
        bytes[offset + 1] = g
        bytes[offset + 2] = b
      }
    }
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
  }

  /// Both sides drawn into the working space chosen for the pair, as the model does. `format` is what the
  /// file's name says, which sets the tolerance.
  static func pair(_ old: Data, _ new: Data, format: ImageFormat = .png) async throws -> (DecodedImage, DecodedImage) {
    let a = try await ImageDecoder.source(old, format: format, scale: 1)
    let b = try await ImageDecoder.source(new, format: format, scale: 1)
    let working = ImageDecoder.workingSpace(for: [a, b])
    return (try ImageDecoder.render(a, in: working), try ImageDecoder.render(b, in: working))
  }

  static func compare(_ old: Data, _ new: Data, format: ImageFormat = .png) async throws -> ImageChange {
    let (a, b) = try await pair(old, new, format: format)
    return try await ImageComparer.compare(a, b)
  }

  /// The highlight's pixel at x, y from the top left, as 8-bit RGBA.
  static func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
    let context = CGContext(
      data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
    let offset = y * image.width * 4 + x * 4
    return (0..<4).map { bytes[offset + $0] }
  }

  @Test func identicalImagesHaveNoChange() async throws {
    let change = try await Self.compare(Self.png(40, 30), Self.png(40, 30))
    #expect(change.changedPixels == 0)
    #expect(change.comparedPixels == 1_200)
    #expect(change.bounds == nil)
    #expect(change.tolerance == 0 && change.toleranceReason == nil)
    #expect(!change.isApproximate && !change.roundsDeepLevels)
  }

  /// A snapshot that changed by one level in a small block is found, with the block as its box, and drawn red.
  @Test func aOneLevelChangeIsFoundWithItsBox() async throws {
    let changed = Self.png(300, 200) { x, y in
      (150..<153).contains(x) && (100..<102).contains(y) ? (255, 129, 0) : (255, 128, 0)
    }
    let change = try await Self.compare(Self.png(300, 200), changed)
    #expect(change.changedPixels == 6)
    #expect(change.bounds == CGRect(x: 150, y: 100, width: 3, height: 2))
    #expect(change.fraction == 6.0 / 60_000)
    #expect(change.pixelSize == CGSize(width: 300, height: 200))

    let red = Self.pixel(change.highlight, 151, 101)
    #expect(red[0] > 200 && red[1] < 80 && red[3] == 255)
    // Elsewhere, the image is grey and dimmed to about a third, so the canvas shows through.
    let dimmed = Self.pixel(change.highlight, 10, 10)
    #expect((80...100).contains(dimmed[3]))
    #expect(abs(Int(dimmed[0]) - Int(dimmed[1])) <= 2 && abs(Int(dimmed[1]) - Int(dimmed[2])) <= 2)
  }

  /// Images of different sizes line up top left. A pixel only one covers has changed, and one neither covers is
  /// not compared.
  @Test func differentSizesCompareFromTheTopLeft() async throws {
    let change = try await Self.compare(Self.png(100, 50), Self.png(120, 40))
    // The new image's extra columns, 20 × 40, and the old image's extra rows, 100 × 10.
    #expect(change.changedPixels == 800 + 1_000)
    #expect(change.comparedPixels == 100 * 50 + 120 * 40 - 100 * 40)
    #expect(change.bounds == CGRect(x: 0, y: 0, width: 120, height: 50))
    #expect(change.pixelSize == CGSize(width: 120, height: 50))
  }

  /// JPEG and HEIC noise of a few levels is not a change; more is.
  @Test func lossyFormatsIgnoreTheirNoise() async throws {
    let noisy = Self.png(20, 20) { x, _ in x < 10 ? (255, 128, 0) : (252, 131, 3) }
    let quiet = try await Self.compare(Self.png(20, 20), noisy, format: .jpeg)
    #expect(quiet.changedPixels == 0)
    #expect(quiet.tolerance == ImageComparer.lossyTolerance && quiet.toleranceReason == .lossy("JPEG"))
    let heic = try await Self.compare(Self.png(20, 20), noisy, format: .heic)
    #expect(heic.toleranceReason == .lossy("HEIC") && heic.changedPixels == 0)

    let changed = Self.png(20, 20) { x, _ in x < 10 ? (255, 128, 0) : (255, 124, 0) }
    #expect(try await Self.compare(Self.png(20, 20), changed, format: .jpeg).changedPixels == 200)
    // A PNG is lossless, so the same three levels are a change.
    #expect(try await Self.compare(Self.png(20, 20), noisy).changedPixels == 200)
  }

  /// The same colour in sRGB and in Display P3 is no change once converted, though rounding moved it a little.
  @Test func convertedSpacesIgnoreTheirRounding() async throws {
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
    // The P3 file stores the sRGB orange converted to P3, rounded to 8 bits as an encoder would.
    let orange = CGColor(colorSpace: sRGB, components: [1, 128.0 / 255, 0, 1])!.converted(
      to: p3, intent: .defaultIntent, options: nil)!.components!
    let level = { (value: CGFloat) in UInt8((value * 255).rounded()) }
    let inP3 = Self.png(10, 10, space: p3) { _, _ in (level(orange[0]), level(orange[1]), level(orange[2])) }
    let change = try await Self.compare(Self.png(10, 10), inP3)
    #expect(change.toleranceReason == .converted)
    #expect(change.changedPixels == 0)
  }

  /// A pair downsampled for display is compared at the files' own pixels, so one pixel changed by one level in a
  /// 10,000-pixel-wide image is found, exactly. It still marks Difference's image, which is at the shown size.
  @Test func aDownsampledPairIsComparedAtFullSize() async throws {
    let old = Self.png(10_000, 200)
    let new = Self.png(10_000, 200) { x, y in x == 5_000 && y == 100 ? (255, 129, 0) : (255, 128, 0) }
    let (a, b) = try await Self.pair(old, new)
    #expect(a.isDownsampled && b.isDownsampled)
    let change = try await ImageComparer.compare(a, b, files: (old, new))
    #expect(!change.isApproximate)
    #expect(change.changedPixels == 1)
    #expect(change.comparedPixels == 2_000_000)
    #expect(change.bounds == CGRect(x: 5_000, y: 100, width: 1, height: 1))
    #expect(change.highlight.width == b.image.width)
    let shown = Double(b.image.width) / 10_000
    let red = Self.pixel(change.highlight, Int(5_000 * shown), Int(100 * shown))
    #expect(red[0] > 200 && red[1] < 80 && red[3] == 255)
  }

  /// A pair too large for the budget is compared at the size it was downsampled to, and says it is approximate,
  /// with its box in the file's pixels.
  @Test func aLargeImageIsComparedApproximately() async throws {
    let original = Self.png(6_000, 20)
    let changed = Self.png(6_000, 20) { x, _ in (3_000..<3_020).contains(x) ? (0, 0, 255) : (255, 128, 0) }
    let (a, b) = try await Self.pair(original, changed)
    let change = try await ImageComparer.compare(a, b, files: (original, changed), budget: 1_000)
    #expect(change.isApproximate)
    #expect(change.pixelSize == CGSize(width: 6_000, height: 20))
    let box = try #require(change.bounds)
    #expect(box.minX <= 3_000 && box.maxX >= 3_020)
    #expect(box.width < 40)
    // Counts are in the file's pixels, near the 400 that changed; downsampling smears the block's edges.
    #expect((300...600).contains(change.changedPixels), "\(change.changedPixels) of \(change.comparedPixels)")
    #expect((115_000...125_000).contains(change.comparedPixels))
  }

  @Test func aCancelledComparisonStops() async throws {
    let (a, b) = try await Self.pair(Self.png(10, 10), Self.png(10, 10))
    // The test holds the main actor, so the task is cancelled before it starts.
    let task = Task { try await ImageComparer.compare(a, b) }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
  }
}
