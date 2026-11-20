import CoreGraphics
import Foundation
import Git
import ImageIO

/// One side of an image, decoded for drawing (see docs/tech-stack.md, "Image diff").
///
/// The pixels are drawn into one working colour space, Display P3, so an sRGB image and a P3 image of the same
/// colours look and compare the same. A large image is downsampled for display to at most
/// ``ImageDecoder/maximumDisplayPixels`` on its long side, so memory stays bounded; its size is still the
/// file's.
nonisolated public struct DecodedImage: @unchecked Sendable {
  /// The image to draw, in the working colour space. CGImage is immutable, so it is safe to share.
  public let image: CGImage
  /// The file's size, in pixels, before any downsampling.
  public let pixelSize: CGSize
  /// How many pixels make a point, from an `@2x` or `@3x` name.
  public let scale: Int
  /// Whether the image has an alpha channel, so a checkerboard shows through.
  public let hasAlpha: Bool
  /// The file's colour space, by name, such as "sRGB IEC61966-2.1".
  public let colorSpaceName: String?
  /// How many frames the file has. Only the first is drawn.
  public let frameCount: Int
  /// The format git's file name gives.
  public let format: ImageFormat

  /// The size the image is drawn at, in points: its pixels divided by its scale.
  public var pointSize: CGSize {
    CGSize(width: pixelSize.width / CGFloat(scale), height: pixelSize.height / CGFloat(scale))
  }

  /// Whether the drawn image was downsampled from the file's pixels.
  public var isDownsampled: Bool { CGFloat(image.width) < pixelSize.width }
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

  /// The working colour space images are drawn into.
  public static let workingSpace = CGColorSpace(name: CGColorSpace.displayP3)!

  @concurrent
  public static func decode(_ data: Data, format: ImageFormat, scale: Int) async throws -> DecodedImage {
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
    try Task.checkCancellation()
    let hasAlpha =
      switch decoded.alphaInfo {
      case .none, .noneSkipFirst, .noneSkipLast: false
      default: true
      }
    guard let image = redraw(decoded) else { throw ImageDecodeError.unreadable }
    return DecodedImage(
      image: image, pixelSize: CGSize(width: width, height: height), scale: scale, hasAlpha: hasAlpha,
      colorSpaceName: decoded.colorSpace?.name as String?, frameCount: CGImageSourceGetCount(source), format: format)
  }

  /// The image drawn into the working space, 8 bits a channel with premultiplied alpha.
  static func redraw(_ image: CGImage) -> CGImage? {
    guard
      let context = CGContext(
        data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: workingSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.interpolationQuality = .none
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return context.makeImage()
  }
}
