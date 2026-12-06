#if DEBUG

import MWDATCore
import MWDATMockDevice
import Observation
import SwiftUI

/// Debug-only MockDeviceKit driver: simulated Ray-Ban Meta glasses whose camera returns the
/// bundled practice question, so the whole pipeline can run without hardware.
@Observable
@MainActor
final class MockGlassesController {
  static let shared = MockGlassesController()

  private(set) var glasses: (any MockGlasses)?
  private(set) var status = "Mock glasses off"

  var isPaired: Bool { glasses != nil }

  func enableAndPair() {
    guard glasses == nil else { return }
    MockDeviceKit.shared.enable()
    do {
      let device = try MockDeviceKit.shared.pairGlasses(model: .rayBanMeta)
      if let video = Bundle.main.url(forResource: "mock-feed", withExtension: "mp4") {
        device.services.camera.setCameraFeed(fileURL: video)
      }
      if let photo = Bundle.main.url(forResource: "biology-question", withExtension: "jpg") {
        device.services.camera.setCapturedImage(fileURL: photo)
      }
      device.powerOn()
      device.unfold()
      device.don()
      glasses = device
      status = "Mock Ray-Ban Meta paired, powered on, worn"
    } catch {
      status = "Pairing failed: \(error.localizedDescription)"
    }
  }

  func pressCaptureButton() {
    glasses?.services.input.capture(pressType: .shortPress)
    status = "Injected capture-button short press"
  }

  func doubleTapTouchpad() {
    glasses?.services.input.select(source: .captouch)
    status = "Injected touchpad select"
  }

  func simulateDisconnect() {
    glasses?.doff()
    glasses?.fold()
    status = "Glasses folded (disconnect)"
  }

  func simulateReconnect() {
    glasses?.unfold()
    glasses?.don()
    status = "Glasses unfolded and worn"
  }

  func disable() {
    MockDeviceKit.shared.disable()
    glasses = nil
    status = "Mock glasses off"
  }
}

struct MockGlassesView: View {
  let pipeline: AnswerPipeline
  @State private var mock = MockGlassesController.shared
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text(mock.status).font(.footnote)
        }
        Section("MockDeviceKit") {
          if mock.isPaired {
            Button("Press capture button (Inputs)") { mock.pressCaptureButton() }
            Button("Double-tap touchpad (Inputs)") { mock.doubleTapTouchpad() }
            Button("Fold glasses (disconnect)") { mock.simulateDisconnect() }
            Button("Unfold glasses (reconnect)") { mock.simulateReconnect() }
            Button("Disable mock glasses", role: .destructive) { mock.disable() }
          } else {
            Button("Pair mock Ray-Ban Meta") { mock.enableAndPair() }
          }
        }
        Section("Pipeline without glasses") {
          Button("Send bundled practice question to Claude") {
            if let url = Bundle.main.url(forResource: "biology-question", withExtension: "jpg"),
              let data = try? Data(contentsOf: url)
            {
              pipeline.process(imageData: data, source: "debug fixture")
              dismiss()
            }
          }
        }
      }
      .navigationTitle("Debug")
      .toolbar { Button("Done") { dismiss() } }
    }
  }
}

#endif
