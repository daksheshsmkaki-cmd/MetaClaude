import Foundation
import Observation
import UIKit

/// What one capture actually produced, for the Image Diagnostics screen.
struct ImageDiagnostics: Sendable {
  let date: Date
  let method: String
  let settings: String
  let fallbackReason: String?
  let originalPixelSize: CGSize
  let originalByteCount: Int
  let originalFormat: String
  let uploadPixelSize: CGSize
  let uploadByteCount: Int
  let modification: String?
  let captureDuration: TimeInterval
  let transferDuration: TimeInterval?
  /// Development copies on disk (Documents/Captures), when saving is enabled.
  let originalFileURL: URL?
  let uploadFileURL: URL?

  var megapixels: Double { originalPixelSize.width * originalPixelSize.height / 1_000_000 }
}

/// trigger → capture → transfer → local check → Claude (legibility + answer verification) → speak,
/// for one deliberate trigger at a time.
///
/// Overlap policy (cancel and replace):
/// - A trigger while a photo is being captured or transferred is ignored (the glasses are busy).
/// - A trigger while analyzing or speaking cancels that request/speech and starts a fresh capture,
///   so a stale answer can never be spoken after a newer capture.
/// - Triggers closer than `debounce` apart are treated as one (button bounce, duplicate events).
/// Retakes are never automatic: a retake verdict is spoken and the pipeline waits for the next
/// deliberate trigger.
@Observable
@MainActor
final class AnswerPipeline {
  enum Phase: Equatable {
    case idle
    case capturing
    case transferring
    case checkingImage
    /// Claude checks legibility, solves, and (when needed) runs a verification pass.
    case analyzing
    case speaking
    case speakingRetake
    case speakingUncertain
    case done
    case retakeRequested
    case uncertain
    case failed
  }

  private(set) var phase: Phase = .idle {
    didSet { if phase != oldValue { onPhaseChange?(phase) } }
  }
  private(set) var lastImage: UIImage?
  private(set) var lastAnswer: ClaudeAnswer?
  private(set) var lastError: String?
  private(set) var lastRecovery: String?
  private(set) var lastTimings: String?
  private(set) var lastImageDiagnostics: ImageDiagnostics?
  /// Retake verdicts in a row; reset by an answer or an uncertain verdict.
  private(set) var consecutiveRetakes = 0
  private(set) var diagnostics: [DiagnosticEntry] = []

  @ObservationIgnored var capture: () async throws -> CaptureResult = { throw CaptureError.noSession }
  @ObservationIgnored var mode: () -> AnswerMode = { .answerOnly }
  @ObservationIgnored var speechRate: () -> Float = { 0.5 }
  @ObservationIgnored var captureSoundsEnabled: () -> Bool = { false }
  @ObservationIgnored var playCaptureSound: (SpeechService.Tone) -> Void = { _ in }
  /// The acknowledgment tick plays only if the photo hasn't arrived by then.
  @ObservationIgnored var acknowledgmentDelay: Duration = .milliseconds(450)
  @ObservationIgnored var saveCaptures: () -> Bool = { false }
  @ObservationIgnored var onPhaseChange: ((Phase) -> Void)?
  /// nil on a successful backend round trip, otherwise the backend/network error.
  @ObservationIgnored var onBackendResult: ((ClaudeServiceError?) -> Void)?

  @ObservationIgnored private let analyzer: ImageAnalyzing
  @ObservationIgnored private let speaker: AnswerSpeaking
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored private var lastTrigger: Date = .distantPast
  @ObservationIgnored private let debounce: TimeInterval
  @ObservationIgnored private var runID = 0
  @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

  init(analyzer: ImageAnalyzing, speaker: AnswerSpeaking, debounce: TimeInterval = 1.0) {
    self.analyzer = analyzer
    self.speaker = speaker
    self.debounce = debounce
  }

  var isRunning: Bool { [.capturing, .transferring, .checkingImage, .analyzing].contains(phase) }
  var isSpeaking: Bool { [.speaking, .speakingRetake, .speakingUncertain].contains(phase) }

  /// Starts a capture → answer cycle. Returns false if the trigger was ignored.
  @discardableResult
  func trigger(source: String) -> Bool {
    let now = Date()
    guard now.timeIntervalSince(lastTrigger) >= debounce else {
      log(.info, "Ignored \(source) trigger (debounced)")
      return false
    }
    guard phase != .capturing, phase != .transferring else {
      log(.info, "Ignored \(source) trigger: capture already in progress")
      return false
    }
    lastTrigger = now
    if phase == .analyzing || phase == .checkingImage || isSpeaking {
      log(.info, "New \(source) trigger replaces the current request")
    }
    start(source: source, preCaptured: nil)
    return true
  }

