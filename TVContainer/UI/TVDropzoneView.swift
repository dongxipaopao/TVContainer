import SwiftUI
import UIKit

/// The Phone Upload tab: a QR code and URL for the dropzone page, plus the
/// one status line that narrates waiting, receiving, signing and installing
/// as it happens. The server only runs while this tab is on screen.
struct TVDropzoneView: View {
    @EnvironmentObject private var library: TVLibrary
    @StateObject private var model = TVDropzoneModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 36) {
            Label("Phone Upload", systemImage: "qrcode.viewfinder").font(.largeTitle.bold())
            if let urlString = model.urlString, let url = URL(string: urlString) {
                HStack(alignment: .top, spacing: 56) {
                    if let image = TVQRCode.image(for: url) {
                        Image(uiImage: image).renderingMode(.original)
                            .interpolation(.none).resizable().scaledToFit()
                            .frame(width: 360, height: 360)
                            .padding(24).background(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .accessibilityLabel("QR code linking to \(urlString)")
                    }
                    VStack(alignment: .leading, spacing: 28) {
                        Text(urlString)
                            .font(.system(size: 36, weight: .semibold, design: .monospaced))
                        Text("Open this page on your iPhone on the same Wi-Fi, choose an .ipa, and it installs here.")
                            .font(.title3).foregroundStyle(.secondary)
                            .frame(maxWidth: 760, alignment: .leading)
                    }
                }
            }
            Text(model.statusText).font(.body)
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 1400, alignment: .leading)
            Spacer()
        }
        .padding(80)
        .frame(maxWidth: 1400, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { model.attach(library); model.start() }
        .onDisappear { model.stop() }
    }
}
