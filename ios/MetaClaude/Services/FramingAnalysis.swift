import CoreGraphics
import CoreVideo
import Foundation
import Vision

// Live Question Detection: inexpensive on-device checks on sampled stream frames that tell the
// wearer when a question *appears* adequately framed. "Framing Ready" is a heuristic, not a
// promise that Claude can read it; the full-resolution capture is still checked by Claude.

/// One recognized text line. `box` is normalized with a top-left origin.
struct TextLine: Equatable, Sendable {
  let text: String
  let confidence: Float
  let box: CGRect
}

/// Everything measured from one frame.
struct FrameMeasurement: Sendable {
  let frameTime: Date
  let frameSize: CGSize
  let lines: [TextLine]
  /// Mean luma 0...255.
  let meanLuma: Double
  /// Fraction of sampled pixels near white (glare / overexposure).
  let brightFraction: Double
  /// Variance of a 4-neighbour Laplacian on the luma plane; higher is sharper.
  let sharpness: Double
  /// Mean absolute luma difference to the previous analysed frame's 16×16 thumbnail (0...255); nil for the first frame.
  let motion: Double?
  let analysisDuration: TimeInterval
}

/// Adjustable after real-world testing. Conservative defaults.
struct FramingThresholds: Sendable, Equatable {
  var minLines = 3
  var minCharacters = 40
  var minMeanConfidence: Float = 0.5
  /// Median line height as a fraction of frame height; smaller text → "Move closer".
  var minLineHeight: CGFloat = 0.016
  /// Text this close (fraction of the frame) to an edge counts as touching it.
  var edgeMargin: CGFloat = 0.025
  var minLuma: Double = 50
  var maxBrightFraction: Double = 0.35
  var minSharpness: Double = 60
  var maxMotion: Double = 9
  /// Consecutive good observations before "Framing Ready".
  var readyStreak = 3
  /// Consecutive bad observations before leaving Ready (hysteresis).
  var leaveStreak = 3
  /// Same issue for this many observations before guidance is given.
  var guidanceStreak = 3
  /// Minimum IoU of the text region between consecutive observations to count as stable.
  var minStability: CGFloat = 0.5
  /// Measurements older than this are ignored.
  var maxAge: TimeInterval = 1.5
}

enum FramingIssue: String, Sendable, Equatable, CaseIterable {
  case noText
  case tooDark
  case glare
  case blurry
  case moving
  case textTooSmall
  case textTooLarge
  case nearEdge
  case notAQuestion

  /// Short phrase for Voice Guidance; nil when there is nothing actionable to say.
  var spokenGuidance: String? {
    switch self {
    case .noText: return "I can't detect the question."
    case .tooDark: return "More light needed."
    case .glare: return "Too much glare."
    case .blurry, .moving: return "Hold still."
    case .textTooSmall: return "Move closer."
    case .textTooLarge: return "Move back slightly."
    case .nearEdge: return "Text is near the edge."
    case .notAQuestion: return nil
    }
  }

  var label: String {
    switch self {
    case .noText: return "No text"
    case .tooDark: return "Too dark"
    case .glare: return "Glare"
    case .blurry: return "Blurry"
    case .moving: return "Moving"
    case .textTooSmall: return "Text too small"
    case .textTooLarge: return "Text cut off on both sides"
    case .nearEdge: return "Text at edge"
    case .notAQuestion: return "No question structure"
    }
  }
}

