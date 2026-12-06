import CoreMedia
import CoreVideo
import VideoToolbox

/// Decodes the compressed `.hvc1` sample buffers the DAT SDK delivers (in foreground and
/// background) into 4:2:0 pixel buffers for on-device analysis.
///
/// Follows Meta's BackgroundStreamingGuide: hardware VTDecompressionSessions are torn down
/// when the app backgrounds, so this forces the software decoder. Every frame must be fed in
/// order (P-frames depend on earlier frames); callers sample the *output*, not the input.
/// Not thread-safe: use from one serial queue.
final class HEVCFrameDecoder {
  enum DecodeError: Error, Equatable {
    case noFormatDescription
    case sessionCreateFailed(OSStatus)
    case decodeFailed(OSStatus)
  }

  /// Raw (already decoded) frames pass straight through.
  static func pixelBufferIfUncompressed(_ sampleBuffer: CMSampleBuffer) -> CVPixelBuffer? {
    CMSampleBufferGetImageBuffer(sampleBuffer)
  }

  private var session: VTDecompressionSession?
  private var formatDescription: CMFormatDescription?
  private(set) var sessionsCreated = 0
  private(set) var framesDecoded = 0

  deinit { invalidate() }

  func invalidate() {
    if let session { VTDecompressionSessionInvalidate(session) }
    session = nil
    formatDescription = nil
  }

  /// Decodes one frame synchronously. Returns nil when the decoder produced no image for this
  /// input (e.g. waiting for a keyframe after a reset).
  func decode(_ sampleBuffer: CMSampleBuffer) throws(DecodeError) -> CVPixelBuffer? {
    if let raw = Self.pixelBufferIfUncompressed(sampleBuffer) { return raw }
    guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { throw .noFormatDescription }

    if session == nil || formatDescription.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: format) }) ?? true {
      try makeSession(for: format)
    }
    guard let session else { return nil }

    var output: CVPixelBuffer?
    var callbackStatus: OSStatus = noErr
    let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil) { status, _, imageBuffer, _, _ in
      callbackStatus = status
      output = imageBuffer
    }
    if status == kVTInvalidSessionErr {
      // The OS invalidated the session (e.g. media services reset); rebuild on the next frame.
      invalidate()
      throw .decodeFailed(status)
    }
    guard status == noErr else { throw .decodeFailed(status) }
    guard callbackStatus == noErr else { throw .decodeFailed(callbackStatus) }
    if output != nil { framesDecoded += 1 }
    return output
  }

  private func makeSession(for format: CMFormatDescription) throws(DecodeError) {
    invalidate()
    let decoderSpec: [String: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: false]
    // Bi-planar 4:2:0: the luma plane is used directly for OCR, sharpness, and exposure.
    let imageAttributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ]
    var newSession: VTDecompressionSession?
    let status = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      formatDescription: format,
      decoderSpecification: decoderSpec as CFDictionary,
      imageBufferAttributes: imageAttributes as CFDictionary,
      outputCallback: nil,
      decompressionSessionOut: &newSession)
    guard status == noErr, let newSession else { throw .sessionCreateFailed(status) }
    session = newSession
    formatDescription = format
    sessionsCreated += 1
  }
}
