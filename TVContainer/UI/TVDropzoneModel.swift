import Foundation
import SwiftUI

/// Owns the Phone Upload tab: the dropzone server, the one live status line,
/// and the install handoff. The handoff mirrors TVReceiverModel.importUpload
/// (incomingAppName, then installArchive, then library.reload) minus the
/// approval prompt: the upload itself is the user's action, and this tab's
/// status line narrates every phase while it happens.
@MainActor
final class TVDropzoneModel: ObservableObject {
    enum Phase: String {
        case waiting, receiving, received, installing, done, failed
    }

    @Published private(set) var phase: Phase = .waiting
    @Published private(set) var statusText = TVDropzoneModel.waitingText
    /// The URL the QR code encodes; nil until the server is actually listening.
    @Published private(set) var urlString: String?

    private static let waitingText = "Waiting for upload — scan the QR code to open the upload page"

    private let server = TVDropzoneServer()
    private weak var library: TVLibrary?
    private var viewActive = false
    private var localIP: String?
    private var installTask: Task<Void, Never>?

    init() {
        server.onListening = { [weak self] port in
            guard let self, self.viewActive, let localIP = self.localIP else { return }
            self.urlString = "http://\(localIP):\(port)"
            if self.phase == .failed {
                self.phase = .waiting
                self.statusText = Self.waitingText
            }
        }
        server.onStartFailure = { [weak self] message in
            guard let self, self.viewActive else { return }
            guard self.phase == .waiting || self.phase == .failed else { return }
            self.phase = .failed
            self.statusText = "Failed — Could not start the upload server: \(message)"
        }
        server.onWaiting = { [weak self] message in
            guard let self, self.viewActive else { return }
            guard self.phase == .waiting || self.phase == .failed else { return }
            self.phase = .failed
            self.statusText = "Failed — \(message)"
        }
        server.onUploadBegan = { [weak self] filename, total in
            guard let self, self.viewActive else { return }
            self.phase = .receiving
            self.statusText = Self.receivingText(filename: filename, received: 0, total: total)
        }
        server.onUploadProgress = { [weak self] filename, received, total in
            guard let self, self.viewActive, self.phase == .receiving else { return }
            self.statusText = Self.receivingText(filename: filename, received: received, total: total)
        }
        server.onUploadFinished = { [weak self] filename, file in
            guard let self else { return }
            self.phase = .received
            self.statusText = "Transfer complete — \(filename)"
            // Strong self capture is deliberate: the stored task keeps the
            // model (and the install) alive until the native installer
            // finishes, even if the tab is dismissed meanwhile. install()
            // clears installTask at the end, breaking the cycle.
            self.installTask = Task { await self.install(file: file, filename: filename) }
        }
        server.onUploadFailed = { [weak self] reason in
            guard let self, self.viewActive else { return }
            guard self.phase == .waiting || self.phase == .receiving else { return }
            self.phase = .failed
            self.statusText = "Failed — \(reason)"
        }
        server.onUploadRejected = { [weak self] reason in
            guard let self, self.viewActive else { return }
            guard self.phase == .waiting || self.phase == .done || self.phase == .failed else { return }
            self.phase = .failed
            self.statusText = "Failed — \(reason)"
        }
        server.statusProvider = { [weak self] in
            guard let self else { return (phase: Phase.failed.rawValue, detail: "TVContainer is unavailable.") }
            return (phase: self.phase.rawValue, detail: self.statusText)
        }
    }

    func attach(_ library: TVLibrary) { self.library = library }

    func start() {
        viewActive = true
        phase = .waiting
        statusText = Self.waitingText
        urlString = nil
        let ip = Self.localIPAddress()
        guard let ip else {
            phase = .failed
            statusText = "Failed — No local network connection. Connect the Apple TV to Wi-Fi or Ethernet, then reopen this tab."
            return
        }
        localIP = ip
        server.start()
    }

    func stop() {
        // Silence the server's callbacks first: stop() cancels any in-flight
        // upload, and its failure callback must not overwrite the reset below.
        viewActive = false
        server.stop()
        urlString = nil
        if phase == .receiving || phase == .received {
            phase = .waiting
            statusText = Self.waitingText
        }
        // An install already handed off is not cancelled: like the paired
        // receiver, the native installer keeps its source and finishes.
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
        if let library = self.library, library.busy {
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

    private static func receivingText(filename: String, received: Int64, total: Int64) -> String {
        let percent = total > 0 ? Int(received * 100 / total) : 0
        let done = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        let whole = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return "Receiving \(filename) — \(percent)% (\(done) of \(whole))"
    }

    /// The TV's IPv4 address on en0 (Ethernet) or en1 (Wi-Fi), if any.
    /// TVReceiverDeviceInfo only exposes the device name, hence getifaddrs here.
    private static func localIPAddress() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var ethernet: String?
        var wifi: String?
        for pointer in sequence(first: interfaces, next: { $0.pointee.ifa_next }) {
            guard let address = pointer.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: pointer.pointee.ifa_name)
            guard name == "en0" || name == "en1" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            if name == "en0" { ethernet = String(cString: host) } else { wifi = String(cString: host) }
        }
        return ethernet ?? wifi
    }
}