/// Recognizes question-like structure in OCR output. Deliberately loose: questions need not be
/// multiple choice, and diagrams/equations may yield few clean lines.
enum QuestionStructure {
  private static let choiceRegex = try! NSRegularExpression(pattern: #"^\s*[\(\[]?([A-Ea-e]|[1-5])[\)\].:]\s*\S"#)
  private static let numberedStemRegex = try! NSRegularExpression(pattern: #"^\s*(Q(uestion)?\s*)?\d{1,3}[.)]\s+\S{2,}"#, options: [.caseInsensitive])
  private static let questionWords = ["which", "what", "how", "why", "when", "where", "who", "calculate", "determine", "identify", "select", "choose", "explain", "find", "solve", "true or false"]

  struct Evidence: Equatable {
    var hasQuestionMark = false
    var hasQuestionWord = false
    var hasNumberedStem = false
    var choiceLabels: Set<String> = []

    var choiceCount: Int { choiceLabels.count }
    var looksLikeQuestion: Bool { hasQuestionMark || hasQuestionWord || hasNumberedStem || choiceCount >= 2 }
  }

  static func evidence(in lines: [TextLine]) -> Evidence {
    var e = Evidence()
    for line in lines {
      let text = line.text
      let range = NSRange(text.startIndex..., in: text)
      if text.contains("?") { e.hasQuestionMark = true }
      let lower = text.lowercased()
      if questionWords.contains(where: { lower.hasPrefix($0) || lower.contains(" \($0) ") }) { e.hasQuestionWord = true }
      if numberedStemRegex.firstMatch(in: text, range: range) != nil, text.count > 12 { e.hasNumberedStem = true }
      if let match = choiceRegex.firstMatch(in: text, range: range), let r = Range(match.range(at: 1), in: text) {
        e.choiceLabels.insert(text[r].uppercased())
      }
    }
    return e
  }
}

/// Instantaneous verdict for one measurement.
struct FrameAssessment: Equatable, Sendable {
  var issue: FramingIssue?
  var textRegion: CGRect?
  var evidence: QuestionStructure.Evidence
  var lineCount: Int
  var meanConfidence: Float
}

enum FramingState: Equatable, Sendable {
  case idle
  case searching
  case adjusting(FramingIssue)
  case ready

  var label: String {
    switch self {
    case .idle: return "Off"
    case .searching: return "Looking for a question"
    case .adjusting(let issue): return issue.label
    case .ready: return "Framing Ready"
    }
  }
}

enum FramingEvent: Equatable, Sendable {
  case ready
  case lost
  case guidance(FramingIssue)
}

/// Turns a stream of measurements into stable state transitions and rate-limited feedback events.
/// Pure and deterministic: time comes from the measurements and `now`.
struct FramingPolicy {
  var thresholds = FramingThresholds()
  /// Minimum time between any two guidance events, and before the same one repeats.
  var guidanceCooldown: TimeInterval = 5
  var repeatCooldown: TimeInterval = 15

  private(set) var state: FramingState = .searching
  private(set) var lastAssessment: FrameAssessment?
  private var goodStreak = 0
  private var badStreak = 0
  private var issueStreak: (FramingIssue, Int)?
  private var previousRegion: CGRect?
  private var lastGuidance: (FramingIssue, Date)?
  private var lastGuidanceAt: Date = .distantPast
  private var lastTextSeen: Date = .distantPast

  init(thresholds: FramingThresholds = FramingThresholds()) {
    self.thresholds = thresholds
  }

  /// Forget streaks (after a capture, when analysis pauses, or on reconnection).
  mutating func reset() {
    state = .searching
    goodStreak = 0
    badStreak = 0
    issueStreak = nil
    previousRegion = nil
    lastAssessment = nil
  }

  func assess(_ m: FrameMeasurement) -> FrameAssessment {
    let t = thresholds
    let usable = m.lines.filter { $0.confidence >= 0.3 && $0.text.count >= 2 }
    let characters = usable.reduce(0) { $0 + $1.text.count }
    let meanConfidence = usable.isEmpty ? 0 : usable.reduce(Float(0)) { $0 + $1.confidence } / Float(usable.count)
    var region: CGRect?
    for line in usable { region = region?.union(line.box) ?? line.box }
    let evidence = QuestionStructure.evidence(in: usable)
    var a = FrameAssessment(issue: nil, textRegion: region, evidence: evidence, lineCount: usable.count, meanConfidence: meanConfidence)

    // Order matters: report the most fundamental, actionable problem first.
    if m.meanLuma < t.minLuma { a.issue = .tooDark; return a }
    if m.brightFraction > t.maxBrightFraction { a.issue = .glare; return a }
    if let motion = m.motion, motion > t.maxMotion { a.issue = .moving; return a }
    guard usable.count >= 2, characters >= 15 else {
      // Little text and a soft image: more likely blur than "nothing there".
      a.issue = m.sharpness < t.minSharpness * 0.5 && !m.lines.isEmpty ? .blurry : .noText
      return a
    }
    if m.sharpness < t.minSharpness || meanConfidence < t.minMeanConfidence { a.issue = .blurry; return a }

    let heights = usable.map(\.box.height).sorted()
    let medianHeight = heights[heights.count / 2]
    if medianHeight < t.minLineHeight { a.issue = .textTooSmall; return a }

    let touchesLeft = usable.filter { $0.box.minX < t.edgeMargin }.count
    let touchesRight = usable.filter { $0.box.maxX > 1 - t.edgeMargin }.count
    let touchesTop = usable.contains { $0.box.minY < t.edgeMargin }
    let touchesBottom = usable.contains { $0.box.maxY > 1 - t.edgeMargin }
    // Several lines cut at both sides is evidence the camera is too close; one edge is possible clipping.
    if touchesLeft >= 2 && touchesRight >= 2 { a.issue = .textTooLarge; return a }
    if touchesLeft > 0 || touchesRight > 0 || touchesTop || touchesBottom { a.issue = .nearEdge; return a }

    if usable.count < t.minLines || characters < t.minCharacters { a.issue = .noText; return a }
    if !evidence.looksLikeQuestion && usable.count < 5 { a.issue = .notAQuestion; return a }
    return a
  }

  /// Feeds one measurement. Returns at most one event to play.
  mutating func ingest(_ m: FrameMeasurement, now: Date) -> FramingEvent? {
    guard now.timeIntervalSince(m.frameTime) <= thresholds.maxAge else { return nil }
    let a = assess(m)
    lastAssessment = a
    if a.lineCount > 0 { lastTextSeen = m.frameTime }

    // Stability: the text region must stay roughly in place between observations.
    var stable = true
    if let region = a.textRegion, let previous = previousRegion {
      stable = Self.iou(region, previous) >= thresholds.minStability
    }
    previousRegion = a.textRegion

    if a.issue == nil && stable {
      goodStreak += 1
      badStreak = 0
      issueStreak = nil
      if state != .ready, goodStreak >= thresholds.readyStreak {
        state = .ready
        return .ready
      }
      return nil
    }

    goodStreak = 0
    let issue = a.issue ?? .moving
    if let (current, count) = issueStreak, current == issue {
      issueStreak = (issue, count + 1)
    } else {
      issueStreak = (issue, 1)
    }

    if state == .ready {
      badStreak += 1
      // Looking away clearly (no text twice) leaves Ready faster than a momentary wobble.
      let leave = badStreak >= thresholds.leaveStreak || (issue == .noText && badStreak >= 2)
      guard leave else { return nil }
      state = issue == .noText ? .searching : .adjusting(issue)
      badStreak = 0
      return .lost
    }

    state = issue == .noText ? .searching : .adjusting(issue)
    guard let (_, count) = issueStreak, count >= thresholds.guidanceStreak else { return nil }
    return guidance(for: issue, now: now)
  }

  private mutating func guidance(for issue: FramingIssue, now: Date) -> FramingEvent? {
    guard issue.spokenGuidance != nil else { return nil }
    // "Can't detect" only when text was seen recently: don't nag while looking around the room.
    if issue == .noText, now.timeIntervalSince(lastTextSeen) > 8 { return nil }
    guard now.timeIntervalSince(lastGuidanceAt) >= guidanceCooldown else { return nil }
    if let (last, at) = lastGuidance, last == issue, now.timeIntervalSince(at) < repeatCooldown { return nil }
    lastGuidance = (issue, now)
    lastGuidanceAt = now
    return .guidance(issue)
  }

  static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
    let inter = i.width * i.height
    return inter / (a.width * a.height + b.width * b.height - inter)
  }
}

// MARK: - Measurement (runs off the main thread)

enum FrameMeasurer {
  /// Luma statistics and a 16×16 thumbnail from the Y plane of a 4:2:0 buffer.
  struct LumaStats {
    var mean: Double
    var brightFraction: Double
    var sharpness: Double
    var thumbnail: [UInt8]
  }

