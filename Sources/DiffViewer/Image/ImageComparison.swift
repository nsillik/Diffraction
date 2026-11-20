import CoreGraphics
import CoreImage
import Foundation
import Git

/// What changed between an image's two sides (see docs/tech-stack.md, "Image diff").
///
/// Both sides are drawn top left on one grid, in their working space, and compared pixel by pixel. A pixel only
/// one side covers has changed. The grid is the files' pixels. Only a pair too large to decode at full size within
/// ``ImageComparer/fullSizeBudget`` is compared at the size it was downsampled to for display, and is then
/// approximate.
nonisolated public struct ImageChange: @unchecked Sendable {
  /// Pixels that differ by more than ``tolerance``. When ``isApproximate``, the reduced grid's count scaled to the
  /// files' pixels.
  public let changedPixels: Int
  /// Pixels either side covers, in the files' pixels.
  public let comparedPixels: Int
  /// The changed pixels' bounding box, in the files' pixels from the top left, or nil when none changed.
  public let bounds: CGRect?
  /// How many 8-bit levels a channel may differ by and still count as the same. 0 compares exactly.
  public let tolerance: Int
  /// Why ``tolerance`` is not 0.
  public let toleranceReason: ToleranceReason?
  /// Whether the pair was compared at reduced size, because it was too large to decode at full size within the
  /// budget. A small change can then be missed.
  public let isApproximate: Bool
  /// Whether a side had more than 8 bits a channel, which the working space's half floats round.
  public let roundsDeepLevels: Bool
  /// What Difference shows, at the size the images are shown: both greyed and dimmed, new over old, with red
  /// wherever a pixel changed. A changed pixel marks the shown pixel it falls in, so even one stays visible. Its
  /// background is clear, so the canvas shows through in light and dark.
  public let highlight: CGImage
  /// The larger of the two sides' sizes, in the files' pixels, which ``highlight`` covers.
  public let pixelSize: CGSize

  nonisolated public enum ToleranceReason: Sendable, Equatable {
    /// JPEG and HEIC re-encode with noise, so a side's levels move a little with no real change. It names the
    /// lossy formats, such as "JPEG", "HEIC", or "JPEG and HEIC".
    case lossy(String)
    /// The sides were in different colour spaces, so converting them rounds.
    case converted
  }

  /// The share of compared pixels that changed, from 0 to 1.
  public var fraction: Double {
    comparedPixels == 0 ? 0 : Double(changedPixels) / Double(comparedPixels)
  }
}

