import SwiftUI
import UIKit

struct TVHomeView: View {
    @EnvironmentObject private var library: TVLibrary
    @State private var selectedTab = 0
    @State private var installURL = ""
    @State private var showProjects = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TabView(selection: $selectedTab) {
            TVAppsView(showProjects: $showProjects).tabItem { Label("Apps", systemImage: "square.grid.2x2") }.tag(0)
            TVInstallView(url: $installURL).tabItem { Label("Install from…", systemImage: "arrow.down.circle") }.tag(1)
            TVSettingsView().tabItem { Label("Settings", systemImage: "gearshape") }.tag(2)
#if DEBUG
            TVCrashLogsView().tabItem { Label("Logs", systemImage: "doc.text.magnifyingglass") }.tag(4)
#endif
        }
        .disabled(showProjects)
        .overlay {
            ZStack {
                if showProjects {
                    Color.black.opacity(0.65).ignoresSafeArea()
                        .transition(.opacity)
                    TVWorthCheckingOutView()
                        .frame(width: 1400, height: 800)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 32))
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                        .onExitCommand { showProjects = false }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(showProjects)
        }
        .animation(reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.32, dampingFraction: 0.88), value: showProjects)
        .alert("TVContainer", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
        .onOpenURL { url in
            if let folder = TVTopShelfLaunchFolder(url) {
                selectedTab = 0
                library.launchFromTopShelf(folder)
                return
            }
            guard url.scheme?.lowercased() == "tvcontainer", url.host == "install",
                  let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value else { return }
            installURL = value
            selectedTab = 1
        }
    }
}

struct TVAppsView: View {
    @EnvironmentObject private var library: TVLibrary
    @State private var search = ""
    @State private var pendingDeletion: TVGuest?
    @Binding var showProjects: Bool
    private var filtered: [TVGuest] {
        library.apps.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.bundleID.localizedCaseInsensitiveContains(search) }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    HStack {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("TVContainer").font(.largeTitle.bold())
                            Text("LiveContainer port for Apple TV").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(library.apps.count) apps").foregroundStyle(.secondary)
                    }
                    HStack(spacing: 20) {
                        TextField("Search apps", text: $search).frame(maxWidth: 700)
                        Button {
                            showProjects = true
                        } label: {
                            Image(systemName: "qrcode")
                                .font(.system(size: 24, weight: .medium))
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Worth checking out")
                        .accessibilityIdentifier("worthCheckingOut")
                    }
                    if library.apps.isEmpty {
                        VStack(spacing: 24) {
                            Image(systemName: "appletv").font(.system(size: 80))
                            Text("Make room for your apps").font(.title2.bold())
                            Text("Import a signing certificate in Settings, then choose Install from….")
                                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }.frame(maxWidth: .infinity, minHeight: 360)
                    } else {
                        TVAppFlowLayout {
                            ForEach(filtered) { app in
                                NavigationLink { TVAppDetailView(app: app) } label: {
                                    TVGuestCard(app: app)
                                }
                                .buttonStyle(.card)
                                .contextMenu {
                                    Button("Launch", systemImage: "play.fill") { library.launch(app) }
                                        .disabled(library.busy)
                                    Button("Delete App", systemImage: "trash", role: .destructive) { pendingDeletion = app }
                                        .disabled(library.busy)
                                }
                            }
                        }
                        if filtered.isEmpty { Text("No matching apps.").foregroundStyle(.secondary) }
                    }
                }.padding(64)
            }
            .modifier(TVDeleteAppConfirmation(app: $pendingDeletion))
        }
    }
}

struct TVAppDetailView: View {
    let app: TVGuest
    @EnvironmentObject private var library: TVLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var pendingDeletion: TVGuest?
    @FocusState private var launchFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            if let icon = app.icon {
                Image(uiImage: icon).resizable().scaledToFit()
                    .frame(width: 300, height: 300 / app.artworkAspectRatio)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            } else {
                Image(systemName: "app.fill").font(.system(size: 90)).foregroundStyle(.blue)
            }
            Text(app.name).font(.largeTitle.bold())
            Text("\(app.bundleID) · \(app.version)").foregroundStyle(.secondary)
            HStack(spacing: 36) {
                Button("Launch", systemImage: "play.fill") { library.launch(app) }
                    .focused($launchFocused).disabled(library.busy)
                Button("Delete App", systemImage: "trash", role: .destructive) { pendingDeletion = app }.disabled(library.busy)
            }
            Text("Press Play/Pause to launch. Inside a guest app, hold Play/Pause for two seconds to open the popup menu (customize it in Settings).")
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: 1000, alignment: .leading)
        }
        .padding(80).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onAppear { launchFocused = true }
        .onPlayPauseCommand { library.launch(app) }
        .modifier(TVDeleteAppConfirmation(app: $pendingDeletion) { dismiss() })
    }
}

