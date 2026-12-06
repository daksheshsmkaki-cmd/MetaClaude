import AVFoundation
import Observation

/// Speaks answers with AVSpeechSynthesizer on the shared audio session, so output follows
/// the active route (the glasses over A2DP when connected).
protocol AnswerSpeaking: AnyObject {
  @MainActor func speak(_ text: String, rate: Float)
  @MainActor func stop()
  @MainActor var isSpeaking: Bool { get }
}

@Observable
@MainActor
final class SpeechService: NSObject, AnswerSpeaking {
  enum State: Equatable { case idle, speaking, paused, interrupted }

  private(set) var state: State = .idle
  private(set) var lastSpokenText: String?
  var isSpeaking: Bool { state == .speaking }

  /// Called when an utterance finishes naturally (not when stopped).
  @ObservationIgnored var onFinish: (() -> Void)?

  @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
  @ObservationIgnored private let audioRoute: AudioRouteService
  @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
  @ObservationIgnored private var currentUtterance: ObjectIdentifier?
  @ObservationIgnored private var currentNotifiesFinish = true
  @ObservationIgnored private var tonePlayers: [AVAudioPlayer] = []

  init(audioRoute: AudioRouteService) {
    self.audioRoute = audioRoute
    super.init()
    synthesizer.delegate = self
    // Use our .playback session so speech follows the Bluetooth route and keeps playing when locked.
    synthesizer.usesApplicationAudioSession = true
    interruptionObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] note in
      let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
      MainActor.assumeIsolated { self?.handleInterruption(type) }
    }
    audioRoute.onOldDeviceUnavailable = { [weak self] in
      // Apple's guidance: pause when headphones/Bluetooth disappear rather than blaring from the speaker.
      guard let self, self.state == .speaking else { return }
      self.synthesizer.pauseSpeaking(at: .word)
      self.state = .paused
      Log.speech.notice("Paused speech: output device disconnected")
    }
  }

  isolated deinit {
    if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
  }

  func speak(_ text: String, rate: Float) {
    speak(text, rate: rate, notifiesFinish: true)
  }

  /// Short framing guidance: never interrupts an answer and never reports completion to the pipeline.
  func speakPrompt(_ text: String, rate: Float) {
    guard state == .idle, !synthesizer.isSpeaking else { return }
    speak(text, rate: rate, notifiesFinish: false)
  }

  private func speak(_ text: String, rate: Float, notifiesFinish: Bool) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if synthesizer.isSpeaking || synthesizer.isPaused { synthesizer.stopSpeaking(at: .immediate) }
    do {
      try audioRoute.configureForSpeech()
    } catch {
      Log.speech.error("Audio session setup failed: \(AudioRouteService.describe(error))")
    }
    audioRoute.markPlaybackFinished()
    let utterance = AVSpeechUtterance(string: trimmed)
    utterance.rate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    utterance.voice = Self.preferredVoice()
    utterance.preUtteranceDelay = 0.05
    if notifiesFinish { lastSpokenText = trimmed }
    currentUtterance = ObjectIdentifier(utterance)
    currentNotifiesFinish = notifiesFinish
    state = .speaking
    Log.speech.info("Speaking \(trimmed.count) chars via \(self.audioRoute.output.label)")
    synthesizer.speak(utterance)
  }

  func replay(rate: Float) {
    guard let lastSpokenText else { return }
    speak(lastSpokenText, rate: rate)
  }

  func resume() {
    guard state == .paused || state == .interrupted else { return }
    if synthesizer.continueSpeaking() { state = .speaking }
  }

  func stop() {
    guard synthesizer.isSpeaking || synthesizer.isPaused else { state = .idle; return }
    synthesizer.stopSpeaking(at: .immediate)
    state = .idle
  }

  enum Tone: Hashable {
    /// Rising two-note sine chime: "Framing Ready".
    case ready
    /// Soft low tick: the capture press was accepted (slow captures only).
    case captureAccepted
    /// Two short filtered-noise bursts, like a camera shutter: the photo reached the iPhone.
    case shutter

    var wav: Data {
      switch self {
      case .ready: return SpeechService.makeToneWAV(notes: [(784, 90), (1175, 140)])
      case .captureAccepted: return SpeechService.makeToneWAV(notes: [(330, 45)], amplitude: 0.3)
      case .shutter: return SpeechService.makeShutterWAV()
      }
    }

    var volume: Float { self == .captureAccepted ? 0.35 : 0.55 }
  }

  @ObservationIgnored private var toneCache: [Tone: Data] = [:]

  /// Tones go through the same session/route as answers; never over a spoken answer.
  func playTone(_ tone: Tone) {
    guard state == .idle, !synthesizer.isSpeaking else { return }
    do {
      try audioRoute.configureForSpeech()
      let data = toneCache[tone] ?? tone.wav
      toneCache[tone] = data
      let player = try AVAudioPlayer(data: data)
      player.volume = tone.volume
      player.play()
      tonePlayers = [player]
    } catch {
      Log.speech.error("Tone failed: \(error.localizedDescription)")
    }
  }

  private func handleInterruption(_ type: AVAudioSession.InterruptionType?) {
    switch type {
    case .began:
      if state == .speaking { state = .interrupted }
      Log.speech.notice("Audio interruption began")
    case .ended:
      Log.speech.notice("Audio interruption ended")
      if state == .interrupted {
        try? audioRoute.configureForSpeech()
        resume()
      }
    default:
      break
    }
  }

  private static func preferredVoice() -> AVSpeechSynthesisVoice? {
    let language = AVSpeechSynthesisVoice.currentLanguageCode()
    let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language }
    return voices.first { $0.quality == .premium }
      ?? voices.first { $0.quality == .enhanced }
      ?? AVSpeechSynthesisVoice(language: language)
  }

  /// 120 ms, 880 Hz sine with a short fade, as 16-bit mono WAV.
  nonisolated static func makeCueWAV(sampleRate: Int = 44_100) -> Data {
    makeToneWAV(notes: [(880, 120)], sampleRate: sampleRate)
  }

  /// Consecutive faded sine notes as 16-bit mono WAV.
  nonisolated static func makeToneWAV(notes: [(frequency: Double, milliseconds: Int)], amplitude: Double = 0.5, sampleRate: Int = 44_100) -> Data {
    var samples: [Int16] = []
    for note in notes {
      let count = sampleRate * note.milliseconds / 1000
      for i in 0..<count {
        let t = Double(i) / Double(sampleRate)
        let envelope = min(1, Double(i) / 400) * min(1, Double(count - i) / 1200)
        samples.append(Int16(sin(2 * .pi * note.frequency * t) * envelope * amplitude * Double(Int16.max)))
      }
    }
    return wav(samples, sampleRate: sampleRate)
  }

  /// ~130 ms: a sharp noise burst, a short gap, and a softer second burst ("ch-chk").
  nonisolated static func makeShutterWAV(sampleRate: Int = 44_100) -> Data {
    var generator = SystemRandomNumberGenerator()
    var samples: [Int16] = []
    var last = 0.0
    func burst(ms: Int, amplitude: Double, decay: Double) {
      let count = sampleRate * ms / 1000
      for i in 0..<count {
        let noise = Double.random(in: -1...1, using: &generator)
        // One-pole low-pass softens the hiss into a click.
        last = last * 0.55 + noise * 0.45
        let envelope = exp(-Double(i) / (Double(sampleRate) * decay)) * min(1, Double(i) / 30)
        samples.append(Int16(last * envelope * amplitude * Double(Int16.max)))
      }
    }
    burst(ms: 45, amplitude: 0.9, decay: 0.010)
    samples.append(contentsOf: [Int16](repeating: 0, count: sampleRate * 35 / 1000))
    burst(ms: 50, amplitude: 0.6, decay: 0.012)
    return wav(samples, sampleRate: sampleRate)
  }

  nonisolated private static func wav(_ samples: [Int16], sampleRate: Int) -> Data {
    let count = samples.count
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    let byteCount = count * 2
    data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + byteCount))
    data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
    append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); append(UInt32(byteCount))
    samples.forEach { append($0) }
    return data
  }
}

extension SpeechService: AVSpeechSynthesizerDelegate {
  // Only react to the utterance we most recently started; a replaced utterance's
  // cancel callback arrives after the new one has begun.
  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    let id = ObjectIdentifier(utterance)
    Task { @MainActor in
      guard id == self.currentUtterance else { return }
      self.currentUtterance = nil
      self.state = .idle
      if self.currentNotifiesFinish { self.onFinish?() }
    }
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    let id = ObjectIdentifier(utterance)
    Task { @MainActor in
      guard id == self.currentUtterance else { return }
      self.currentUtterance = nil
      self.state = .idle
    }
  }
}
