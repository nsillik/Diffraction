import CoreGraphics
import Foundation
import Git
import ImageIO

/// One side of an image, decoded for drawing and comparing (see docs/tech-stack.md, "Image diff").
///
/// Both sides are drawn into one working space, chosen for the pair by ``ImageDecoder/workingSpace(for:)``, so
/// they compare pixel for pixel. A large image is downsampled for display to at most
/// ``ImageDecoder/maximumDisplayPixels`` on its long side, so memory stays bounded; its size is still the file's.
nonisolated public struct DecodedImage: @unchecked Sendable {
  /// The image to draw, in the working space. CGImage is immutable, so it is safe to share.
  public let image: CGImage
  /// The file's size, in pixels, before any downsampling.
  public let pixelSize: CGSize
  /// How many pixels make a point, from an `@2x` or `@3x` name.
  public let scale: Int
  /// Whether the image has an alpha channel, so a checkerboard shows through.
  public let hasAlpha: Bool
  /// The file's colour space, by name, such as "kCGColorSpaceSRGB".
  public let colorSpaceName: String?
  /// How many frames the file has. Only the first is drawn.
  public let frameCount: Int
  /// The format git's file name gives.
  public let format: ImageFormat
  /// The file's bits a channel. Past 8, the working space's half floats keep about 11 bits of each.
  public let sourceBitsPerComponent: Int

  /// The size the image is drawn at, in points: its pixels divided by its scale.
  public var pointSize: CGSize {
    CGSize(width: pixelSize.width / CGFloat(scale), height: pixelSize.height / CGFloat(scale))
  }

  /// Whether the drawn image was downsampled from the file's pixels.
  public var isDownsampled: Bool { CGFloat(image.width) < pixelSize.width }
}

/// One side read from its file, in its own colour space, before both sides are drawn into one working space.
nonisolated public struct SourceImage: @unchecked Sendable {
  public let image: CGImage
  public let pixelSize: CGSize
  public let scale: Int
  public let hasAlpha: Bool
  public let frameCount: Int
  public let format: ImageFormat

  /// The colour space its pixels are in: an indexed image's base space, or sRGB if it names none.
  public var colorSpace: CGColorSpace {
    guard let space = image.colorSpace else { return ImageDecoder.sRGB }
    return space.model == .indexed ? (space.baseColorSpace ?? ImageDecoder.sRGB) : space
  }
}

/// The colour space and depth two sides are drawn into, so they compare pixel for pixel.
nonisolated public struct WorkingSpace: @unchecked Sendable, Equatable {
  public let space: CGColorSpace
  public let bitsPerComponent: Int

  public static func == (lhs: WorkingSpace, rhs: WorkingSpace) -> Bool {
    lhs.bitsPerComponent == rhs.bitsPerComponent && CFEqual(lhs.space, rhs.space)
  }
}

public enum ImageDecodeError: Error, Equatable, Sendable, LocalizedError {
  case unreadable

  public var errorDescription: String? {
    switch self {
    case .unreadable: "The image could not be read."
    }
  }
}