  /// Runs the pipeline on an already-captured image (used by tests and the debug menu).
  func process(imageData: Data, source: String) {
    start(source: source, preCaptured: CaptureResult(data: imageData, method: .streamPhoto, settings: "fixture", captureDuration: 0, transferDuration: nil, fallbackReason: nil))
  }

  private func start(source: String, preCaptured: CaptureResult?) {
    task?.cancel()
    speaker.stop()
    runID += 1
    let id = runID
    beginBackgroundTime()
    task = Task { [weak self] in
      await self?.run(id: id, source: source, preCaptured: preCaptured)
      self?.endBackgroundTimeIfIdle(id: id)
    }
  }

  func cancel() {
    task?.cancel()
    task = nil
    speaker.stop()
    if isRunning { phase = .idle }
    endBackgroundTime()
  }

  /// Speech finished naturally.
  func speechDidFinish() {
    switch phase {
    case .speaking: phase = .done
    case .speakingRetake: phase = .retakeRequested
    case .speakingUncertain: phase = .uncertain
    default: break
    }
    endBackgroundTime()
  }

  func replay() {
    guard let answer = lastAnswer else { return }
    phase = speakingPhase(for: answer.resolvedStatus)
    speaker.speak(answer.textToSpeak, rate: speechRate())
  }

  func stopSpeaking() {
    speaker.stop()
    speechDidFinish()
  }

  func clearError() {
    lastError = nil
    lastRecovery = nil
    if phase == .failed { phase = .idle }
  }

  // MARK: - Pipeline

  private func run(id: Int, source: String, preCaptured: CaptureResult?) async {
    let started = Date()
    lastError = nil
    lastRecovery = nil
    let captureID = UUID().uuidString
    log(.info, "Pipeline started (\(source))")

    do {
      // 1–2. Capture and transfer (standalone photos report transfer progress separately).
      let captured: CaptureResult
      if let preCaptured {
        captured = preCaptured
      } else {
        phase = .capturing
        // Soft tick for slower captures, so the wearer knows the press was accepted.
        let ackTask: Task<Void, Never>? = captureSoundsEnabled() ? Task { [weak self, acknowledgmentDelay] in
          try? await Task.sleep(for: acknowledgmentDelay)
          guard let self, !Task.isCancelled, id == self.runID, self.phase == .capturing else { return }
          self.playCaptureSound(.captureAccepted)
        } : nil
        defer { ackTask?.cancel() }
        captured = try await capture()
        ackTask?.cancel()
        try Task.checkCancellation()
        // Shutter only once the image is actually on the iPhone, and only for the current run.
        if captureSoundsEnabled(), id == runID { playCaptureSound(.shutter) }
      }
      try Task.checkCancellation()
      let capturedAt = Date()

      // 3. Local check: decodable, big enough; original bytes preserved when Claude accepts them.
      phase = .checkingImage
      let processed = try ImageProcessor.process(captured.data)
      lastImage = processed.thumbnail
      let files = saveCaptures() ? Self.saveForInspection(original: captured.data, upload: processed.uploadData, id: captureID) : nil
      lastImageDiagnostics = ImageDiagnostics(
        date: Date(), method: captured.method.rawValue, settings: captured.settings, fallbackReason: captured.fallbackReason,
        originalPixelSize: processed.originalPixelSize, originalByteCount: processed.originalByteCount,
        originalFormat: processed.originalFormat, uploadPixelSize: processed.uploadPixelSize,
        uploadByteCount: processed.uploadData.count, modification: processed.modification,
        captureDuration: captured.captureDuration, transferDuration: captured.transferDuration,
        originalFileURL: files?.original, uploadFileURL: files?.upload)
      if let fallback = captured.fallbackReason {
        log(.warning, "Standalone photo unavailable, used stream photo instead: \(fallback)")
      }
      log(.info, "\(captured.method.rawValue) \(captured.settings): \(Int(processed.originalPixelSize.width))×\(Int(processed.originalPixelSize.height)), \(processed.originalByteCount / 1024) KB → upload \(processed.uploadData.count / 1024) KB\(processed.modification.map { " (\($0))" } ?? " (original bytes, unmodified)")")

      // 4. Claude: legibility gate + answer + verification, returned as one structured verdict.
      phase = .analyzing
      let answer = try await analyzer.analyze(jpeg: processed.uploadData, mode: mode(), captureID: captureID, consecutiveRetakes: consecutiveRetakes)
      onBackendResult?(nil)
      try Task.checkCancellation()
      guard id == runID else { return }
      lastAnswer = answer
      let analyzed = Date()
      lastTimings = String(
        format: "capture %.1fs · Claude %.1fs · total %.1fs",
        capturedAt.timeIntervalSince(started), analyzed.timeIntervalSince(capturedAt), analyzed.timeIntervalSince(started))

      let status = answer.resolvedStatus
      switch status {
      case .answer:
        consecutiveRetakes = 0
        log(.info, "Answer \(answer.answerKey ?? "") (\(answer.confidenceLevel ?? "?") confidence, verification \(answer.verification ?? "n/a"))")
      case .retake:
        consecutiveRetakes += 1
        log(.warning, "Retake requested (\(consecutiveRetakes) in a row): \((answer.issues ?? []).joined(separator: ", "))")
      case .uncertain:
        consecutiveRetakes = 0
        log(.warning, "Uncertain: \(answer.gateNote ?? "question ambiguous")")
      }
      if answer.mock {
        let upstream = answer.diagnostics?.upstreamError.map { " Upstream error (\($0.code)): \($0.message)" } ?? ""
        log(.warning, "MOCK answer returned — not from Claude.\(upstream)")
      }

      // 5. Speak automatically: the answer, the retake request, or the uncertainty notice.
      phase = speakingPhase(for: status)
      speaker.speak(answer.textToSpeak, rate: speechRate())
    } catch is CancellationError {
      log(.info, "Pipeline cancelled")
    } catch ClaudeServiceError.cancelled {
      log(.info, "Request cancelled")
    } catch {
      guard id == runID, !Task.isCancelled else { return }
      fail(error)
    }
  }

