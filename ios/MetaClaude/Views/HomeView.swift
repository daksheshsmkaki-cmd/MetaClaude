import AVKit
import SwiftUI

struct HomeView: View {
  @Bindable var viewModel: MetaClaudeViewModel
  @State private var showSettings = false
  #if DEBUG
  @State private var showMockMenu = false
  #endif

  private var glasses: MetaGlassesService { viewModel.glasses }
  private var camera: CameraCaptureService { viewModel.camera }
  private var pipeline: AnswerPipeline { viewModel.pipeline }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          StatusCard(viewModel: viewModel)
          PipelinePill(state: viewModel.pipelineState)
            .animation(.snappy, value: viewModel.pipelineState)
          banners
          CameraView(camera: camera, lastCapture: pipeline.lastImage)
          if !viewModel.config.isBackendConfigured {
            NoticeCard(
              icon: "server.rack", tint: .orange, title: "Backend not configured",
              message: "Open Settings and enter the backend URL and app token.")
          }
          AnswerCard(pipeline: pipeline)
          controls
        }
        .padding(16)
      }
      .background(Color(white: 0.06).ignoresSafeArea())
      .navigationTitle("MetaClaude")
      .toolbar {
        #if DEBUG
        ToolbarItem(placement: .topBarLeading) {
          Button { showMockMenu = true } label: { Image(systemName: "ladybug") }
            .accessibilityLabel("Mock glasses debug menu")
        }
        #endif
        ToolbarItem(placement: .topBarTrailing) {
          Button { showSettings = true } label: { Image(systemName: "gearshape.fill") }
            .accessibilityLabel("Settings")
        }
      }
      .sheet(isPresented: $showSettings) { SettingsView(viewModel: viewModel) }
      #if DEBUG
      .sheet(isPresented: $showMockMenu) { MockGlassesView(pipeline: pipeline) }
      #endif
      .alert("Something went wrong", isPresented: Binding(get: { viewModel.alertMessage != nil }, set: { if !$0 { viewModel.alertMessage = nil } })) {
        Button("OK") { viewModel.alertMessage = nil }
      } message: {
        Text(viewModel.alertMessage ?? "")
      }
      .alert("Allow camera access", isPresented: Bindable(camera).showCameraPermissionRedirectConfirm) {
        Button("Cancel", role: .cancel) {}
        Button("Continue") { Task { await camera.confirmCameraPermissionRedirect() } }
      } message: {
        Text("MetaClaude will open the Meta AI app so you can allow camera access on your glasses. Choose “Allow always” to avoid this each session.")
      }
      .onChange(of: glasses.pendingError) { viewModel.drainErrors() }
      .onChange(of: camera.pendingError) { viewModel.drainErrors() }
      .onChange(of: viewModel.alertMessage) { viewModel.drainErrors() }
      .onChange(of: glasses.devices) { viewModel.updateVoiceInvocations() }
      .onAppear { viewModel.onAppear() }
    }
  }

  @ViewBuilder private var banners: some View {
    if glasses.requiresFirmwareUpdate {
      NoticeCard(icon: "arrow.down.circle.fill", tint: .yellow, title: "Glasses update required",
                 message: "Your glasses need a firmware update to work with MetaClaude.",
                 actionTitle: "Update firmware") { Task { await glasses.openFirmwareUpdate() } }
    }
    if camera.requiresGlassesAppUpdate {
      NoticeCard(icon: "arrow.down.circle.fill", tint: .yellow, title: "Update app on glasses",
                 message: "The camera app on your glasses is out of date.",
                 actionTitle: "Update app on glasses") { Task { await glasses.openDATGlassesAppUpdate() } }
    }
    if camera.hasSession, !viewModel.audioRoute.output.isGlasses {
      AudioRouteWarning(route: viewModel.audioRoute)
    }
    if viewModel.audioRoute.routeLostDuringPlayback {
      NoticeCard(icon: "wave.3.right", tint: .orange, title: "Glasses audio disconnected",
                 message: "Speech paused because the Bluetooth audio route dropped. Reconnect, then tap Replay.")
    }
  }

  @ViewBuilder private var controls: some View {
    VStack(spacing: 12) {
      if !glasses.isRegistered {
        BigButton(title: glasses.registrationState == .registering ? "Connecting…" : "Connect Glasses",
                  systemImage: "eyeglasses", style: .primary) { glasses.connectGlasses() }
          .disabled(glasses.registrationState == .registering)
        Text("Opens the Meta AI app. Approve MetaClaude there, then you'll return here automatically.")
          .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
      } else {
        BigButton(title: captureTitle, systemImage: "camera.viewfinder", style: .primary) {
          viewModel.captureAndAsk()
        }
        .disabled(!viewModel.canCapture || !viewModel.config.isBackendConfigured)
        .accessibilityHint("Takes a photo with your glasses, asks Claude, and speaks the answer.")

        HStack(spacing: 12) {
          if camera.hasSession {
            BigButton(title: "End Session", systemImage: "stop.circle", style: .secondary) { camera.endSession() }
              .disabled(camera.sessionState == .stopping)
          } else {
            BigButton(title: "Start Session", systemImage: "play.circle", style: .secondary) { viewModel.startHandsFree() }
              .disabled(!camera.hasActiveDevice || camera.isBusy)
          }
          if camera.previewWanted || camera.streamPurpose == .preview {
            BigButton(title: "Stop Preview", systemImage: "video.slash", style: .secondary) { camera.stopStreaming() }
              .disabled(camera.streamState == .stopping)
          } else {
            BigButton(title: "Start Preview", systemImage: "video", style: .secondary) { Task { await camera.startStreaming() } }
              .disabled(!camera.isSessionActive)
          }
        }
        HStack(spacing: 12) {
          BigButton(title: "Stop Speech", systemImage: "speaker.slash", style: .secondary) { pipeline.stopSpeaking() }
            .disabled(!pipeline.isSpeaking)
          BigButton(title: "Replay Answer", systemImage: "arrow.counterclockwise", style: .secondary) { pipeline.replay() }
            .disabled(pipeline.lastAnswer == nil)
        }
        if !camera.hasActiveDevice {
          Text("Put on your glasses, unfold them, and make sure they're connected in the Meta AI app.")
            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
      }
    }
  }

  private var captureTitle: String {
    switch pipeline.phase {
    case .capturing: return "Capturing…"
    case .transferring: return "Transferring…"
    case .checkingImage, .analyzing: return "Analyzing…"
    default: return "Capture and Ask"
    }
  }
}

