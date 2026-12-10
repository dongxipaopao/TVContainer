import SwiftUI

/// The Install tab's WebDAV section: a one-time server form (address,
/// username, password, starting folder, self-signed toggle), then a folder
/// browser. Choosing a file downloads it and installs it through the same
/// pipeline as every other source; the one status line under the section
/// narrates connecting, browsing, downloading, signing and installing.
struct TVWebDAVView: View {
    @EnvironmentObject private var library: TVLibrary
    @StateObject private var model = TVWebDAVModel()
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var folder = ""
    @State private var allowInsecure = false
    @State private var formLoaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Label("Install from WebDAV", systemImage: "server.rack").font(.title2.bold())
            if model.phase == .setup || model.editingServer {
                form
            } else {
                browser
            }
            statusLine
        }
        .onAppear {
            model.attach(library)
            loadForm()
            model.prepare()
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 20) {
            TextField("http://192.168.1.10:5005/dav", text: $server)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField(model.hasSavedServer ? "Password (saved — leave empty to keep it)" : "Password", text: $password)
            TextField("Starting folder (optional, e.g. /dav/apps)", text: $folder)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Toggle("Trust self-signed certificate", isOn: $allowInsecure)
            HStack(spacing: 36) {
                Button("Save and Connect", systemImage: "link") {
                    model.saveAndConnect(server: server, username: username, passwordField: password,
                                         folder: folder, allowInsecure: allowInsecure)
                    password = ""
                }
                if model.editingServer {
                    Button("Cancel") { model.cancelEditing() }
                }
            }
        }
        .focusSection()
    }

    private var browser: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 36) {
                Text(model.currentPath).font(.headline).lineLimit(1)
                Spacer()
                if model.canGoUp {
                    Button("Up", systemImage: "arrow.up") { model.goUp() }.disabled(model.isBusy)
                }
                Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }.disabled(model.isBusy)
                Button("Edit Server", systemImage: "gearshape") { model.beginEditing() }.disabled(model.isBusy)
                Button("Disconnect") { model.disconnect() }.disabled(model.phase == .installing)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if model.entries.isEmpty, model.phase != .loading {
                        Text("This folder has no subfolders or apps.").foregroundStyle(.secondary)
                    }
                    ForEach(model.entries) { entry in
                        Button {
                            if entry.isDirectory { model.openFolder(entry) } else { model.install(entry) }
                        } label: {
                            HStack(spacing: 20) {
                                Image(systemName: entry.isDirectory ? "folder.fill" : "app.fill")
                                    .foregroundStyle(entry.isDirectory ? .yellow : .blue)
                                Text(entry.name).lineLimit(1)
                                Spacer()
                                if entry.isDirectory {
                                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                } else if entry.size > 0 {
                                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .disabled(model.isBusy)
                    }
                }
            }
            .frame(maxHeight: 420)
            .focusSection()
        }
    }

    private var statusLine: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 24) {
                if model.phase == .loading || model.phase == .installing { ProgressView() }
                Text(model.statusText).font(.body)
                    .lineLimit(nil)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if model.isDownloading {
                    Button("Cancel Download") { model.cancelDownload() }
                }
            }
            if model.isDownloading {
                TVDownloadProgressView(progress: model.downloadProgress)
            }
        }
    }

    private func loadForm() {
        guard !formLoaded else { return }
        formLoaded = true
        if let saved = TVWebDAVConfig.load() {
            server = saved.server
            username = saved.username
            folder = saved.folder
            allowInsecure = saved.allowInsecure
        }
    }
}