  private func speakingPhase(for status: AnswerStatus) -> Phase {
    switch status {
    case .answer: return .speaking
    case .retake: return .speakingRetake
    case .uncertain: return .speakingUncertain
    }
  }

  private func fail(_ error: Error) {
    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    lastError = message
    lastRecovery = (error as? LocalizedError)?.recoverySuggestion
    phase = .failed
    if let serviceError = error as? ClaudeServiceError { onBackendResult?(serviceError) }
    let code = (error as? ClaudeServiceError)?.code
    log(.error, code.map { "[\($0)] \(message)" } ?? message)
    // Tell the wearer, since the phone may be in a pocket.
    speaker.speak("Sorry, that didn't work. \(message)", rate: speechRate())
  }

  // MARK: - Background execution

  /// Asks iOS for time to finish this capture/upload if the app is backgrounded mid-request.
  private func beginBackgroundTime() {
    guard backgroundTask == .invalid else { return }
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "MetaClaude capture") { [weak self] in
      MainActor.assumeIsolated {
        self?.log(.warning, "iOS background time expired before the request finished")
        self?.endBackgroundTime()
      }
    }
  }

  private func endBackgroundTimeIfIdle(id: Int) {
    // Speech keeps running on the audio background mode; the task only needs to cover the request.
    guard id == runID else { return }
    endBackgroundTime()
  }

  private func endBackgroundTime() {
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }

  // MARK: - Development copies

  private static func saveForInspection(original: Data, upload: Data, id: String) -> (original: URL, upload: URL)? {
    guard let dir = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appending(path: "Captures", directoryHint: .isDirectory)
    else { return nil }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // Keep the most recent 20 pairs.
    if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey]),
      files.count > 40
    {
      let sorted = files.sorted { ($0.lastPathComponent) < ($1.lastPathComponent) }
      sorted.prefix(files.count - 38).forEach { try? FileManager.default.removeItem(at: $0) }
    }
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let originalURL = dir.appending(path: "\(stamp)-original.jpg")
    let uploadURL = dir.appending(path: "\(stamp)-upload.jpg")
    do {
      try original.write(to: originalURL, options: .completeFileProtectionUntilFirstUserAuthentication)
      try upload.write(to: uploadURL, options: .completeFileProtectionUntilFirstUserAuthentication)
      return (originalURL, uploadURL)
    } catch {
      return nil
    }
  }

  func log(_ level: DiagnosticEntry.Level, _ message: String) {
    diagnostics.append(DiagnosticEntry(date: Date(), level: level, message: message))
    if diagnostics.count > 200 { diagnostics.removeFirst(diagnostics.count - 200) }
    switch level {
    case .info: Log.pipeline.info(message)
    case .warning: Log.pipeline.notice(message)
    case .error: Log.pipeline.error(message)
    }
  }
}