/// Decodes image files with ImageIO, off the main actor.
nonisolated public enum ImageDecoder {
  /// The longest side, in pixels, an image is drawn at. A larger image is downsampled for display.
  public static let maximumDisplayPixels = 4_096

  static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
  static let extendedSRGB = CGColorSpace(name: CGColorSpace.extendedSRGB)!

  /// Reads one side, downsampled if large, in its own colour space.
  @concurrent
  public static func source(_ data: Data, format: ImageFormat, scale: Int) async throws -> SourceImage {
    try Task.checkCancellation()
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, options), CGImageSourceGetCount(source) > 0,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { throw ImageDecodeError.unreadable }
    var width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
    var height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
    // An orientation that turns the image a quarter swaps its sides, as the thumbnail below applies it.
    if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (5...8).contains(orientation) {
      swap(&width, &height)
    }
    guard width > 0, height > 0 else { throw ImageDecodeError.unreadable }
    // The thumbnail call decodes only as many pixels as it returns, so a huge file never needs its full size
    // in memory.
    let thumbnailOptions =
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: min(maximumDisplayPixels, Int(max(width, height))),
      ] as CFDictionary
    guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else {
      throw ImageDecodeError.unreadable
    }
    let hasAlpha =
      switch decoded.alphaInfo {
      case .none, .noneSkipFirst, .noneSkipLast: false
      default: true
      }
    return SourceImage(
      image: decoded, pixelSize: CGSize(width: width, height: height), scale: scale, hasAlpha: hasAlpha,
      frameCount: CGImageSourceGetCount(source), format: format)
  }

  /// The space two sides are drawn into. Snapshots are nearly always in one RGB space, which keeps every level
  /// as it is. Greyscale whose 256 greys stay apart in sRGB, such as Gamma 2.2 grey, the usual one, goes into
  /// sRGB; linear grey would merge some, so it does not. Anything else, such as an sRGB image against
  /// a Display P3 one, or a side with more than 8 bits a channel, goes into extended sRGB in half floats: sRGB's
  /// primaries, with values past 0 and 1 for wider colours, which keeps every 8-bit level of sRGB and of Display
  /// P3 apart. Display P3, even at 16 bits or in floats, merges some of sRGB's levels, so two snapshots one level
  /// apart could decode the same.
  public static func workingSpace(for sources: [SourceImage]) -> WorkingSpace {
    let deep = sources.contains { $0.image.bitsPerComponent > 8 }
    let spaces = sources.map(\.colorSpace)
    if !deep, let first = spaces.first {
      if first.model == .rgb, spaces.allSatisfy({ CFEqual($0, first) }) {
        return WorkingSpace(space: first, bitsPerComponent: 8)
      }
      if spaces.allSatisfy({ CFEqual($0, sRGB) || ($0.model == .monochrome && keepsEveryLevelInSRGB($0)) }) {
        return WorkingSpace(space: sRGB, bitsPerComponent: 8)
      }
    }
    return WorkingSpace(space: extendedSRGB, bitsPerComponent: 16)
  }

  /// Whether 256 levels of a grey space stay 256 levels drawn into 8-bit sRGB. Measured, not assumed: Gamma 2.2
  /// grey keeps them, and linear grey keeps 183.
  static func keepsEveryLevelInSRGB(_ space: CGColorSpace) -> Bool {
    guard
      let ramp = CGContext(
        data: nil, width: 256, height: 1, bitsPerComponent: 8, bytesPerRow: 256, space: space,
        bitmapInfo: CGImageAlphaInfo.none.rawValue),
      let pixels = ramp.data?.assumingMemoryBound(to: UInt8.self)
    else { return false }
    for level in 0..<256 { pixels[level] = UInt8(level) }
    guard let image = ramp.makeImage(), let drawn = redraw(image, in: WorkingSpace(space: sRGB, bitsPerComponent: 8)),
      let data = drawn.dataProvider?.data as Data?
    else { return false }
    let bytesPerPixel = drawn.bitsPerPixel / 8
    return Set((0..<256).map { data[$0 * bytesPerPixel] }).count == 256
  }

  /// One side drawn into the working space, with premultiplied alpha.
  public static func render(_ source: SourceImage, in working: WorkingSpace) throws -> DecodedImage {
    guard let image = redraw(source.image, in: working) else { throw ImageDecodeError.unreadable }
    return DecodedImage(
      image: image, pixelSize: source.pixelSize, scale: source.scale, hasAlpha: source.hasAlpha,
      colorSpaceName: source.colorSpace.name as String?, frameCount: source.frameCount, format: source.format,
      sourceBitsPerComponent: source.image.bitsPerComponent)
  }

  /// How many bytes the file's pixels take decoded at full size: 4 a pixel, or 8 past 8 bits a channel.
  static func fullSizeBytes(_ data: Data) -> Int? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
    else { return nil }
    let depth = (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8
    return width * height * (depth > 8 ? 8 : 4)
  }

  /// The file's pixels at full size, with its orientation applied, in its own colour space. For comparing a pair
  /// that was downsampled for display.
  static func fullSize(_ data: Data) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
    else { return nil }
    let options =
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: max(width, height),
      ] as CFDictionary
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
  }

  /// Reads and draws one image on its own, as if it were both sides.
  @concurrent
  public static func decode(_ data: Data, format: ImageFormat, scale: Int) async throws -> DecodedImage {
    let source = try await source(data, format: format, scale: scale)
    return try render(source, in: workingSpace(for: [source]))
  }

  static func redraw(_ image: CGImage, in working: WorkingSpace) -> CGImage? {
    // 16 bits a channel are half floats, for extended sRGB's values past 0 and 1.
    let info: UInt32 =
      working.bitsPerComponent == 16
      ? CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
        | CGBitmapInfo.byteOrder16Little.rawValue
      : CGImageAlphaInfo.premultipliedLast.rawValue
    guard
      let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: working.bitsPerComponent,
        bytesPerRow: 0, space: working.space, bitmapInfo: info)
    else { return nil }
    context.interpolationQuality = .none
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()
  }
}
