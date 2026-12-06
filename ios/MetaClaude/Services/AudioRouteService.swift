import AVFoundation
import Observation

/// Configures the shared audio session for spoken answers and reports where audio is
/// actually going. A connected DAT camera session does not guarantee speaker routing,
/// so the UI reads this rather than assuming.
@Observable
@MainActor
final class AudioRouteService {
  enum Output: Equatable, Sendable {
    case glasses(name: String)
    case otherBluetooth(name: String)
    case iPhoneSpeaker
    case wired(name: String)
    case other(name: String)
    case none

    var label: String {
      switch self {
      case .glasses: return "Ray-Bans"
      case .otherBluetooth(let name): return "Bluetooth: \(name)"
      case .iPhoneSpeaker: return "iPhone"
      case .wired(let name): return name
      case .other(let name): return name
      case .none: return "None"
      }
    }

    var isGlasses: Bool { if case .glasses = self { return true } else { return false } }
  }

  private(set) var output: Output = .none
  private(set) var portDescription: String = ""
  private(set) var lastChangeReason: String = ""
  /// Set when the glasses route disappears mid-answer (e.g. Bluetooth dropped).
  private(set) var routeLostDuringPlayback = false

  @ObservationIgnored private var observers: [NSObjectProtocol] = []
  @ObservationIgnored var onOldDeviceUnavailable: (() -> Void)?

  init() {
    let center = NotificationCenter.default
    observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
      let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
      MainActor.assumeIsolated { self?.handleRouteChange(reason: reason) }
    })
    refresh()
  }

  isolated deinit {
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  /// `.playback` lets iOS route to the glasses over A2DP (high quality, no mic). `.spokenAudio`
  /// lets other spoken-audio apps pause rather than mix; `.duckOthers` lowers music under answers.
  ///
  /// Measured on device: activating this from the background (phone locked) failed with
  /// "Session activation failed", so the answer was silent. Fallback: a mixable `.playback`
  /// session, which iOS allows to start in the background for apps with the `audio` mode.
  func configureForSpeech() throws {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
      try session.setActive(true)
      usingMixableFallback = false
    } catch {
      Log.audio.error("Audio activation failed (\(Self.describe(error))); retrying as a mixable session")
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
      usingMixableFallback = true
      Log.audio.notice("Audio activated as a mixable session")
    }
    refresh()
  }

  /// Pocket Mode: activate the playback session while the app is still allowed to (as the phone
  /// locks) and leave it active, so answers can start later from the background. No audio is
  /// played and the microphone is not used.
  func prepareForBackground() {
    do {
      try configureForSpeech()
      Log.audio.info("Audio session kept active for Pocket Mode (\(self.output.label)\(self.usingMixableFallback ? ", mixable" : ""))")
    } catch {
      Log.audio.error("Couldn't keep audio active for Pocket Mode: \(Self.describe(error))")
    }
  }

  /// True when the last activation needed the mixable fallback.
  private(set) var usingMixableFallback = false

  static func describe(_ error: Error) -> String {
    let code = (error as NSError).code
    let bytes = withUnsafeBytes(of: UInt32(truncatingIfNeeded: code).bigEndian, Array.init)
    let fourCC = bytes.allSatisfy { $0 >= 32 && $0 < 127 } ? " '\(String(decoding: bytes, as: UTF8.self))'" : ""
    return "\(error.localizedDescription), code \(code)\(fourCC)"
  }

  func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  func refresh() {
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    portDescription = outputs.map { "\($0.portName) [\($0.portType.rawValue)]" }.joined(separator: ", ")
    output = Self.classify(outputs.map { ($0.portType, $0.portName) })
  }

  func markPlaybackFinished() { routeLostDuringPlayback = false }

  static func classify(_ ports: [(AVAudioSession.Port, String)]) -> Output {
    guard let (type, name) = ports.first else { return .none }
    switch type {
    case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
      return isMetaGlasses(name) ? .glasses(name: name) : .otherBluetooth(name: name)
    case .builtInSpeaker, .builtInReceiver:
      return .iPhoneSpeaker
    case .headphones, .usbAudio:
      return .wired(name: name)
    default:
      return .other(name: name)
    }
  }

  /// Glasses advertise names like "Ray-Ban Meta 0A1B", "Meta Ray-Ban Display", "Oakley Meta HSTN".
  static func isMetaGlasses(_ name: String) -> Bool {
    let lower = name.lowercased()
    return ["ray-ban", "rayban", "ray ban", "meta", "oakley"].contains { lower.contains($0) }
  }

  private func handleRouteChange(reason: AVAudioSession.RouteChangeReason?) {
    let wasGlasses = output.isGlasses
    refresh()
    lastChangeReason = reason.map(Self.describe) ?? "unknown"
    Log.audio.info("Route changed (\(self.lastChangeReason)): \(self.portDescription)")
    if reason == .oldDeviceUnavailable {
      if wasGlasses { routeLostDuringPlayback = true }
      onOldDeviceUnavailable?()
    }
  }

  private static func describe(_ reason: AVAudioSession.RouteChangeReason) -> String {
    switch reason {
    case .newDeviceAvailable: return "new device"
    case .oldDeviceUnavailable: return "device disconnected"
    case .categoryChange: return "category change"
    case .override: return "override"
    case .wakeFromSleep: return "wake"
    case .noSuitableRouteForCategory: return "no suitable route"
    case .routeConfigurationChange: return "configuration change"
    case .unknown: return "unknown"
    @unknown default: return "other"
    }
  }
}
