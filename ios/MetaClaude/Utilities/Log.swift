import Foundation
import os

/// Unified logging. Only pass messages that contain no secrets, answers, or image data —
/// they are logged as public. Debug builds also mirror to the console (`devicectl --console`).
struct AppLog: Sendable {
  let category: String
  private let logger: Logger

  init(_ category: String) {
    self.category = category
    logger = Logger(subsystem: Log.subsystem, category: category)
  }

  func info(_ message: String) { logger.info("\(message, privacy: .public)"); mirror(message) }
  func notice(_ message: String) { logger.notice("\(message, privacy: .public)"); mirror(message) }
  func error(_ message: String) { logger.error("\(message, privacy: .public)"); mirror("ERROR " + message) }

  private func mirror(_ message: String) {
    #if DEBUG
    NSLog("[MC.%@] %@", category, message)
    LogFile.shared.append("[\(category)] \(message)")
    #endif
  }
}

#if DEBUG
/// Development log file (Documents/Logs/metaclaude.log) so locked-phone runs can be inspected
/// afterwards with `devicectl device copy from`. Same no-secrets rule as AppLog.
final class LogFile: @unchecked Sendable {
  static let shared = LogFile()
  private let queue = DispatchQueue(label: "metaclaude.logfile")
  private let url: URL?
  private let formatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()

  private init() {
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appending(path: "Logs")
    if let dir {
      // Writable while locked (after first unlock).
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    }
    url = dir?.appending(path: "metaclaude.log")
  }

  func append(_ line: String) {
    let stamp = formatter.string(from: Date())
    queue.async { [url] in
      guard let url, let data = "\(stamp) \(line)\n".data(using: .utf8) else { return }
      if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 3_000_000 {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent().appending(path: "metaclaude.old.log"))
        try? FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appending(path: "metaclaude.old.log"))
      }
      if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
      } else {
        FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
      }
    }
  }
}
#endif

enum Log {
  static let subsystem = "com.daksheshkaki.metaclaude"
  static let glasses = AppLog("Glasses")
  static let camera = AppLog("Camera")
  static let network = AppLog("Network")
  static let speech = AppLog("Speech")
  static let audio = AppLog("AudioRoute")
  static let pipeline = AppLog("Pipeline")
}
