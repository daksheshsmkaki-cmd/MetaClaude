import MWDATCore
import Observation
import SwiftUI

/// Composes the glasses, camera, Claude, speech, and audio-route services into the
/// single screen's state.
@Observable
@MainActor
final class MetaClaudeViewModel {
  let config: AppConfiguration
  let glasses: MetaGlassesService
  let camera: CameraCaptureService
  let audioRoute: AudioRouteService
  let speech: SpeechService
  let pipeline: AnswerPipeline
  let voice: VoiceInvocationService
  let claude: ClaudeService
  let directClaude: DirectClaudeService
  let framing: LiveFramingService
  private(set) var backendStatus: BackendStatus = .unknown

  /// One alert at a time, sourced from any service.
  var alertMessage: String?

  init(wearables: WearablesInterface, config: AppConfiguration = AppConfiguration()) {
    self.config = config
    glasses = MetaGlassesService(wearables: wearables)
    camera = CameraCaptureService(wearables: wearables)
    audioRoute = AudioRouteService()
    speech = SpeechService(audioRoute: audioRoute)
    voice = VoiceInvocationService(wearables: wearables)
    claude = ClaudeService(endpoint: { @MainActor [config] in
      guard let url = config.backendURL, !config.activeToken.isEmpty else { return nil }
      return BackendEndpoint(baseURL: url, token: config.activeToken)
    })
    directClaude = DirectClaudeService(credentials: { @MainActor [config] in
      let key = config.anthropicAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
      return key.isEmpty ? nil : DirectClaudeService.Credentials(apiKey: key, model: config.model)
    })
    let router = AnalyzerRouter(direct: directClaude, backend: claude, useDirect: { @MainActor [config] in config.connection == .direct })
    pipeline = AnswerPipeline(analyzer: router, speaker: speech)
    framing = LiveFramingService()

    pipeline.capture = { [camera, config] in try await camera.capture(quality: config.cameraQuality) }
    pipeline.saveCaptures = { [config] in config.saveCaptures }
    pipeline.mode = { [config] in config.answerMode }
    pipeline.speechRate = { [config] in config.speechRate }
    pipeline.captureSoundsEnabled = { [config] in config.captureSounds }
    pipeline.playCaptureSound = { [speech, audioRoute] tone in
      speech.playTone(tone)
      Log.audio.info("Capture sound \(tone == .shutter ? "shutter" : "accepted") via \(audioRoute.output.label)")
    }
    speech.onFinish = { [pipeline] in pipeline.speechDidFinish() }

    camera.wantsInputs = { [config] in config.useGlassesInputs }
    camera.keepSessionInBackground = { [config] in config.pocketMode }
    camera.onCaptureTrigger = { [weak self] in self?.captureAndAsk(source: "glasses button") }
    camera.wantsScanning = { [config] in config.liveDetection || config.pocketMode }
    camera.wantsFramingAnalysis = { [config] in config.liveDetection }

    // Live Question Detection: measurements arrive from the camera service, independent of any view.
    framing.enabled = { [config] in config.liveDetection }
    framing.feedback = { [config] in config.framingFeedback }
    framing.playTone = { [speech] tone in speech.playTone(tone) }
    framing.speakPrompt = { [speech, config] text in speech.speakPrompt(text, rate: config.speechRate) }
    camera.frameProcessor.onMeasurement = { [weak self] measurement in self?.framing.ingest(measurement) }
    camera.onScanSuspended = { [weak self] paused in
      guard let self else { return }
      self.framing.suspend(paused || self.pipeline.isRunning || self.pipeline.isSpeaking)
    }
    pipeline.onPhaseChange = { [weak self] _ in
      guard let self else { return }
      // No framing cues while capturing, waiting for Claude, or speaking the answer.
      self.framing.suspend(self.pipeline.isRunning || self.pipeline.isSpeaking)
    }
    pipeline.onBackendResult = { [weak self] error in
      guard let self else { return }
      if let error {
        if let status = BackendStatus.from(error) { self.backendStatus = status }
      } else {
        self.backendStatus = .connected(cloud: self.config.connection == .direct || self.config.backendURL?.scheme?.lowercased() == "https")
      }
    }
    voice.onLaunch = { [weak self] in self?.startHandsFree() }
  }

