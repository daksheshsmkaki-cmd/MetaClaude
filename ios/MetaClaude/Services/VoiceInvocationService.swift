import MWDATCore
import Observation

/// Experimental: "Hey Meta, start MetaClaude". Requires Voice Invocation approval and a spoken
/// app name configured in Wearables Developer Center; without that, start() reports an error.
@Observable
@MainActor
final class VoiceInvocationService {
  private(set) var status: String = "Off"

  @ObservationIgnored var onLaunch: (() -> Void)?
  @ObservationIgnored private let wearables: WearablesInterface
  @ObservationIgnored private var stream: VoiceInvocationsStream?
  @ObservationIgnored private var invocationToken: AnyListenerToken?
  @ObservationIgnored private var errorToken: AnyListenerToken?
  @ObservationIgnored private var currentDevice: DeviceIdentifier?

  init(wearables: WearablesInterface) {
    self.wearables = wearables
  }

  func start(deviceIdentifier: DeviceIdentifier) {
    guard currentDevice != deviceIdentifier else { return }
    do {
      if stream == nil {
        let newStream = try VoiceInvocationsStream(wearables: wearables)
        invocationToken = newStream.invocationsPublisher.listen { [weak self] invocation in
          guard let launch = invocation as? LaunchApp else { return }
          Task { @MainActor in
            self?.status = "Launch request received"
            self?.onLaunch?()
            // Every invocation must be acknowledged exactly once.
            _ = await launch.responseHandle.sendSuccess(actionOutput: nil)
          }
        }
        errorToken = newStream.errorPublisher.listen { [weak self] error in
          Task { @MainActor in self?.status = "Error: \(error.localizedDescription)" }
        }
        stream = newStream
      }
      try stream?.start(deviceIdentifier: deviceIdentifier)
      currentDevice = deviceIdentifier
      status = "Listening for “Hey Meta, start MetaClaude”"
    } catch {
      status = "Unavailable: \(error.localizedDescription)"
    }
  }

  func stop() {
    stream?.stop()
    currentDevice = nil
    status = "Off"
  }
}
