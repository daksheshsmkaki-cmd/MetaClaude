import SwiftUI

/// Live glasses preview with the latest captured image inset.
struct CameraView: View {
  let camera: CameraCaptureService
  let lastCapture: UIImage?

  var body: some View {
    ZStack(alignment: .bottomTrailing) {
      LivePreview(camera: camera)
        .frame(maxWidth: .infinity)
        .aspectRatio(9.0 / 12.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 18))

      if let lastCapture {
        Image(uiImage: lastCapture)
          .resizable()
          .scaledToFill()
          .frame(width: 96, height: 128)
          .clipShape(RoundedRectangle(cornerRadius: 12))
          .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.8), lineWidth: 2))
          .padding(10)
          .accessibilityLabel("Latest captured image")
          .transition(.scale.combined(with: .opacity))
      }
    }
    .animation(.snappy, value: lastCapture)
  }
}

/// Isolated so ~15 fps frame updates only re-render this view.
private struct LivePreview: View {
  let camera: CameraCaptureService

  var body: some View {
    ZStack {
      Color(white: 0.1)
      if let frame = camera.currentVideoFrame {
        Image(uiImage: frame).resizable().scaledToFill()
          .accessibilityLabel("Live glasses camera preview")
      } else {
        VStack(spacing: 10) {
          if camera.isBusy {
            ProgressView().controlSize(.large)
            Text(camera.sessionState == .starting ? "Connecting to glasses…" : "Starting camera (\(camera.streamStateText))…")
          } else {
            Image(systemName: "eyeglasses").font(.system(size: 44))
            Text(camera.isSessionActive ? "Session active · preview off" : "No active session")
          }
        }
        .foregroundStyle(.secondary)
      }
      if camera.streamState == .paused {
        Text("Paused — tap the side of your glasses to resume")
          .font(.footnote.bold()).padding(8)
          .background(Capsule().fill(.black.opacity(0.7)))
          .frame(maxHeight: .infinity, alignment: .top).padding(.top, 10)
      }
    }
  }
}
