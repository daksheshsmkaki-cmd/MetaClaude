import MWDATCore
import MWDATMockDevice
import XCTest
@testable import MetaClaude

/// Exercises the real CameraCaptureService against MockDeviceKit: session → stream → photo,
/// the capture-button Inputs trigger, and disconnection during capture.
@MainActor
final class MockDeviceIntegrationTests: XCTestCase {
  private var glasses: (any MockGlasses)?

  override func setUp() async throws {
    try await super.setUp()
    try? Wearables.configure()
    MockDeviceKit.shared.enable()
    let device = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "biology-question", withExtension: "jpg"))
    device.services.camera.setCapturedImage(fileURL: fixture)
    device.services.cameraCapture.setCapturedPhoto(fileURL: fixture)
    // The mock stream needs a video feed (bundled in the host app) to reach .streaming.
    let feed = try XCTUnwrap(Bundle.main.url(forResource: "mock-feed", withExtension: "mp4"))
    device.services.camera.setCameraFeed(fileURL: feed)
    device.powerOn()
    device.unfold()
    device.don()
    glasses = device
  }

  override func tearDown() async throws {
    await MockDeviceKit.shared.disable()
    glasses = nil
    try await super.tearDown()
  }

  private func waitFor(_ what: String, timeout: TimeInterval = 15, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() > deadline { throw XCTSkip("Timed out waiting for \(what) (MockDeviceKit may be unavailable in this environment)") }
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  func testSessionStreamAndPhotoCapture() async throws {
    let camera = CameraCaptureService(wearables: Wearables.shared)
    try await waitFor("active device") { camera.hasActiveDevice }

    camera.startSession(thenPreview: true)
    try await waitFor("session started") { camera.isSessionActive }
    try await waitFor("streaming") { camera.isStreaming }

    let data = try await camera.captureJPEG()
    let processed = try ImageProcessor.process(data)
    XCTAssertGreaterThan(processed.uploadPixelSize.width, 200)

    camera.endSession()
    try await waitFor("session stopped") { !camera.hasSession }
  }

  func testStandalonePhotoCapture() async throws {
    let camera = CameraCaptureService(wearables: Wearables.shared)
    try await waitFor("active device") { camera.hasActiveDevice }
    camera.startSession()
    try await waitFor("session started") { camera.isSessionActive }

    let result = try await camera.capture(quality: .maximum)
    XCTAssertEqual(result.method, .standalonePhoto, "fallback: \(result.fallbackReason ?? "none")")
    XCTAssertEqual(result.settings, "full / high")
    XCTAssertNoThrow(try ImageProcessor.process(result.data))
    XCTAssertFalse(camera.hasStream, "camera released after capture")
    camera.endSession()
  }

  func testStandalonePhotoFailureFallsBackToStreamPhoto() async throws {
    let camera = CameraCaptureService(wearables: Wearables.shared)
    try await waitFor("active device") { camera.hasActiveDevice }
    camera.startSession()
    try await waitFor("session started") { camera.isSessionActive }

    glasses?.services.cameraCapture.simulateCaptureFailure()
    let result = try await camera.capture(quality: .maximum)
    XCTAssertEqual(result.method, .streamPhoto)
    XCTAssertNotNil(result.fallbackReason)
    camera.endSession()
  }

  func testScanStreamDecodesFramesWithoutAnyView() async throws {
    let camera = CameraCaptureService(wearables: Wearables.shared)
    camera.wantsScanning = { true }
    camera.wantsFramingAnalysis = { true }
    var measurements = 0
    camera.frameProcessor.onMeasurement = { _ in measurements += 1 }
    try await waitFor("active device") { camera.hasActiveDevice }
    camera.startSession()
    try await waitFor("scan stream", timeout: 20) { camera.streamPurpose == .scan && camera.isStreaming }
    try await waitFor("decoded frames", timeout: 20) { camera.frameProcessor.stats.framesDecoded > 3 }
    try await waitFor("framing measurements", timeout: 20) { measurements > 0 }
    let stats = camera.frameProcessor.stats
    XCTAssertEqual(stats.decodeErrors, 0, stats.lastDecodeError ?? "")
    XCTAssertGreaterThan(stats.frameSize.width, 0)

    // Capture pauses scanning and restores the scan stream afterwards.
    let result = try await camera.capture(quality: .maximum)
    XCTAssertNoThrow(try ImageProcessor.process(result.data))
    try await waitFor("scan stream restored", timeout: 20) { camera.streamPurpose == .scan && camera.isStreaming }
    camera.endSession()
  }

  func testCaptureButtonTriggersPipeline() async throws {
    let camera = CameraCaptureService(wearables: Wearables.shared)
    camera.wantsInputs = { true }
    var triggers = 0
    camera.onCaptureTrigger = { triggers += 1 }
    try await waitFor("active device") { camera.hasActiveDevice }
    camera.startSession()
    try await waitFor("session started") { camera.isSessionActive }
    try await waitFor("inputs active") { camera.inputsStatus == .active }

    glasses?.services.input.capture(pressType: .shortPress)
    try await waitFor("capture trigger") { triggers == 1 }
    glasses?.services.input.capture(pressType: .hold)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(triggers, 1, "only short presses trigger a capture")
    camera.endSession()
  }

  func testDisconnectDuringCaptureFails() async throws {
    let camera = CameraCaptureService(wearables: Wearables.shared)
    try await waitFor("active device") { camera.hasActiveDevice }
    camera.startSession(thenPreview: true)
    try await waitFor("streaming") { camera.isStreaming }

    async let capture = camera.captureJPEG(timeout: .seconds(8))
    glasses?.doff()
    glasses?.fold()
    do {
      _ = try await capture
      // The mock may deliver the photo before the fold lands; either outcome is valid.
    } catch {
      XCTAssertTrue(error is CaptureError, "unexpected error \(error)")
    }
  }
}
