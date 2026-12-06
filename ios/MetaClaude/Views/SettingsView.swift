import SwiftUI

struct SettingsView: View {
  @Bindable var viewModel: MetaClaudeViewModel
  @Environment(\.dismiss) private var dismiss
  @State private var healthResult: String?
  @State private var checking = false

  private var config: AppConfiguration { viewModel.config }

  var body: some View {
    @Bindable var config = viewModel.config
    NavigationStack {
      Form {
        Section {
          Picker("Connection", selection: $config.connection) {
            ForEach(ClaudeConnection.allCases) { Text($0.title).tag($0) }
          }
          .onChange(of: config.connection) { Task { await viewModel.checkBackend() } }
          LabeledContent("Status") {
            Text(viewModel.backendStatus.label).foregroundStyle(viewModel.backendStatus.isConnected ? .green : .orange)
          }
          if let detail = viewModel.backendStatus.detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
          if config.connection == .direct {
            SecureField("Anthropic API key", text: $config.anthropicAPIKey)
              .textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("Model", text: $config.model)
              .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(checking ? "Checking…" : "Test key") { Task { await testConnection() } }
              .disabled(checking || config.anthropicAPIKey.isEmpty)
            if let healthResult { Text(healthResult).font(.footnote) }
          }
        } header: {
          Text("Claude")
        } footer: {
          Text(config.connection == .direct
            ? "Direct: this iPhone calls the Claude API itself — no Mac or server. The key is stored only in this iPhone's Keychain (not backed up, never logged). Set a spending limit in the Claude Console."
            : "Backend: captures go through your MetaClaude backend, which holds the API key.")
        }

        if config.connection == .backend {
        Section {
          LabeledContent("Using", value: config.useDevBackend ? "Development (local)" : "Production (cloud)")
          TextField("https://your-service.up.railway.app", text: $config.backendURLString)
            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
          SecureField("Production app token", text: $config.appToken)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
          Button(checking ? "Checking…" : "Test connection") { Task { await testConnection() } }
            .disabled(checking || config.backendURL == nil)
          if let healthResult { Text(healthResult).font(.footnote) }
        } header: {
          Text("Backend")
        } footer: {
          Text("The Anthropic API key stays on the backend. The app token only authorizes this app to your backend and is stored in the iOS Keychain.")
        }

        Section {
          Toggle("Use local development backend", isOn: $config.useDevBackend)
            .onChange(of: config.useDevBackend) { Task { await viewModel.checkBackend() } }
          TextField("http://your-mac.local:3001", text: $config.devBackendURLString)
            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
          SecureField("Development app token", text: $config.devAppToken)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
          if config.useDevBackend, config.isUsingInsecureTransport {
            Text("Plain HTTP works only on your local network, and needs the Mac running.")
              .font(.footnote).foregroundStyle(.orange)
          }
        } header: {
          Text("Development backend")
        } footer: {
          Text("Off for normal use: MetaClaude then never contacts your Mac.")
        }
        }

        Section {
          Toggle("Pocket Mode", isOn: $config.pocketMode)
            .onChange(of: config.pocketMode) { viewModel.liveDetectionChanged() }
          LabeledContent("Status", value: viewModel.pocketModeStatus)
          LabeledContent("Locked-phone path", value: viewModel.lockedPhoneCompatibility)
          if let report = viewModel.camera.lastBackgroundReport {
            LabeledContent("Last background period", value: report)
          }
          if let note = viewModel.camera.lastSessionStopNote {
            Text(note).font(.footnote).foregroundStyle(.secondary)
          }
        } header: {
          Text("Pocket Mode")
        } footer: {
          Text("Keeps the glasses session when the phone locks. Pocket Mode requests a compressed camera stream even with Live Question Detection off. Locked operation remains experimental and may stop if iOS suspends the app. The glasses' privacy light stays on while it runs. A force-quit app can't be woken by the glasses.")
        }

        Section {
          Toggle("Live Question Detection", isOn: $config.liveDetection)
            .onChange(of: config.liveDetection) { viewModel.liveDetectionChanged() }
          Picker("Feedback", selection: $config.framingFeedback) {
            ForEach(FramingFeedback.allCases) { Text($0.title).tag($0) }
          }
          .disabled(!config.liveDetection)
          LabeledContent("Status", value: viewModel.liveDetectionStatus)
          if let event = viewModel.framing.lastEventDescription {
            LabeledContent("Last event", value: event)
          }
        } header: {
          Text("Live Question Detection")
        } footer: {
          Text("Analyzes sampled camera frames on this iPhone (Apple Vision) — nothing is uploaded until you capture. “Framing Ready” means the text looks well framed; Claude still checks the full photo. Tones Only plays one chime when ready.")
        }

        Section {
          Picker("Capture quality", selection: $config.cameraQuality) {
            ForEach(CameraQuality.allCases) { Text($0.title).tag($0) }
          }
          Text(config.cameraQuality.detail).font(.footnote).foregroundStyle(.secondary)
          NavigationLink("Image Diagnostics") { ImageDiagnosticsView(pipeline: viewModel.pipeline) }
          Toggle("Keep copies of captures (development)", isOn: $config.saveCaptures)
        } header: {
          Text("Camera")
        } footer: {
          Text("Standalone photo is an experimental Meta capability. If it fails, MetaClaude uses a stream photo and says so in Image Diagnostics.")
        }

        Section("Answers") {
          Picker("Answer style", selection: $config.answerMode) {
            ForEach(AnswerMode.allCases) { Text($0.title).tag($0) }
          }
          VStack(alignment: .leading) {
            Text("Speaking rate: \(rateLabel)")
            Slider(value: $config.speechRate, in: 0.35...0.6, step: 0.05)
              .accessibilityLabel("Speaking rate")
          }
          Toggle("Capture sounds", isOn: $config.captureSounds)
          Button("Test speech output") {
            viewModel.speech.speak("This is MetaClaude. If you hear this in your glasses, audio routing works.", rate: config.speechRate)
          }
        }

        Section {
          Toggle("Use glasses capture button", isOn: $config.useGlassesInputs)
          Text(viewModel.camera.inputsStatus.label).font(.footnote).foregroundStyle(.secondary)
          if let event = viewModel.camera.lastInputEvent {
            Text("Last event: \(event)").font(.footnote).foregroundStyle(.secondary)
          }
          Toggle("“Hey Meta, start MetaClaude”", isOn: $config.voiceInvocationsEnabled)
            .onChange(of: config.voiceInvocationsEnabled) { viewModel.updateVoiceInvocations() }
          Text(viewModel.voice.status).font(.footnote).foregroundStyle(.secondary)
        } header: {
          Text("Hands-free (experimental)")
        } footer: {
          Text("The capture button uses Meta's beta Inputs capability, which must be enabled for the app in Wearables Developer Center; changes apply on the next Start Session. Voice launch needs Developer Center approval.")
        }

        Section("Audio route") {
          LabeledContent("Output", value: viewModel.audioRoute.output.label)
          LabeledContent("Ports", value: viewModel.audioRoute.portDescription.isEmpty ? "—" : viewModel.audioRoute.portDescription)
          LabeledContent("Last change", value: viewModel.audioRoute.lastChangeReason.isEmpty ? "—" : viewModel.audioRoute.lastChangeReason)
          Button("Refresh") { viewModel.audioRoute.refresh() }
        }

        Section("Glasses") {
          LabeledContent("Registration", value: String(describing: viewModel.glasses.registrationState))
          LabeledContent("Session", value: viewModel.camera.sessionState.description)
          LabeledContent("Stream", value: viewModel.camera.streamStateText)
          if viewModel.glasses.isRegistered {
            Button("Disconnect from Meta AI", role: .destructive) { viewModel.glasses.disconnectGlasses() }
          }
        }

        Section("Runtime diagnostics") {
          let stats = viewModel.camera.frameStats
          let diag = viewModel.pipeline.lastImageDiagnostics
          LabeledContent("Last capture", value: diag.map { "\($0.method) · \(Int($0.originalPixelSize.width))×\(Int($0.originalPixelSize.height))" } ?? "—")
          LabeledContent("Stream", value: viewModel.camera.streamPurpose.map { "\($0.rawValue) · \(viewModel.camera.streamStateText)" } ?? "none")
          LabeledContent("Frames received", value: "\(stats.framesReceived) (\(stats.backgroundFramesReceived) in background)")
          LabeledContent("Last frame", value: stats.lastFrameAt.map { "\(Int(Date().timeIntervalSince($0))) s ago\(stats.lastFrameWasBackground ? " (background)" : "")" } ?? "—")
          LabeledContent("HEVC decoding", value: hevcLabel(stats))
          LabeledContent("Frame analysis", value: stats.analyses == 0 ? "—" : String(format: "%d runs · %.0f ms avg · every %.1f s", stats.analyses, stats.averageAnalysisDuration * 1000, stats.analysisInterval))
          LabeledContent("Last ready", value: viewModel.framing.lastReadyAt.map { $0.formatted(date: .omitted, time: .standard) } ?? "—")
          LabeledContent("Claude latency", value: viewModel.pipeline.lastTimings ?? "—")
          LabeledContent("Audio route", value: viewModel.audioRoute.output.label)
        }

        Section("Diagnostics log") {
          if viewModel.pipeline.diagnostics.isEmpty {
            Text("No events yet").foregroundStyle(.secondary)
          }
          ForEach(viewModel.pipeline.diagnostics.reversed()) { entry in
            VStack(alignment: .leading, spacing: 2) {
              Text(entry.message).font(.footnote).foregroundStyle(color(entry.level))
              Text(entry.date.formatted(date: .omitted, time: .standard)).font(.caption2).foregroundStyle(.secondary)
            }
          }
        }
      }
      .navigationTitle("Settings")
      .toolbar { Button("Done") { dismiss() } }
    }
  }

