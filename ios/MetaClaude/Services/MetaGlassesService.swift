// Adapted from the official CameraAccess sample's WearablesViewModel (Meta Platforms, Inc.):
// registration with the Meta AI app, device discovery, and firmware-compatibility monitoring.

import MWDATCore
import Observation
import SwiftUI

@Observable
@MainActor
final class MetaGlassesService {
  var devices: [DeviceIdentifier]
  var registrationState: RegistrationState
  var requiresFirmwareUpdate: Bool = false
  /// Display name of the first available device, for the status card.
  private(set) var primaryDeviceName: String?
  /// Errors to surface in the UI; the view model drains this.
  var pendingError: String?

  @ObservationIgnored private var registrationTask: Task<Void, Never>?
  @ObservationIgnored private var deviceStreamTask: Task<Void, Never>?
  @ObservationIgnored let wearables: WearablesInterface
  @ObservationIgnored private var deviceCompatibility: [DeviceIdentifier: Compatibility] = [:]
  @ObservationIgnored private var compatibilityListenerTokens: [DeviceIdentifier: AnyListenerToken] = [:]

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    self.devices = wearables.devices
    self.registrationState = wearables.registrationState
    updatePrimaryDeviceName()

    deviceStreamTask = Task { [weak self] in
      guard let self else { return }
      for await devices in wearables.devicesStream() {
        self.devices = devices
        self.updatePrimaryDeviceName()
        self.monitorDeviceCompatibility(devices: devices)
      }
    }

    registrationTask = Task { [weak self] in
      for await state in wearables.registrationStateStream() {
        self?.registrationState = state
        Log.glasses.info("Registration state: \(String(describing: state))")
      }
    }
  }

  isolated deinit {
    registrationTask?.cancel()
    deviceStreamTask?.cancel()
  }

  var isRegistered: Bool { registrationState == .registered }
  var hasDevice: Bool { !devices.isEmpty }

  /// Opens the Meta AI app so the wearer can approve MetaClaude (Developer Mode skips attestation).
  func connectGlasses() {
    guard registrationState != .registering else { return }
    Task { @MainActor in
      do {
        try await wearables.startRegistration()
      } catch let error as RegistrationError {
        pendingError = Self.describe(error)
      } catch {
        pendingError = error.localizedDescription
      }
    }
  }

  func disconnectGlasses() {
    Task { @MainActor in
      do {
        try await wearables.startUnregistration()
      } catch let error as UnregistrationError {
        pendingError = error.description
      } catch {
        pendingError = error.localizedDescription
      }
    }
  }

  /// Forwards Meta AI callback URLs (registration and permission results) to the SDK.
  func handle(url: URL) {
    guard
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
    else { return }
    Task {
      do {
        _ = try await wearables.handleUrl(url)
      } catch let error as RegistrationError {
        pendingError = Self.describe(error)
      } catch {
        pendingError = error.localizedDescription
      }
    }
  }

  func openFirmwareUpdate() async {
    do {
      try await wearables.openFirmwareUpdate()
    } catch {
      pendingError = error.description
    }
  }

  func openDATGlassesAppUpdate() async {
    do {
      try await wearables.openDATGlassesAppUpdate()
    } catch {
      pendingError = error.description
    }
  }

  static func describe(_ error: RegistrationError) -> String {
    switch error {
    case .metaAINotInstalled: return "Install the Meta AI app, pair your glasses, then tap Connect Glasses again."
    case .networkUnavailable: return "Registration needs an internet connection. Check your connection and try again."
    case .configurationInvalid: return "The app's Meta configuration is invalid. Make sure Developer Mode is on in Meta AI (Settings › your glasses › Developer Mode)."
    default: return error.description
    }
  }

  private func updatePrimaryDeviceName() {
    primaryDeviceName = devices.first.flatMap { wearables.deviceForIdentifier($0)?.nameOrId() }
  }

  private func monitorDeviceCompatibility(devices: [DeviceIdentifier]) {
    let deviceSet = Set(devices)
    compatibilityListenerTokens = compatibilityListenerTokens.filter { deviceSet.contains($0.key) }
    deviceCompatibility = deviceCompatibility.filter { deviceSet.contains($0.key) }
    updateFirmwareUpdateRequired()

    for deviceId in devices {
      guard compatibilityListenerTokens[deviceId] == nil else { continue }
      guard let device = wearables.deviceForIdentifier(deviceId) else { continue }
      deviceCompatibility[deviceId] = device.compatibility()
      updateFirmwareUpdateRequired()

      let deviceName = device.nameOrId()
      let token = device.addCompatibilityListener { [weak self] compatibility in
        Task { [weak self] in
          await self?.handleCompatibilityChange(compatibility, deviceId: deviceId, deviceName: deviceName)
        }
      }
      compatibilityListenerTokens[deviceId] = token
    }
  }

  private func updateFirmwareUpdateRequired() {
    requiresFirmwareUpdate = deviceCompatibility.values.contains(.deviceUpdateRequired)
  }

  private func handleCompatibilityChange(_ compatibility: Compatibility, deviceId: DeviceIdentifier, deviceName: String) {
    deviceCompatibility[deviceId] = compatibility
    updateFirmwareUpdateRequired()
    if compatibility == .deviceUpdateRequired {
      pendingError = "\(deviceName) needs a firmware update to work with this app."
    }
  }
}
