import MWDATCore
import SwiftUI

#if DEBUG
import MWDATMockDevice
#endif

@main
struct MetaClaudeApp: App {
  @State private var viewModel: MetaClaudeViewModel
  @Environment(\.scenePhase) private var scenePhase

  init() {
    do {
      try Wearables.configure()
    } catch {
      Log.glasses.error("Failed to configure Wearables SDK: \(error.localizedDescription)")
    }
    #if DEBUG
    // Unit tests drive MockDeviceKit themselves.
    if ProcessInfo.processInfo.arguments.contains("--mock-glasses") {
      MockGlassesController.shared.enableAndPair()
    }
    #endif
    _viewModel = State(wrappedValue: MetaClaudeViewModel(wearables: Wearables.shared))
  }

  var body: some Scene {
    WindowGroup {
      HomeView(viewModel: viewModel)
        .preferredColorScheme(.dark)
        .onOpenURL { viewModel.handle(url: $0) }
        .onChange(of: scenePhase) { _, phase in viewModel.scenePhaseChanged(phase) }
    }
  }
}
