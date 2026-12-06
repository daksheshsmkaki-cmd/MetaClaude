import AVFoundation
import XCTest
@testable import MetaClaude

// MARK: - Fixtures

enum Fixtures {
  static var biologyJPEG: Data {
    let url = Bundle(for: BundleToken.self).url(forResource: "biology-question", withExtension: "jpg")!
    return try! Data(contentsOf: url)
  }

  static func image(width: Int, height: Int, orientation: UIImage.Orientation = .up) -> Data {
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
      UIColor.white.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
      UIColor.black.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height / 4))
    }
    let oriented = UIImage(cgImage: image.cgImage!, scale: 1, orientation: orientation)
    // jpegData bakes orientation into EXIF, not pixels — like a camera would.
    return oriented.jpegData(compressionQuality: 0.9)!
  }

  static func answerJSON(answer: String = "The answer is C. Mitochondria produce ATP.", mock: Bool = false, status: String = "answer") -> Data {
    let json: [String: Any] = [
      "requestId": "r1", "status": status, "answerKey": status == "answer" ? "C" : NSNull(), "confidenceLevel": "high",
      "issues": status == "retake" ? ["blurry"] : [], "verification": "skipped",
      "answer": answer, "spokenText": answer, "mode": "short",
      "model": "claude-sonnet-5-5", "mock": mock, "stopReason": "end_turn",
      "usage": ["inputTokens": 1500, "outputTokens": 30], "latencyMs": 1200,
    ]
    return try! JSONSerialization.data(withJSONObject: json)
  }
}

private final class BundleToken {}

func http(_ status: Int) -> HTTPURLResponse {
  HTTPURLResponse(url: URL(string: "https://example.test/v1/analyze")!, statusCode: status, httpVersion: nil, headerFields: nil)!
}

// MARK: - Image handling

final class ImageProcessorTests: XCTestCase {
  func testRejectsEmptyData() {
    XCTAssertThrowsError(try ImageProcessor.process(Data())) { XCTAssertEqual($0 as? ImageProcessor.ProcessingError, .empty) }
  }

  func testRejectsNonImageData() {
    XCTAssertThrowsError(try ImageProcessor.process(Data("not an image".utf8))) {
      XCTAssertEqual($0 as? ImageProcessor.ProcessingError, .notAnImage)
    }
  }

  func testRejectsTinyImages() {
    XCTAssertThrowsError(try ImageProcessor.process(Fixtures.image(width: 120, height: 80)))
  }

  func testSendsOriginalBytesWhenClaudeCanAcceptThem() throws {
    let original = Fixtures.image(width: 1080, height: 1440)
    let output = try ImageProcessor.process(original)
    XCTAssertEqual(output.uploadData, original, "no re-encode, no resize")
    XCTAssertNil(output.modification)
    XCTAssertEqual(output.uploadPixelSize, CGSize(width: 1080, height: 1440))
  }

  func testDownscalesFullResolutionToClaudeLimitsOnce() throws {
    let output = try ImageProcessor.process(Fixtures.image(width: 3024, height: 4032))
    XCTAssertLessThanOrEqual(max(output.uploadPixelSize.width, output.uploadPixelSize.height), ImageProcessor.maxLongEdge)
    XCTAssertLessThanOrEqual(output.uploadPixelSize.width * output.uploadPixelSize.height, ImageProcessor.maxPixels)
    XCTAssertEqual(output.uploadPixelSize.width / output.uploadPixelSize.height, 3024.0 / 4032.0, accuracy: 0.01)
    XCTAssertEqual(output.originalPixelSize, CGSize(width: 3024, height: 4032))
    XCTAssertNotNil(output.modification)
    XCTAssertLessThanOrEqual(output.uploadData.count, ImageProcessor.maxUploadBytes)
  }