  // MARK: - Derived status

  var connectionLabel: String {
    if !glasses.isRegistered { return "Not connected to Meta AI" }
    return camera.hasActiveDevice ? "Glasses Connected" : "Glasses Disconnected"
  }

  var deviceName: String { glasses.primaryDeviceName ?? "—" }

  var cameraLabel: String {
    if camera.isStreaming, camera.streamPurpose == .scan { return "Scanning for questions" }
    if camera.isStreaming { return "Camera Ready" }
    if camera.streamState == .paused { return "Camera Paused" }
    if camera.isSessionActive { return "Off until capture" }
    return "Camera Unavailable"
  }

  var pipelineState: PipelineState {
    switch pipeline.phase {
    case .capturing:
      if let progress = camera.photoTransferProgress { return .transferring(progress) }
      return .capturing
    case .transferring: return .transferring(camera.photoTransferProgress)
    case .checkingImage: return .checkingImage
    case .analyzing: return .analyzing
    case .speaking: return .speaking
    case .speakingRetake: return .speakingRetake
    case .speakingUncertain: return .speakingUncertain
    case .retakeRequested: return .retakeRequested
    case .uncertain: return .uncertain
    case .failed: return .failed(pipeline.lastError ?? "Error")
    case .idle, .done:
      if !glasses.isRegistered { return .disconnected }
      if !camera.hasActiveDevice { return camera.hasSession ? .connectionInterrupted : .disconnected }
      if camera.isBusy { return .connecting }
      if pipeline.phase == .done, pipeline.lastAnswer?.resolvedStatus == .answer { return .answerVerified }
      if camera.isSessionActive { return .ready }
      return .disconnected
    }
  }

  /// Plain-language Pocket Mode status: whether locked-phone operation is actually armed.
  var pocketModeStatus: String {
    guard config.pocketMode else { return "Off — the glasses disconnect when the phone locks" }
    guard config.useGlassesInputs else { return "Unavailable — turn on the glasses capture button" }
    guard camera.isSessionActive else { return "Waiting — start a session" }
    guard camera.inputsStatus == .active else { return "Unavailable — capture button not active" }
    guard camera.streamPurpose == .scan, camera.isStreaming else { return "Preparing background stream" }
    let stats = camera.frameStats
    if camera.isRunningInBackground, stats.lastFrameWasBackground,
       let last = stats.lastFrameAt, Date().timeIntervalSince(last) < 5 {
      return "Receiving background frames — capture still requires testing"
    }
    return "Stream ready — locked operation unverified"
  }

  /// Real Live Question Detection runtime state, not just the toggle.
  var liveDetectionStatus: String {
    guard config.liveDetection else { return "Off" }
    guard camera.isSessionActive else { return "Waiting — start a session" }
    if camera.streamPurpose != .scan && !pipeline.isRunning { return "Scan stream not running" }
    return framing.statusLabel
  }

  /// Whether the locked-phone path is supported by what's actually running right now.
  var lockedPhoneCompatibility: String {
    if !config.pocketMode { return "Pocket Mode off" }
    if camera.inputsStatus != .active { return "Not ready — the glasses capture button must be active" }
    if config.liveDetection || config.pocketMode {
      return camera.streamPurpose == .scan ? "Scan stream running (.hvc1; background-capable per Meta)" : "Scan stream not running"
    }
    return "Session only (no scan stream) — background survival not verified"
  }

  func checkBackend() async {
    backendStatus = .checking
    backendStatus = config.connection == .direct ? await directClaude.probe() : await claude.probe()
  }

  var canCapture: Bool { camera.hasSession && !pipeline.isRunning }

  // MARK: - Actions

