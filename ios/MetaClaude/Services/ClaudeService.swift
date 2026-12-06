import Foundation

/// Sends a captured JPEG to the MetaClaude backend and returns Claude's answer.
protocol ImageAnalyzing: Sendable {
  /// `consecutiveRetakes`: retake verdicts in a row before this capture, so the backend can add guidance.
  func analyze(jpeg: Data, mode: AnswerMode, captureID: String, consecutiveRetakes: Int) async throws -> ClaudeAnswer
}

struct BackendEndpoint: Sendable {
  let baseURL: URL
  let token: String
}

/// URLSession-backed client for `POST /v1/analyze` and `GET /health`.
struct ClaudeService: ImageAnalyzing {
  let endpoint: @Sendable () async -> BackendEndpoint?
  var session: URLSession = .shared
  var timeout: TimeInterval = 60

  func analyze(jpeg: Data, mode: AnswerMode, captureID: String, consecutiveRetakes: Int) async throws -> ClaudeAnswer {
    guard let endpoint = await endpoint() else { throw ClaudeServiceError.notConfigured }
    var request = URLRequest(url: endpoint.baseURL.appending(path: "v1/analyze"))
    request.httpMethod = "POST"
    request.timeoutInterval = timeout
    request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
    request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
    request.setValue(mode.rawValue, forHTTPHeaderField: "X-Answer-Mode")
    request.setValue(captureID, forHTTPHeaderField: "X-Capture-Id")
    request.setValue(String(consecutiveRetakes), forHTTPHeaderField: "X-Consecutive-Retakes")

    let started = Date()
    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await session.upload(for: request, from: jpeg)
    } catch {
      throw Self.map(error)
    }
    Log.network.info("analyze HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1) in \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(jpeg.count) bytes")
    return try Self.decode(data: data, response: response)
  }

  /// Parses a backend response; split out so tests can exercise it without a network.
  static func decode(data: Data, response: URLResponse) throws -> ClaudeAnswer {
    guard let http = response as? HTTPURLResponse else {
      throw ClaudeServiceError.invalidResponse("No HTTP response.")
    }
    let decoder = JSONDecoder()
    if (200..<300).contains(http.statusCode) {
      do {
        let answer = try decoder.decode(ClaudeAnswer.self, from: data)
        guard !answer.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw ClaudeServiceError.backend(status: http.statusCode, code: "empty_response", message: "Claude returned an empty response.", retryable: true, recovery: "Capture the image again.")
        }
        return answer
      } catch let error as ClaudeServiceError {
        throw error
      } catch {
        throw ClaudeServiceError.invalidResponse("Couldn't parse the answer.")
      }
    }
    if let body = try? decoder.decode(BackendErrorBody.self, from: data) {
      throw ClaudeServiceError.backend(
        status: http.statusCode,
        code: body.error.code,
        message: body.error.message,
        retryable: body.error.retryable ?? false,
        recovery: body.error.recovery
      )
    }
    throw ClaudeServiceError.invalidResponse("HTTP \(http.statusCode).")
  }

  static func map(_ error: Error) -> ClaudeServiceError {
    if error is CancellationError { return .cancelled }
    guard let urlError = error as? URLError else { return .unreachable(error.localizedDescription) }
    switch urlError.code {
    case .cancelled: return .cancelled
    case .timedOut: return .timedOut
    case .appTransportSecurityRequiresSecureConnection:
      return .unreachable("iOS blocked plain HTTP to this address. Use HTTPS or a .local / LAN address.")
    case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
      return .unreachable("The HTTPS certificate wasn't accepted.")
    default:
      return .unreachable(urlError.localizedDescription)
    }
  }

  /// Health + authenticated check: classifies the backend as connected, offline, auth error, or unavailable.
  func probe() async -> BackendStatus {
    guard let endpoint = await endpoint() else { return .notConfigured }
    var request = URLRequest(url: endpoint.baseURL.appending(path: "v1/auth-check"))
    request.timeoutInterval = 10
    request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
    do {
      let (data, response) = try await session.data(for: request)
      let status = (response as? HTTPURLResponse)?.statusCode ?? -1
      switch status {
      case 200:
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if json?["claudeConfigured"] as? Bool == false { return .unavailable("Backend has no Claude key") }
        return .connected(cloud: endpoint.baseURL.scheme?.lowercased() == "https")
      case 401, 403: return .authError
      case 404: return .unavailable("Backend is an older version (no auth-check)")
      case 429: return .unavailable("Rate limited")
      default: return .unavailable("HTTP \(status)")
      }
    } catch {
      return .offline(Self.map(error).localizedDescription)
    }
  }

  /// Checks `/health` for the Settings screen.
  func health() async -> Result<String, ClaudeServiceError> {
    guard let endpoint = await endpoint() else { return .failure(.notConfigured) }
    var request = URLRequest(url: endpoint.baseURL.appending(path: "health"))
    request.timeoutInterval = 8
    do {
      let (data, response) = try await session.data(for: request)
      guard (response as? HTTPURLResponse)?.statusCode == 200,
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
      else { return .failure(.invalidResponse("Health check failed.")) }
      let model = json["model"] as? String ?? "?"
      let configured = json["claudeConfigured"] as? Bool ?? false
      return .success("Backend OK · model \(model) · Claude key \(configured ? "set" : "missing (mock answers)")")
    } catch {
      return .failure(Self.map(error))
    }
  }
}

/// Real backend reachability, from probes and from the outcome of actual requests.
enum BackendStatus: Equatable, Sendable {
  case unknown
  case notConfigured
  case checking
  case connected(cloud: Bool)
  case offline(String)
  case authError
  case unavailable(String)

  var label: String {
    switch self {
    case .unknown: return "Not checked"
    case .notConfigured: return "Not configured"
    case .checking: return "Checking…"
    case .connected(let cloud): return cloud ? "Cloud Connected" : "Local Dev Backend Connected"
    case .offline: return "Offline"
    case .authError: return "Authentication Error"
    case .unavailable: return "Service Unavailable"
    }
  }

  var detail: String? {
    switch self {
    case .offline(let d), .unavailable(let d): return d
    case .authError: return "The API key or app token was rejected."
    default: return nil
    }
  }

  var isConnected: Bool { if case .connected = self { return true } else { return false } }

  /// Derives status from a failed analyze request.
  static func from(_ error: ClaudeServiceError) -> BackendStatus? {
    switch error {
    case .unreachable(let d): return .offline(d)
    case .timedOut: return .offline("Request timed out")
    case .backend(let status, let code, let message, _, _):
      if status == 401 || code == "unauthorized" { return .authError }
      if status >= 500 || status == 429 { return .unavailable(message) }
      return nil
    default: return nil
    }
  }
}
