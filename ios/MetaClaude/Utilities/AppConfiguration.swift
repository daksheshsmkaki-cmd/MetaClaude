import Foundation
import Observation
import Security

/// User settings. Plain preferences live in UserDefaults; the backend app token lives in the Keychain.
@Observable
@MainActor
final class AppConfiguration {
  private enum Key {
    static let backendURL = "backendURL"
    static let answerMode = "answerMode"
    static let speechRate = "speechRate"
    static let audioCue = "audioCue"
    static let useGlassesInputs = "useGlassesInputs"
    static let pocketMode = "keepSessionInBackground"
    static let cameraQuality = "cameraQuality"
    static let saveCaptures = "saveCaptures"
    static let voiceInvocations = "voiceInvocations"
    static let devBackendURL = "devBackendURL"
    static let useDevBackend = "useDevBackend"
    static let liveDetection = "liveDetection"
    static let framingFeedback = "framingFeedback"
    static let connection = "claudeConnection"
    static let model = "claudeModel"
    /// v3: the Sonnet default became Opus 5.5.
    static let migratedToOpus = "migratedModelToOpus55"
    static let captureSounds = "captureSounds"
    static let seeded = "seededFromBuildSettings"
    /// v2: production cloud backend replaced the Mac-hosted one.
    static let seededCloud = "seededCloudBackend"
  }

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let keychain: KeychainStore

  /// Production (cloud, HTTPS) backend.
  var backendURLString: String { didSet { defaults.set(backendURLString, forKey: Key.backendURL) } }
  /// Local development backend (e.g. http://your-mac.local:3001), used only when `useDevBackend` is on.
  var devBackendURLString: String { didSet { defaults.set(devBackendURLString, forKey: Key.devBackendURL) } }
  var useDevBackend: Bool { didSet { defaults.set(useDevBackend, forKey: Key.useDevBackend) } }
  /// Live Question Detection: on-device framing analysis of a compressed scan stream.
  var liveDetection: Bool { didSet { defaults.set(liveDetection, forKey: Key.liveDetection) } }
  var framingFeedback: FramingFeedback { didSet { defaults.set(framingFeedback.rawValue, forKey: Key.framingFeedback) } }
  var answerMode: AnswerMode { didSet { defaults.set(answerMode.rawValue, forKey: Key.answerMode) } }
  /// AVSpeechUtterance rate (0...1). 0.5 is the system default.
  var speechRate: Float { didSet { defaults.set(speechRate, forKey: Key.speechRate) } }
  /// Capture sounds through the glasses: a soft tick when a press is accepted (slow captures only)
  /// and a shutter when the photo reaches the iPhone. Replaces the old start-of-capture beep.
  var captureSounds: Bool { didSet { defaults.set(captureSounds, forKey: Key.captureSounds) } }
  /// Experimental: attach MWDATInputs and treat the capture button as the trigger.
  var useGlassesInputs: Bool { didSet { defaults.set(useGlassesInputs, forKey: Key.useGlassesInputs) } }
  /// Pocket Mode: keep the glasses session when the app is backgrounded or the phone locks
  /// (the official sample ends it). Whether iOS keeps delivering events is verified on device.
  var pocketMode: Bool { didSet { defaults.set(pocketMode, forKey: Key.pocketMode) } }
  var cameraQuality: CameraQuality { didSet { defaults.set(cameraQuality.rawValue, forKey: Key.cameraQuality) } }
  /// Development: keep the original and uploaded image of recent captures for inspection.
  var saveCaptures: Bool { didSet { defaults.set(saveCaptures, forKey: Key.saveCaptures) } }
  /// Experimental: listen for "Hey Meta, start MetaClaude".
  var voiceInvocationsEnabled: Bool { didSet { defaults.set(voiceInvocationsEnabled, forKey: Key.voiceInvocations) } }