  func captureAndAsk(source: String = "phone button") {
    guard config.isBackendConfigured else {
      alertMessage = config.connection == .direct ? "Enter your Anthropic API key in Settings first." : "Set the backend URL and app token in Settings first."
      return
    }
    guard camera.hasSession else {
      alertMessage = "Start a glasses session first."
      return
    }
    pipeline.trigger(source: source)
  }

  /// Connects to the glasses without turning the camera on. The camera (and its privacy LED)
  /// only turns on for each capture; "Start Preview" keeps it on for a live view.
  func startHandsFree() {
    camera.startSession()
  }

  func onAppear() {
    audioRoute.refresh()
  }

  @ObservationIgnored private var heartbeatTask: Task<Void, Never>?

  /// While backgrounded, logs what is actually alive every 15 s. Gaps in these lines show
  /// exactly when iOS suspended the app.
  private func startBackgroundHeartbeat() {
    heartbeatTask?.cancel()
    heartbeatTask = Task { [weak self] in
      var tick = 0
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(15))
        guard let self, !Task.isCancelled else { return }
        tick += 1
        let stats = self.camera.frameProcessor.stats
        let remaining = UIApplication.shared.backgroundTimeRemaining
        Log.pipeline.info("BG heartbeat \(tick * 15)s: session=\(self.camera.sessionState.description) stream=\(self.camera.streamPurpose?.rawValue ?? "none")/\(self.camera.streamStateText) frames=\(stats.framesReceived) bgFrames=\(stats.backgroundFramesReceived) inputs=\(self.camera.inputsStatus.label) framing=\(self.framing.state.label) route=\(self.audioRoute.output.label) bgTime=\(remaining > 1e6 ? "unlimited" : String(Int(remaining)))")
      }
    }
  }

  func scenePhaseChanged(_ phase: ScenePhase) {
    pipeline.log(.info, "App is \(String(describing: phase)) (pocketMode=\(config.pocketMode), liveDetection=\(config.liveDetection), connection=\(config.connection.rawValue))")
    if phase == .background { startBackgroundHeartbeat() } else if phase == .active { heartbeatTask?.cancel() }
    // Answers must be able to start while locked: keep the playback session active from here on.
    if phase != .active, config.pocketMode, camera.hasSession { audioRoute.prepareForBackground() }
    if phase == .active {
      audioRoute.refresh()
      #if DEBUG
      if config.importAPIKeyFileIfPresent() { pipeline.log(.info, "Imported Anthropic API key into the Keychain") }
      #endif
      if let report = camera.lastBackgroundReport { pipeline.log(.info, "Background: \(report)") }
      Task { await checkBackend() }
    }
  }

  /// Applies Live Question Detection setting changes immediately.
  func liveDetectionChanged() {
    framing.reset()
    camera.updateScanning()
  }

  func handle(url: URL) {
    glasses.handle(url: url)
  }

  func updateVoiceInvocations() {
    guard config.voiceInvocationsEnabled, let device = glasses.devices.first else {
      voice.stop()
      return
    }
    voice.start(deviceIdentifier: device)
  }

  /// Moves service error slots into the single alert; called from the view's onChange.
  func drainErrors() {
    guard alertMessage == nil else { return }
    if let message = glasses.pendingError {
      glasses.pendingError = nil
      alertMessage = message
      pipeline.log(.error, message)
    } else if let message = camera.pendingError {
      camera.pendingError = nil
      alertMessage = message
      pipeline.log(.error, message)
    }
  }
}

/// Sends each capture to Claude directly or via the backend, per Settings.
struct AnalyzerRouter: ImageAnalyzing {
  let direct: DirectClaudeService
  let backend: ClaudeService
  let useDirect: @Sendable () async -> Bool

  func analyze(jpeg: Data, mode: AnswerMode, captureID: String, consecutiveRetakes: Int) async throws -> ClaudeAnswer {
    if await useDirect() {
      return try await direct.analyze(jpeg: jpeg, mode: mode, captureID: captureID, consecutiveRetakes: consecutiveRetakes)
    }
    return try await backend.analyze(jpeg: jpeg, mode: mode, captureID: captureID, consecutiveRetakes: consecutiveRetakes)
  }
}
