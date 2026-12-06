import Foundation

/// How much explanation Claude should give. Raw values match the backend's `x-answer-mode`.
enum AnswerMode: String, CaseIterable, Identifiable, Codable, Sendable {
  case answerOnly = "answer_only"
  case short = "short"
  case detailed = "detailed"

  var id: String { rawValue }

  var title: String {
    switch self {
    case .answerOnly: return "Answer Only"
    case .short: return "Answer + Brief Explanation"
    case .detailed: return "Detailed Explanation"
    }
  }
}

/// The backend's readiness verdict for one image.
enum AnswerStatus: String, Decodable, Sendable {
  /// Readable and the answer is sufficiently supported.
  case answer
  /// Essential text, choices, or diagrams are unreadable or missing.
  case retake
  /// Readable, but the question itself can't be answered reliably.
  case uncertain
}

/// Successful `/v1/analyze` response.
struct ClaudeAnswer: Decodable, Equatable, Sendable {
  struct Usage: Decodable, Equatable, Sendable {
    let inputTokens: Int
    let outputTokens: Int
  }

  struct Diagnostics: Decodable, Equatable, Sendable {
    struct UpstreamError: Decodable, Equatable, Sendable {
      let code: String
      let message: String
    }
    let upstreamError: UpstreamError?
  }

  let requestId: String?
  /// Missing on older backends; treated as `.answer`.
  let status: AnswerStatus?
  let answerKey: String?
  let retakeReason: String?
  let confidenceLevel: String?
  let issues: [String]?
  let verification: String?
  let gateNote: String?
  let answer: String
  let spokenText: String
  let mode: AnswerMode
  let model: String
  let mock: Bool
  let stopReason: String?
  let usage: Usage?
  let latencyMs: Int?
  let diagnostics: Diagnostics?

  var resolvedStatus: AnswerStatus { status ?? .answer }

  /// Text handed to the speech synthesizer; falls back to the display answer.
  var textToSpeak: String {
    let trimmed = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? answer : trimmed
  }
}

/// Errors from the backend round trip, with user-facing recovery hints.
enum ClaudeServiceError: Error, Equatable, LocalizedError, Sendable {
  /// Structured error body from the backend (`{ error: { code, message, retryable, recovery } }`).
  case backend(status: Int, code: String, message: String, retryable: Bool, recovery: String?)
  case notConfigured
  case unreachable(String)
  case timedOut
  case invalidResponse(String)
  case cancelled

  var errorDescription: String? {
    switch self {
    case .backend(_, _, let message, _, _): return message
    case .notConfigured: return "The backend URL or app token isn't set."
    case .unreachable(let detail): return "Can't reach the MetaClaude backend. \(detail)"
    case .timedOut: return "The backend took too long to answer."
    case .invalidResponse(let detail): return "The backend sent an unexpected response. \(detail)"
    case .cancelled: return "Request cancelled."
    }
  }

  var recoverySuggestion: String? {
    switch self {
    case .backend(_, _, _, _, let recovery): return recovery
    case .notConfigured: return "Open Settings and enter the backend URL and app token."
    case .unreachable: return "Check that the backend is running and the phone is on the same network (or the tunnel is up)."
    case .timedOut: return "Capture again. If it keeps happening, check the Mac's connection."
    case .invalidResponse: return "Make sure the URL points at the MetaClaude backend."
    case .cancelled: return nil
    }
  }

  var isRetryable: Bool {
    switch self {
    case .backend(_, _, _, let retryable, _): return retryable
    case .unreachable, .timedOut: return true
    case .notConfigured, .invalidResponse, .cancelled: return false
    }
  }

  /// Stable code for diagnostics.
  var code: String {
    switch self {
    case .backend(_, let code, _, _, _): return code
    case .notConfigured: return "not_configured"
    case .unreachable: return "backend_unreachable"
    case .timedOut: return "backend_timeout"
    case .invalidResponse: return "invalid_response"
    case .cancelled: return "cancelled"
    }
  }
}

struct BackendErrorBody: Decodable {
  struct Body: Decodable {
    let code: String
    let message: String
    let retryable: Bool?
    let recovery: String?
  }
  let error: Body
}