// MARK: - Components

struct StatusCard: View {
  let viewModel: MetaClaudeViewModel

  var body: some View {
    VStack(spacing: 10) {
      StatusRow(icon: "eyeglasses", title: "Glasses", value: viewModel.connectionLabel,
                ok: viewModel.camera.hasActiveDevice && viewModel.glasses.isRegistered)
      StatusRow(icon: "tag", title: "Device", value: viewModel.deviceName, ok: nil)
      StatusRow(icon: "camera", title: "Camera", value: viewModel.cameraLabel, ok: viewModel.camera.isStreaming)
      StatusRow(icon: "speaker.wave.2", title: "Audio Output", value: viewModel.audioRoute.output.label,
                ok: viewModel.audioRoute.output.isGlasses)
      StatusRow(icon: "cloud", title: "Backend", value: viewModel.backendStatus.label,
                ok: viewModel.backendStatus == .unknown || viewModel.backendStatus == .checking ? nil : viewModel.backendStatus.isConnected)
      if viewModel.config.liveDetection {
        StatusRow(icon: "text.viewfinder", title: "Live Detection", value: viewModel.liveDetectionStatus,
                  ok: viewModel.framing.state == .ready && viewModel.framing.isReceivingFrames ? true : nil)
      }
      StatusRow(icon: "iphone.and.arrow.forward", title: "Pocket Mode", value: viewModel.pocketModeStatus,
                ok: viewModel.config.pocketMode ? viewModel.pocketModeStatus.hasPrefix("A") : nil)
      if viewModel.config.useGlassesInputs {
        StatusRow(icon: "button.horizontal.top.press", title: "Capture Button", value: viewModel.camera.inputsStatus.label,
                  ok: viewModel.camera.inputsStatus == .active ? true : (viewModel.camera.inputsStatus == .off ? nil : false))
      }
    }
    .padding(16)
    .background(RoundedRectangle(cornerRadius: 18).fill(Color(white: 0.12)))
  }
}

struct StatusRow: View {
  let icon: String
  let title: String
  let value: String
  let ok: Bool?

  var body: some View {
    HStack(alignment: .firstTextBaseline) {
      Label(title, systemImage: icon).foregroundStyle(.secondary)
      Spacer(minLength: 12)
      if let ok {
        Circle().fill(ok ? Color.green : Color.orange).frame(width: 8, height: 8)
      }
      Text(value).fontWeight(.medium).multilineTextAlignment(.trailing).lineLimit(3)
    }
    .font(.subheadline)
    .accessibilityElement(children: .combine)
  }
}

