import SwiftUI

@main
struct TVContainerApp: App {
    @StateObject private var library = TVLibrary()
    @StateObject private var receiver = TVReceiverModel()
    @Environment(\.scenePhase) private var scenePhase
    var body: some Scene {
        WindowGroup {
            ZStack {
                TVHomeView()
                Color.clear.frame(width: 0, height: 0).modifier(TVReceiverPromptModifier())
                Color.clear.frame(width: 0, height: 0).modifier(TVLargeInstallPromptModifier())
            }
                .environmentObject(library).environmentObject(receiver)
                .preferredColorScheme(.dark)
                .onAppear { receiver.attach(library); receiver.setActive(scenePhase != .background) }
                // A tvOS keyboard can cover the root view without backgrounding
                // the app. Keep its pending certificate/password flow alive.
                .onChange(of: scenePhase) { _, phase in receiver.setActive(phase != .background) }
        }
    }
}

@MainActor
final class TVLibrary: ObservableObject {
    @Published private(set) var largeInstallPrompt = false
    @Published private(set) var largeInstallName = ""
    private var largeInstallDecision: CheckedContinuation<Bool, Never>?
    @Published var apps: [TVGuest] = []
    @Published var status = ""
    @Published var busy = false
    @Published var downloading = false
    @Published var downloadProgress = TVDownloadProgress()
    @Published var error: String?
    @Published var launchingName: String?
    @Published var certificateInstalled = TVInstaller.hasCertificate()
    private var operation: Task<Void, Never>?
    private var activeDownloadID: UUID?

    init() {
        // Deliberately no reload() here: returning from a guest
        // relaunches this process while the tvOS home screen is
        // showing, and scanning the guest folder + loading every icon
        // + publishing TopShelf before the first frame stretches that
        // flash. TVHomeView triggers reload() in onAppear, after the
        // (dark) first frame is already on screen.
        if let notice = UserDefaults.standard.string(forKey: "tvLaunchNotice") {
            // Light notice only (status line), never a blocking alert:
            // bootstrap already cleared the stale selection.
            status = notice
            UserDefaults.standard.removeObject(forKey: "tvLaunchNotice")
        }
        if let message = UserDefaults.standard.string(forKey: "error") {
            error = message
            UserDefaults.standard.removeObject(forKey: "error")
        }
        if UserDefaults.standard.bool(forKey: "SigningInProgress") {
            error = "上次安装被中断，请重新下载安装。"
            UserDefaults.standard.removeObject(forKey: "SigningInProgress")
        }
    }

    func reload() {
        let root = TVInstaller.applicationsURL()
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        apps = folders.filter { $0.pathExtension == "app" }.map { url in
            // A guest whose Info.plist / LCAppInfo.plist is missing or
            // unreadable (partial install, storage purge) still gets a
            // tile, marked damaged, so it can be long-press uninstalled
            // instead of haunting the folder invisibly.
            let info = NSDictionary(contentsOf: url.appendingPathComponent("Info.plist"))
            let identifier = info?["CFBundleIdentifier"] as? String
            let metadata = NSDictionary(contentsOf: url.appendingPathComponent("LCAppInfo.plist"))
            let damaged = identifier == nil || metadata?["LCDataUUID"] as? String == nil
            let baseName = info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String
                ?? identifier ?? url.lastPathComponent
            return TVGuest(id: url.lastPathComponent,
                name: damaged ? "\(baseName)（已损坏）" : baseName,
                bundleID: identifier ?? "", version: info?["CFBundleShortVersionString"] as? String ?? "",
                icon: info.flatMap { TVGuestIcon.load(bundleURL: url, info: $0) },
                damaged: damaged)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        certificateInstalled = TVInstaller.hasCertificate()
        TVTopShelfPublisher.publish(apps.filter { !$0.damaged })
    }

    static func remoteURL(_ input: String) throws -> URL {
        guard let url = URL(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw TVFailure("Enter a full HTTP or HTTPS download URL.")
        }
        return url
    }

    func install(_ input: String) {
        start {
            let url = try Self.remoteURL(input)
            guard self.certificateInstalled else { throw TVFailure("Import your signing certificate in Settings first.") }
            self.status = "Downloading app…"
            let file = try await self.download(url, limit: .max)
            defer { try? FileManager.default.removeItem(at: file) }
            try Task.checkCancellation()
            let size = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard await self.confirmLargeInstallation(size: size, name: url.lastPathComponent) else { throw CancellationError() }
            try Task.checkCancellation()
            self.status = "Preparing and signing app…"
            let isUpdate = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                TVInstaller.incomingAppInfo(file) { _, isUpdate, _ in continuation.resume(returning: isUpdate) }
            }
            if isUpdate { self.status = "Updating app…" }
            UserDefaults.standard.set(true, forKey: "SigningInProgress")
            defer { UserDefaults.standard.removeObject(forKey: "SigningInProgress") }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                TVInstaller.installArchive(file) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            self.reload()
            self.status = isUpdate ? "App updated. Open Apps to launch it." : "App installed. Open Apps to launch it."
        }
    }

