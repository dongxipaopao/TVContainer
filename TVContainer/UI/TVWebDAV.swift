import Foundation
import Security

/// One saved WebDAV server for the Install tab: address, username and an
/// optional starting folder in preferences; the password lives only in the
/// Keychain (see TVWebDAVSecrets). Nothing here runs until the user saves a
/// server and connects, and the client only ever talks to that one address.
struct TVWebDAVConfig: Equatable {
    /// Normalized server address: `scheme://host[:port][/base path]`, no trailing slash.
    var server: String
    var username: String
    /// Starting folder as typed (a URL path such as "/dav/apps"); empty means
    /// the server address's own path.
    var folder: String
    /// Trust this server's self-signed certificate (HTTPS only, this host only).
    var allowInsecure = false

    private static let serverKey = "TVWebDAV.server"
    private static let usernameKey = "TVWebDAV.username"
    private static let folderKey = "TVWebDAV.folder"
    private static let allowInsecureKey = "TVWebDAV.allowInsecure"

    static func load() -> TVWebDAVConfig? {
        let defaults = UserDefaults.standard
        guard let server = defaults.string(forKey: serverKey), !server.isEmpty else { return nil }
        return TVWebDAVConfig(server: server,
                              username: defaults.string(forKey: usernameKey) ?? "",
                              folder: defaults.string(forKey: folderKey) ?? "",
                              allowInsecure: defaults.bool(forKey: allowInsecureKey))
    }

    func save() {
        let defaults = UserDefaults.standard
        defaults.set(server, forKey: Self.serverKey)
        defaults.set(username, forKey: Self.usernameKey)
        defaults.set(folder, forKey: Self.folderKey)
        defaults.set(allowInsecure, forKey: Self.allowInsecureKey)
    }

    var isComplete: Bool {
        Self.normalizedServer(server) != nil &&
            !username.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var host: String { URLComponents(string: server)?.host ?? "" }

    /// The folder browsing starts in: the configured folder when one was
    /// given, otherwise the server address's own path.
    var rootPath: String {
        let trimmed = folder.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return Self.normalizedPath(trimmed) }
        return Self.normalizedPath(URLComponents(string: server)?.path ?? "")
    }

    /// The full URL of an absolute (decoded) path on this server: the
    /// server's scheme, host and port with the path replaced.
    func url(forPath path: String) -> URL? {
        guard var components = URLComponents(string: server),
              components.scheme != nil, components.host != nil else { return nil }
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let origin = components.string else { return nil }
        return URL(string: origin + Self.encodedPath(Self.normalizedPath(path)))
    }

    /// A typed address as a storable server URL, or nil when it is not a
    /// plain HTTP(S) address with a host: an "http://" is assumed when the
    /// scheme is missing, embedded credentials, queries and fragments are
    /// rejected, and the trailing slash is dropped.
    static func normalizedServer(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        var rebuilt = URLComponents()
        rebuilt.scheme = scheme
        rebuilt.host = host
        rebuilt.port = components.port
        let path = normalizedPath(components.path)
        rebuilt.path = path == "/" ? "" : path
        return rebuilt.string
    }

    /// "/dav/Apps" from "/dav/Apps/", "/" from "" — an absolute path, no
    /// trailing slash but the root's.
    static func normalizedPath(_ path: String) -> String {
        var result = path.trimmingCharacters(in: .whitespaces)
        if result.isEmpty { return "/" }
        if !result.hasPrefix("/") { result = "/" + result }
        while result.count > 1, result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// Percent-encode a decoded path segment by segment, so a name the
    /// server decoded for the listing is the name asked for (RFC 3986
    /// `pchar`: a space, a `#`, the brackets of a title are all encoded).
    static func encodedPath(_ decoded: String) -> String {
        let segmentAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@")
        return decoded.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? String($0) }
            .joined(separator: "/")
    }
}

