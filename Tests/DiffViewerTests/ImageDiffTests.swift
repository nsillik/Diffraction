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

  /// The first pixel's bytes in the working space.
  static func firstPixel(_ image: CGImage) -> [UInt8] {
    let data = image.dataProvider!.data! as Data
    return Array(data.prefix(4))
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
    #expect(decoded.image.colorSpace?.name == CGColorSpace.displayP3)
    let opaque = try await ImageDecoder.decode(Self.image(8, 8), format: .png, scale: 1)
    #expect(!opaque.hasAlpha)
  }

  /// The same colour stored in sRGB and in Display P3 decodes to the same pixels in the working space.
  @Test func colourSpacesAreComparedInOneWorkingSpace() async throws {
    let sRGB = try await ImageDecoder.decode(Self.image(4, 4), format: .png, scale: 1)
    let p3 = try await ImageDecoder.decode(
      Self.image(4, 4, space: CGColorSpace(name: CGColorSpace.displayP3)!), format: .png, scale: 1)
    let a = Self.firstPixel(sRGB.image)
    let b = Self.firstPixel(p3.image)
    #expect(zip(a, b).allSatisfy { abs(Int($0) - Int($1)) <= 2 })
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
}
