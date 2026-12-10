import SwiftUI
import UIKit

/// Section 1 of the Install from… page: QR code and URL for the dropzone
/// page, plus the one status line that narrates waiting, receiving, signing
/// and installing as it happens. The server only runs while the Install
/// page is on screen (onAppear/onDisappear below).
struct TVDropzoneView: View {
    @EnvironmentObject private var library: TVLibrary
    @StateObject private var model = TVDropzoneModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let urlString = model.urlString, let url = URL(string: urlString) {
                HStack(alignment: .top, spacing: 40) {
                    if let image = TVQRCode.image(for: url) {
                        Image(uiImage: image).renderingMode(.original)
                            .interpolation(.none).resizable().scaledToFit()
                            .frame(width: 240, height: 240)
                            .padding(16).background(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .accessibilityLabel("QR code linking to \(urlString)")
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        Text(urlString)
                            .font(.system(size: 30, weight: .semibold, design: .monospaced))
                        Text("Open this page on your iPhone on the same Wi-Fi, choose an .ipa, and it installs here.")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: 760, alignment: .leading)
                    }
                }
            }
            Text(model.statusText).font(.body)
                .lineLimit(nil)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { model.attach(library); model.start() }
        .onDisappear { model.stop() }
    }
}
