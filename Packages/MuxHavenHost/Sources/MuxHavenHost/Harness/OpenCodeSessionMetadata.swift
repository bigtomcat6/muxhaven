import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore

/// Identity-only response from the same loopback v1 server; never reads message history.
struct OpenCodeSessionMetadata: Sendable {
    enum Error: Swift.Error { case invalid }
    let isRoot: Bool

    static func load(_ id: HarnessSessionID, port: Int, session: URLSession, directory: String?) async throws -> Self {
        guard let directory, directory.hasPrefix("/"), !directory.utf8.contains(0),
              directory.utf8.count <= 8192,
              OpenCodeSessionIdentifier.isValid(id.rawValue) else { throw Error.invalid }
        #if !canImport(FoundationNetworking)
        let url = URL(string: "http://127.0.0.1:\(port)/session/\(id.rawValue)")!
        return try await withThrowingTaskGroup(of: Self.self) { group in
            group.addTask {
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (bytes, response) = try await session.bytes(for: request, delegate: NoOpenCodeRedirects())
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.url == url, http.mimeType == "application/json",
                      http.expectedContentLength <= 262_144 else { throw Error.invalid }
                var data = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    guard data.count < 262_144 else { throw Error.invalid }
                    data.append(byte)
                }
                try Task.checkCancellation()
                return try decode(data, id: id, directory: directory)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw Error.invalid
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw Error.invalid }
            return result
        }
        #else
        throw Error.invalid
        #endif
    }

    private static func decode(_ data: Data, id: HarnessSessionID, directory: String) throws -> Self {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["id"] as? String == id.rawValue,
              ["slug", "projectID", "title", "version"].allSatisfy({ object[$0] is String }),
              let path = object["directory"] as? String, path.hasPrefix("/"),
              !path.utf8.contains(0), path.utf8.count <= 8192,
              let time = object["time"] as? [String: Any], ["created", "updated"].allSatisfy({ key in
                  guard let value = time[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return false }
                  return value.doubleValue.isFinite && value.doubleValue >= 0
              }) else { throw Error.invalid }
        func canonical(_ value: String) -> URL { URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath() }
        guard canonical(path) == canonical(directory) else { throw Error.invalid }
        if let parent = object["parentID"] {
            guard let parent = parent as? String, parent.hasPrefix("ses"), validHarnessID(parent), parent != id.rawValue else { throw Error.invalid }
            return Self(isRoot: false)
        }
        return Self(isRoot: true)
    }
}

final class NoOpenCodeRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