nonisolated public enum ImageComparer {
  /// How many levels JPEG or HEIC noise may move a channel. Re-encoding a JPEG at the same quality moves most
  /// pixels by 1 or 2.
  public static let lossyTolerance = 3
  /// How many levels converting between colour spaces may round a channel. An 8-bit sRGB colour stored as 8-bit
  /// Display P3 comes back within 1 level for 82% of colours and within 3 for 97%, measured on a lattice of 4,096;
  /// a few dark, saturated ones move up to 7, and still show as changed.
  public static let convertedTolerance = 3
  /// Rows compared at a time, so only a band of each side is unpacked.
  static let bandRows = 256
  /// How many bytes both sides may take decoded at full size, to compare a pair that was downsampled for
  /// display at the files' own pixels. Two 8-bit 9,000 × 6,000 images take 432 MB. A larger pair is compared at
  /// reduced size. The full-size images are released once the comparison is done.
  public static let fullSizeBudget = 512 * 1_024 * 1_024

  /// Compares both sides, off the main actor. It checks for cancellation between bands. When a side was
  /// downsampled for display, it decodes both `files` at full size, within `budget`, and compares those.
  @concurrent
  public static func compare(
    _ old: DecodedImage, _ new: DecodedImage, files: (old: Data, new: Data)? = nil, budget: Int = fullSizeBudget
  ) async throws -> ImageChange {
    var full: (old: CGImage, new: CGImage)?
    if old.isDownsampled || new.isDownsampled, let files,
      let oldBytes = ImageDecoder.fullSizeBytes(files.old), let newBytes = ImageDecoder.fullSizeBytes(files.new),
      oldBytes + newBytes <= budget
    {
      try Task.checkCancellation()
      if let a = ImageDecoder.fullSize(files.old), let b = ImageDecoder.fullSize(files.new) { full = (a, b) }
    }
    return try compareNow(old, new, full: full)
  }

  static func compareNow(
    _ old: DecodedImage, _ new: DecodedImage, full: (old: CGImage, new: CGImage)? = nil
  ) throws -> ImageChange {
    guard let space = new.image.colorSpace, old.image.bitsPerComponent == new.image.bitsPerComponent else {
      throw ImageDecodeError.unreadable
    }
    let deep = new.image.bitsPerComponent == 16
    // The scale the images are shown at: 1, unless a side was downsampled, then the smaller of the two sides'.
    let shownScale = min(
      CGFloat(old.image.width) / old.pixelSize.width, CGFloat(new.image.width) / new.pixelSize.width, 1)
    // The pair is compared at the files' pixels, from the full-size images when a side was downsampled, or, over
    // the budget, at the shown scale.
    let exact = full != nil || shownScale == 1
    let scale = exact ? 1 : shownScale
    let union = CGSize(width: max(old.pixelSize.width, new.pixelSize.width), height: max(old.pixelSize.height, new.pixelSize.height))
    func grid(_ scale: CGFloat) -> (Int, Int) {
      (max(1, Int((union.width * scale).rounded())), max(1, Int((union.height * scale).rounded())))
    }
    let (width, height) = grid(scale)
    // The mask is at the shown size, for Difference's image.
    let (maskWidth, maskHeight) = grid(shownScale)
    let toMask = shownScale / scale
    let oldSize = (Int((old.pixelSize.width * scale).rounded()), Int((old.pixelSize.height * scale).rounded()))
    let newSize = (Int((new.pixelSize.width * scale).rounded()), Int((new.pixelSize.height * scale).rounded()))
    let oldDrawn = full?.old ?? old.image
    let newDrawn = full?.new ?? new.image

    let lossyFormats = [ImageFormat.jpeg, .heic].filter { [old.format, new.format].contains($0) }
    let lossy = !lossyFormats.isEmpty
    // Sides in different spaces were converted into half floats, which rounds; sides in one space were not.
    let converted = deep && old.colorSpaceName != new.colorSpaceName
    let reason: ImageChange.ToleranceReason? =
      lossy ? .lossy(lossyFormats.map { $0 == .jpeg ? "JPEG" : "HEIC" }.joined(separator: " and ")) : converted ? .converted : nil
    let tolerance = lossy ? lossyTolerance : converted ? convertedTolerance : 0

    let info: UInt32 =
      deep
      ? CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
        | CGBitmapInfo.byteOrder16Little.rawValue
      : CGImageAlphaInfo.premultipliedLast.rawValue
    let bandRows = min(Self.bandRows, height)
    func band() -> CGContext? {
      let context = CGContext(
        data: nil, width: width, height: bandRows, bitsPerComponent: deep ? 16 : 8, bytesPerRow: 0, space: space,
        bitmapInfo: info)
      context?.interpolationQuality = .none
      return context
    }
    // The mask is grey, white where a pixel changed. Alpha-only bitmaps need no colour space, which Swift's
    // CGContext cannot be given.
    guard let oldBand = band(), let newBand = band(),
      let maskContext = CGContext(
        data: nil, width: maskWidth, height: maskHeight, bitsPerComponent: 8, bytesPerRow: maskWidth,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
      let maskBytes = maskContext.data?.assumingMemoryBound(to: UInt8.self)
    else { throw ImageDecodeError.unreadable }
    memset(maskBytes, 0, maskWidth * maskHeight)

    var changed = 0
    var compared = 0
    var minX = Int.max
    var minY = Int.max
    var maxX = -1
    var maxY = -1
    // A half float's difference counts once it passes the tolerance by more than half a level of rounding.
    let floatLimit = (Float(tolerance) + 0.5) / 255

    var top = 0
    while top < height {
      try Task.checkCancellation()
      let rows = min(bandRows, height - top)
      for (context, image, size) in [(oldBand, oldDrawn, oldSize), (newBand, newDrawn, newSize)] {
        context.clear(CGRect(x: 0, y: 0, width: width, height: bandRows))
        // Bitmap rows run top down in memory, and the context's y up, so the band's first row is the grid's `top`.
        context.draw(
          image,
          in: CGRect(x: 0, y: CGFloat(top + bandRows - size.1), width: CGFloat(size.0), height: CGFloat(size.1)))
      }
      let rowBytes = oldBand.bytesPerRow
      let bytesPerPixel = oldBand.bitsPerPixel / 8
      guard let a = oldBand.data, let b = newBand.data else { throw ImageDecodeError.unreadable }
      for row in 0..<rows {
        let y = top + row
        let inOldRow = y < oldSize.1
        let inNewRow = y < newSize.1
        guard inOldRow || inNewRow else { break }
        let oldRow = a.advanced(by: row * rowBytes)
        let newRow = b.advanced(by: row * rowBytes)
        let maskRow = maskBytes.advanced(by: min(maskHeight - 1, Int(CGFloat(y) * toMask)) * maskWidth)
        // Where both sides cover the row, identical bytes are identical pixels, so a row of a snapshot that did
        // not change is passed over in one comparison of its memory.
        var start = 0
        if inOldRow && inNewRow {
          let overlap = min(oldSize.0, newSize.0)
          if memcmp(oldRow, newRow, overlap * bytesPerPixel) == 0 {
            compared += overlap
            start = overlap
          }
        }
        for x in start..<width {
          let inOld = inOldRow && x < oldSize.0
          let inNew = inNewRow && x < newSize.0
          guard inOld || inNew else { continue }
          compared += 1
          var differs = inOld != inNew
          if !differs {
            if deep {
              let p = oldRow.assumingMemoryBound(to: Float16.self).advanced(by: x * 4)
              let q = newRow.assumingMemoryBound(to: Float16.self).advanced(by: x * 4)
              for channel in 0..<4 where abs(Float(p[channel]) - Float(q[channel])) > floatLimit {
                differs = true
                break
              }
            } else {
              let p = oldRow.assumingMemoryBound(to: UInt8.self).advanced(by: x * 4)
              let q = newRow.assumingMemoryBound(to: UInt8.self).advanced(by: x * 4)
              for channel in 0..<4 where abs(Int(p[channel]) - Int(q[channel])) > tolerance {
                differs = true
                break
              }
            }
          }
          guard differs else { continue }
          changed += 1
          maskRow[toMask == 1 ? x : min(maskWidth - 1, Int(CGFloat(x) * toMask))] = 255
          minX = min(minX, x)
          maxX = max(maxX, x)
          minY = min(minY, y)
          maxY = max(maxY, y)
        }
      }
      top += rows
    }
    try Task.checkCancellation()
    guard let mask = maskContext.makeImage(),
      let highlight = highlight(
        old: old, new: new, mask: mask, grid: CGSize(width: maskWidth, height: maskHeight), scale: shownScale,
        space: space)
    else { throw ImageDecodeError.unreadable }
    var bounds: CGRect?
    if maxX >= 0 {
      // Back to the files' pixels, outward, so a downsampled grid's box still covers the change.
      let x0 = (CGFloat(minX) / scale).rounded(.down)
      let y0 = (CGFloat(minY) / scale).rounded(.down)
      let x1 = min(union.width, (CGFloat(maxX + 1) / scale).rounded(.up))
      let y1 = min(union.height, (CGFloat(maxY + 1) / scale).rounded(.up))
      bounds = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
    // A downsampled grid's pixel stands for 1 / scale² of the files'.
    let area = 1 / (scale * scale)
    return ImageChange(
      changedPixels: Int((CGFloat(changed) * area).rounded()), comparedPixels: Int((CGFloat(compared) * area).rounded()),
      bounds: bounds, tolerance: tolerance, toleranceReason: reason,
      isApproximate: !exact, roundsDeepLevels: [old, new].contains { $0.sourceBitsPerComponent > 8 },
      highlight: highlight, pixelSize: union)
  }

  /// One Core Image context for every comparison. It is thread-safe, and costly to make.
  private static let context = CIContext(options: [.cacheIntermediates: false])

  /// Difference's image, with Core Image: both sides greyed and dimmed to a third, new over old, with red where
  /// the mask is white. Drawn at 8 bits in sRGB, which is enough to show where.
  private static func highlight(
    old: DecodedImage, new: DecodedImage, mask: CGImage, grid: CGSize, scale: CGFloat, space: CGColorSpace
  ) -> CGImage? {
    let extent = CGRect(origin: .zero, size: grid)
    // Each side top left on the grid: Core Image's y runs up, so a side sits at the grid's height less its own.
    func placed(_ side: DecodedImage) -> CIImage {
      let image = CIImage(cgImage: side.image, options: [.colorSpace: space]).samplingNearest()
      let factor = side.pixelSize.width * scale / CGFloat(side.image.width)
      let height = side.pixelSize.height * scale
      return image.transformed(by: CGAffineTransform(scaleX: factor, y: factor))
        .transformed(by: CGAffineTransform(translationX: 0, y: grid.height - height))
    }
    let both = placed(new).composited(over: placed(old))
    let dimmed =
      both
      .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
      .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.35)])
    let red = CIImage(color: CIColor(red: 1, green: 0.15, blue: 0.1)).cropped(to: extent)
    let output = red.applyingFilter(
      "CIBlendWithMask",
      parameters: [kCIInputBackgroundImageKey: dimmed, kCIInputMaskImageKey: CIImage(cgImage: mask).samplingNearest()])
    let image = context.createCGImage(
      output.cropped(to: extent), from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    // The context would otherwise keep what it drew from, the size of both sides, until the next comparison.
    context.clearCaches()
    return image
  }
}