  func testTargetSizeRespectsLongEdgeAndPixelBudget() {
    XCTAssertEqual(ImageProcessor.targetSize(for: CGSize(width: 1000, height: 750)), CGSize(width: 1000, height: 750))
    let wide = ImageProcessor.targetSize(for: CGSize(width: 6000, height: 1000))
    XCTAssertLessThanOrEqual(wide.width, 2576)
    let tall = ImageProcessor.targetSize(for: CGSize(width: 3024, height: 4032))
    XCTAssertLessThanOrEqual(tall.width * tall.height, 3_750_000)
  }

  func testNormalizesExifOrientation() throws {
    // A landscape bitmap tagged .right displays as portrait; output pixels must be portrait.
    let output = try ImageProcessor.process(Fixtures.image(width: 1600, height: 1200, orientation: .right))
    XCTAssertGreaterThan(output.uploadPixelSize.height, output.uploadPixelSize.width)
    XCTAssertNotNil(output.modification)
    let decoded = try XCTUnwrap(UIImage(data: output.uploadData))
    XCTAssertEqual(decoded.imageOrientation, .up)
  }

  func testProcessesRealFixtureWithinPixelBudget() throws {
    // 2400×1800 is 4.3 MP, over Claude's ~3.75 MP budget, so it is resized once.
    let output = try ImageProcessor.process(Fixtures.biologyJPEG)
    XCTAssertEqual(output.originalPixelSize, CGSize(width: 2400, height: 1800))
    XCTAssertLessThanOrEqual(output.uploadPixelSize.width * output.uploadPixelSize.height, ImageProcessor.maxPixels)
    XCTAssertNotNil(output.modification)
  }
}

// MARK: - Claude response parsing

final class ClaudeResponseParsingTests: XCTestCase {
  func testDecodesRetakeAndUncertain() throws {
    XCTAssertEqual(try ClaudeService.decode(data: Fixtures.answerJSON(answer: "Retake", status: "retake"), response: http(200)).resolvedStatus, .retake)
    XCTAssertEqual(try ClaudeService.decode(data: Fixtures.answerJSON(answer: "Ambiguous", status: "uncertain"), response: http(200)).resolvedStatus, .uncertain)
  }

  func testDecodesSuccess() throws {
    let answer = try ClaudeService.decode(data: Fixtures.answerJSON(), response: http(200))
    XCTAssertEqual(answer.resolvedStatus, .answer)
    XCTAssertEqual(answer.answerKey, "C")
    XCTAssertEqual(answer.answer, "The answer is C. Mitochondria produce ATP.")
    XCTAssertEqual(answer.mode, .short)
    XCTAssertFalse(answer.mock)
    XCTAssertEqual(answer.usage?.inputTokens, 1500)
  }

  func testDecodesMockWithDiagnostics() throws {
    let json = """
      {"answer":"This is a mock response","spokenText":"This is a mock response","mode":"short","model":"mock (claude-sonnet-5-5)","mock":true,"stopReason":null,
       "diagnostics":{"upstreamError":{"code":"anthropic_auth","message":"Anthropic rejected the API key: invalid x-api-key"}}}
      """
    let answer = try ClaudeService.decode(data: Data(json.utf8), response: http(200))
    XCTAssertTrue(answer.mock)
    XCTAssertEqual(answer.diagnostics?.upstreamError?.code, "anthropic_auth")
  }

  func testEmptyAnswerIsAnError() {
    XCTAssertThrowsError(try ClaudeService.decode(data: Fixtures.answerJSON(answer: "  "), response: http(200))) {
      XCTAssertEqual(($0 as? ClaudeServiceError)?.code, "empty_response")
    }
  }

