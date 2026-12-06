import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import os
import UIKit

/// Receives camera stream sample buffers on the SDK's callback thread, independent of any view.
///
/// - Decodes every compressed frame in order on a serial queue (HEVC needs the full sequence).
/// - Runs framing analysis on a sampled subset on a second queue, never overlapping.
/// - Keeps the most recent decoded frame for the scan-frame capture fallback and the preview.
///
/// Thread-safe: all mutable state is behind a lock or confined to its queue.
final class FrameProcessor: @unchecked Sendable {
  struct Stats: Sendable, Equatable {
    var framesReceived = 0
    var framesDecoded = 0
    var decodeErrors = 0
    var compressed: Bool?
    var lastFrameAt: Date?
    var lastFrameWasBackground = false
    var backgroundFramesReceived = 0
    var frameSize: CGSize = .zero
    var decoderSessions = 0
    var lastDecodeError: String?
    var analyses = 0
    var lastAnalysisDuration: TimeInterval = 0
    var averageAnalysisDuration: TimeInterval = 0
    var analysisInterval: TimeInterval = 0
  }

  /// Delivered on the main actor.
  var onMeasurement: (@MainActor @Sendable (FrameMeasurement) -> Void)?
  var onPreviewImage: (@MainActor @Sendable (UIImage) -> Void)?

  private let decodeQueue = DispatchQueue(label: "metaclaude.frames.decode", qos: .userInitiated)
  private let analysisQueue = DispatchQueue(label: "metaclaude.frames.analysis", qos: .utility)
  private let decoder = HEVCFrameDecoder()
  private let state = OSAllocatedUnfairLock(uncheckedState: Shared())
  private let previewContext = CIContext()
  private let softwareContext = CIContext(options: [.useSoftwareRenderer: true])

  private struct Shared {
    var stats = Stats()
    var analysisEnabled = false
    var previewEnabled = false
    var isBackground = false
    var analyzing = false
    var lastAnalysisStart: Date = .distantPast
    var lastPreview: Date = .distantPast
    var baseInterval: TimeInterval = 0.5
    var interval: TimeInterval = 0.5
    var latest: (buffer: CVPixelBuffer, time: Date)?
    var previousThumbnail: [UInt8]?
  }

  // MARK: Control (any thread)

  func configure(analysisEnabled: Bool, previewEnabled: Bool, isBackground: Bool, interval: TimeInterval) {
    state.withLockUnchecked {
      $0.analysisEnabled = analysisEnabled
      $0.previewEnabled = previewEnabled && !isBackground
      $0.isBackground = isBackground
      if $0.baseInterval != interval { $0.baseInterval = interval; $0.interval = interval }
      if !analysisEnabled { $0.previousThumbnail = nil }
    }
  }

  /// Adaptive rate: slow down when the scene is stable or empty, speed up when it changes.
  func setRelaxed(_ relaxed: Bool) {
    state.withLockUnchecked { $0.interval = relaxed ? $0.baseInterval * 2 : $0.baseInterval }
  }

  var stats: Stats { state.withLockUnchecked { s in var v = s.stats; v.analysisInterval = s.interval; return v } }

  func resetStream() {
    decodeQueue.async { [self] in
      decoder.invalidate()
      state.withLockUnchecked {
        $0.latest = nil
        $0.previousThumbnail = nil
        $0.stats.compressed = nil
      }
    }
  }

  /// The newest decoded frame, if it arrived after `after`.
  func latestFrame(after: Date) -> (CVPixelBuffer, Date)? {
    state.withLockUnchecked { s in
      guard let latest = s.latest, latest.time > after else { return nil }
      return (latest.buffer, latest.time)
    }
  }

  /// JPEG of a decoded frame (scan-frame capture fallback). Software rendering works in the background.
  func jpeg(from buffer: CVPixelBuffer, quality: CGFloat = 0.95) -> Data? {
    let image = CIImage(cvPixelBuffer: buffer)
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
    return softwareContext.jpegRepresentation(of: image, colorSpace: colorSpace, options: options)
  }

