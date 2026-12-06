// Session and camera lifecycle adapted from the official CameraAccess sample's CameraViewModel
// (Meta Platforms, Inc.): explicit DeviceSession → Camera/Stream steps, SDK-state-driven UI,
// confirmed camera-permission redirect, background teardown with error suppression.
// MetaClaude adds: on-demand capture (camera on only while capturing), the experimental
// standalone full-resolution Photo capability, the experimental MWDATInputs capture-button
// trigger, and Pocket Mode (keep the session when backgrounded).

import MWDATCamera
import MWDATCore
import MWDATInputs
import Observation
import SwiftUI
import UIKit

enum CaptureError: Error, LocalizedError, Equatable {
  case noSession
  case permissionNeeded
  case streamNotReady
  case captureRejected
  case captureFailed(String)
  case timedOut
  case busy

  var errorDescription: String? {
    switch self {
    case .noSession: return "Start a glasses session first."
    case .permissionNeeded: return "MetaClaude needs camera permission in the Meta AI app."
    case .streamNotReady: return "The glasses camera didn't start. Make sure the glasses are on and unfolded."
    case .captureRejected: return "The glasses couldn't start a capture. Try again in a moment."
    case .captureFailed(let detail): return "Photo capture failed: \(detail)"
    case .timedOut: return "The glasses didn't return a photo in time."
    case .busy: return "A capture is already in progress."
    }
  }
}

/// How a photo is taken from the glasses.
enum CaptureMethod: String, Sendable {
  /// Experimental `camera.photo` (standalone still capture, up to full sensor resolution).
  case standalonePhoto = "Standalone photo"
  /// `stream.capturePhoto` while a video stream runs (stable API, lower resolution).
  case streamPhoto = "Stream photo"
  /// JPEG of the latest decoded `.hvc1` scan frame (works where photo capture doesn't; lowest resolution).
  case scanFrame = "Scan frame"
}

/// Why a camera stream is running.
enum StreamPurpose: String, Sendable {
  /// Raw frames for the on-screen preview or a single stream photo (foreground only).
  case preview
  /// Compressed `.hvc1` frames for Live Question Detection; delivered in the background too.
  case scan
}

/// User-facing capture strategy.
enum CameraQuality: String, CaseIterable, Identifiable, Sendable {
  case maximum
  case pocketBest
  case standard

  var id: String { rawValue }
  var title: String {
    switch self {
    case .maximum: return "Maximum Quality"
    case .pocketBest: return "Best Supported in Pocket Mode"
    case .standard: return "Standard Fallback"
    }
  }
  var detail: String {
    switch self {
    case .maximum: return "Experimental standalone photo at full resolution, high quality. Slowest transfer. Falls back to a stream photo if it fails."
    case .pocketBest: return "Experimental standalone photo at large resolution for faster Bluetooth transfer while locked. Falls back to a stream photo."
    case .standard: return "Photo taken from the video stream (stable API, lower resolution)."
    }
  }
}

struct CaptureResult: Sendable {
  let data: Data
  let method: CaptureMethod
  /// e.g. "full / high" for standalone, or the stream preset.
  let settings: String
  let captureDuration: TimeInterval
  /// Time from the first transfer-progress event to delivery (standalone only).
  let transferDuration: TimeInterval?
  /// Set when the requested method failed and a fallback was used.
  let fallbackReason: String?
}

@Observable
@MainActor
final class CameraCaptureService {
  // MARK: Device / session / stream state mirrored from the SDK

  private(set) var hasActiveDevice: Bool = false
  var sessionState: DeviceSessionState = .idle
  var streamState: StreamState = .stopped
  var currentVideoFrame: UIImage?
  var hasReceivedFirstFrame: Bool = false
  var showCameraPermissionRedirectConfirm: Bool = false
  /// Latest error message for the UI; the view model drains it.
  var pendingError: String?
  /// Set when session start reports the on-glasses app is outdated.
  var requiresGlassesAppUpdate: Bool = false

  // MARK: Inputs (experimental)

  enum InputsStatus: Equatable {
    case off
    case activating
    case active
    case unavailable(String)

    var label: String {
      switch self {
      case .off: return "Off"
      case .activating: return "Activating…"
      case .active: return "Capture button active"
      case .unavailable(let reason): return reason
      }
    }
  }

  /// 0...1 while a standalone photo transfers over Bluetooth/Wi-Fi; nil otherwise.
  private(set) var photoTransferProgress: Double?
  /// True while the app is backgrounded with a live session (Pocket Mode).
  private(set) var isRunningInBackground = false

  private(set) var inputsStatus: InputsStatus = .off
  private(set) var lastInputEvent: String?