  func testStructuredBackendErrors() {
    let cases: [(Int, String, Bool)] = [
      (401, "unauthorized", false), (429, "anthropic_rate_limit", true), (502, "anthropic_credit", false),
      (504, "anthropic_timeout", true), (502, "anthropic_auth", false),
    ]
    for (status, code, retryable) in cases {
      let body = #"{"error":{"code":"\#(code)","message":"msg","retryable":\#(retryable),"recovery":"do this"}}"#
      XCTAssertThrowsError(try ClaudeService.decode(data: Data(body.utf8), response: http(status))) { error in
        guard case .backend(let s, let c, _, let r, let recovery) = error as? ClaudeServiceError else { return XCTFail("\(error)") }
        XCTAssertEqual(s, status); XCTAssertEqual(c, code); XCTAssertEqual(r, retryable); XCTAssertEqual(recovery, "do this")
      }
    }
  }

  func testUnstructuredErrorBody() {
    XCTAssertThrowsError(try ClaudeService.decode(data: Data("<html>".utf8), response: http(500))) {
      XCTAssertEqual(($0 as? ClaudeServiceError)?.code, "invalid_response")
    }
  }

  func testMalformedSuccessBody() {
    XCTAssertThrowsError(try ClaudeService.decode(data: Data("{}".utf8), response: http(200))) {
      XCTAssertEqual(($0 as? ClaudeServiceError)?.code, "invalid_response")
    }
  }

  func testSpeakableFallsBackToAnswer() throws {
    let json = #"{"answer":"A","spokenText":"","mode":"answer_only","model":"m","mock":false}"#
    XCTAssertEqual(try ClaudeService.decode(data: Data(json.utf8), response: http(200)).textToSpeak, "A")
  }
}

// MARK: - Network errors (URLProtocol stub)

final class StubURLProtocol: URLProtocol {
  nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
  nonisolated(unsafe) static var lastRequest: URLRequest?

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.lastRequest = request
    do {
      let (response, data) = try Self.handler!(request)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }
  override func stopLoading() {}
}

final class ClaudeServiceNetworkTests: XCTestCase {
  private func service(configured: Bool = true) -> ClaudeService {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return ClaudeService(
      endpoint: { configured ? BackendEndpoint(baseURL: URL(string: "https://example.test")!, token: "tok") : nil },
      session: URLSession(configuration: config))
  }

  func testSendsAuthenticatedJPEGRequest() async throws {
    StubURLProtocol.handler = { _ in (http(200), Fixtures.answerJSON()) }
    let answer = try await service().analyze(jpeg: Data([0xFF, 0xD8, 0xFF]), mode: .detailed, captureID: "cap-1", consecutiveRetakes: 2)
    XCTAssertEqual(answer.model, "claude-sonnet-5-5")
    let request = try XCTUnwrap(StubURLProtocol.lastRequest)
    XCTAssertEqual(request.url?.path, "/v1/analyze")
    XCTAssertEqual(request.httpMethod, "POST")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Answer-Mode"), "detailed")
    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Capture-Id"), "cap-1")
    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Consecutive-Retakes"), "2")
  }

  func testNotConfigured() async {
    do {
      _ = try await service(configured: false).analyze(jpeg: Data([1]), mode: .short, captureID: "x", consecutiveRetakes: 0)
      XCTFail("expected error")
    } catch {
      XCTAssertEqual(error as? ClaudeServiceError, .notConfigured)
    }
  }

  func testBackendUnreachable() async {
    StubURLProtocol.handler = { _ in throw URLError(.cannotConnectToHost) }
    do {
      _ = try await service().analyze(jpeg: Data([1]), mode: .short, captureID: "x", consecutiveRetakes: 0)
      XCTFail("expected error")
    } catch {
      XCTAssertEqual((error as? ClaudeServiceError)?.code, "backend_unreachable")
      XCTAssertTrue((error as? ClaudeServiceError)?.isRetryable ?? false)
    }
  }

  func testTimeoutMapsToTimedOut() {
    XCTAssertEqual(ClaudeService.map(URLError(.timedOut)), .timedOut)
    XCTAssertEqual(ClaudeService.map(URLError(.cancelled)), .cancelled)
    XCTAssertEqual(ClaudeService.map(CancellationError()), .cancelled)
  }
}

// MARK: - Audio routing and speech