  private func hevcLabel(_ stats: FrameProcessor.Stats) -> String {
    guard let compressed = stats.compressed else { return "—" }
    guard compressed else { return "raw frames (no decoding needed)" }
    var text = "\(stats.framesDecoded)/\(stats.framesReceived) decoded · \(Int(stats.frameSize.width))×\(Int(stats.frameSize.height))"
    if stats.decodeErrors > 0 { text += " · \(stats.decodeErrors) errors" }
    return text
  }

  private var rateLabel: String {
    switch config.speechRate {
    case ..<0.43: return "Slow"
    case ..<0.53: return "Normal"
    default: return "Fast"
    }
  }

  private func color(_ level: DiagnosticEntry.Level) -> Color {
    switch level {
    case .info: return .primary
    case .warning: return .orange
    case .error: return .red
    }
  }

  private func testConnection() async {
    checking = true
    defer { checking = false }
    await viewModel.checkBackend()
    if config.connection == .direct {
      healthResult = viewModel.backendStatus.isConnected ? "✅ Key accepted by the Claude API" : "❌ \(viewModel.backendStatus.label). \(viewModel.backendStatus.detail ?? "")"
      return
    }
    switch await viewModel.claude.health() {
    case .success(let message): healthResult = "✅ \(message)"
    case .failure(let error): healthResult = "❌ \(error.localizedDescription) \(error.recoverySuggestion ?? "")"
    }
  }
}
