import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import MuxHavenCore

/// The provider-facing automation operations. The Host resolves a private
/// endpoint, keeps it out of the wire, and passes only this typed boundary into
/// the replacement workflow.
protocol OpenCodeAutomationTransport: Sendable {
    func list(directory: String?) async throws -> [OpenCodeAutomationRow]
    func get(_ automationID: String) async throws -> OpenCodeAutomationRow
    func create(_ payload: OpenCodeAutomationCreatePayload) async throws -> OpenCodeAutomationRow
    func pause(_ automationID: String) async throws -> OpenCodeAutomationRow
    func resume(_ automationID: String) async throws -> OpenCodeAutomationRow
    func delete(_ automationID: String) async throws
    func scopedGate(directory: String) async throws -> OpenCodeAutomationScopedGate
}

struct OpenCodeAutomationScopedGate: Equatable, Sendable {
    let automationsEnabled: Bool
    let commandAvailable: Bool?
}

struct OpenCodeAutomationCreatePayload: Equatable, Sendable {
    let creator: HarnessSessionID?
    let directory: String?
    let draft: OpenCodeAutomationDraft

    init(creator: HarnessSessionID?, directory: String?, draft: OpenCodeAutomationDraft) {
        self.creator = creator
        self.directory = directory
        self.draft = draft
    }
}

/// A failed mutation past the dispatch boundary is ambiguous. A failed read is
/// never uncertain because it has no provider effect.
enum OpenCodeAutomationTransportError: Error, Equatable, Sendable {
    case refused(OpenCodeAutomationFailure)
    case uncertain(OpenCodeAutomationUncertainty)

    var failure: OpenCodeAutomationFailure? {
        if case .refused(let failure) = self { return failure }
        return nil
    }

    var uncertainty: OpenCodeAutomationUncertainty? {
        if case .uncertain(let uncertainty) = self { return uncertainty }
        return nil
    }
}

/// One authenticated, escaped, no-redirect v2.4 automation client. No request or
/// response logs the endpoint password, and no provider error is promoted into a
/// success.
struct OpenCodeAutomationHTTPClient: OpenCodeAutomationTransport {
    static let canonicalDisabledMessage =
        "Automations are disabled. Set automations to true in config to enable them."
    static let maximumResponseBytes = 4 * 1_048_576
    static let maximumRequestBytes = 1_048_576

    private let endpoint: OpenCodeServiceEndpoint
    private let session: URLSession
    private let timeout: TimeInterval

    init(endpoint: OpenCodeServiceEndpoint, session: URLSession, timeout: TimeInterval = 8) {
        self.endpoint = endpoint
        self.session = session
        self.timeout = timeout
    }

    func list(directory: String?) async throws -> [OpenCodeAutomationRow] {
        var query: [(String, String)] = []
        if let directory { query.append(("directory", directory)) }
        let data = try await read(path: ["api", "experimental", "automation"], query: query)
        do {
            let page = try JSONDecoder().decode(WireData<[WireAutomationInfo]>.self, from: data)
            return try page.data.map { try $0.row }
        } catch let error as OpenCodeAutomationTransportError {
            throw error
        } catch {
            throw OpenCodeAutomationTransportError.refused(.invalidResponse)
        }
    }

    func get(_ automationID: String) async throws -> OpenCodeAutomationRow {
        let data = try await read(path: ["api", "experimental", "automation", automationID])
        return try decodeRow(data)
    }