  static func lumaStats(_ pixelBuffer: CVPixelBuffer) -> LumaStats? {
    let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
    guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return nil }
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
    let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
    let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    let y = base.assumingMemoryBound(to: UInt8.self)
    guard width > 8, height > 8 else { return nil }

    // Sample every 2nd pixel: ~110k samples for 504×896, a few milliseconds.
    let step = 2
    var sum = 0.0, bright = 0, count = 0
    var lapSum = 0.0, lapSq = 0.0, lapCount = 0
    var row = step
    while row < height - step {
      let line = y + row * stride
      var col = step
      while col < width - step {
        let c = Int(line[col])
        sum += Double(c)
        if c > 245 { bright += 1 }
        count += 1
        let lap = Int(line[col - step]) + Int(line[col + step]) + Int((line - step * stride)[col]) + Int((line + step * stride)[col]) - 4 * c
        lapSum += Double(lap)
        lapSq += Double(lap * lap)
        lapCount += 1
        col += step
      }
      row += step
    }
    let lapMean = lapSum / Double(max(lapCount, 1))
    let sharpness = lapSq / Double(max(lapCount, 1)) - lapMean * lapMean

    var thumb = [UInt8](repeating: 0, count: 256)
    for ty in 0..<16 {
      for tx in 0..<16 {
        let py = (ty * height) / 16 + height / 32
        let px = (tx * width) / 16 + width / 32
        thumb[ty * 16 + tx] = y[py * stride + px]
      }
    }
    return LumaStats(mean: sum / Double(max(count, 1)), brightFraction: Double(bright) / Double(max(count, 1)), sharpness: sharpness, thumbnail: thumb)
  }

  static func motion(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var total = 0
    for i in a.indices { total += abs(Int(a[i]) - Int(b[i])) }
    return Double(total) / Double(a.count)
  }

  /// Vision text recognition. `cpuOnly` avoids the GPU, which iOS forbids in the background.
  static func recognizeText(_ pixelBuffer: CVPixelBuffer, cpuOnly: Bool) -> [TextLine] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .fast
    request.usesLanguageCorrection = false
    if cpuOnly, let stages = try? request.supportedComputeStageDevices {
      for (stage, devices) in stages {
        if let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) {
          request.setComputeDevice(cpu, for: stage)
        }
      }
    }
    let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up)
    do {
      try handler.perform([request])
    } catch {
      return []
    }
    return (request.results ?? []).compactMap { observation in
      guard let candidate = observation.topCandidates(1).first else { return nil }
      let b = observation.boundingBox
      // Vision uses a bottom-left origin; flip to top-left.
      return TextLine(text: candidate.string, confidence: candidate.confidence, box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
    }
  }
}
