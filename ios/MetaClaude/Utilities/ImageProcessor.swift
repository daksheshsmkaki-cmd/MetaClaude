import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Turns the glasses photo into the upload. The original JPEG bytes are sent untouched whenever
/// Claude can accept them; otherwise the image is resized once, at high quality, to Claude's
/// maximum input size. Every change is reported in `Output` so diagnostics show what happened.
enum ImageProcessor {
  struct Output: Sendable {
    /// Exactly what is uploaded.
    let uploadData: Data
    let uploadPixelSize: CGSize
    let originalPixelSize: CGSize
    let originalByteCount: Int
    let originalFormat: String
    /// nil when the original bytes were sent unchanged.
    let modification: String?
    let thumbnail: UIImage

    var wasModified: Bool { modification != nil }
  }

  enum ProcessingError: Error, LocalizedError, Equatable {
    case empty
    case notAnImage
    case tooSmall(CGSize)
    case encodingFailed

    var errorDescription: String? {
      switch self {
      case .empty: return "The glasses returned an empty photo."
      case .notAnImage: return "The glasses returned data that isn't a readable image."
      case .tooSmall(let size): return "The captured image is too small to read (\(Int(size.width))×\(Int(size.height)))."
      case .encodingFailed: return "Couldn't prepare the image for upload."
      }
    }
  }

  /// Claude Sonnet 5.5 high-resolution vision: up to 2576 px on the long edge and ~3.75 MP.
  /// Larger images are downscaled by the API anyway, so sending more only adds upload time.
  static let maxLongEdge: CGFloat = 2576
  static let maxPixels: CGFloat = 3_750_000
  /// Stay well under the API's 5 MB per-image limit after base64 encoding.
  static let maxUploadBytes = 3_600_000
  static let minShortEdge: CGFloat = 200
  /// Used only when a resize/re-encode is unavoidable: one pass, high quality.
  static let reencodeQuality: CGFloat = 0.92

  static func process(_ data: Data) throws -> Output {
    guard !data.isEmpty else { throw ProcessingError.empty }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let type = CGImageSourceGetType(source),
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
      let height = props[kCGImagePropertyPixelHeight] as? CGFloat
    else { throw ProcessingError.notAnImage }

    let orientation = (props[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
    let rotated = [.left, .right, .leftMirrored, .rightMirrored].contains(orientation)
    let displaySize = rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    guard min(displaySize.width, displaySize.height) >= minShortEdge else { throw ProcessingError.tooSmall(displaySize) }

    let isJPEG = UTType(type as String) == .jpeg
    let format = UTType(type as String)?.preferredFilenameExtension?.uppercased() ?? "image"
    let target = targetSize(for: displaySize)
    let needsResize = target != displaySize

    // Reasons the original bytes can't be sent as-is.
    var reasons: [String] = []
    if !isJPEG { reasons.append("converted \(format) to JPEG") }
    if orientation != .up { reasons.append("applied EXIF rotation") }
    if needsResize {
      reasons.append("downscaled \(Int(displaySize.width))×\(Int(displaySize.height)) → \(Int(target.width))×\(Int(target.height)) (Claude's max input)")
    }
    if reasons.isEmpty, data.count > maxUploadBytes { reasons.append("re-encoded to fit the upload size limit") }

    let thumbnail = makeThumbnail(source: source, longEdge: 480) ?? UIImage()

    if reasons.isEmpty {
      return Output(uploadData: data, uploadPixelSize: displaySize, originalPixelSize: displaySize,
                    originalByteCount: data.count, originalFormat: format, modification: nil, thumbnail: thumbnail)
    }

    // One high-quality pass: decode with orientation applied at the target size, encode once.
    guard let resized = makeThumbnail(source: source, longEdge: max(target.width, target.height)),
      let encoded = encodeJPEG(resized, quality: reencodeQuality)
    else { throw ProcessingError.encodingFailed }
    var upload = encoded
    if upload.count > maxUploadBytes, let smaller = encodeJPEG(resized, quality: 0.85) {
      upload = smaller
      reasons.append("quality 0.85 to fit size limit")
    }
    return Output(uploadData: upload, uploadPixelSize: resized.size, originalPixelSize: displaySize,
                  originalByteCount: data.count, originalFormat: format, modification: reasons.joined(separator: "; "),
                  thumbnail: thumbnail)
  }

  /// Largest size within both Claude limits, preserving aspect ratio.
  static func targetSize(for size: CGSize) -> CGSize {
    var scale: CGFloat = 1
    let longEdge = max(size.width, size.height)
    if longEdge > maxLongEdge { scale = maxLongEdge / longEdge }
    let pixels = size.width * size.height * scale * scale
    if pixels > maxPixels { scale *= (maxPixels / pixels).squareRoot() }
    guard scale < 1 else { return size }
    return CGSize(width: (size.width * scale).rounded(.down), height: (size.height * scale).rounded(.down))
  }

  /// ImageIO decode at a bounded size with EXIF orientation applied (no UIKit redraw, no smoothing pass).
  private static func makeThumbnail(source: CGImageSource, longEdge: CGFloat) -> UIImage? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: Int(longEdge),
      kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return UIImage(cgImage: cg)
  }

  private static func encodeJPEG(_ image: UIImage, quality: CGFloat) -> Data? {
    guard let cg = image.cgImage else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? out as Data : nil
  }
}
