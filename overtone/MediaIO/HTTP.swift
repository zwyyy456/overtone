import Foundation
import Security

struct Credential: Codable, Sendable {
    var username: String
    var secret: String

    func apply(to request: inout URLRequest) {
        let value = Data("\(username):\(secret)".utf8).base64EncodedString()
        request.setValue("Basic \(value)", forHTTPHeaderField: "Authorization")
    }

    static func load(_ id: UUID, space: UUID? = nil) throws -> Self? {
        var query = key(id, space: space)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecItemNotFound: return nil
        case errSecSuccess:
            guard let data = result as? Data else { throw LibraryError.credentials }
            return try JSONDecoder().decode(Self.self, from: data)
        default: throw LibraryError.credentials
        }
    }

    func save(_ id: UUID, space: UUID? = nil) throws {
        let query = Self.key(id, space: space)
        let data = try JSONEncoder().encode(self)
        #if os(iOS)
        let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #else
        let accessibility = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        let values: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: accessibility]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(query.merging(values) { _, value in value } as CFDictionary, nil) == errSecSuccess
            else { throw LibraryError.credentials }
        } else if status != errSecSuccess {
            throw LibraryError.credentials
        }
    }

    private static func key(_ id: UUID, space: UUID?) -> [String: Any] {
        let account = space.map { $0.uuidString + "/" + id.uuidString } ?? id.uuidString
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "tech.hyperseek.overtone.sources",
         kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true]
    }
}

final class HTTPPolicy: NSObject, URLSessionTaskDelegate {
    private let maxRedirects: Int

    init(maxRedirects: Int) { self.maxRedirects = maxRedirects }

    static func session(maxRedirects: Int = 3) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config, delegate: HTTPPolicy(maxRedirects: maxRedirects), delegateQueue: nil)
    }

    static func strongETag(_ value: String?) -> String? {
        guard let value, value.utf8.count >= 2, value.first == "\"", value.last == "\"",
              value.utf8.dropFirst().dropLast().allSatisfy({ $0 == 0x21 || (0x23...0x7e).contains($0) || $0 >= 0x80 })
        else { return nil }
        return value
    }

    static func retryAfter(_ value: String?, default fallback: TimeInterval) -> TimeInterval {
        if let value, let seconds = Int(value), seconds >= 0 { return Double(min(seconds, Int(Int32.max))) }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        if let value, let until = date.date(from: value) { return max(0, until.timeIntervalSinceNow) }
        return fallback
    }

    static func busyDelay(for response: HTTPURLResponse) -> TimeInterval? {
        guard [429, 503].contains(response.statusCode) else { return nil }
        return retryAfter(response.value(forHTTPHeaderField: "Retry-After"), default: 5)
    }

    static func collect(_ body: URLSession.AsyncBytes, limit: Int) async throws -> Data {
        var data = Data()
        for try await byte in body {
            guard data.count < limit else {
                body.task.cancel()
                throw LibraryError.invalidResponse
            }
            data.append(byte)
        }
        return data
    }

    static func isHTTP(_ url: URL) -> Bool {
        ["https", "http"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
            && url.user == nil && url.password == nil
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && (lhs.port ?? (lhs.scheme == "https" ? 443 : 80)) ==
                (rhs.port ?? (rhs.scheme == "https" ? 443 : 80))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let origin = response.url, let target = request.url, Self.isHTTP(target),
              allowRedirect(for: task), origin.scheme != "https" || target.scheme == "https"
        else { return nil }
        if Self.sameOrigin(origin, target) {
            var redirected = task.currentRequest ?? request
            redirected.url = target
            return redirected
        }
        guard request.httpMethod == "GET" else { return nil }
        var redirected = URLRequest(url: target)
        if let serviceType = task.originalRequest?.networkServiceType { redirected.networkServiceType = serviceType }
        redirected.setValue(task.originalRequest?.value(forHTTPHeaderField: "Range"), forHTTPHeaderField: "Range")
        redirected.setValue(task.originalRequest?.value(forHTTPHeaderField: "If-Range"), forHTTPHeaderField: "If-Range")
        redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return redirected
    }
    private func allowRedirect(for task: URLSessionTask) -> Bool {
        let count = Int(task.taskDescription ?? "") ?? 0
        task.taskDescription = String(count + 1)
        return count < maxRedirects
    }
}
