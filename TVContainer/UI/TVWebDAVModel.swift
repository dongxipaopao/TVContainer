import Foundation
import SwiftUI

/// Owns the Install tab's WebDAV section: the saved server's folder browser,
/// the one live status line, and the download-then-install handoff. The
/// handoff mirrors TVDropzoneModel.install (hasCertificate gate, library.busy,
/// incomingAppName, then installArchive, then library.reload); the tap on a
/// file is the user's action, so no approval prompt is shown.
@MainActor
final class TVWebDAVModel: ObservableObject {
    enum Phase: String {
        case setup, loading, browsing, downloading, installing, done, failed
    }

    @Published private(set) var phase: Phase = .setup
    @Published private(set) var statusText = "Not connected — enter your WebDAV server details and choose Save and Connect"
    @Published private(set) var entries: [TVWebDAVEntry] = []
    @Published private(set) var currentPath = "/"
    @Published private(set) var downloadProgress = TVDownloadProgress()
    /// A complete server is saved (config + password); the form can be hidden.
    @Published private(set) var hasSavedServer = false
    /// The settings form is showing instead of the browser (user chose Edit).
    @Published var editingServer = false

    private static let lastFolderKey = "TVWebDAV.lastFolder"

    private var config: TVWebDAVConfig?
    private var password: String?
    private weak var library: TVLibrary?
    private var listTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    private var didAutoConnect = false

    var isConnected: Bool { config != nil && password != nil }
    var isDownloading: Bool { phase == .downloading }
    var isBusy: Bool { phase == .loading || phase == .downloading || phase == .installing }
    var canGoUp: Bool {
        guard let config else { return false }
        return currentPath != config.rootPath
    }

    func attach(_ library: TVLibrary) { self.library = library }

    /// Refreshes the saved-server state for the form, and connects the first
    /// time the section appears when a complete server is already saved.
    func prepare() {
        refreshSavedState()
        guard !didAutoConnect else { return }
        didAutoConnect = true
        if hasSavedServer { connect() }
    }

    func refreshSavedState() {
        hasSavedServer = (TVWebDAVConfig.load()?.isComplete ?? false) && TVWebDAVSecrets.password() != nil
    }

    /// Validates and saves the form, then connects. An empty password field
    /// keeps the password already in the Keychain.
    func saveAndConnect(server: String, username: String, passwordField: String,
                        folder: String, allowInsecure: Bool) {
        guard let normalized = TVWebDAVConfig.normalizedServer(server) else {
            formError("Enter a full WebDAV server address, including http:// or https://.")
            return
        }
        let user = username.trimmingCharacters(in: .whitespaces)
        guard !user.isEmpty else {
            formError("Enter the WebDAV username.")
            return
        }
        if !passwordField.isEmpty, !TVWebDAVSecrets.setPassword(passwordField) {
            formError("The password could not be saved to this Apple TV's Keychain.")
            return
        }
        guard let password = TVWebDAVSecrets.password(), !password.isEmpty else {
            formError("Enter the WebDAV password.")
            return
        }
        let config = TVWebDAVConfig(server: normalized, username: user,
                                    folder: folder.trimmingCharacters(in: .whitespaces),
                                    allowInsecure: allowInsecure)
        config.save()
        self.config = config
        self.password = password
        editingServer = false
        refreshSavedState()
        connect()
    }

    func beginEditing() { editingServer = true }
    func cancelEditing() { editingServer = false }

    /// Connects with the saved server and lists the folder browsing last
    /// stopped in (falling back to the server's root folder).
    func connect() {
        guard let config = TVWebDAVConfig.load(), config.isComplete,
              let password = TVWebDAVSecrets.password(), !password.isEmpty else {
            self.config = nil
            self.password = nil
            phase = .setup
            statusText = "Not connected — enter your WebDAV server details and choose Save and Connect"
            refreshSavedState()
            return
        }
        self.config = config
        self.password = password
        let remembered = UserDefaults.standard.string(forKey: Self.lastFolderKey)
        let start = remembered.map(TVWebDAVConfig.normalizedPath) ?? config.rootPath
        list(path: start, fallbackToRoot: start != config.rootPath)
    }

    func disconnect() {
        // An install already handed off is not cancelled, as in the dropzone.
        guard phase != .installing else { return }
        listTask?.cancel()
        if phase == .downloading { downloadTask?.cancel() }
        config = nil
        password = nil
        entries = []
        editingServer = false
        phase = .setup
        statusText = "Not connected — enter your WebDAV server details and choose Save and Connect"
    }

    func openFolder(_ entry: TVWebDAVEntry) {
        guard entry.isDirectory, !isBusy else { return }
        list(path: entry.path, fallbackToRoot: false)
    }

    func goUp() {
        guard canGoUp, !isBusy, let config else { return }
        var parent = (currentPath as NSString).deletingLastPathComponent
        if parent.isEmpty { parent = "/" }
        // Never browse above the server's root folder.
        if !parent.hasPrefix(config.rootPath) { parent = config.rootPath }
        list(path: parent, fallbackToRoot: false)
    }

    func refresh() {
        guard isConnected, !isBusy else { return }
        list(path: currentPath, fallbackToRoot: false)
    }