    func importCertificate(_ input: String, password: String) {
        start {
            let url = try Self.remoteURL(input)
            self.status = "Downloading certificate…"
            let file = try await self.download(url, limit: 4 * 1024 * 1024)
            defer { try? FileManager.default.removeItem(at: file) }
            try Task.checkCancellation()
            let data = try Data(contentsOf: file)
            try TVInstaller.importCertificate(data, password: password)
            self.reload()
            self.status = "Signing certificate imported."
        }
    }

    func removeCertificate() {
        do {
            try TVInstaller.removeCertificate()
            reload()
            status = "Signing certificate removed."
        } catch { self.error = error.localizedDescription }
    }
    func launch(_ app: TVGuest) {
        guard !busy, launchingName == nil else { return }
        guard !app.damaged else {
            error = "该应用已损坏，无法启动。请长按磁贴选择「卸载」清理后重新安装。"
            return
        }
        // The process relaunches straight into the guest; show a transition
        // instead of leaving the grid frozen until the screen changes.
        launchingName = app.name
        TVInstaller.launchApp(app.id) { [weak self] error in
            Task { @MainActor in
                self?.launchingName = nil
                self?.error = error?.localizedDescription
            }
        }
    }
    func launchFromTopShelf(_ folder: String) {
        if apps.isEmpty { reload() }
        guard !busy else {
            error = "请等当前操作完成后再选择应用。"
            return
        }
        guard let app = apps.first(where: { $0.id == folder }) else {
            error = "该应用已不在设备上。"
            return
        }
        launch(app)
    }
    @discardableResult
    func remove(_ app: TVGuest) -> Bool {
        guard !busy else { return false }
        // Data removal can fail after the bundle is already gone.
        defer { reload() }
        do { try TVInstaller.removeApp(app.id); return true }
        catch { self.error = error.localizedDescription; return false }
    }
    func cancelDownload() { if downloading { operation?.cancel() } }

    func confirmLargeInstallation(size: Int64, name: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard size > TVUploadHeader.largeIPAWarningThreshold else { return true }
        guard largeInstallDecision == nil else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                largeInstallDecision = continuation
                largeInstallName = TVTransferProtocol.displayName(name)
                largeInstallPrompt = true
            }
        } onCancel: {
            Task { @MainActor in self.resolveLargeInstallation(false) }
        }
    }
    func resolveLargeInstallation(_ install: Bool) {
        let decision = largeInstallDecision
        largeInstallDecision = nil; largeInstallPrompt = false
        decision?.resume(returning: install)
    }

    private func download(_ url: URL, limit: Int64) async throws -> URL {
        let id = UUID()
        activeDownloadID = id
        downloadProgress = TVDownloadProgress()
        downloading = true
        defer { downloading = false; activeDownloadID = nil }
        return try await TVDownload.fetch(url, limit: limit) { [weak self] update in
            Task { @MainActor in
                guard let self, self.activeDownloadID == id, self.downloading else { return }
                self.downloadProgress = update
            }
        }
    }
    private func start(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        operation = Task {
            defer { busy = false; downloading = false; operation = nil }
            do { try await work() }
            catch is CancellationError { status = "Download cancelled." }
            catch let failure as URLError where failure.code == .cancelled { status = "Download cancelled." }
            catch { self.error = error.localizedDescription; status = "" }
        }
    }
}

struct TVLargeInstallPromptModifier: ViewModifier {
    @EnvironmentObject private var library: TVLibrary
    func body(content: Content) -> some View {
        content.alert("Install large app?", isPresented: Binding(
            get: { library.largeInstallPrompt },
            set: { if !$0 { library.resolveLargeInstallation(false) } })) {
            Button("Install", role: .destructive) { library.resolveLargeInstallation(true) }
            Button("Abort") { library.resolveLargeInstallation(false) }
        } message: {
            Text("\(library.largeInstallName) is larger than 2 GiB. Installing it may take a long time and requires additional storage for extraction and signing. Large apps have not been validated and installation may fail. Continue?")
        }
    }
}
