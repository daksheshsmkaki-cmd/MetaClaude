import Foundation
import Observation

/// How framing feedback is played through the glasses.
enum FramingFeedback: String, CaseIterable, Identifiable, Sendable {
  case tones
  case voice
  case silent

  var id: String { rawValue }
  var title: String {
    switch self {
    case .tones: return "Tones Only"
    case .voice: return "Voice Guidance"
    case .silent: return "Silent Detection"
    }
  }
}

/// Live Question Detection: consumes on-device frame measurements, keeps a stable framing state,
/// and plays rate-limited cues. Suspended during capture, analysis, and answer playback.
@Observable
@MainActor
final class LiveFramingService {
  private(set) var state: FramingState = .idle
  private(set) var lastAssessment: FrameAssessment?
  private(set) var lastMeasurementAt: Date?
  private(set) var lastReadyAt: Date?
  private(set) var lastEventDescription: String?
  private(set) var readyCount = 0
  private(set) var isSuspended = false

  @ObservationIgnored var enabled: () -> Bool = { false }
  @ObservationIgnored var feedback: () -> FramingFeedback = { .tones }
  @ObservationIgnored var playTone: (SpeechService.Tone) -> Void = { _ in }
  @ObservationIgnored var speakPrompt: (String) -> Void = { _ in }
  @ObservationIgnored var now: () -> Date = Date.init

  @ObservationIgnored private var policy = FramingPolicy()
  /// Last measurement the UI should trust; older results are treated as stale.
  @ObservationIgnored private let staleAfter: TimeInterval = 2.5

  var thresholds: FramingThresholds {
    get { policy.thresholds }
    set { policy.thresholds = newValue }
  }

  /// True only when fresh measurements are actually arriving.
  var isReceivingFrames: Bool {
    guard let lastMeasurementAt else { return false }
    return now().timeIntervalSince(lastMeasurementAt) < staleAfter
  }

  /// Runtime label for the UI: never "Ready" from stale data.
  var statusLabel: String {
    guard enabled() else { return "Off" }
    if isSuspended { return "Paused during capture/answer" }
    guard isReceivingFrames else { return "No live frames" }
    return state.label
  }

  func suspend(_ suspended: Bool) {
    guard suspended != isSuspended else { return }
    isSuspended = suspended
    // Start fresh afterwards so a pre-capture "ready" isn't carried over.
    policy.reset()
    state = suspended ? .idle : .searching
  }

  func reset() {
    policy.reset()
    state = enabled() ? .searching : .idle
  }

  func ingest(_ measurement: FrameMeasurement) {
    guard enabled(), !isSuspended else { return }
    lastMeasurementAt = measurement.frameTime
    let event = policy.ingest(measurement, now: now())
    lastAssessment = policy.lastAssessment
    state = policy.state
    guard let event else { return }
    handle(event)
  }

  private func handle(_ event: FramingEvent) {
    let style = feedback()
    switch event {
    case .ready:
      readyCount += 1
      lastReadyAt = now()
      lastEventDescription = "Framing Ready (\(lastAssessment?.lineCount ?? 0) lines, \(lastAssessment?.evidence.choiceCount ?? 0) choices)"
      Log.pipeline.info("Framing Ready")
      switch style {
      case .tones: playTone(.ready)
      case .voice: speakPrompt("Ready.")
      case .silent: break
      }
    case .lost:
      lastEventDescription = "Framing lost"
    case .guidance(let issue):
      lastEventDescription = "Guidance: \(issue.label)"
      Log.pipeline.info("Framing guidance: \(issue.rawValue)")
      // A tone can't say what to fix, so Tones Only plays just the ready chime.
      if style == .voice, let phrase = issue.spokenGuidance { speakPrompt(phrase) }
    }
  }
}