    func install(_ entry: TVWebDAVEntry) {
        guard !entry.isDirectory, !isBusy, installTask == nil else { return }
        // Strong self capture is deliberate, as in TVDropzoneModel: the
        // stored task keeps the model (and the install) alive until the
        // native installer finishes. The task clears itself at the end.
        downloadTask = Task { await self.downloadAndInstall(entry) }
    }

    func cancelDownload() {
        guard phase == .downloading else { return }
        downloadTask?.cancel()
    }

    private func list(path: String, fallbackToRoot: Bool) {
        guard let config, let password else { return }
        let client = TVWebDAVClient(config: config, password: password)
        phase = .loading
        statusText = "Connecting to \(config.host)…"
        listTask = Task {
            do {
                let entries = try await client.list(path)
                guard !Task.isCancelled else { return }
                self.entries = entries
                self.currentPath = TVWebDAVConfig.normalizedPath(path)
                UserDefaults.standard.set(self.currentPath, forKey: Self.lastFolderKey)
                self.phase = .browsing
                self.statusText = Self.browsingText(path: self.currentPath)
            } catch {
                guard !Task.isCancelled else { return }
                if fallbackToRoot, let config = self.config {
                    self.list(path: config.rootPath, fallbackToRoot: false)
                    return
                }
                self.phase = .failed
                self.statusText = "Failed — \(error.localizedDescription)"
            }
        }
    }

    private func downloadAndInstall(_ entry: TVWebDAVEntry) async {
        defer { downloadTask = nil }
        guard let config, let password else { return }
        guard TVInstaller.hasCertificate() else {
            phase = .failed
            statusText = "Failed — Import a signing certificate in Settings first"
            return
        }
        if let library, library.busy {
            phase = .failed
            statusText = "Failed — TVContainer is busy. Try again when the current operation finishes."
            return
        }
        let client = TVWebDAVClient(config: config, password: password)
        phase = .downloading
        downloadProgress = TVDownloadProgress()
        statusText = Self.downloadingText(filename: entry.name, progress: downloadProgress)
        let file: URL
        do {
            file = try await client.download(entry, limit: .max) { [weak self] update in
                Task { @MainActor in
                    guard let self, self.phase == .downloading else { return }
                    self.downloadProgress = update
                    self.statusText = Self.downloadingText(filename: entry.name, progress: update)
                }
            }
        } catch is CancellationError {
            phase = .browsing
            statusText = "Download cancelled — \(entry.name)"
            return
        } catch let error as URLError where error.code == .cancelled {
            // TVDownload surfaces a cancelled task as URLError.cancelled,
            // the same case TVLibrary's start() treats as a cancellation.
            phase = .browsing
            statusText = "Download cancelled — \(entry.name)"
            return
        } catch {
            phase = .failed
            statusText = "Failed — \(error.localizedDescription)"
            return
        }
        phase = .browsing
        statusText = "Download complete — \(entry.name)"
        installTask = Task { await self.install(file: file, filename: entry.name) }
    }

    private func install(file: URL, filename: String) async {
        defer {
            try? FileManager.default.removeItem(at: file)
            installTask = nil
        }
        guard TVInstaller.hasCertificate() else {
            phase = .failed
            statusText = "Failed — Import a signing certificate in Settings first"
            return
        }
        if let library, library.busy {
            phase = .failed
            statusText = "Failed — TVContainer is busy. Try again when the current operation finishes."
            return
        }
        library?.busy = true
        defer { library?.busy = false }
        phase = .installing
        statusText = "Signing & installing — \(filename)"
        do {
            let incoming = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(name: String, isUpdate: Bool), Error>) in
                TVInstaller.incomingAppInfo(file) { name, isUpdate, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let name { continuation.resume(returning: (name, isUpdate)) }
                    else { continuation.resume(throwing: TVTransferFailure("The IPA contains no readable app.")) }
                }
            }
            let displayName = TVTransferProtocol.displayName(incoming.name)
            statusText = incoming.isUpdate ? "Updating — \(displayName)" : "Signing & installing — \(displayName)"
            UserDefaults.standard.set(true, forKey: "SigningInProgress")
            defer { UserDefaults.standard.removeObject(forKey: "SigningInProgress") }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                TVInstaller.installArchive(file) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            library?.reload()
            phase = .done
            statusText = incoming.isUpdate ? "Update complete — \(displayName)" : "Install complete — \(displayName)"
        } catch {
            phase = .failed
            statusText = "Failed — \(error.localizedDescription)"
        }
    }

    /// A form validation problem: the words change, the form stays on screen
    /// (the phase is left alone, unlike a connection or install failure).
    private func formError(_ message: String) {
        statusText = "Failed — \(message)"
    }

    private static func browsingText(path: String) -> String {
        "Browsing \(path) — choose an app to download and install it"
    }

    private static func downloadingText(filename: String, progress: TVDownloadProgress) -> String {
        let received = progress.received
        let total = progress.total ?? 0
        let percent = total > 0 ? Int(received * 100 / total) : 0
        let done = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        let whole = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return "Downloading \(filename) — \(percent)% (\(done) of \(whole))"
    }
}