  /// Called when the wearer presses the capture button (or double-taps) while Inputs is active.
  @ObservationIgnored var onCaptureTrigger: (() -> Void)?
  /// Read at session start; when true, the capture button is requested via MWDATInputs.
  @ObservationIgnored var wantsInputs: () -> Bool = { false }
  /// Pocket Mode: when true, backgrounding keeps the session alive (not the sample's default).
  @ObservationIgnored var keepSessionInBackground: () -> Bool = { false }
  /// Live Question Detection: when true, a compressed scan stream runs whenever the session is idle.
  @ObservationIgnored var wantsScanning: () -> Bool = { false }
  /// OCR is independent of the stream required by Pocket Mode.
  @ObservationIgnored var wantsFramingAnalysis: () -> Bool = { false }
  /// Scan stream resolution / frame rate (accepted rates: 2, 7, 15, 24, 30).
  @ObservationIgnored var scanResolution: StreamingResolution = .medium
  @ObservationIgnored var scanFrameRate: UInt = 7
  /// Called when scanning pauses for a capture (true) or resumes (false).
  @ObservationIgnored var onScanSuspended: ((Bool) -> Void)?

  // MARK: Scan stream / background diagnostics

  let frameProcessor = FrameProcessor()
  private(set) var streamPurpose: StreamPurpose?
  /// Refreshed about once a second while a scan stream runs.
  private(set) var frameStats = FrameProcessor.Stats()
  private(set) var backgroundEnteredAt: Date?
  /// Plain-language result of the last background period, e.g. "412 frames in 61 s while locked".
  private(set) var lastBackgroundReport: String?
  private(set) var lastSessionStopNote: String?
  /// Wanted by the UI's "Start Preview"; with a scan stream the preview shows decoded scan frames.
  private(set) var previewWanted = false
  @ObservationIgnored private var statsTask: Task<Void, Never>?
  @ObservationIgnored private var framesAtBackground = 0
  @ObservationIgnored private var isPausedForCapture = false

  // MARK: Derived

  var isSessionActive: Bool { sessionState == .started }
  var hasSession: Bool {
    switch sessionState {
    case .starting, .started, .paused, .stopping: return true
    case .idle, .stopped: return false
    }
  }
  var isStreaming: Bool { streamState == .streaming }
  var hasStream: Bool { streamState != .stopped }
  var isBusy: Bool {
    sessionState == .starting || sessionState == .stopping
      || streamState == .starting || streamState == .waitingForDevice || streamState == .stopping
  }
  var streamStateText: String {
    switch streamState {
    case .streaming: return "streaming"
    case .starting: return "starting"
    case .waitingForDevice: return "waiting for device"
    case .stopping: return "stopping"
    case .stopped: return "stopped"
    case .paused: return "paused (tap glasses to resume)"
    }
  }

  // MARK: Private