/// The WebDAV password, in the Keychain only: never in preferences, never in
/// a log. Written the way TVReceiverKeychain writes (update, then add).
enum TVWebDAVSecrets {
    private static let service = "com.hubzzzgr.tvcontainer.webdav"
    private static let account = "password"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func password() -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Stores the password (an empty value deletes it). False when the
    /// Keychain refused the write, so the caller can say so instead of
    /// silently keeping an old password.
    @discardableResult
    static func setPassword(_ value: String) -> Bool {
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item.merge(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        return status == errSecSuccess
    }
}

/// One row of a folder listing: a subfolder, or an installable file.
struct TVWebDAVEntry: Identifiable, Equatable {
    /// Display name (the last path component, decoded).
    let name: String
    /// Decoded absolute path on the server.
    let path: String
    let isDirectory: Bool
    /// Content length for files; 0 when the server did not say.
    let size: Int64
    var id: String { path }
}

/// A minimal WebDAV client: PROPFIND folder listings and downloads through
/// TVDownload. Basic auth is sent preemptively; a self-signed certificate is
/// trusted only for the configured host and only when the config allows it.
struct TVWebDAVClient {
    let config: TVWebDAVConfig
    let password: String

    private var authorization: String {
        "Basic " + Data("\(config.username):\(password)".utf8).base64EncodedString()
    }

    private func request(forPath path: String, method: String) -> URLRequest? {
        guard let url = config.url(forPath: path) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    /// Lists one folder (PROPFIND, Depth: 1): subfolders and .ipa/.zip files
    /// only, folders first, each group sorted by name. The folder itself and
    /// hidden entries are excluded.
    func list(_ path: String) async throws -> [TVWebDAVEntry] {
        let target = TVWebDAVConfig.normalizedPath(path)
        guard var request = request(forPath: target, method: "PROPFIND") else {
            throw TVFailure("The WebDAV server address is not valid.")
        }
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"<?xml version="1.0" encoding="utf-8" ?><propfind xmlns="DAV:"><prop><resourcetype/><getcontentlength/></prop></propfind>"#.utf8)
        let runner = TVWebDAVRequestRunner(allowInsecure: config.allowInsecure, expectedHost: config.host)
        let (status, data) = try await runner.run(request)
        if status == 401 || status == 403 {
            throw TVFailure("The WebDAV server refused the username or password.")
        }
        if status == 404 {
            throw TVFailure("The folder was not found on the WebDAV server: \(target)")
        }
        guard status == 207 else {
            if status > 0 { throw TVFailure("The WebDAV server answered \(status).") }
            throw TVFailure("The WebDAV server did not answer.")
        }
        let parser = TVMultistatusParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.shouldProcessNamespaces = false
        xml.shouldReportNamespacePrefixes = false
        // A valid answer holds at least one response (the folder itself):
        // none at all is not a multistatus document.
        guard xml.parse(), !parser.responses.isEmpty else {
            throw TVFailure("The WebDAV server's answer could not be read.")
        }
        var entries: [TVWebDAVEntry] = []
        for raw in parser.responses {
            guard let entryPath = Self.path(forHref: raw.href, requestedPath: target) else { continue }
            if TVWebDAVConfig.normalizedPath(entryPath) == target { continue }
            let name = (entryPath as NSString).lastPathComponent
            guard !name.isEmpty, !name.hasPrefix(".") else { continue }
            if raw.isDirectory {
                entries.append(TVWebDAVEntry(name: name, path: entryPath, isDirectory: true, size: 0))
            } else {
                let ext = (name as NSString).pathExtension.lowercased()
                guard ext == "ipa" || ext == "zip" else { continue }
                entries.append(TVWebDAVEntry(name: name, path: entryPath, isDirectory: false, size: raw.size))
            }
            if entries.count > 16_384 { throw TVFailure("The folder listing is too long.") }
        }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Downloads one file through TVDownload with this client's credentials:
    /// streamed to a temporary file, never held in memory. The returned file
    /// is the caller's to delete.
    func download(_ entry: TVWebDAVEntry, limit: Int64,
                  progress: @escaping @Sendable (TVDownloadProgress) -> Void) async throws -> URL {
        guard let url = config.url(forPath: entry.path) else {
            throw TVFailure("The WebDAV server address is not valid.")
        }
        let authorization = authorization
        return try await TVDownload.fetch(url, limit: limit, configureRequest: { request in
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }, insecureHost: config.allowInsecure ? config.host : nil, progress: progress)
    }

    /// A response's href as a decoded absolute path: a full URL loses its
    /// origin, a relative href is read under the folder that was asked.
    private static func path(forHref href: String, requestedPath: String) -> String? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var raw = trimmed
        if let components = URLComponents(string: trimmed), components.scheme != nil, components.host != nil {
            raw = components.percentEncodedPath
        } else if !trimmed.hasPrefix("/") {
            raw = (requestedPath == "/" ? "" : requestedPath) + "/" + trimmed
        }
        return raw.removingPercentEncoding ?? raw
    }
}

/// Runs one PROPFIND request to completion: accumulates the body with a
/// size cap and makes the self-signed trust decision for the configured
/// host. One instance per request; callbacks arrive on the session's own
/// serial delegate queue.
private final class TVWebDAVRequestRunner: NSObject, URLSessionDataDelegate {
    private let allowInsecure: Bool
    private let expectedHost: String
    private let maxBodyBytes = 64 << 20
    private var continuation: CheckedContinuation<(status: Int, data: Data), Error>?
    private var session: URLSession?
    private var status = 0
    private var body = Data()
    private var overflow = false

