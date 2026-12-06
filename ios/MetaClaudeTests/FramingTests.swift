import CoreMedia
import VideoToolbox
import XCTest
@testable import MetaClaude

final class FramingPolicyTests: XCTestCase {
  private let t0 = Date(timeIntervalSince1970: 1_000_000)

  private func line(_ text: String, y: CGFloat, x: CGFloat = 0.15, width: CGFloat = 0.6, height: CGFloat = 0.03, confidence: Float = 0.9) -> TextLine {
    TextLine(text: text, confidence: confidence, box: CGRect(x: x, y: y, width: width, height: height))
  }

  private var questionLines: [TextLine] {
    [
      line("14. Which organelle produces most of the cell's ATP?", y: 0.20),
      line("A. Nucleus", y: 0.30),
      line("B. Mitochondrion", y: 0.36),
      line("C. Golgi apparatus", y: 0.42),
      line("D. Ribosome", y: 0.48),
    ]
  }

  private func m(_ lines: [TextLine], at offset: TimeInterval, luma: Double = 130, sharpness: Double = 200, motion: Double? = 2, bright: Double = 0.02) -> FrameMeasurement {
    FrameMeasurement(frameTime: t0.addingTimeInterval(offset), frameSize: CGSize(width: 504, height: 896), lines: lines,
                     meanLuma: luma, brightFraction: bright, sharpness: sharpness, motion: motion, analysisDuration: 0.05)
  }

  func testReadyOnlyAfterStableStreakAndOnce() {
    var policy = FramingPolicy()
    var events: [FramingEvent?] = []
    for i in 0..<6 {
      let measurement = m(questionLines, at: Double(i) * 0.5)
      events.append(policy.ingest(measurement, now: measurement.frameTime))
    }
    XCTAssertEqual(events.compactMap { $0 }, [.ready], "exactly one ready cue")
    XCTAssertNil(events[0]); XCTAssertNil(events[1])
    XCTAssertEqual(events[2], .ready, "ready after 3 consecutive good observations")
    XCTAssertEqual(policy.state, .ready)
  }

  func testLookingAwayResetsAndReadyCanRepeat() {
    var policy = FramingPolicy()
    var time = 0.0
    func feed(_ lines: [TextLine]) -> FramingEvent? {
      defer { time += 0.5 }
      let measurement = m(lines, at: time)
      return policy.ingest(measurement, now: measurement.frameTime)
    }
    for _ in 0..<3 { _ = feed(questionLines) }
    XCTAssertEqual(policy.state, .ready)
    XCTAssertNil(feed([]), "one empty frame is tolerated (hysteresis)")
    XCTAssertEqual(policy.state, .ready)
    XCTAssertEqual(feed([]), .lost)
    XCTAssertEqual(policy.state, .searching)
    var later: [FramingEvent] = []
    for _ in 0..<4 { if let e = feed(questionLines) { later.append(e) } }
    XCTAssertEqual(later, [.ready])
  }

  func testStaleMeasurementsIgnored() {
    var policy = FramingPolicy()
    for i in 0..<5 {
      let measurement = m(questionLines, at: Double(i) * 0.5)
      // Arrives 3 s late: never counts toward ready.
      XCTAssertNil(policy.ingest(measurement, now: measurement.frameTime.addingTimeInterval(3)))
    }
    XCTAssertNotEqual(policy.state, .ready)
  }

  func testIssuesDetected() {
    let policy = FramingPolicy()
    XCTAssertEqual(policy.assess(m(questionLines, at: 0, luma: 20)).issue, .tooDark)
    XCTAssertEqual(policy.assess(m(questionLines, at: 0, sharpness: 10)).issue, .blurry)
    XCTAssertEqual(policy.assess(m(questionLines, at: 0, motion: 30)).issue, .moving)
    XCTAssertEqual(policy.assess(m(questionLines, at: 0, bright: 0.6)).issue, .glare)
    XCTAssertEqual(policy.assess(m([], at: 0)).issue, .noText)
    let tiny = questionLines.map { TextLine(text: $0.text, confidence: $0.confidence, box: CGRect(x: $0.box.minX, y: $0.box.minY, width: 0.2, height: 0.008)) }
    XCTAssertEqual(policy.assess(m(tiny, at: 0)).issue, .textTooSmall)
    var clipped = questionLines
    clipped[4] = line("D. Ribosome and", y: 0.985, height: 0.03)
    XCTAssertEqual(policy.assess(m(clipped, at: 0)).issue, .nearEdge)
    let wide = questionLines.map { TextLine(text: $0.text, confidence: $0.confidence, box: CGRect(x: 0.0, y: $0.box.minY, width: 1.0, height: 0.03)) }
    XCTAssertEqual(policy.assess(m(wide, at: 0)).issue, .textTooLarge)
    XCTAssertNil(policy.assess(m(questionLines, at: 0)).issue)
  }

  func testGuidanceIsRateLimitedAndDeduplicated() {
    var policy = FramingPolicy()
    var events: [FramingEvent] = []
    // 20 s of dark frames at 2 Hz.
    for i in 0..<40 {
      let measurement = m(questionLines, at: Double(i) * 0.5, luma: 20)
      if let e = policy.ingest(measurement, now: measurement.frameTime) { events.append(e) }
    }
    XCTAssertEqual(events.first, .guidance(.tooDark))
    XCTAssertEqual(events.count, 2, "same guidance repeats only after the 15 s cooldown: \(events)")
  }