private struct TVDeleteAppConfirmation: ViewModifier {
    @EnvironmentObject private var library: TVLibrary
    @Binding var app: TVGuest?
    var onDeleted: () -> Void = {}

    func body(content: Content) -> some View {
        content.alert(app.map { "Delete \($0.name)?" } ?? "Delete app?", isPresented: Binding(
            get: { app != nil }, set: { if !$0 { app = nil } }), presenting: app) { guest in
            Button("Delete App and Data", role: .destructive) {
                if library.remove(guest) { onDeleted() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("This removes the installed app and its local container.") }
    }
}

struct TVOperationStatus: View {
    @EnvironmentObject private var library: TVLibrary
    var body: some View {
        if !library.status.isEmpty {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 24) {
                    if library.busy && !library.downloading { ProgressView() }
                    Text(library.status).font(.body).foregroundStyle(.secondary)
                        .lineLimit(nil)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if library.downloading { Button("Cancel Download") { library.cancelDownload() } }
                }
                if library.downloading {
                    TVDownloadProgressView(progress: library.downloadProgress)
                }
            }
        }
    }
}

/// The Install from… page: the three install sources stacked vertically in
/// one column — 1 QR Scan, 2 WebDAV, 3 URL — each in its own card.
struct TVInstallView: View {
    @EnvironmentObject private var library: TVLibrary
    @Binding var url: String
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Label("Install from…", systemImage: "arrow.down.circle").font(.title.bold())
                TVInstallSection(number: 1, title: "QR Scan", icon: "qrcode.viewfinder") {
                    TVDropzoneView()
                }
                TVInstallSection(number: 2, title: "WebDAV", icon: "server.rack") {
                    TVWebDAVView()
                }
                TVInstallSection(number: 3, title: "URL", icon: "link") {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Enter a direct download link to a decrypted tvOS IPA, or a ZIP containing one IPA.")
                            .font(.callout).foregroundStyle(.secondary)
                        TextField("https://example.com/app.ipa", text: $url)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(library.busy)
                        Button("Download and Install", systemImage: "arrow.down.to.line") { library.install(url) }
                            .disabled(library.busy || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if !library.certificateInstalled {
                            Label("Import a signing certificate in Settings before installing apps.", systemImage: "key")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        TVOperationStatus()
                    }
                }
            }
            .padding(.horizontal, 64).padding(.vertical, 48)
            .frame(maxWidth: 1600, alignment: .leading)
        }
    }
}

private struct TVInstallSection<Content: View>: View {
    let number: Int
    let title: String
    let icon: String
    let content: Content

    init(number: Int, title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.number = number
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 16) {
                Text("\(number)")
                    .font(.headline.bold())
                    .frame(width: 44, height: 44)
                    .background(.blue.opacity(0.85), in: Circle())
                    .foregroundStyle(.white)
                Label(title, systemImage: icon).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            }
            content
        }
        .padding(32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .focusSection()
    }
}

