import ConcurrencyExtras
import CoreGraphics
import Dependencies
import Foundation
import Git
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import DiffViewer

/// Decoding images and loading both sides of an image file (see docs/base-features.md, "Image diff").
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ImageDiffTests {
  /// An image of one colour, `width` by `height`, encoded as `type`, with `frames` frames.
  static func image(
    _ width: Int, _ height: Int, type: UTType = .png, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
    color: [CGFloat] = [0.8, 0.2, 0.4, 1], alpha: Bool = false, frames: Int = 1
  ) -> Data {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast).rawValue)!
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    context.setFillColor(CGColor(colorSpace: sRGB, components: color)!)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = context.makeImage()!
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil)!
    for _ in 0..<frames { CGImageDestinationAddImage(destination, image, nil) }
    CGImageDestinationFinalize(destination)
    return data as Data
  }

  /// Each pixel's red channel in the first row, from 0 to 1: 8-bit levels, or half floats.
  static func reds(_ image: CGImage) -> [Double] {
    let bytes = [UInt8](image.dataProvider!.data! as Data)
    let pixelBytes = image.bitsPerPixel / 8
    return (0..<image.width).map { x in
      let offset = x * pixelBytes
      guard image.bitsPerComponent == 16 else { return Double(bytes[offset]) / 255 }
      return Double(Float16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8))
    }
  }

  /// A row of 256 pixels whose red runs through every 8-bit level, in `space`.
  static func redRamp(space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) -> Data {
    let context = CGContext(
      data: nil, width: 256, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: space,
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
    for x in 0..<256 {
      pixels[x * 4] = UInt8(x)
      pixels[x * 4 + 1] = 0
      pixels[x * 4 + 2] = 0
    }
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
  }

  @Test func formatsAndScalesComeFromTheName() {
    #expect(ImageFormat(path: "Snapshots/button.PNG") == .png)
    #expect(ImageFormat(path: "a.jpeg") == .jpeg && ImageFormat(path: "a.jpg") == .jpeg)
    #expect(ImageFormat(path: "a.heic") == .heic && ImageFormat(path: "a.tif") == .tiff && ImageFormat(path: "a.gif") == .gif)
    #expect(ImageFormat(path: "a.svg") == nil && ImageFormat(path: "a.png.txt") == nil)
    #expect(ImageFormat.scale(of: "icon@2x.png") == 2)
    #expect(ImageFormat.scale(of: "Snapshots/icon@3x.png") == 3)
    #expect(ImageFormat.scale(of: "icon.png") == 1)
  }

  @Test func anImageDecodesWithItsSizeScaleAndAlpha() async throws {
    let decoded = try await ImageDecoder.decode(Self.image(64, 32, alpha: true), format: .png, scale: 2)
    #expect(decoded.pixelSize == CGSize(width: 64, height: 32))
    #expect(decoded.pointSize == CGSize(width: 32, height: 16))
    #expect(decoded.hasAlpha)
    #expect(!decoded.isDownsampled)
    // An sRGB image stays in sRGB, which keeps every level.
    #expect(decoded.image.colorSpace?.name == CGColorSpace.sRGB)
    let opaque = try await ImageDecoder.decode(Self.image(8, 8), format: .png, scale: 1)
    #expect(!opaque.hasAlpha)
  }

  /// The same colour stored in sRGB and in Display P3 is drawn into one 16-bit working space, where it is the
  /// same pixels.
  @Test func colourSpacesAreComparedInOneWorkingSpace() async throws {
    let sRGB = try await ImageDecoder.source(Self.image(4, 4), format: .png, scale: 1)
    let p3 = try await ImageDecoder.source(
      Self.image(4, 4, space: CGColorSpace(name: CGColorSpace.displayP3)!), format: .png, scale: 1)
    let working = ImageDecoder.workingSpace(for: [sRGB, p3])
    #expect(working.bitsPerComponent == 16)
    #expect(working.space.name == CGColorSpace.extendedSRGB)
    let a = Self.reds(try ImageDecoder.render(sRGB, in: working).image)
    let b = Self.reds(try ImageDecoder.render(p3, in: working).image)
    #expect(abs(a[0] - b[0]) < 0.01)
  }

  /// Every level of a saturated colour stays its own, so two snapshots one level apart never decode the same:
  /// in their shared space, and converted into extended sRGB beside another space. 8-bit Display P3 merged
  /// about 20 of sRGB's 256 reds, and even 16-bit Display P3 merged some.
  @Test func aOneLevelDifferenceSurvivesDecoding() async throws {
    let ramp = try await ImageDecoder.source(Self.redRamp(), format: .png, scale: 1)
    let same = ImageDecoder.workingSpace(for: [ramp, ramp])
    #expect(same.space.name == CGColorSpace.sRGB && same.bitsPerComponent == 8)
    #expect(Set(Self.reds(try ImageDecoder.render(ramp, in: same).image)).count == 256)

    let p3 = try await ImageDecoder.source(
      Self.redRamp(space: CGColorSpace(name: CGColorSpace.displayP3)!), format: .png, scale: 1)
    let mixed = ImageDecoder.workingSpace(for: [ramp, p3])
    #expect(mixed.bitsPerComponent == 16)
    #expect(Set(Self.reds(try ImageDecoder.render(ramp, in: mixed).image)).count == 256)
    #expect(Set(Self.reds(try ImageDecoder.render(p3, in: mixed).image)).count == 256)

    // Gamma 2.2 grey, the usual one, goes into sRGB, where each grey is exact. Linear grey would keep 183 of
    // 256 there, so it goes into half floats.
    let grey = try await ImageDecoder.source(
      Self.image(2, 2, space: CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)!, color: [0.5, 1]), format: .png,
      scale: 1)
    #expect(ImageDecoder.workingSpace(for: [grey, grey]) == WorkingSpace(space: ImageDecoder.sRGB, bitsPerComponent: 8))
    #expect(!ImageDecoder.keepsEveryLevelInSRGB(CGColorSpace(name: CGColorSpace.linearGray)!))
    let linear = SourceImage(
      image: try #require(Self.greyRamp(CGColorSpace(name: CGColorSpace.linearGray)!)), pixelSize: CGSize(width: 256, height: 1),
      scale: 1, hasAlpha: false, frameCount: 1, format: .png)
    #expect(ImageDecoder.workingSpace(for: [linear, linear]).bitsPerComponent == 16)
  }

  /// 256 greys in a row, in `space`, as a CGImage.
  static func greyRamp(_ space: CGColorSpace) -> CGImage? {
    let context = CGContext(
      data: nil, width: 256, height: 1, bitsPerComponent: 8, bytesPerRow: 256, space: space,
      bitmapInfo: CGImageAlphaInfo.none.rawValue)
    let pixels = context?.data?.assumingMemoryBound(to: UInt8.self)
    for level in 0..<256 { pixels?[level] = UInt8(level) }
    return context?.makeImage()
  }

  @Test func aLargeImageIsDownsampledAndKeepsItsSize() async throws {
    let decoded = try await ImageDecoder.decode(Self.image(6_000, 1_000), format: .png, scale: 1)
    #expect(decoded.pixelSize == CGSize(width: 6_000, height: 1_000))
    #expect(decoded.image.width == ImageDecoder.maximumDisplayPixels)
    #expect(decoded.isDownsampled)
  }

  @Test func aGIFShowsItsFirstFrameAndCountsThem() async throws {
    let decoded = try await ImageDecoder.decode(Self.image(10, 10, type: .gif, frames: 3), format: .gif, scale: 1)
    #expect(decoded.frameCount == 3)
    #expect(decoded.pixelSize == CGSize(width: 10, height: 10))
  }

  @Test func otherBytesAreUnreadable() async {
    await #expect(throws: ImageDecodeError.unreadable) {
      try await ImageDecoder.decode(Data("not an image".utf8), format: .png, scale: 1)
    }
  }

  // MARK: The model

  /// A document of one image file, with the given sides' blobs.
  static func file(old: ObjectID?, new: ObjectID?, path: String = "Snapshots/button.png") -> (DiffFile, ResolvedComparison) {
    var builder = DiffDocumentBuilder(comparison: Fixture.comparison)
    builder.appendFile(
      status: old == nil ? .added : new == nil ? .deleted : .modified,
      old: old.map { FileSide(path: path, mode: .regular, blob: $0) },
      new: new.map { FileSide(path: path, mode: .regular, blob: $0) }, content: .binary)
    let document = builder.build()
    return (document.files[0], document.comparison)
  }

  func model(
    _ file: DiffFile, _ comparison: ResolvedComparison, images: [ObjectID: Data], loads: LockIsolated<Int> = .init(0)
  ) -> ImageDiffModel {
    withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in throw CancellationError() }, content: { _, _ in throw CancellationError() },
        imageBytes: { _, request in
          loads.withValue { $0 += 1 }
          guard let blob = request.file.side(request.side)?.blob, let data = images[blob] else {
            throw GitError.contentUnavailable(path: request.file.path)
          }
          return data
        })
    } operation: {
      ImageDiffModel(file: file, comparison: comparison, repository: Fixture.repository)
    }
  }

  static let oldID = ObjectID(String(repeating: "1", count: 40))
  static let newID = ObjectID(String(repeating: "2", count: 40))

  @Test func bothSidesLoadAndOneUpTogglesBetweenThem() async {
    let (file, comparison) = Self.file(old: Self.oldID, new: Self.newID)
    let model = model(file, comparison, images: [Self.oldID: Self.image(220, 80), Self.newID: Self.image(240, 80)])
    await model.settle()
    #expect(model.old.image?.pixelSize == CGSize(width: 220, height: 80))
    #expect(model.new.image?.pixelSize == CGSize(width: 240, height: 80))
    #expect(model.oneUpSide == .new)
    model.toggleSide()
    #expect(model.oneUpSide == .old)
  }

  @Test func anAddedImageHasNoOldSideAndAFailureSaysWhy() async {
    let (added, comparison) = Self.file(old: nil, new: Self.newID)
    let model = model(added, comparison, images: [:])
    await model.settle()
    #expect(model.old == .none)
    #expect(model.new == .failed("The content of Snapshots/button.png is not available locally."))
    // One-Up has only the side there is.
    model.toggleSide()
    #expect(model.oneUpSide == .new)

    let (deleted, _) = Self.file(old: Self.oldID, new: nil)
    let other = self.model(deleted, comparison, images: [Self.oldID: Self.image(4, 4)])
    #expect(other.oneUpSide == .old)
    await other.settle()
    #expect(other.new == .none)
    #expect(other.old.image != nil)
  }

  /// A refresh that leaves the image's versions as they were loads nothing again.
  @Test func aRefreshReloadsOnlyWhenTheVersionsChange() async {
    let (file, comparison) = Self.file(old: Self.oldID, new: Self.newID)
    let loads = LockIsolated(0)
    let changed = ObjectID(String(repeating: "3", count: 40))
    let images = [Self.oldID: Self.image(4, 4), Self.newID: Self.image(5, 5), changed: Self.image(6, 6)]
    let model = model(file, comparison, images: images, loads: loads)
    await model.settle()
    #expect(loads.value == 2)
    model.update(file: file, comparison: comparison, repository: Fixture.repository)
    await model.settle()
    #expect(loads.value == 2)
    let (edited, _) = Self.file(old: Self.oldID, new: changed)
    model.update(file: edited, comparison: comparison, repository: Fixture.repository)
    await model.settle()
    #expect(loads.value == 4)
    #expect(model.new.image?.pixelSize == CGSize(width: 6, height: 6))
  }

  /// Once both sides load they are compared; an added image has nothing to compare.
  @Test func bothSidesAreComparedOnceLoaded() async throws {
    let (file, comparison) = Self.file(old: Self.oldID, new: Self.newID)
    let model = model(file, comparison, images: [Self.oldID: Self.image(8, 8), Self.newID: Self.image(8, 8, color: [0.1, 0.2, 0.3, 1])])
    await model.settle()
    let change = try #require(model.change.change)
    #expect(change.changedPixels == 64)

    let (added, _) = Self.file(old: nil, new: Self.newID)
    let other = self.model(added, comparison, images: [Self.newID: Self.image(8, 8)])
    await other.settle()
    guard case .notCompared = other.change else {
      Issue.record("An added image was compared: \(other.change)")
      return
    }
  }

  /// An image opens in the mode it is given, and says when the reader picks another. Difference and Split need
  /// both sides, so an added image opens in Two-Up.
  @Test func anImageOpensInTheModeLastPicked() {
    let (file, comparison) = Self.file(old: Self.oldID, new: Self.newID)
    let model = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in throw CancellationError() }, content: { _, _ in throw CancellationError() },
        imageBytes: { _, _ in throw CancellationError() })
    } operation: {
      ImageDiffModel(file: file, comparison: comparison, repository: Fixture.repository, mode: .split)
    }
    #expect(model.mode == .split)
    var chosen: [ImageDiffModel.Mode] = []
    model.modeChosen = { chosen.append($0) }
    model.mode = .difference
    #expect(chosen == [.difference])

    let (added, _) = Self.file(old: nil, new: Self.newID)
    let other = withDependencies {
      $0.diff = DiffClient(
        document: { _, _, _ in throw CancellationError() }, content: { _, _ in throw CancellationError() },
        imageBytes: { _, _ in throw CancellationError() })
    } operation: {
      ImageDiffModel(file: added, comparison: comparison, repository: Fixture.repository, mode: .difference)
    }
    #expect(other.mode == .twoUp)
  }

  @Test func theSplitStaysWithinTheImages() {
    let (file, comparison) = Self.file(old: Self.oldID, new: Self.newID)
    let model = model(file, comparison, images: [:])
    model.splitFraction = 1.4
    #expect(model.splitFraction == 1)
    model.splitFraction = -0.2
    #expect(model.splitFraction == 0)
    model.splitFraction = 0.3
    #expect(model.splitFraction == 0.3)
  }
}