@MainActor
final class AudioAndSpeechTests: XCTestCase {
  func testClassifiesRoutes() {
    XCTAssertEqual(AudioRouteService.classify([(.bluetoothA2DP, "Ray-Ban Meta 0A1B")]), .glasses(name: "Ray-Ban Meta 0A1B"))
    XCTAssertEqual(AudioRouteService.classify([(.bluetoothHFP, "Oakley Meta HSTN")]), .glasses(name: "Oakley Meta HSTN"))
    XCTAssertEqual(AudioRouteService.classify([(.bluetoothA2DP, "AirPods Pro")]), .otherBluetooth(name: "AirPods Pro"))
    XCTAssertEqual(AudioRouteService.classify([(.builtInSpeaker, "Speaker")]), .iPhoneSpeaker)
    XCTAssertEqual(AudioRouteService.classify([]), .none)
    XCTAssertEqual(AudioRouteService.Output.glasses(name: "x").label, "Ray-Bans")
    XCTAssertEqual(AudioRouteService.Output.iPhoneSpeaker.label, "iPhone")
  }

  func testTonesAreShortDistinctWAVs() throws {
    var durations: [SpeechService.Tone: TimeInterval] = [:]
    for tone in [SpeechService.Tone.ready, .captureAccepted, .shutter] {
      let data = tone.wav
      XCTAssertEqual(String(data: data.prefix(4), encoding: .ascii), "RIFF")
      durations[tone] = try AVAudioPlayer(data: data).duration
    }
    XCTAssertEqual(durations[.shutter]!, 0.13, accuracy: 0.01)
    XCTAssertEqual(durations[.captureAccepted]!, 0.045, accuracy: 0.01)
    XCTAssertEqual(durations[.ready]!, 0.23, accuracy: 0.01)
    XCTAssertNotEqual(SpeechService.Tone.shutter.wav.count, SpeechService.Tone.ready.wav.count)
  }

  func testSpeechStateTransitions() async throws {
    let speech = SpeechService(audioRoute: AudioRouteService())
    XCTAssertEqual(speech.state, .idle)
    speech.speak("Hello", rate: 0.5)
    XCTAssertEqual(speech.state, .speaking)
    XCTAssertEqual(speech.lastSpokenText, "Hello")
    speech.stop()
    XCTAssertEqual(speech.state, .idle)
    // A stale cancel callback from the stopped utterance must not affect a new one.
    speech.speak("Second", rate: 0.5)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertNotEqual(speech.state, .paused)
    speech.stop()
    speech.speak("   ", rate: 0.5)
    XCTAssertEqual(speech.state, .idle, "blank text is not spoken")
  }
}

// MARK: - Pipeline

final class FakeAnalyzer: ImageAnalyzing, @unchecked Sendable {
  var result: Result<ClaudeAnswer, Error>
  var delay: Duration = .zero
  private(set) var calls: [(bytes: Int, mode: AnswerMode, retakes: Int)] = []
  var results: [Result<ClaudeAnswer, Error>] = []
  private let lock = NSLock()

  init(result: Result<ClaudeAnswer, Error>) { self.result = result }

  func analyze(jpeg: Data, mode: AnswerMode, captureID: String, consecutiveRetakes: Int) async throws -> ClaudeAnswer {
    let next: Result<ClaudeAnswer, Error> = lock.withLock {
      calls.append((jpeg.count, mode, consecutiveRetakes))
      return results.isEmpty ? result : results.removeFirst()
    }
    if delay != .zero { try await Task.sleep(for: delay) }
    return try next.get()
  }

  var callCount: Int { lock.withLock { calls.count } }
}

extension CaptureResult {
  static func fixture(_ data: Data) -> CaptureResult {
    CaptureResult(data: data, method: .standalonePhoto, settings: "test", captureDuration: 0.1, transferDuration: 0.05, fallbackReason: nil)
  }
}