    func create(_ payload: OpenCodeAutomationCreatePayload) async throws -> OpenCodeAutomationRow {
        // Provider authorization cannot turn a fixed shell command into an
        // unattended prompt, and its interactive permission path is not reachable
        // from this HTTP surface. Refuse before any request; authoring a shell
        // automation belongs to the local `/automation` flow.
        if case .shell = payload.draft.action {
            throw OpenCodeAutomationTransportError.refused(.unsupportedAuthoring(.shellAction))
        }
        if case .event = payload.draft.trigger {
            throw OpenCodeAutomationTransportError.refused(.unsupportedAuthoring(.eventWatch))
        }
        let trimmedName = payload.draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw OpenCodeAutomationTransportError.refused(.unsupportedAuthoring(.invalidName))
        }
        if let directory = payload.directory {
            guard directory.hasPrefix("/"), !directory.utf8.contains(0),
                  directory.utf8.count <= 8_192 else {
                throw OpenCodeAutomationTransportError.refused(.unsupportedAuthoring(.invalidDirectory))
            }
        }
        let body: Data
        do {
            let draft = payload.draft
            let expires = draft.expiresAt.map { Self.instant($0) }
            body = try JSONEncoder().encode(WireCreateBody(
                sessionID: payload.creator?.rawValue,
                directory: payload.directory,
                name: draft.name,
                trigger: draft.trigger,
                action: draft.action,
                expires: expires))
        } catch {
            throw OpenCodeAutomationTransportError.refused(.invalidRequest("The automation form could not be encoded"))
        }
        guard body.count <= Self.maximumRequestBytes else {
            throw OpenCodeAutomationTransportError.refused(.invalidRequest("The automation form is too large"))
        }
        let data = try await mutate(path: ["api", "experimental", "automation"], method: "POST", body: body)
        return try decodeMutationRow(data)
    }

    func pause(_ automationID: String) async throws -> OpenCodeAutomationRow {
        try await mutationRow(automationID, action: "pause")
    }

    func resume(_ automationID: String) async throws -> OpenCodeAutomationRow {
        try await mutationRow(automationID, action: "resume")
    }

    func delete(_ automationID: String) async throws {
        let (data, status) = try await perform(
            path: ["api", "experimental", "automation", automationID],
            method: "DELETE",
            mutation: true)
        guard status == 204, data.isEmpty else {
            throw OpenCodeAutomationTransportError.uncertain(.invalidResponse)
        }
    }

    func scopedGate(directory: String) async throws -> OpenCodeAutomationScopedGate {
        let config = try await read(
            path: ["api", "config"],
            query: [("location[directory]", directory)])
        let enabled: Bool
        do {
            let entries = try JSONDecoder().decode([WireConfigEntry].self, from: config)
            // Config entries are lowest to highest precedence; only a document
            // that explicitly carries `automations` participates. The last one wins.
            var value: Bool?
            for entry in entries where entry.type == "document" {
                if let automations = entry.info?.automations { value = automations }
            }
            enabled = value ?? true
        } catch {
            throw OpenCodeAutomationTransportError.refused(.invalidResponse)
        }
        // `/api/command` decides whether the saved-folder shortcut can offer the
        // unsent `/automation` draft. It is advisory: a failure leaves it nil
        // rather than claiming the command is absent.
        var commandAvailable: Bool?
        do {
            let command = try await read(
                path: ["api", "command"],
                query: [("location[directory]", directory)])
            if let page = try? JSONDecoder().decode(WireCommandPage.self, from: command) {
                commandAvailable = page.data.contains { $0.name == "automation" }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The command list is advisory; config still supplies the disabled
            // gate. Do not turn this into a false "command absent".
            commandAvailable = nil
        }
        return OpenCodeAutomationScopedGate(automationsEnabled: enabled,
                                            commandAvailable: commandAvailable)
    }

    private func mutationRow(_ automationID: String, action: String) async throws -> OpenCodeAutomationRow {
        // The pinned pause/resume routes declare no request payload; an empty
        // JSON object is not part of the contract.
        let data = try await mutate(
            path: ["api", "experimental", "automation", automationID, action],
            method: "POST",
            body: nil)
        return try decodeMutationRow(data)
    }

    private func decodeMutationRow(_ data: Data) throws -> OpenCodeAutomationRow {
        do {
            return try JSONDecoder().decode(WireData<WireAutomationInfo>.self, from: data).data.row
        } catch {
            // The mutation was accepted at the HTTP boundary but did not return a
            // usable row. Never report that as a definite refusal or a success.
            throw OpenCodeAutomationTransportError.uncertain(.invalidResponse)
        }
    }

    private func decodeRow(_ data: Data) throws -> OpenCodeAutomationRow {
        do {
            return try JSONDecoder().decode(WireData<WireAutomationInfo>.self, from: data).data.row
        } catch {
            throw OpenCodeAutomationTransportError.refused(.invalidResponse)
        }
    }

    private func read(path: [String], method: String = "GET",
                      query: [(String, String)] = []) async throws -> Data {
        try await perform(path: path, method: method, query: query, mutation: false).0
    }

    private func mutate(path: [String], method: String, body: Data?) async throws -> Data {
        try await perform(path: path, method: method, body: body, mutation: true).0
    }

    private func perform(path: [String], method: String = "GET",
                         query: [(String, String)] = [], body: Data? = nil,
                         mutation: Bool) async throws -> (Data, Int) {
        let request: URLRequest
        do {
            request = try makeRequest(path: path, method: method, query: query, body: body)
        } catch {
            throw OpenCodeAutomationTransportError.refused(.invalidRequest("The automation request is invalid"))
        }
        do {
            let (data, response) = try await session.data(for: request, delegate: NoOpenCodeRedirects())
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw OpenCodeAutomationTransportError.refused(.invalidResponse)
            }
            if (200..<300).contains(http.statusCode) {
                guard data.count <= Self.maximumResponseBytes else {
                    throw mutation
                        ? OpenCodeAutomationTransportError.uncertain(.invalidResponse)
                        : OpenCodeAutomationTransportError.refused(.invalidResponse)
                }
                return (data, http.statusCode)
            }
            let failure = Self.failure(status: http.statusCode, data: data)
            if (400..<500).contains(http.statusCode) {
                throw OpenCodeAutomationTransportError.refused(failure)
            }
            // A redirect is not followed and a 5xx may follow a committed write.
            throw mutation
                ? OpenCodeAutomationTransportError.uncertain(.outcomeUnknown)
                : OpenCodeAutomationTransportError.refused(failure)
        } catch let error as OpenCodeAutomationTransportError {
            throw error
        } catch is CancellationError {
            throw mutation
                ? OpenCodeAutomationTransportError.uncertain(.outcomeUnknown)
                : OpenCodeAutomationTransportError.refused(.cancelled)
        } catch {
            throw mutation
                ? OpenCodeAutomationTransportError.uncertain(.outcomeUnknown)
                : OpenCodeAutomationTransportError.refused(.unavailable)
        }
    }

    private static func failure(status: Int, data: Data) -> OpenCodeAutomationFailure {
        let body = try? JSONDecoder().decode(WireErrorBody.self, from: data)
        let message = body?.message.map { String($0.prefix(2_048)) }
        if status == 403, message == canonicalDisabledMessage { return .disabled }
        switch status {
        case 400: return .invalidRequest(message ?? "")
        case 401: return .unauthorized
        case 403: return .forbidden(message ?? "")
        case 404:
            return body?._tag == "AutomationNotFoundError" ? .notFound : .notFound
        default: return .httpStatus(status)
        }
    }

    private static func instant(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private func makeRequest(path: [String], method: String,
                             query: [(String, String)], body: Data?) throws -> URLRequest {
        guard var components = URLComponents(url: endpoint.url, resolvingAgainstBaseURL: false) else {
            throw OpenCodeAutomationTransportError.refused(.invalidResponse)
        }
        components.percentEncodedPath = "/" + path.map(Self.percentEncode).joined(separator: "/")
        components.percentEncodedQuery = query.isEmpty
            ? nil
            : query.map { "\(Self.percentEncode($0.0))=\(Self.percentEncode($0.1))" }.joined(separator: "&")
        guard let url = components.url else {
            throw OpenCodeAutomationTransportError.refused(.invalidResponse)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue(
            "Basic " + Data(("opencode:" + endpoint.password).utf8).base64EncodedString(),
            forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    private static func percentEncode(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                result.append(Character(UnicodeScalar(byte)))
            default:
                result += String(format: "%%%02X", Int(byte))
            }
        }
        return result
    }
}

// MARK: - Provider wire shapes

private struct WireData<Value: Decodable>: Decodable {
    let data: Value
}

private struct WireCreateBody: Encodable {
    let sessionID: String?
    let directory: String?
    let name: String
    let trigger: OpenCodeAutomationTrigger
    let action: OpenCodeAutomationActionInput
    let expires: String?
}

private struct WireTime: Decodable {
    let created: Double
    let updated: Double
}

private struct WireAutomationInfo: Decodable {
    let id: String
    let name: String
    let projectID: String
    let sessionID: String?
    let directory: String
    let trigger: OpenCodeAutomationTrigger
    let tz: String
    let action: OpenCodeAutomationAction
    let expires: Double?
    let status: OpenCodeAutomationStatus
    let nextDueAt: Double?
    let runCount: Int
    let lastRunAt: Double?
    let lastOutcome: OpenCodeAutomationOutcome?
    let lastOutput: String?
    let time: WireTime

    var row: OpenCodeAutomationRow {
        get throws {
            guard Self.validID(id), !name.isEmpty, !projectID.isEmpty,
                  runCount >= 0, !tz.isEmpty else {
                throw OpenCodeAutomationTransportError.refused(.invalidResponse)
            }
            let creator: HarnessSessionID?
            if let sessionID {
                guard Self.validSessionID(sessionID) else {
                    throw OpenCodeAutomationTransportError.refused(.invalidResponse)
                }
                creator = HarnessSessionID(sessionID)
            } else {
                creator = nil
            }
            let expiresAt = try Self.millis(expires)
            let nextDueAt = try Self.millis(nextDueAt)
            let lastRunAt = try Self.millis(lastRunAt)
            let createdAt = try Self.millis(time.created) ?? Date(timeIntervalSince1970: 0)
            let updatedAt = try Self.millis(time.updated) ?? Date(timeIntervalSince1970: 0)
            return OpenCodeAutomationRow(
                automationID: id,
                name: name,
                projectID: projectID,
                creator: creator,
                directory: directory,
                trigger: trigger,
                timeZone: tz,
                action: action,
                expiresAt: expiresAt,
                status: status,
                nextDueAt: nextDueAt,
                runCount: runCount,
                lastRunAt: lastRunAt,
                lastOutcome: lastOutcome,
                lastOutput: lastOutput,
                createdAt: createdAt,
                updatedAt: updatedAt)
        }
    }

    private static func validID(_ id: String) -> Bool {
        id.hasPrefix("aut_") && id.utf8.count <= 512 && !id.contains("/") && !id.utf8.contains(0)
    }

    private static func validSessionID(_ id: String) -> Bool {
        id.hasPrefix("ses_") && id.utf8.count <= 512 && !id.contains("/") && !id.utf8.contains(0)
    }

    private static func millis(_ value: Double?) throws -> Date? {
        guard let value else { return nil }
        guard value.isFinite, value >= 0, value <= 253_402_300_799_000 else {
            throw OpenCodeAutomationTransportError.refused(.invalidResponse)
        }
        return Date(timeIntervalSince1970: value / 1_000)
    }
}

private struct WireErrorBody: Decodable {
    let _tag: String
    let message: String?
    let automationID: String?
}

private struct WireConfigEntry: Decodable {
    let type: String
    let info: WireConfigInfo?
}

private struct WireConfigInfo: Decodable {
    let automations: Bool?
}

private struct WireCommandPage: Decodable {
    let data: [WireCommandInfo]
}

private struct WireCommandInfo: Decodable {
    let name: String
}