    init(allowInsecure: Bool, expectedHost: String) {
        self.allowInsecure = allowInsecure
        self.expectedHost = expectedHost
        super.init()
    }

    func run(_ request: URLRequest) async throws -> (status: Int, data: Data) {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 300
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            self.session = session
            session.dataTask(with: request).resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if body.count + data.count > maxBodyBytes {
            overflow = true
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        self.session = nil
        if overflow {
            continuation?.resume(throwing: TVFailure("The WebDAV server's answer was too large."))
        } else if let error {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume(returning: (status: status, data: body))
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // A self-signed certificate is trusted for the configured host only,
        // and only when the user turned the toggle on for this server.
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              allowInsecure, challenge.protectionSpace.host == expectedHost,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

/// Reads a `207 Multi-Status` body. Element names are matched by their local
/// part (servers prefix `DAV:` as `d`, `D`, or not at all); an entry is kept
/// when one of its propstats answered 200, or when no status was said at
/// all, and dropped when the response itself carries an error status.
private final class TVMultistatusParser: NSObject, XMLParserDelegate {
    struct Response {
        var href = ""
        var isDirectory = false
        var size: Int64 = 0
    }

    private struct Raw {
        var href = ""
        var isDirectory = false
        var size: Int64 = 0
        var sawOK = false
        var sawPropStatus = false
        var responseFailed = false
    }

    private(set) var responses: [Response] = []
    private var current: Raw?
    private var stack: [String] = []
    private var text = ""

    private func localName(_ name: String) -> String { name.components(separatedBy: ":").last ?? name }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        stack.append(name)
        text = ""
        if name == "response" { current = Raw() }
        if name == "collection", stack.contains("resourcetype") { current?.isDirectory = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = localName(elementName)
        defer {
            if !stack.isEmpty { stack.removeLast() }
            text = ""
        }
        guard var entry = current else { return }
        switch name {
        case "href":
            if entry.href.isEmpty { entry.href = text.trimmingCharacters(in: .whitespacesAndNewlines) }
        case "getcontentlength":
            entry.size = Int64(text.trimmingCharacters(in: .whitespaces)) ?? entry.size
        case "status":
            if stack.contains("propstat") {
                entry.sawPropStatus = true
                if text.contains(" 200 ") || text.hasSuffix(" 200") { entry.sawOK = true }
            } else if stack.dropLast().last == "response" {
                if !(text.contains(" 200 ") || text.hasSuffix(" 200")) { entry.responseFailed = true }
            }
        case "response":
            if !entry.href.isEmpty, !entry.responseFailed, entry.sawOK || !entry.sawPropStatus {
                responses.append(Response(href: entry.href, isDirectory: entry.isDirectory, size: entry.size))
            }
            current = nil
            return
        default:
            break
        }
        current = entry
    }
}