  @ObservationIgnored private let wearables: WearablesInterface
  @ObservationIgnored private let deviceSelector: AutoDeviceSelector
  @ObservationIgnored private var deviceSession: DeviceSession?
  @ObservationIgnored private var camera: MWDATCamera.Camera?
  @ObservationIgnored private var inputs: Inputs?
  @ObservationIgnored private var inputsTask: Task<Void, Never>?
  @ObservationIgnored private var isStoppingForBackground = false
  @ObservationIgnored private var backgroundStopSuppressionTask: Task<Void, Never>?
  @ObservationIgnored private var deviceMonitorTask: Task<Void, Never>?
  @ObservationIgnored private var appLifecycleTask: Task<Void, Never>?
  @ObservationIgnored private var foregroundTask: Task<Void, Never>?
  @ObservationIgnored private let sessionTokenBag = ListenerTokenBag()
  @ObservationIgnored private let streamTokenBag = ListenerTokenBag()
  @ObservationIgnored private let inputsTokenBag = ListenerTokenBag()
  @ObservationIgnored private var autoStartPreview = false
  @ObservationIgnored private var photoContinuation: CheckedContinuation<Data, Error>?
  @ObservationIgnored private var photoTimeoutTask: Task<Void, Never>?
  @ObservationIgnored private var streamWaiters: [CheckedContinuation<Bool, Never>] = []

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    self.deviceSelector = AutoDeviceSelector(wearables: wearables)
    startDeviceMonitoring()
    startAppLifecycleMonitoring()
    frameProcessor.onPreviewImage = { [weak self] image in
      guard let self, self.previewWanted, !self.isRunningInBackground else { return }
      self.currentVideoFrame = image
      if !self.hasReceivedFirstFrame { self.hasReceivedFirstFrame = true }
    }
  }

  isolated deinit {
    deviceMonitorTask?.cancel()
    appLifecycleTask?.cancel()
    foregroundTask?.cancel()
    backgroundStopSuppressionTask?.cancel()
    inputsTask?.cancel()
    statsTask?.cancel()
    deviceSession?.stop()
  }

  // MARK: - Step 1: session

  /// Creates and starts a `DeviceSession`. With `thenPreview`, the camera stream starts
  /// automatically once the session reaches `.started`.
  func startSession(thenPreview: Bool = false) {
    autoStartPreview = thenPreview
    guard !hasSession else {
      if thenPreview, isSessionActive { Task { await startStreaming() } }
      return
    }
    requiresGlassesAppUpdate = false
    do throws(DeviceSessionError) {
      let session = try wearables.createSession(deviceSelector: deviceSelector)
      deviceSession = session
      observeSession(session)
      sessionState = .starting
      try session.start()
      Log.glasses.info("Session start requested")
    } catch {
      handleSessionError(error)
      sessionState = .idle
      cleanupSession()
    }
  }

  func endSession() {
    guard let session = deviceSession else { return }
    sessionState = .stopping
    session.stop()
  }

  // MARK: - Step 2: stream (preview)

  func startStreaming() async {
    guard let session = deviceSession, session.state == .started else {
      pendingError = "Start a session before previewing."
      return
    }
    previewWanted = true
    // With Live Question Detection the scan stream doubles as the preview.
    if wantsScanning() {
      configureProcessor()
      if camera == nil { await startStream(.scan) }
      return
    }
    guard camera == nil else { return }
    do {
      if try await wearables.checkPermissionStatus(.camera) == .granted {
        beginStream(on: session, purpose: .preview)
      } else {
        showCameraPermissionRedirectConfirm = true
      }
    } catch {
      pendingError = error.localizedDescription
    }
  }

  /// Confirmed by the user: opens Meta AI to request camera access, then starts the stream.
  func confirmCameraPermissionRedirect() async {
    showCameraPermissionRedirectConfirm = false
    guard let session = deviceSession, session.state == .started, camera == nil else { return }
    do {
      guard try await wearables.requestPermission(.camera) == .granted else {
        pendingError = "Camera permission denied. Grant it in the Meta AI app to use MetaClaude."
        return
      }
    } catch {
      pendingError = error.localizedDescription
      return
    }
    beginStream(on: session, purpose: wantsScanning() ? .scan : .preview)
  }

  private func beginStream(on session: DeviceSession, purpose: StreamPurpose) {
    guard camera == nil else { return }
    let config: StreamConfiguration
    switch purpose {
    case .preview:
      // Raw frames for an on-screen preview; low resolution keeps Bluetooth quality high.
      // Still photos come from capturePhoto, independent of the preview resolution.
      config = StreamConfiguration(videoCodec: .raw, resolution: .low, frameRate: 15)
    case .scan:
      // Meta: raw frames stop in the background; .hvc1 sample buffers keep arriving.
      config = StreamConfiguration(videoCodec: .hvc1, resolution: scanResolution, frameRate: scanFrameRate)
      frameProcessor.resetStream()
      configureProcessor()
    }
    do {
      guard let newCamera = try session.addCamera(config: config) else {
        pendingError = "Couldn't create the camera. Try again."
        return
      }
      camera = newCamera
      streamPurpose = purpose
      setupStreamListeners(for: newCamera.stream, purpose: purpose)
      streamState = .starting
      newCamera.stream.start()
      if purpose == .scan { startStatsRefresh() }
      Log.camera.info("Stream start requested (\(purpose.rawValue))")
    } catch {
      camera = nil
      pendingError = error.localizedDescription
    }
  }

  /// Starts a stream for `purpose` if permission is already granted (never prompts; used when
  /// the phone may be locked).
  private func startStream(_ purpose: StreamPurpose) async {
    guard let session = deviceSession, session.state == .started, camera == nil else { return }
    guard (try? await wearables.checkPermissionStatus(.camera)) == .granted else {
      Log.camera.notice("Camera permission not granted; not starting \(purpose.rawValue) stream")
      return
    }
    beginStream(on: session, purpose: purpose)
  }

  func stopStreaming() {
    previewWanted = false
    if streamPurpose == .scan, wantsScanning() {
      // Hide the preview but keep scanning for Live Question Detection.
      configureProcessor()
      currentVideoFrame = nil
      hasReceivedFirstFrame = false
      return
    }
    guard let activeCamera = camera else { return }
    streamState = .stopping
    activeCamera.stop()
  }

  /// Stops the camera without clearing the user's preview preference (used around captures).
  private func stopCameraForCapture() {
    guard let activeCamera = camera else { return }
    streamState = .stopping
    activeCamera.stop()
  }

  // MARK: - Scanning (Live Question Detection)

  /// Starts or stops the scan stream to match the current settings. Safe to call any time.
  func updateScanning() {
    configureProcessor()
    guard isSessionActive, !isStandaloneCapturing, photoContinuation == nil, !isPausedForCapture else { return }
    if wantsScanning() {
      if camera == nil { Task { await startStream(.scan) } }
      else if streamPurpose == .preview {
        Task { [weak self] in
          guard let self else { return }
          self.stopCameraForCapture()
          if await self.waitUntil(timeout: .seconds(5), { self.camera == nil }), self.wantsScanning() {
            await self.startStream(.scan)
          }
        }
      }
    } else if streamPurpose == .scan {
      Log.camera.info("Live Question Detection off; stopping scan stream")
      if previewWanted { previewWanted = false }
      stopCameraForCapture()
    }
  }

  private func configureProcessor() {
    frameProcessor.configure(
      analysisEnabled: wantsFramingAnalysis() && !isPausedForCapture,
      previewEnabled: previewWanted,
      isBackground: isRunningInBackground,
      interval: 0.5)
  }

  private func startStatsRefresh() {
    statsTask?.cancel()
    statsTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        self.frameStats = self.frameProcessor.stats
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  /// Restores the right stream after a capture: the scan stream if wanted, else the preview if it was on.
  private func resumeAfterCapture(previewWasRunning: Bool) {
    isPausedForCapture = false
    onScanSuspended?(false)
    configureProcessor()
    if !wantsScanning(), streamPurpose == .scan, !previewWanted {
      // A scan stream started only for a fallback photo: turn the camera (and its LED) off again.
      stopCameraForCapture()
      return
    }
    guard isSessionActive, camera == nil else { return }
    if wantsScanning() {
      Task { await startStream(.scan) }
    } else if previewWasRunning {
      Task { await startStream(.preview) }
    }
  }

  // MARK: - Capture

  /// Captures one photo using the requested strategy, falling back to a stream photo if the
  /// experimental standalone capture fails. The camera (and its privacy LED) is only on while
  /// capturing unless the live preview was already running.
  func capture(quality: CameraQuality) async throws -> CaptureResult {
    guard photoContinuation == nil, !isStandaloneCapturing else { throw CaptureError.busy }
    guard hasSession else { throw CaptureError.noSession }
    guard isSessionActive else { throw CaptureError.streamNotReady }
    if try await wearables.checkPermissionStatus(.camera) != .granted { throw CaptureError.permissionNeeded }

    let started = Date()
    let background = isRunningInBackground
    let previewWasRunning = streamPurpose == .preview
    isPausedForCapture = true
    onScanSuspended?(true)
    configureProcessor()
    defer { resumeAfterCapture(previewWasRunning: previewWasRunning) }
    let context = background ? " (phone locked/background)" : ""

    var reasons: [String] = []
    if quality != .standard {
      let resolution: PhotoResolution = quality == .maximum ? .full : .large
      do {
        let (data, transfer) = try await captureStandalone(resolution: resolution, quality: .high)
        return CaptureResult(data: data, method: .standalonePhoto, settings: "\(resolution.rawValue) / high\(context)", captureDuration: Date().timeIntervalSince(started), transferDuration: transfer, fallbackReason: nil)
      } catch let error as CaptureError where error == .busy || error == .noSession {
        throw error
      } catch {
        let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        Log.camera.error("Standalone photo failed\(context) (\(reason)); falling back to stream photo")
        reasons.append("standalone photo: \(reason)")
      }
    }
    // Stream photo: on the scan stream when Live Question Detection is on (it survives the
    // background), otherwise on a raw stream started just for this photo.
    let purpose: StreamPurpose = wantsScanning() || background ? .scan : .preview
    do {
      let data = try await captureJPEG(purpose: purpose)
      return CaptureResult(data: data, method: .streamPhoto, settings: "stream photo (\(purpose.rawValue) stream)\(context)", captureDuration: Date().timeIntervalSince(started), transferDuration: nil, fallbackReason: reasons.isEmpty ? nil : reasons.joined(separator: "; "))
    } catch let error as CaptureError where error == .busy || error == .noSession || error == .permissionNeeded {
      throw error
    } catch {
      let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      Log.camera.error("Stream photo failed\(context) (\(reason)); falling back to scan frame")
      reasons.append("stream photo: \(reason)")
    }
    let (data, size) = try await captureScanFrame()
    return CaptureResult(data: data, method: .scanFrame, settings: "\(Int(size.width))×\(Int(size.height)) decoded .hvc1 frame\(context)", captureDuration: Date().timeIntervalSince(started), transferDuration: nil, fallbackReason: reasons.joined(separator: "; "))
  }

  /// Last resort: a JPEG of a fresh decoded scan-stream frame (never a stale one).
  private func captureScanFrame() async throws -> (Data, CGSize) {
    let requested = Date()
    if streamPurpose != .scan {
      if camera != nil {
        stopCameraForCapture()
        guard await waitUntil(timeout: .seconds(5), { self.camera == nil }) else { throw CaptureError.streamNotReady }
      }
      await startStream(.scan)
    }
    // Wait for a frame decoded after the request so the image matches what the wearer sees now.
    let freshAfter = requested.addingTimeInterval(0.2)
    guard await waitUntil(timeout: .seconds(6), { self.frameProcessor.latestFrame(after: freshAfter) != nil }),
      let (buffer, _) = frameProcessor.latestFrame(after: freshAfter),
      let jpeg = frameProcessor.jpeg(from: buffer)
    else { throw CaptureError.timedOut }
    let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    Log.camera.info("Scan-frame capture: \(Int(size.width))×\(Int(size.height)), \(jpeg.count) bytes")
    return (jpeg, size)
  }

  /// Stream-based capture (`stream.capturePhoto`). If the live preview is off, the camera is
  /// turned on just for this photo and turned off again afterwards.
  func captureJPEG(timeout: Duration = .seconds(15), purpose: StreamPurpose = .preview) async throws -> Data {
    guard photoContinuation == nil else { throw CaptureError.busy }
    guard hasSession else { throw CaptureError.noSession }

    let cameraStartedForCapture = camera == nil
    do {
      let data = try await capturePhotoFromStream(timeout: timeout, purpose: purpose)
      if cameraStartedForCapture, streamPurpose == .preview, !previewWanted { stopCameraForCapture() }
      return data
    } catch {
      if cameraStartedForCapture, streamPurpose == .preview, !previewWanted { stopCameraForCapture() }
      throw error
    }
  }

  // MARK: - Standalone photo (experimental MWDATCamera Photo)

  @ObservationIgnored private var isStandaloneCapturing = false

  /// Meta's sequence: stop any stream → add Camera → register Photo publishers → photo.start()
  /// → wait for .started → capturePhoto(resolution:quality:) → wait for the full transfer →
  /// stop Photo, then Camera. The original image bytes are returned untouched.
  private func captureStandalone(resolution: PhotoResolution, quality: PhotoQuality) async throws -> (Data, TimeInterval?) {
    guard let session = deviceSession, session.state == .started else { throw CaptureError.noSession }
    isStandaloneCapturing = true
    defer {
      isStandaloneCapturing = false
      photoTransferProgress = nil
    }

    // Stream and Photo compete for the camera: stop the live preview first and restore it after.
    // The caller (capture) restores the scan stream or preview afterwards.
    if camera != nil {
      Log.camera.info("Stopping \(self.streamPurpose?.rawValue ?? "") stream for standalone photo")
      stopCameraForCapture()
      guard await waitUntil(timeout: .seconds(5), { self.camera == nil }) else { throw CaptureError.captureFailed("The live stream didn't stop.") }
    }

    guard let photoCamera = try session.addCamera(config: StreamConfiguration()) else {
      throw CaptureError.captureFailed("Couldn't attach the camera.")
    }
    let photo = photoCamera.photo
    let tokens = ListenerTokenBag()
    let box = PhotoWaiter()
    defer {
      photo.stop()
      photoCamera.stop()
      tokens.clear()
    }

    photo.statePublisher.listen { state in
      Task { @MainActor in
        Log.camera.info("Photo state: \(state)")
        box.state = state
      }
    }.store(in: tokens)
    photo.errorPublisher.listen { error in
      Task { @MainActor in
        Log.camera.error("Photo error: \(error.localizedDescription)")
        box.fail(CaptureError.captureFailed(error.localizedDescription))
      }
    }.store(in: tokens)
    photo.transferProgressPublisher.listen { [weak self] progress in
      Task { @MainActor in
        if box.transferStarted == nil {
          box.transferStarted = Date()
          Log.camera.info("Photo transfer started: \(progress.totalBytes) bytes")
        }
        let quarter = Int(progress.fraction * 4)
        if quarter > box.loggedQuarter {
          box.loggedQuarter = quarter
          Log.camera.info("Photo transfer \(quarter * 25)% (\(progress.bytesReceived)/\(progress.totalBytes) bytes)")
        }
        self?.photoTransferProgress = progress.fraction
      }
    }.store(in: tokens)
    photo.photoDataPublisher.listen { capture in
      let data = capture.imageData
      Task { @MainActor in
        Log.camera.info("Standalone photo received: \(data.count) bytes")
        box.succeed(data)
      }
    }.store(in: tokens)

    Log.camera.info("Starting standalone Photo (\(resolution.rawValue) / \(quality.rawValue))")
    photo.start()
    guard await waitUntil(timeout: .seconds(10), { box.state == .started || box.error != nil }), box.error == nil else {
      throw box.error ?? CaptureError.captureFailed("Photo didn't become ready.")
    }
    photo.capturePhoto(resolution: resolution, quality: quality)
    // Measured on Ray-Ban Meta (Gen 2) over Bluetooth: full/high ≈ 1.4 MB in ≈ 45 s. Stopping Photo
    // before delivery discards the image, so the timeout must comfortably exceed the transfer.
    let data = try await box.wait(timeout: resolution == .full ? .seconds(120) : .seconds(90))
    let transfer = box.transferStarted.map { Date().timeIntervalSince($0) }
    return (data, transfer)
  }

  private func waitUntil(timeout: Duration, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
      if ContinuousClock.now >= deadline { return false }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return true
  }

  private func capturePhotoFromStream(timeout: Duration, purpose: StreamPurpose) async throws -> Data {
    if !isStreaming {
      if isSessionActive, camera == nil {
        if try await wearables.checkPermissionStatus(.camera) != .granted { throw CaptureError.permissionNeeded }
        Log.camera.info("Turning camera on for a single capture (\(purpose.rawValue) stream)")
        await startStream(purpose)
      }
      guard await waitForStreaming(timeout: .seconds(10)) else { throw CaptureError.streamNotReady }
    }
    guard let stream = camera?.stream else { throw CaptureError.streamNotReady }

    return try await withCheckedThrowingContinuation { continuation in
      photoContinuation = continuation
      photoTimeoutTask = Task { [weak self] in
        try? await Task.sleep(for: timeout)
        guard !Task.isCancelled else { return }
        self?.finishPhoto(.failure(CaptureError.timedOut))
      }
      Log.camera.info("capturePhoto requested")
      if !stream.capturePhoto(format: .jpeg) {
        finishPhoto(.failure(CaptureError.captureRejected))
      }
    }
  }

  private func finishPhoto(_ result: Result<Data, Error>) {
    photoTimeoutTask?.cancel()
    photoTimeoutTask = nil
    guard let continuation = photoContinuation else { return }
    photoContinuation = nil
    continuation.resume(with: result)
  }

  private func waitForStreaming(timeout: Duration) async -> Bool {
    if isStreaming { return true }
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      self?.resolveStreamWaiters(false)
    }
    defer { timeoutTask.cancel() }
    return await withCheckedContinuation { streamWaiters.append($0) }
  }

  private func resolveStreamWaiters(_ value: Bool) {
    let waiters = streamWaiters
    streamWaiters.removeAll()
    waiters.forEach { $0.resume(returning: value) }
  }

  // MARK: - Inputs (experimental capture button)

  private func attachInputsIfWanted(to session: DeviceSession) {
    guard wantsInputs(), inputs == nil else { return }
    inputsStatus = .activating
    do {
      // Capture button and touchpad; leave Back to the system.
      let configuration = InputsConfiguration(sources: [.captureButton, .captouch], consumeBack: false)
      guard let newInputs = try session.addInputs(configuration: configuration) else {
        inputsStatus = .unavailable("Inputs unavailable (session not started)")
        return
      }
      inputs = newInputs
      newInputs.statePublisher.listen { [weak self] state in
        Task { @MainActor in self?.handleInputsState(state) }
      }.store(in: inputsTokenBag)
      newInputs.errorPublisher.listen { [weak self] error in
        Task { @MainActor in self?.handleInputsError(error) }
      }.store(in: inputsTokenBag)
      let events = newInputs.events
      inputsTask = Task { [weak self] in
        for await event in events {
          self?.handleInputEvent(event)
        }
      }
      Log.glasses.info("Inputs attached")
    } catch {
      inputsStatus = .unavailable("Inputs failed: \(error.localizedDescription)")
    }
  }

  private func handleInputsState(_ state: InputsState) {
    Log.glasses.info("Inputs state: \(state.description)")
    switch state {
    case .active: inputsStatus = .active
    case .activating: inputsStatus = .activating
    case .inactive, .deactivating:
      if case .unavailable = inputsStatus { return }
      inputsStatus = .off
    @unknown default:
      break
    }
  }

  private func handleInputsError(_ error: InputsError) {
    Log.glasses.error("Inputs error: \(error.description)")
    switch error {
    case .permissionDenied:
      inputsStatus = .unavailable("Capture button not approved for this app (needs Inputs enabled in Wearables Developer Center). Use the phone button.")
    case .capabilityUnavailable:
      inputsStatus = .unavailable("Capture button events aren't supported by these glasses/firmware.")
    default:
      inputsStatus = .unavailable("Capture button unavailable: \(error.localizedDescription)")
    }
  }

  private func handleInputEvent(_ event: InputEvent) {
    switch event {
    case .capture(let press, _, _):
      lastInputEvent = "Capture button: \(press)"
      if press == .shortPress { onCaptureTrigger?() }
    case .select(let source, _):
      // Touchpad double-tap. Single taps pause/resume the stream on the glasses themselves.
      lastInputEvent = "Select (\(source))"
      onCaptureTrigger?()
    case .nav(let direction, _, _):
      lastInputEvent = "Nav \(direction)"
    case .back:
      lastInputEvent = "Back"
    case .button(let button, _, _):
      lastInputEvent = "Button \(button)"
    case .drag(let action, _, _, _, _, _, _):
      lastInputEvent = "Drag \(action)"
    @unknown default:
      lastInputEvent = "Unknown input event"
    }
    Log.glasses.info("Input event: \(self.lastInputEvent ?? "")")
  }

  private func detachInputs() {
    inputsTask?.cancel()
    inputsTask = nil
    inputsTokenBag.clear()
    inputs = nil
    if case .unavailable = inputsStatus { return }
    inputsStatus = .off
  }

  // MARK: - Device and lifecycle monitoring

  private func startDeviceMonitoring() {
    deviceMonitorTask = Task { [weak self] in
      guard let self else { return }
      for await deviceId in deviceSelector.activeDeviceStream() {
        hasActiveDevice = deviceId != nil
      }
    }
  }

  private func startAppLifecycleMonitoring() {
    appLifecycleTask = Task { [weak self] in
      guard let self else { return }
      for await _ in NotificationCenter.default.notifications(named: UIApplication.didEnterBackgroundNotification) {
        self.handleDidEnterBackground()
      }
    }
    foregroundTask = Task { [weak self] in
      for await _ in NotificationCenter.default.notifications(named: UIApplication.willEnterForegroundNotification) {
        guard let self else { return }
        if self.isRunningInBackground {
          self.isRunningInBackground = false
          self.configureProcessor()
          self.reportBackgroundPeriod()
          Log.glasses.notice("Returned to foreground; session state \(self.sessionState.description)")
          self.updateScanning()
        }
      }
    }
  }

  private func handleDidEnterBackground() {
    guard hasSession, sessionState != .stopping else { return }
    if keepSessionInBackground() {
      isRunningInBackground = true
      backgroundEnteredAt = Date()
      framesAtBackground = frameProcessor.stats.framesReceived
      configureProcessor()
      // Raw preview frames aren't delivered in the background; the .hvc1 scan stream keeps running.
      if streamPurpose == .preview, !isStandaloneCapturing, photoContinuation == nil { stopCameraForCapture() }
      Log.glasses.notice("Pocket Mode: backgrounded, keeping session (scan stream: \(self.streamPurpose == .scan ? "running" : "off"))")
      return
    }
    // Same as the official sample: end the session when the app backgrounds.
    Log.glasses.notice("Backgrounded; ending session")
    beginBackgroundStopErrorSuppression()
    endSession()
  }

  /// Records what actually happened while backgrounded, from frame timestamps (not assumptions).
  private func reportBackgroundPeriod() {
    guard let entered = backgroundEnteredAt else { return }
    let stats = frameProcessor.stats
    let seconds = Int(Date().timeIntervalSince(entered))
    let frames = stats.framesReceived - framesAtBackground
    var report = "\(frames) frames in \(seconds) s in background"
    if let last = stats.lastFrameAt, stats.lastFrameWasBackground {
      report += "; last background frame \(Int(Date().timeIntervalSince(last))) s before returning"
    }
    if streamPurpose != .scan && frames == 0 { report = "No scan stream in background (\(seconds) s)" }
    lastBackgroundReport = report
    backgroundEnteredAt = nil
    Log.camera.notice("Background report: \(report)")
  }

  private func beginBackgroundStopErrorSuppression() {
    isStoppingForBackground = true
    backgroundStopSuppressionTask?.cancel()
    backgroundStopSuppressionTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(5))
      guard let self, !Task.isCancelled else { return }
      self.isStoppingForBackground = false
      self.backgroundStopSuppressionTask = nil
    }
  }

  private func endBackgroundStopErrorSuppression() {
    backgroundStopSuppressionTask?.cancel()
    backgroundStopSuppressionTask = nil
    isStoppingForBackground = false
  }

  // MARK: - Session observation

  private func observeSession(_ session: DeviceSession) {
    session.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.handleSessionStateChange(state) }
    }.store(in: sessionTokenBag)
    session.errorPublisher.listen { [weak self] error in
      Task { @MainActor in self?.handleSessionError(error) }
    }.store(in: sessionTokenBag)
  }

  private func handleSessionStateChange(_ state: DeviceSessionState) {
    sessionState = state
    Log.glasses.info("Session state: \(state.description)")
    switch state {
    case .started:
      if let session = deviceSession {
        attachInputsIfWanted(to: session)
        if autoStartPreview {
          autoStartPreview = false
          Task { await startStreaming() }
        } else if wantsScanning() {
          Task { await startStream(.scan) }
        }
      }
    case .stopped:
      lastSessionStopNote = "Session stopped at \(Date().formatted(date: .omitted, time: .standard))\(isRunningInBackground ? " while in background" : "")"
      endBackgroundStopErrorSuppression()
      cleanupSession()
    default:
      break
    }
  }

  private func handleSessionError(_ error: DeviceSessionError) {
    guard !isStoppingForBackground else { return }
    Log.glasses.error("Session error: \(error.localizedDescription)")
    if error == .datAppOnTheGlassesUpdateRequired { requiresGlassesAppUpdate = true }
    if error == .noEligibleDevice {
      pendingError = "No glasses available. Put them on, unfold them, and make sure they're connected in the Meta AI app."
    } else {
      pendingError = error.localizedDescription
    }
  }

  private func cleanupSession() {
    detachInputs()
    previewWanted = false
    sessionTokenBag.clear()
    deviceSession = nil
    autoStartPreview = false
    finishPhoto(.failure(CaptureError.captureFailed("The glasses disconnected.")))
    resolveStreamWaiters(false)
  }

  // MARK: - Stream observation

  private func setupStreamListeners(for stream: MWDATCamera.Stream, purpose: StreamPurpose) {
    stream.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.handleStreamStateChange(state) }
    }.store(in: streamTokenBag)

    if purpose == .scan {
      // Hand compressed buffers straight to the processor on the SDK thread; no main-actor hop per frame.
      let processor = frameProcessor
      stream.videoFramePublisher.listen { frame in
        processor.ingest(frame.sampleBuffer)
      }.store(in: streamTokenBag)
    } else {
    stream.videoFramePublisher.listen { [weak self] frame in
      // Decode off the main actor; raw frames are only delivered in the foreground.
      guard let image = frame.makeUIImage() else { return }
      Task { @MainActor [weak self] in
        guard let self, !self.isRunningInBackground else { return }
        self.currentVideoFrame = image
        if !self.hasReceivedFirstFrame { self.hasReceivedFirstFrame = true }
      }
    }.store(in: streamTokenBag)
    }

    stream.errorPublisher.listen { [weak self] error in
      Task { @MainActor in self?.handleStreamError(error) }
    }.store(in: streamTokenBag)

    stream.photoDataPublisher.listen { [weak self] photo in
      let data = photo.data
      Task { @MainActor in
        Log.camera.info("Photo received: \(data.count) bytes")
        self?.finishPhoto(.success(data))
      }
    }.store(in: streamTokenBag)
  }

  private func handleStreamStateChange(_ state: StreamState) {
    streamState = state
    Log.camera.info("Stream state: \(self.streamStateText)")
    if state == .streaming { resolveStreamWaiters(true) }
    if state == .stopped { clearStreamResources() }
  }

  private func clearStreamResources() {
    streamTokenBag.clear()
    camera?.stop()
    camera = nil
    if streamPurpose == .scan {
      statsTask?.cancel()
      frameStats = frameProcessor.stats
    }
    streamPurpose = nil
    streamState = .stopped
    currentVideoFrame = nil
    hasReceivedFirstFrame = false
    finishPhoto(.failure(CaptureError.captureFailed("The camera stream stopped.")))
    resolveStreamWaiters(false)
  }

  private func handleStreamError(_ error: StreamError) {
    if error == .photoCaptureFailed {
      finishPhoto(.failure(CaptureError.captureFailed(error.localizedDescription)))
    }
    guard !isStoppingForBackground else { return }
    Log.camera.error("Stream error: \(error.localizedDescription)")
    pendingError = error.localizedDescription
  }
}

/// One-shot result holder for a standalone photo capture.
@MainActor
private final class PhotoWaiter {
  var state: PhotoState = .stopped
  var transferStarted: Date?
  var loggedQuarter = 0
  private(set) var error: Error?
  private var result: Result<Data, Error>?
  private var continuation: CheckedContinuation<Data, Error>?

  func succeed(_ data: Data) { finish(.success(data)) }

  func fail(_ error: Error) {
    self.error = error
    finish(.failure(error))
  }

  private func finish(_ value: Result<Data, Error>) {
    guard result == nil else { return }
    result = value
    continuation?.resume(with: value)
    continuation = nil
  }

  func wait(timeout: Duration) async throws -> Data {
    if let result { return try result.get() }
    let timer = Task { @MainActor [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled else { return }
      self?.fail(CaptureError.timedOut)
    }
    defer { timer.cancel() }
    return try await withCheckedThrowingContinuation { continuation = $0 }
  }
}