  /// Direct: the phone calls the Claude API itself (no Mac or server). Backend: via MetaClaude backend.
  var connection: ClaudeConnection { didSet { defaults.set(connection.rawValue, forKey: Key.connection) } }
  var model: String { didSet { defaults.set(model, forKey: Key.model) } }
  /// Direct mode only. Kept in the Keychain (this device only, readable while locked); never logged.
  var anthropicAPIKey: String {
    didSet { keychain.set(anthropicAPIKey.trimmingCharacters(in: .whitespacesAndNewlines), for: "anthropicAPIKey") }
  }

  var appToken: String {
    didSet { keychain.set(appToken.trimmingCharacters(in: .whitespacesAndNewlines), for: "appToken") }
  }
  var devAppToken: String {
    didSet { keychain.set(devAppToken.trimmingCharacters(in: .whitespacesAndNewlines), for: "devAppToken") }
  }

  init(defaults: UserDefaults = .standard, keychain: KeychainStore = KeychainStore(service: "com.daksheshkaki.metaclaude"), bundle: Bundle = .main) {
    self.defaults = defaults
    self.keychain = keychain

    // First launch: seed from the optional, git-ignored Secrets.xcconfig.
    if !defaults.bool(forKey: Key.seeded) {
      defaults.set(true, forKey: Key.seeded)
      if let url = bundle.object(forInfoDictionaryKey: "MCDefaultBackendURL") as? String, !url.isEmpty, defaults.string(forKey: Key.backendURL) == nil {
        defaults.set(url, forKey: Key.backendURL)
      }
      if let token = bundle.object(forInfoDictionaryKey: "MCDefaultBackendToken") as? String, !token.isEmpty, keychain.get("appToken") == nil {
        keychain.set(token, for: "appToken")
      }
    }

    // v2: move a Mac-hosted backend to the development slot and seed the cloud backend.
    if !defaults.bool(forKey: Key.seededCloud) {
      let previous = defaults.string(forKey: Key.backendURL) ?? ""
      if previous.lowercased().hasPrefix("http://"), defaults.string(forKey: Key.devBackendURL) == nil {
        defaults.set(previous, forKey: Key.devBackendURL)
        if let token = keychain.get("appToken") { keychain.set(token, for: "devAppToken") }
        defaults.removeObject(forKey: Key.backendURL)
      }
      if let url = bundle.object(forInfoDictionaryKey: "MCDefaultBackendURL") as? String, url.lowercased().hasPrefix("https://"), !url.contains("PENDING") {
        // Done only once a real cloud URL is built in.
        defaults.set(true, forKey: Key.seededCloud)
        if defaults.string(forKey: Key.backendURL) == nil { defaults.set(url, forKey: Key.backendURL) }
        if let token = bundle.object(forInfoDictionaryKey: "MCDefaultBackendToken") as? String, !token.isEmpty { keychain.set(token, for: "appToken") }
      }
      if let url = bundle.object(forInfoDictionaryKey: "MCDevBackendURL") as? String, !url.isEmpty, defaults.string(forKey: Key.devBackendURL) == nil {
        defaults.set(url, forKey: Key.devBackendURL)
      }
      if let token = bundle.object(forInfoDictionaryKey: "MCDevBackendToken") as? String, !token.isEmpty, keychain.get("devAppToken") == nil {
        keychain.set(token, for: "devAppToken")
      }
    }

    backendURLString = defaults.string(forKey: Key.backendURL) ?? ""
    devBackendURLString = defaults.string(forKey: Key.devBackendURL) ?? ""
    // Until a cloud backend is configured, fall back to the development one.
    useDevBackend = defaults.object(forKey: Key.useDevBackend) as? Bool ?? (defaults.string(forKey: Key.backendURL) ?? "").isEmpty
    liveDetection = defaults.object(forKey: Key.liveDetection) as? Bool ?? true
    framingFeedback = defaults.string(forKey: Key.framingFeedback).flatMap(FramingFeedback.init(rawValue:)) ?? .tones
    answerMode = defaults.string(forKey: Key.answerMode).flatMap(AnswerMode.init(rawValue:)) ?? .answerOnly
    speechRate = defaults.object(forKey: Key.speechRate) as? Float ?? 0.5
    captureSounds = defaults.object(forKey: Key.captureSounds) as? Bool ?? (defaults.object(forKey: Key.audioCue) as? Bool ?? true)
    useGlassesInputs = defaults.object(forKey: Key.useGlassesInputs) as? Bool ?? true
    pocketMode = defaults.object(forKey: Key.pocketMode) as? Bool ?? false
    cameraQuality = defaults.string(forKey: Key.cameraQuality).flatMap(CameraQuality.init(rawValue:)) ?? .maximum
    #if DEBUG
    saveCaptures = defaults.object(forKey: Key.saveCaptures) as? Bool ?? true
    #else
    saveCaptures = defaults.object(forKey: Key.saveCaptures) as? Bool ?? false
    #endif
    voiceInvocationsEnabled = defaults.object(forKey: Key.voiceInvocations) as? Bool ?? false
    appToken = keychain.get("appToken") ?? ""
    devAppToken = keychain.get("devAppToken") ?? ""
    connection = defaults.string(forKey: Key.connection).flatMap(ClaudeConnection.init(rawValue:)) ?? .direct
    // One-time move of the old Sonnet default to Opus; later manual choices are kept.
    if !defaults.bool(forKey: Key.migratedToOpus) {
      defaults.set(true, forKey: Key.migratedToOpus)
      if defaults.string(forKey: Key.model) == Self.previousDefaultModel { defaults.removeObject(forKey: Key.model) }
    }
    model = defaults.string(forKey: Key.model) ?? Self.defaultModel
    anthropicAPIKey = keychain.get("anthropicAPIKey") ?? ""
  }