@MainActor
final class FakeSpeaker: AnswerSpeaking {
  var spoken: [String] = []
  var stops = 0
  var isSpeaking = false
  func speak(_ text: String, rate: Float) { spoken.append(text); isSpeaking = true }
  func stop() { stops += 1; isSpeaking = false }
}

@MainActor
final class AnswerPipelineTests: XCTestCase {
  private func answer(_ text: String = "The answer is C.") throws -> ClaudeAnswer {
    try ClaudeService.decode(data: Fixtures.answerJSON(answer: text), response: http(200))
  }

  private func waitFor(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() > deadline { return XCTFail("timed out waiting") }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  func testCaptureAnalyzeAndSpeakAutomatically() async throws {
    let analyzer = FakeAnalyzer(result: .success(try answer()))
    let speaker = FakeSpeaker()
    let pipeline = AnswerPipeline(analyzer: analyzer, speaker: speaker, debounce: 0)
    pipeline.capture = { .fixture(Fixtures.biologyJPEG) }
    pipeline.mode = { .answerOnly }

    XCTAssertTrue(pipeline.trigger(source: "test"))
    try await waitFor { pipeline.phase == .speaking }
    XCTAssertEqual(speaker.spoken, ["The answer is C."])
    XCTAssertEqual(analyzer.calls.first?.mode, .answerOnly)
    XCTAssertNotNil(pipeline.lastImage)
    XCTAssertEqual(pipeline.lastAnswer?.answer, "The answer is C.")

    pipeline.speechDidFinish()
    XCTAssertEqual(pipeline.phase, .done)
    pipeline.replay()
    XCTAssertEqual(speaker.spoken.count, 2)
  }

  func testRetakeIsSpokenAndCountedWithoutAutoCapture() async throws {
    let retake = try ClaudeService.decode(data: Fixtures.answerJSON(answer: "The image is blurry. Please take another picture.", status: "retake"), response: http(200))
    let analyzer = FakeAnalyzer(result: .success(retake))
    let speaker = FakeSpeaker()
    var captures = 0
    let pipeline = AnswerPipeline(analyzer: analyzer, speaker: speaker, debounce: 0)
    pipeline.capture = { captures += 1; return .fixture(Fixtures.biologyJPEG) }

    pipeline.trigger(source: "1")
    try await waitFor { pipeline.phase == .speakingRetake }
    XCTAssertEqual(speaker.spoken, ["The image is blurry. Please take another picture."])
    XCTAssertEqual(pipeline.consecutiveRetakes, 1)
    pipeline.speechDidFinish()
    XCTAssertEqual(pipeline.phase, .retakeRequested)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(captures, 1, "no automatic re-capture")

    // Second deliberate trigger: backend is told how many retakes preceded it; then an answer resets the count.
    analyzer.results = [.success(try answer("The answer is B."))]
    pipeline.trigger(source: "2")
    try await waitFor { pipeline.phase == .speaking }
    XCTAssertEqual(analyzer.calls.last?.retakes, 1)
    XCTAssertEqual(pipeline.consecutiveRetakes, 0)
    XCTAssertEqual(speaker.spoken.last, "The answer is B.")
  }

  func testUncertainIsSpokenAsSuch() async throws {
    let uncertain = try ClaudeService.decode(data: Fixtures.answerJSON(answer: "The question is ambiguous.", status: "uncertain"), response: http(200))
    let speaker = FakeSpeaker()
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(uncertain)), speaker: speaker, debounce: 0)
    pipeline.capture = { .fixture(Fixtures.biologyJPEG) }
    pipeline.trigger(source: "t")
    try await waitFor { pipeline.phase == .speakingUncertain }
    pipeline.speechDidFinish()
    XCTAssertEqual(pipeline.phase, .uncertain)
    XCTAssertEqual(pipeline.consecutiveRetakes, 0)
  }

  func testRecordsImageDiagnostics() async throws {
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(try answer())), speaker: FakeSpeaker(), debounce: 0)
    let photo = Fixtures.image(width: 1080, height: 1440)
    pipeline.capture = { .fixture(photo) }
    pipeline.trigger(source: "t")
    try await waitFor { pipeline.phase == .speaking }
    let d = try XCTUnwrap(pipeline.lastImageDiagnostics)
    XCTAssertEqual(d.method, CaptureMethod.standalonePhoto.rawValue)
    XCTAssertEqual(d.originalByteCount, photo.count)
    XCTAssertEqual(d.uploadByteCount, photo.count, "original bytes uploaded unchanged")
    XCTAssertNil(d.modification)
  }

  func testCaptureFailureSurfacesError() async throws {
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(try answer())), speaker: FakeSpeaker(), debounce: 0)
    pipeline.capture = { throw CaptureError.timedOut }
    pipeline.trigger(source: "test")
    try await waitFor { pipeline.phase == .failed }
    XCTAssertEqual(pipeline.lastError, CaptureError.timedOut.errorDescription)
  }

  func testUnreadableImageDoesNotCallClaude() async throws {
    let analyzer = FakeAnalyzer(result: .success(try answer()))
    let pipeline = AnswerPipeline(analyzer: analyzer, speaker: FakeSpeaker(), debounce: 0)
    pipeline.capture = { .fixture(Data("garbage".utf8)) }
    pipeline.trigger(source: "test")
    try await waitFor { pipeline.phase == .failed }
    XCTAssertEqual(analyzer.callCount, 0)
  }

  func testBackendErrorShowsRecovery() async throws {
    let error = ClaudeServiceError.backend(status: 429, code: "anthropic_rate_limit", message: "Claude API rate limit reached.", retryable: true, recovery: "Wait a few seconds.")
    let speaker = FakeSpeaker()
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .failure(error)), speaker: speaker, debounce: 0)
    pipeline.capture = { .fixture(Fixtures.biologyJPEG) }
    pipeline.trigger(source: "test")
    try await waitFor { pipeline.phase == .failed }
    XCTAssertEqual(pipeline.lastError, "Claude API rate limit reached.")
    XCTAssertEqual(pipeline.lastRecovery, "Wait a few seconds.")
    XCTAssertEqual(speaker.spoken, ["Sorry, that didn't work. Claude API rate limit reached."], "errors are spoken, since the phone may be in a pocket")
  }

  func testDebouncesDuplicateTriggers() throws {
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(try answer())), speaker: FakeSpeaker(), debounce: 5)
    pipeline.capture = { try await Task.sleep(for: .seconds(1)); return .fixture(Fixtures.biologyJPEG) }
    XCTAssertTrue(pipeline.trigger(source: "a"))
    XCTAssertFalse(pipeline.trigger(source: "b"))
  }

  func testIgnoresTriggerWhileCapturing() async throws {
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(try answer())), speaker: FakeSpeaker(), debounce: 0)
    pipeline.capture = { try await Task.sleep(for: .seconds(2)); return .fixture(Fixtures.biologyJPEG) }
    pipeline.trigger(source: "a")
    try await waitFor { pipeline.phase == .capturing }
    XCTAssertFalse(pipeline.trigger(source: "b"))
    pipeline.cancel()
  }

  func testNewTriggerReplacesInFlightAnalysis() async throws {
    let analyzer = FakeAnalyzer(result: .success(try answer("second")))
    analyzer.delay = .milliseconds(300)
    let speaker = FakeSpeaker()
    let pipeline = AnswerPipeline(analyzer: analyzer, speaker: speaker, debounce: 0)
    pipeline.capture = { .fixture(Fixtures.biologyJPEG) }

    pipeline.trigger(source: "first")
    try await waitFor { pipeline.phase == .analyzing }
    XCTAssertTrue(pipeline.trigger(source: "second"))
    try await waitFor { pipeline.phase == .speaking }
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertEqual(speaker.spoken, ["second"], "only the replacing request is spoken")
    XCTAssertEqual(analyzer.callCount, 2)
  }

  func testFastCapturePlaysOnlyShutterBeforeAnalysis() async throws {
    let analyzer = FakeAnalyzer(result: .success(try answer()))
    let pipeline = AnswerPipeline(analyzer: analyzer, speaker: FakeSpeaker(), debounce: 0)
    var sounds: [(SpeechService.Tone, Int)] = []
    pipeline.captureSoundsEnabled = { true }
    pipeline.playCaptureSound = { sounds.append(($0, analyzer.callCount)) }
    pipeline.capture = { .fixture(Fixtures.biologyJPEG) }
    pipeline.trigger(source: "test")
    try await waitFor { pipeline.phase == .speaking }
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(sounds.map(\.0), [.shutter], "no tick for a fast capture, one shutter")
    XCTAssertEqual(sounds.first?.1, 0, "shutter plays before Claude is called")
  }

  func testSlowCapturePlaysTickThenShutter() async throws {
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(try answer())), speaker: FakeSpeaker(), debounce: 0)
    var sounds: [SpeechService.Tone] = []
    pipeline.captureSoundsEnabled = { true }
    pipeline.acknowledgmentDelay = .milliseconds(100)
    pipeline.playCaptureSound = { sounds.append($0) }
    pipeline.capture = { try await Task.sleep(for: .milliseconds(400)); return .fixture(Fixtures.biologyJPEG) }
    pipeline.trigger(source: "test")
    try await waitFor { pipeline.phase == .speaking }
    XCTAssertEqual(sounds, [.captureAccepted, .shutter])
  }

  func testFailedCaptureNeverPlaysShutter() async throws {
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(try answer())), speaker: FakeSpeaker(), debounce: 0)
    var sounds: [SpeechService.Tone] = []
    pipeline.captureSoundsEnabled = { true }
    pipeline.playCaptureSound = { sounds.append($0) }
    pipeline.capture = { throw CaptureError.timedOut }
    pipeline.trigger(source: "test")
    try await waitFor { pipeline.phase == .failed }
    XCTAssertFalse(sounds.contains(.shutter))
  }

  func testReplacedCaptureHasNoStaleSounds() async throws {
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(try answer())), speaker: FakeSpeaker(), debounce: 0)
    var sounds: [SpeechService.Tone] = []
    pipeline.captureSoundsEnabled = { true }
    pipeline.acknowledgmentDelay = .milliseconds(150)
    pipeline.playCaptureSound = { sounds.append($0) }
    pipeline.capture = { try await Task.sleep(for: .milliseconds(500)); return .fixture(Fixtures.biologyJPEG) }
    pipeline.trigger(source: "first")
    try await waitFor { pipeline.phase == .capturing }
    pipeline.cancel()
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertTrue(sounds.isEmpty, "a cancelled capture plays nothing: \(sounds)")
  }

  func testCaptureSoundsOff() async throws {
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(try answer())), speaker: FakeSpeaker(), debounce: 0)
    var sounds: [SpeechService.Tone] = []
    pipeline.captureSoundsEnabled = { false }
    pipeline.playCaptureSound = { sounds.append($0) }
    pipeline.capture = { .fixture(Fixtures.biologyJPEG) }
    pipeline.trigger(source: "test")
    try await waitFor { pipeline.phase == .speaking }
    XCTAssertTrue(sounds.isEmpty)
  }

  func testMockAnswerIsLoggedAsMock() async throws {
    let mock = try ClaudeService.decode(data: Fixtures.answerJSON(answer: "mock", mock: true), response: http(200))
    let pipeline = AnswerPipeline(analyzer: FakeAnalyzer(result: .success(mock)), speaker: FakeSpeaker(), debounce: 0)
    pipeline.capture = { .fixture(Fixtures.biologyJPEG) }
    pipeline.trigger(source: "test")
    try await waitFor { pipeline.phase == .speaking }
    XCTAssertTrue(pipeline.diagnostics.contains { $0.level == .warning && $0.message.contains("MOCK") })
  }
}