struct TVSettingsView: View {
    @EnvironmentObject private var library: TVLibrary
    @EnvironmentObject private var receiver: TVReceiverModel
    @State private var certificateURL = ""
    @State private var password = ""
    @State private var confirmRemove = false
    // Popup menu (guest switcher dock) preferences. TVRemoteHooks reads the
    // same keys from the shared defaults when a guest starts, so changes
    // apply the next time a guest is entered.
    @AppStorage("tvPopup.edge") private var popupEdge = "right"
    @AppStorage("tvPopup.labelMode") private var popupLabelMode = "iconText"
    @AppStorage("tvPopup.iconSize") private var popupIconSize = "medium"
    @AppStorage("tvPopup.barWidth") private var popupBarWidth = "medium"
    @AppStorage("tvPopup.visibleCount") private var popupVisibleCount = 5
    @AppStorage("tvPopup.trigger") private var popupTrigger = "longPress"
    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        switch (version, build) {
        case let (v?, b?) where !v.isEmpty && !b.isEmpty: return "Version \(v) (\(b))"
        case let (v?, _) where !v.isEmpty: return "Version \(v)"
        default: return "Version unknown"
        }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    Text("Settings").font(.largeTitle.bold())
                    TVSettingsGroup("SideTVStore TCP Server", icon: "network") {
                        TVReceiverSettings(receiver: receiver)
                    }
                    TVSettingsGroup("Signing Certificate", icon: "key") {
                        Label(library.certificateInstalled ? "Signing certificate installed" : "No signing certificate",
                              systemImage: library.certificateInstalled ? "checkmark.seal.fill" : "exclamationmark.circle")
                            .foregroundStyle(library.certificateInstalled ? .green : .orange)
                        Text("Enter a P12 download URL from the developer team that signed TVContainer. The certificate and password are stored in this Apple TV’s Keychain.")
                            .foregroundStyle(.secondary)
                        TextField("https://example.com/certificate.p12", text: $certificateURL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(library.busy)
                        SecureField("Certificate password (may be empty)", text: $password).disabled(library.busy)
                        HStack(spacing: 36) {
                            Button("Download Certificate", systemImage: "key.fill") {
                                library.importCertificate(certificateURL, password: password)
                                password = ""
                            }.disabled(library.busy || certificateURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if library.certificateInstalled {
                                Button("Remove Certificate", role: .destructive) { confirmRemove = true }.disabled(library.busy)
                            }
                        }
                        TVOperationStatus()
                    }
                    TVSettingsGroup("Popup Menu", icon: "dock.rectangle") {
                        Text("Inside a guest app, Play/Pause opens a floating dock along one edge of the screen to switch apps or return to TVContainer. Changes apply the next time you enter a guest.")
                            .font(.callout).foregroundStyle(.secondary)
                        Picker("Edge", selection: $popupEdge) {
                            Text("Left").tag("left")
                            Text("Right").tag("right")
                            Text("Top").tag("top")
                            Text("Bottom").tag("bottom")
                        }.pickerStyle(.segmented)
                        Picker("Show", selection: $popupLabelMode) {
                            Text("Icon only").tag("icon")
                            Text("Icon + name").tag("iconText")
                        }.pickerStyle(.segmented)
                        Picker("Icon size", selection: $popupIconSize) {
                            Text("Small").tag("small")
                            Text("Medium").tag("medium")
                            Text("Large").tag("large")
                        }.pickerStyle(.segmented)
                        Picker("Bar width", selection: $popupBarWidth) {
                            Text("Narrow").tag("narrow")
                            Text("Medium").tag("medium")
                            Text("Wide").tag("wide")
                        }.pickerStyle(.segmented)
                        Picker("Visible items", selection: $popupVisibleCount) {
                            ForEach(3...8, id: \.self) { count in
                                Text("\(count)").tag(count)
                            }
                        }.pickerStyle(.segmented)
                        Text("Items beyond the visible count scroll into view as you move focus along the dock.")
                            .font(.callout).foregroundStyle(.secondary)
                        Picker("Open with", selection: $popupTrigger) {
                            Text("Hold 2s").tag("longPress")
                            Text("Single press").tag("single")
                            Text("Both").tag("both")
                        }.pickerStyle(.segmented)
                        Text("Single press takes over the guest's own Play/Pause button (for example a video player's pause). Hold 2s leaves it to the guest.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    TVSettingsGroup("Local Storage", icon: "internaldrive") {
                        Text("tvOS may purge cached apps and guest data when storage is low. Keep your original IPAs and back up important guest data outside Apple TV.").foregroundStyle(.secondary)
                    }
                    TVSettingsGroup("About", icon: "info.circle") {
                        Text(versionText).foregroundStyle(.secondary)
                    }
                    Text("TVContainer · Standalone · tvOS 17+").font(.caption).foregroundStyle(.secondary)
                }.padding(80).frame(maxWidth: 1400, alignment: .leading)
            }
            .alert("Remove signing certificate?", isPresented: $confirmRemove) {
                Button("Remove", role: .destructive) { library.removeCertificate() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Import it again before installing or signing more apps.") }
        }
        .background(TVSettingsRemoteControl { receiver.fingerprintsHidden.toggle() }.frame(width: 0, height: 0))
    }
}

private struct TVSettingsGroup<Content: View>: View {
    let title: String
    let icon: String
    let content: Content

    init(_ title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Label(title, systemImage: icon).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            content
        }
        .padding(36)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .focusSection()
    }
}

private struct TVSettingsRemoteControl: UIViewControllerRepresentable {
    let action: () -> Void
    func makeUIViewController(context: Context) -> Controller { Controller(action: action) }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.action = action }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.removeGesture() }

    final class Controller: UIViewController {
        var action: () -> Void
        private var gesture: UILongPressGestureRecognizer?
        init(action: @escaping () -> Void) { self.action = action; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard gesture == nil, let window = view.window else { return }
            let gesture = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            gesture.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
            gesture.minimumPressDuration = 2
            gesture.cancelsTouchesInView = false
            window.addGestureRecognizer(gesture)
            self.gesture = gesture
        }
        override func viewWillDisappear(_ animated: Bool) { removeGesture(); super.viewWillDisappear(animated) }
        func removeGesture() {
            if let gesture { gesture.view?.removeGestureRecognizer(gesture) }
            gesture = nil
        }
        @objc private func held(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { action() }
        }
    }
}
