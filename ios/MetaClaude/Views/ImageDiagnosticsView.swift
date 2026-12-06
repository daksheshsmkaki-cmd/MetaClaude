import SwiftUI

/// Shows what the last capture actually produced and what was sent to Claude, with the
/// original and uploaded images side by side for inspection.
struct ImageDiagnosticsView: View {
  let pipeline: AnswerPipeline

  var body: some View {
    List {
      if let d = pipeline.lastImageDiagnostics {
        Section("Capture") {
          LabeledContent("Method", value: d.method)
          LabeledContent("Settings", value: d.settings)
          if let fallback = d.fallbackReason {
            Text("Fallback used: \(fallback)").font(.footnote).foregroundStyle(.orange)
          }
          LabeledContent("Capture time", value: String(format: "%.1f s", d.captureDuration))
          LabeledContent("Transfer time", value: d.transferDuration.map { String(format: "%.1f s", $0) } ?? "n/a")
        }
        Section("Original from glasses") {
          LabeledContent("Dimensions", value: "\(Int(d.originalPixelSize.width)) × \(Int(d.originalPixelSize.height))")
          LabeledContent("Megapixels", value: String(format: "%.2f MP", d.megapixels))
          LabeledContent("File size", value: ByteCountFormatter.string(fromByteCount: Int64(d.originalByteCount), countStyle: .file))
          LabeledContent("Format", value: d.originalFormat)
        }
        Section("Sent to Claude") {
          LabeledContent("Dimensions", value: "\(Int(d.uploadPixelSize.width)) × \(Int(d.uploadPixelSize.height))")
          LabeledContent("File size", value: ByteCountFormatter.string(fromByteCount: Int64(d.uploadByteCount), countStyle: .file))
          LabeledContent("Resized / re-encoded", value: d.modification == nil ? "No — original bytes" : "Yes")
          if let modification = d.modification { Text(modification).font(.footnote).foregroundStyle(.secondary) }
        }
        if let original = d.originalFileURL, let upload = d.uploadFileURL {
          Section("Compare (pinch to zoom)") {
            NavigationLink("Original capture") { ZoomableImage(url: original, title: "Original") }
            NavigationLink("Image sent to Claude") { ZoomableImage(url: upload, title: "Sent to Claude") }
          }
        }
      } else {
        Text("No capture yet. Press the glasses button or Capture and Ask.").foregroundStyle(.secondary)
      }
    }
    .navigationTitle("Image Diagnostics")
  }
}

private struct ZoomableImage: View {
  let url: URL
  let title: String
  @State private var scale: CGFloat = 1
  @GestureState private var pinch: CGFloat = 1

  var body: some View {
    ScrollView([.horizontal, .vertical]) {
      if let image = UIImage(contentsOfFile: url.path) {
        Image(uiImage: image)
          .resizable()
          .interpolation(.none)
          .scaledToFit()
          .frame(width: UIScreen.main.bounds.width * scale * pinch)
          .gesture(MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
            .onEnded { scale = min(max(scale * $0.magnification, 1), 8) })
      } else {
        Text("Image not available").foregroundStyle(.secondary)
      }
    }
    .navigationTitle(title)
    .navigationBarTitleDisplayMode(.inline)
  }
}