  func testNoTextGuidanceOnlyAfterTextWasSeen() {
    var policy = FramingPolicy()
    var events: [FramingEvent] = []
    for i in 0..<30 {
      let measurement = m([], at: Double(i) * 0.5)
      if let e = policy.ingest(measurement, now: measurement.frameTime) { events.append(e) }
    }
    XCTAssertTrue(events.isEmpty, "looking around a room with no text never nags")
  }

  func testUnstableRegionDoesNotBecomeReady() {
    var policy = FramingPolicy()
    var events: [FramingEvent] = []
    for i in 0..<8 {
      // Region jumps between top and bottom of the frame every observation.
      let dy: CGFloat = i % 2 == 0 ? 0 : 0.4
      let lines = questionLines.map { TextLine(text: $0.text, confidence: $0.confidence, box: $0.box.offsetBy(dx: 0, dy: dy)) }
      let measurement = m(lines, at: Double(i) * 0.5)
      if let e = policy.ingest(measurement, now: measurement.frameTime) { events.append(e) }
    }
    XCTAssertFalse(events.contains(.ready))
  }
}

final class QuestionStructureTests: XCTestCase {
  private func lines(_ texts: [String]) -> [TextLine] {
    texts.enumerated().map { TextLine(text: $1, confidence: 0.9, box: CGRect(x: 0.1, y: 0.1 + CGFloat($0) * 0.05, width: 0.5, height: 0.03)) }
  }

  func testMultipleChoiceLetters() {
    let e = QuestionStructure.evidence(in: lines(["What is 2 + 2?", "A. 3", "B) 4", "(C) 5", "d. 6"]))
    XCTAssertTrue(e.hasQuestionMark)
    XCTAssertEqual(e.choiceLabels, ["A", "B", "C", "D"])
    XCTAssertTrue(e.looksLikeQuestion)
  }

  func testNumberedChoicesAndStem() {
    let e = QuestionStructure.evidence(in: lines(["15. In a dihybrid cross the ratio shown indicates", "1. dominance", "2. epistasis", "3. linkage"]))
    XCTAssertTrue(e.hasNumberedStem)
    XCTAssertGreaterThanOrEqual(e.choiceCount, 2)
  }

  func testPlainProseIsNotAQuestion() {
    let e = QuestionStructure.evidence(in: lines(["The mitochondrion is the site of", "oxidative phosphorylation in", "eukaryotic cells"]))
    XCTAssertFalse(e.looksLikeQuestion)
  }

  func testGeneticSymbolsAreNotChoices() {
    // "Aa x aa" style genotypes must not be read as answer choices.
    let e = QuestionStructure.evidence(in: lines(["Aa x aa", "AaBb x AaBb", "H2O + CO2"]))
    XCTAssertEqual(e.choiceCount, 0)
  }
}

final class HEVCDecoderTests: XCTestCase {
  /// Encodes real HEVC frames with VideoToolbox, then decodes them with the app's decoder.
  func testDecodesHEVCSampleBuffers() throws {
    let width = 320, height = 240
    var samples: [CMSampleBuffer] = []
    var compression: VTCompressionSession?
    let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC,
                                            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &compression)
    guard status == noErr, let compression else { throw XCTSkip("HEVC encoder unavailable (\(status))") }
    VTSessionSetProperty(compression, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    let lock = NSLock()
    for i in 0..<6 {
      var pixelBuffer: CVPixelBuffer?
      CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &pixelBuffer)
      let buffer = try XCTUnwrap(pixelBuffer)
      CVPixelBufferLockBaseAddress(buffer, [])
      memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), Int32(40 * i), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * height)
      memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1), 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
      CVPixelBufferUnlockBaseAddress(buffer, [])
      VTCompressionSessionEncodeFrame(compression, imageBuffer: buffer, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 15),
                                      duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
        guard status == noErr, let sample else { return }
        lock.lock(); samples.append(sample); lock.unlock()
      }
    }
    VTCompressionSessionCompleteFrames(compression, untilPresentationTimeStamp: .invalid)
    VTCompressionSessionInvalidate(compression)
    XCTAssertFalse(samples.isEmpty)
    XCTAssertNil(CMSampleBufferGetImageBuffer(samples[0]), "encoded samples are compressed")

    let decoder = HEVCFrameDecoder()
    var decoded = 0
    for sample in samples {
      if let output = try decoder.decode(sample) {
        decoded += 1
        XCTAssertEqual(CVPixelBufferGetWidth(output), width)
        XCTAssertNotNil(FrameMeasurer.lumaStats(output))
      }
    }
    XCTAssertEqual(decoded, samples.count)
    XCTAssertEqual(decoder.sessionsCreated, 1, "one decoder session for an unchanged format")
  }
}

final class BackendStatusTests: XCTestCase {
  func testErrorClassification() {
    XCTAssertEqual(BackendStatus.from(.unreachable("x")), .offline("x"))
    XCTAssertEqual(BackendStatus.from(.backend(status: 401, code: "unauthorized", message: "m", retryable: false, recovery: nil)), .authError)
    XCTAssertEqual(BackendStatus.from(.backend(status: 503, code: "upstream", message: "down", retryable: true, recovery: nil)), .unavailable("down"))
    XCTAssertNil(BackendStatus.from(.backend(status: 400, code: "bad_image", message: "m", retryable: false, recovery: nil)))
    XCTAssertEqual(BackendStatus.connected(cloud: true).label, "Cloud Connected")
  }
}
