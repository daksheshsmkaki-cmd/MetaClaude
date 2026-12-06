import Foundation

/// The capture → transfer → check → analyze → speak cycle, as shown in the status pill.
enum PipelineState: Equatable, Sendable {
  case disconnected
  case connecting
  case ready
  case capturing
  case transferring(Double?)
  case checkingImage
  case analyzing
  case answerVerified
  case speaking
  case retakeRequested
  case speakingRetake
  case uncertain
  case speakingUncertain
  case connectionInterrupted
  case failed(String)

  var label: String {
    switch self {
    case .disconnected: return "Disconnected"
    case .connecting: return "Connecting"
    case .ready: return "Ready"
    case .capturing: return "Capturing"
    case .transferring(let fraction):
      return fraction.map { "Transferring \(Int($0 * 100))%" } ?? "Transferring"
    case .checkingImage: return "Checking readability"
    case .analyzing: return "Analyzing"
    case .answerVerified: return "Answer verified"
    case .speaking: return "Speaking"
    case .retakeRequested: return "Retake requested"
    case .speakingRetake: return "Asking for a retake"
    case .uncertain: return "Question ambiguous"
    case .speakingUncertain: return "Speaking (uncertain)"
    case .connectionInterrupted: return "Connection interrupted"
    case .failed: return "Error"
    }
  }

  var systemImage: String {
    switch self {
    case .disconnected: return "eyeglasses.slash"
    case .connecting: return "antenna.radiowaves.left.and.right"
    case .ready, .answerVerified: return "checkmark.circle.fill"
    case .capturing: return "camera.fill"
    case .transferring: return "arrow.down.circle"
    case .checkingImage: return "text.viewfinder"
    case .analyzing: return "sparkles"
    case .speaking, .speakingRetake, .speakingUncertain: return "speaker.wave.2.fill"
    case .retakeRequested: return "camera.badge.clock"
    case .uncertain: return "questionmark.circle.fill"
    case .connectionInterrupted: return "bolt.horizontal.circle"
    case .failed: return "exclamationmark.triangle.fill"
    }
  }

  var isBusy: Bool {
    switch self {
    case .capturing, .transferring, .checkingImage, .analyzing: return true
    default: return false
    }
  }

  var isSpeaking: Bool {
    switch self {
    case .speaking, .speakingRetake, .speakingUncertain: return true
    default: return false
    }
  }
}

/// One entry in the in-app diagnostics log. Never holds image data or secrets.
struct DiagnosticEntry: Identifiable, Equatable, Sendable {
  enum Level: String, Sendable { case info, warning, error }
  let id = UUID()
  let date: Date
  let level: Level
  let message: String
}