struct PipelinePill: View {
  let state: PipelineState

  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: state.systemImage)
        .symbolEffect(.pulse, isActive: state.isBusy || state.isSpeaking)
      Text(state.label).fontWeight(.semibold)
    }
    .font(.headline)
    .padding(.horizontal, 18).padding(.vertical, 10)
    .background(Capsule().fill(tint.opacity(0.2)))
    .foregroundStyle(tint)
    .accessibilityLabel("Status: \(state.label)")
  }

  private var tint: Color {
    switch state {
    case .disconnected: return .gray
    case .connecting: return .blue
    case .ready, .answerVerified: return .green
    case .capturing, .transferring: return .yellow
    case .checkingImage, .analyzing: return .purple
    case .speaking: return .teal
    case .retakeRequested, .speakingRetake, .uncertain, .speakingUncertain: return .orange
    case .connectionInterrupted, .failed: return .red
    }
  }
}

struct AnswerCard: View {
  let pipeline: AnswerPipeline

  private var title: String {
    switch pipeline.lastAnswer?.resolvedStatus {
    case .retake: return "Retake requested\(pipeline.consecutiveRetakes > 1 ? " (\(pipeline.consecutiveRetakes) in a row)" : "")"
    case .uncertain: return "Question ambiguous"
    default: return "Claude's answer"
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(title).font(.headline)
        Spacer()
        if pipeline.lastAnswer?.mock == true {
          Text("MOCK").font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(Color.orange)).foregroundStyle(.black)
            .accessibilityLabel("Mock response, not from Claude")
        }
      }
      if let error = pipeline.lastError {
        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        if let recovery = pipeline.lastRecovery {
          Text(recovery).font(.footnote).foregroundStyle(.secondary)
        }
      } else if let answer = pipeline.lastAnswer {
        Text(answer.answer).font(.title3).textSelection(.enabled)
        if let upstream = answer.diagnostics?.upstreamError {
          Text("Claude API error (\(upstream.code)): \(upstream.message)")
            .font(.footnote).foregroundStyle(.orange)
        }
        if let timings = pipeline.lastTimings {
          Text("\(answer.model) · \(timings)").font(.caption).foregroundStyle(.secondary)
        }
        if let verification = answer.verification, verification != "skipped" {
          Text("Second-pass check: \(verification)").font(.caption).foregroundStyle(.secondary)
        }
      } else {
        Text("Look at a question and press Capture and Ask.").foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(16)
    .background(RoundedRectangle(cornerRadius: 18).fill(Color(white: 0.12)))
  }
}

struct AudioRouteWarning: View {
  let route: AudioRouteService

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("Audio is not going to your Ray-Bans", systemImage: "speaker.badge.exclamationmark.fill")
        .font(.headline).foregroundStyle(.orange)
      Text("Current output: \(route.output.label). Make sure the glasses are connected as an audio device: iPhone Settings › Bluetooth (glasses show as Connected), turn off other Bluetooth headphones, or pick the glasses below.")
        .font(.footnote).foregroundStyle(.secondary)
      HStack {
        RoutePicker().frame(width: 36, height: 36)
        Text("Choose audio output").font(.footnote)
        Spacer()
        Button("Refresh") { route.refresh() }.font(.footnote)
      }
    }
    .padding(14)
    .background(RoundedRectangle(cornerRadius: 16).fill(Color.orange.opacity(0.12)))
  }
}

struct RoutePicker: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let view = AVRoutePickerView()
    view.tintColor = .white
    view.activeTintColor = .systemGreen
    return view
  }
  func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct NoticeCard: View {
  let icon: String
  let tint: Color
  let title: String
  let message: String
  var actionTitle: String?
  var action: (() -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(title, systemImage: icon).font(.headline).foregroundStyle(tint)
      Text(message).font(.footnote).foregroundStyle(.secondary)
      if let actionTitle, let action {
        Button(actionTitle, action: action).buttonStyle(.borderedProminent).tint(tint)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background(RoundedRectangle(cornerRadius: 16).fill(tint.opacity(0.12)))
  }
}

struct BigButton: View {
  enum Style { case primary, secondary }
  let title: String
  let systemImage: String
  let style: Style
  let action: () -> Void
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    Button(action: action) {
      Label(title, systemImage: systemImage)
        .font(style == .primary ? .title3.bold() : .body.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: style == .primary ? 64 : 50)
        .foregroundStyle(style == .primary ? Color.black : Color.white)
        .background(
          RoundedRectangle(cornerRadius: 16)
            .fill(style == .primary ? Color.white : Color(white: 0.18))
        )
        .opacity(isEnabled ? 1 : 0.4)
    }
    .buttonStyle(.plain)
  }
}