  // MARK: Frames (SDK callback thread)

  func ingest(_ sampleBuffer: CMSampleBuffer) {
    let receivedAt = Date()
    decodeQueue.async { [self] in
      let compressed = HEVCFrameDecoder.pixelBufferIfUncompressed(sampleBuffer) == nil
      let result = Result { () throws(HEVCFrameDecoder.DecodeError) in try decoder.decode(sampleBuffer) }
      let decoded: CVPixelBuffer? = (try? result.get()) ?? nil
      let errorText: String? = if case .failure(let error) = result { "\(error)" } else { nil }
      let sessions = decoder.sessionsCreated

      let work = state.withLockUnchecked { s -> (analyze: Bool, preview: Bool, background: Bool) in
        s.stats.framesReceived += 1
        s.stats.compressed = compressed
        s.stats.lastFrameAt = receivedAt
        s.stats.lastFrameWasBackground = s.isBackground
        if s.isBackground { s.stats.backgroundFramesReceived += 1 }
        s.stats.decoderSessions = sessions
        if let errorText {
          s.stats.decodeErrors += 1
          s.stats.lastDecodeError = errorText
        }
        guard let decoded else { return (false, false, s.isBackground) }
        s.stats.framesDecoded += 1
        s.stats.frameSize = CGSize(width: CVPixelBufferGetWidth(decoded), height: CVPixelBufferGetHeight(decoded))
        s.latest = (decoded, receivedAt)
        var analyze = false
        if s.analysisEnabled, !s.analyzing, receivedAt.timeIntervalSince(s.lastAnalysisStart) >= s.interval {
          s.analyzing = true
          s.lastAnalysisStart = receivedAt
          analyze = true
        }
        var preview = false
        if s.previewEnabled, receivedAt.timeIntervalSince(s.lastPreview) >= 0.1 {
          s.lastPreview = receivedAt
          preview = true
        }
        return (analyze, preview, s.isBackground)
      }

      guard let decoded else { return }
      if work.preview, let image = makePreview(decoded) {
        let callback = onPreviewImage
        Task { @MainActor in callback?(image) }
      }
      if work.analyze {
        analysisQueue.async { [self] in analyze(decoded, frameTime: receivedAt, cpuOnly: work.background) }
      }
    }
  }

  private func analyze(_ buffer: CVPixelBuffer, frameTime: Date, cpuOnly: Bool) {
    let started = Date()
    let luma = FrameMeasurer.lumaStats(buffer)
    let lines = FrameMeasurer.recognizeText(buffer, cpuOnly: cpuOnly)
    let duration = Date().timeIntervalSince(started)
    let motion: Double? = state.withLockUnchecked { s in
      defer { s.previousThumbnail = luma?.thumbnail }
      guard let previous = s.previousThumbnail, let current = luma?.thumbnail else { return nil }
      return FrameMeasurer.motion(previous, current)
    }
    let measurement = FrameMeasurement(
      frameTime: frameTime,
      frameSize: CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)),
      lines: lines,
      meanLuma: luma?.mean ?? 128,
      brightFraction: luma?.brightFraction ?? 0,
      sharpness: luma?.sharpness ?? 0,
      motion: motion,
      analysisDuration: duration)
    state.withLockUnchecked { s in
      s.analyzing = false
      s.stats.analyses += 1
      s.stats.lastAnalysisDuration = duration
      let n = Double(s.stats.analyses)
      s.stats.averageAnalysisDuration += (duration - s.stats.averageAnalysisDuration) / n
    }
    let callback = onMeasurement
    Task { @MainActor in callback?(measurement) }
  }

  private func makePreview(_ buffer: CVPixelBuffer) -> UIImage? {
    let image = CIImage(cvPixelBuffer: buffer)
    guard let cg = previewContext.createCGImage(image, from: image.extent) else { return nil }
    return UIImage(cgImage: cg)
  }
}