  static let defaultModel = "claude-opus-5-5"
  static let previousDefaultModel = "claude-sonnet-5-5"

  #if DEBUG
  /// Development convenience: a key copied over USB into the app's private Documents folder
  /// (`devicectl device copy to`) is moved into the Keychain and the file is deleted.
  @discardableResult
  func importAPIKeyFileIfPresent() -> Bool {
    guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
    let file = docs.appending(path: "import-anthropic-key.txt")
    guard let data = try? Data(contentsOf: file) else { return false }
    try? FileManager.default.removeItem(at: file)
    let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard key.hasPrefix("sk-ant-") else { return false }
    anthropicAPIKey = key
    connection = .direct
    return true
  }
  #endif

  /// The backend in use: production unless the development backend is explicitly selected.
  var backendURL: URL? { Self.parse(useDevBackend ? devBackendURLString : backendURLString) }
  var activeToken: String { useDevBackend ? devAppToken : appToken }

  private static func parse(_ string: String) -> URL? {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else {
      return nil
    }
    return url
  }

  var isBackendConfigured: Bool {
    switch connection {
    case .direct: return !anthropicAPIKey.trimmingCharacters(in: .whitespaces).isEmpty
    case .backend: return backendURL != nil && !activeToken.isEmpty
    }
  }

  /// Plain HTTP is only acceptable on the local network (ATS enforces the same).
  var isUsingInsecureTransport: Bool { backendURL?.scheme?.lowercased() == "http" }
}

enum ClaudeConnection: String, CaseIterable, Identifiable, Sendable {
  case direct
  case backend

  var id: String { rawValue }
  var title: String {
    switch self {
    case .direct: return "Direct from iPhone"
    case .backend: return "MetaClaude backend"
    }
  }
}

/// Minimal generic-password Keychain wrapper.
struct KeychainStore: Sendable {
  let service: String

  func get(_ account: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  func set(_ value: String, for account: String) {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(base as CFDictionary)
    guard !value.isEmpty else { return }
    var add = base
    add[kSecValueData as String] = Data(value.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }
}
