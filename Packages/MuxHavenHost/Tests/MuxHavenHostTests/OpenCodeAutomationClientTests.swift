#if !canImport(FoundationNetworking)
import Foundation
import Testing
import MuxHavenCore
@testable import MuxHavenHost

@Suite("OpenCode automation HTTP client", .serialized)
struct OpenCodeAutomationClientTests {
    @Test func listUsesBareDirectoryFilterAuthenticationAndPinnedFields() async throws {
        let port = 13601
        let requests = LockedAutomationRequests()
        AutomationURLProtocol.handler = { request in
            requests.append(request)
            return (200, Data("""
            {"data":[{
              "id":"aut_01","name":"Build check","projectID":"prj_1","sessionID":"ses_creator",
              "directory":"/work/café + tea","trigger":{"type":"every","every":"90 seconds","tz":"UTC"},
              "tz":"UTC","action":{"type":"prompt","prompt":"Review","to":{"session":"ses_target"}},
              "expires":1767225600000,"status":"active","nextDueAt":1767225600000,"runCount":2,
              "lastRunAt":1767225600000,"lastOutcome":"late","lastOutput":"Exit code: 0\\nok",
              "time":{"created":1767225600000,"updated":1767225600000}
            }]}
            """.utf8))
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port, password: "secret + 界")
        defer { session.invalidateAndCancel() }

        let rows = try await client.list(directory: "/work/café + tea")
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.automationID == "aut_01")
        #expect(row.creator == HarnessSessionID("ses_creator"))
        #expect(row.recipient == HarnessSessionID("ses_target"))
        #expect(row.trigger == .every(every: "90 seconds", timeZone: "UTC"))
        #expect(row.lastOutcome == .late)
        #expect(row.createdAt == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(row.shellOutput == nil)

        let request = try #require(requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/api/experimental/automation")
        #expect(formValue("directory", in: request.url) == "/work/café + tea")
        #expect(request.value(forHTTPHeaderField: "Authorization")
                == "Basic " + Data("opencode:secret + 界".utf8).base64EncodedString())
        #expect(!(request.url?.absoluteString.contains("secret") ?? true))
    }

    @Test func listGlobalOmitsDirectoryQuery() async throws {
        let port = 13602
        let requests = LockedAutomationRequests()
        AutomationURLProtocol.handler = { request in
            requests.append(request)
            return (200, Data(#"{"data":[]}"#.utf8))
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        #expect(try await client.list(directory: nil).isEmpty)
        let request = try #require(requests.first)
        #expect(request.url?.query == nil)
    }

    @Test func itemUsesEscapedPathAndUnknownProviderValuesStayTyped() async throws {
        let port = 13603
        let requests = LockedAutomationRequests()
        AutomationURLProtocol.handler = { request in
            requests.append(request)
            return (200, Data("""
            {"data":{
              "id":"aut_future","name":"Future","projectID":"prj_1","directory":"/work",
              "trigger":{"type":"future"},
              "tz":"UTC","action":{"type":"future","payload":"ignored"},
              "status":"future","runCount":0,
              "time":{"created":1767225600000,"updated":1767225600000}
            }}
            """.utf8))
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        let row = try await client.get("aut_future/id")
        #expect(row.trigger == .unknown(type: "future"))
        #expect(row.action == .unknown(type: "future"))
        #expect(row.status == .unknown("future"))
        #expect(row.lastOutcome == nil)
        let request = try #require(requests.first)
        #expect(request.url?.absoluteString.contains("/api/experimental/automation/aut_future%2Fid") == true)
    }

    @Test func createEncodesOnlyThePinnedCreateShape() async throws {
        let port = 13604
        let requests = LockedAutomationRequests()
        AutomationURLProtocol.handler = { request in
            requests.append(request)
            return (200, Data("""
            {"data":{
              "id":"aut_new","name":"Build","projectID":"prj_1","sessionID":"ses_creator",
              "directory":"/work","trigger":{"type":"cron","cron":"0 9 * * 1-5","tz":"UTC"},
              "tz":"UTC","action":{"type":"shell","command":"make test"},"status":"active",
              "runCount":0,"time":{"created":1767225600000,"updated":1767225600000}
            }}
            """.utf8))
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        let draft = OpenCodeAutomationDraft(
            name: "Build",
            trigger: .cron(cron: "0 9 * * 1-5", timeZone: "UTC"),
            action: .prompt(text: "Review", target: .session(HarnessSessionID("ses_target"))),
            expiresAt: Date(timeIntervalSince1970: 1_767_225_600))
        let row = try await client.create(.init(creator: HarnessSessionID("ses_creator"),
                                                directory: "/work", draft: draft))
        #expect(row.automationID == "aut_new")
        let request = try #require(requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/api/experimental/automation")
        let bodyData = try #require(requestBody(request))
        let body = try #require(
            try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(Set(body.keys) == ["sessionID", "directory", "name", "trigger", "action", "expires"])
        #expect(body["sessionID"] as? String == "ses_creator")
        #expect(body["directory"] as? String == "/work")
        #expect(body["name"] as? String == "Build")
        #expect(body["expires"] as? String == "2026-01-01T00:00:00.000Z")
        let trigger = try #require(body["trigger"] as? [String: Any])
        #expect(trigger["type"] as? String == "cron")
        #expect(trigger["cron"] as? String == "0 9 * * 1-5")
        let action = try #require(body["action"] as? [String: Any])
        #expect(action["type"] as? String == "prompt")
        #expect(action["prompt"] as? String == "Review")
        #expect((action["to"] as? [String: Any])?["session"] as? String == "ses_target")
    }

    @Test func directShellAndEventAuthoringIsRefusedBeforeNetwork() async throws {
        let port = 13612
        let requests = LockedAutomationRequests()
        AutomationURLProtocol.handler = { request in
            requests.append(request)
            return (500, Data())
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        let shell = OpenCodeAutomationDraft(
            name: "Shell", trigger: .every(every: "1 minute", timeZone: nil),
            action: .shell(command: "true"))
        do {
            _ = try await client.create(.init(creator: nil, directory: "/work", draft: shell))
            Issue.record("direct shell authoring reached the provider")
        } catch let error as OpenCodeAutomationTransportError {
            #expect(error == .refused(.unsupportedAuthoring(.shellAction)))
        }
        let event = OpenCodeAutomationDraft(
            name: "Event", trigger: .event(server: "mcp", event: "push", arguments: nil),
            action: .prompt(text: "Review", target: nil))
        do {
            _ = try await client.create(.init(creator: nil, directory: "/work", draft: event))
            Issue.record("direct event authoring reached the provider")
        } catch let error as OpenCodeAutomationTransportError {
            #expect(error == .refused(.unsupportedAuthoring(.eventWatch)))
        }
        #expect(requests.count == 0)
    }

    @Test func pauseResumeDeleteMatchThePinnedRoutesAndDeleteRequires204() async throws {
        let port = 13605
        let requests = LockedAutomationRequests()
        AutomationURLProtocol.handler = { request in
            requests.append(request)
            if request.httpMethod == "DELETE" { return (204, Data()) }
            return (200, Data("""
            {"data":{
              "id":"aut_1","name":"A","projectID":"prj_1","directory":"/work",
              "trigger":{"type":"every","every":"1 minute"},"tz":"UTC",
              "action":{"type":"shell","command":"true"},"status":"paused","runCount":0,
              "time":{"created":1,"updated":1}
            }}
            """.utf8))
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        _ = try await client.pause("aut_1")
        _ = try await client.resume("aut_1")
        try await client.delete("aut_1")
        #expect(requests.map(\.httpMethod) == ["POST", "POST", "DELETE"])
        #expect(requests.map { $0.url?.path } == [
            "/api/experimental/automation/aut_1/pause",
            "/api/experimental/automation/aut_1/resume",
            "/api/experimental/automation/aut_1",
        ])
        #expect(requests[0].url?.query == nil)
        #expect(requests[1].url?.query == nil)
        #expect(requests[0].value(forHTTPHeaderField: "Content-Type") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "Content-Type") == nil)
        #expect(requestBody(requests[0]) == nil)
        #expect(requestBody(requests[1]) == nil)
    }

    @Test func delete200IsAmbiguousBut204IsConfirmed() async throws {
        let port = 13606
        AutomationURLProtocol.handler = { _ in (200, Data("{}".utf8)) }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        do {
            try await client.delete("aut_1")
            Issue.record("a non-204 delete response was reported as confirmed")
        } catch let error as OpenCodeAutomationTransportError {
            #expect(error == .uncertain(.invalidResponse))
        }
    }

    @Test func disabledAndPermissionRefusalsRemainDistinct() async throws {
        let port = 13607
        let replies = LockedAutomationReplies([
            (403, Data("""
            {"_tag":"ForbiddenError","message":"Automations are disabled. Set automations to true in config to enable them."}
            """.utf8)),
            (403, Data(#"{"_tag":"ForbiddenError","message":"Permission denied by policy"}"#.utf8)),
            (400, Data(#"{"_tag":"InvalidRequestError","message":"Invalid time: past","kind":"automation"}"#.utf8)),
            (404, Data(#"{"_tag":"AutomationNotFoundError","automationID":"aut_1","message":"missing"}"#.utf8)),
        ])
        AutomationURLProtocol.handler = { _ in replies.next() }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        await expectFailure(.disabled) { _ = try await client.get("aut_1") }
        await expectFailure(.forbidden("Permission denied by policy")) { _ = try await client.get("aut_1") }
        await expectFailure(.invalidRequest("Invalid time: past")) { _ = try await client.get("aut_1") }
        await expectFailure(.notFound) { _ = try await client.get("aut_1") }
    }

    @Test func scopedGateUsesConfigPrecedenceAndLocationEncoding() async throws {
        let port = 13608
        let requests = LockedAutomationRequests()
        AutomationURLProtocol.handler = { request in
            requests.append(request)
            switch request.url?.path {
            case "/api/config":
                return (200, Data("""
                [
                  {"type":"document","path":"/global.json","info":{"automations":true}},
                  {"type":"directory","path":"/work"},
                  {"type":"document","path":"/work/opencode.json","info":{"automations":false}}
                ]
                """.utf8))
            case "/api/command":
                return (200, Data(#"{"location":{"directory":"/work"},"data":[{"name":"automation"}]}"#.utf8))
            default:
                return (500, Data())
            }
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        let gate = try await client.scopedGate(directory: "/work/a+b & 界")
        #expect(gate.automationsEnabled == false)
        #expect(gate.commandAvailable == true)
        #expect(requests.count == 2)
        for request in requests {
            #expect(formValue("location[directory]", in: request.url) == "/work/a+b & 界")
        }
        #expect(requests[0].url?.path == "/api/config")
        #expect(requests[1].url?.path == "/api/command")
    }

    @Test func scopedGateDefaultsEnabledWhenNoDocumentMentionsAutomations() async throws {
        let port = 13609
        AutomationURLProtocol.handler = { request in
            if request.url?.path == "/api/config" {
                return (200, Data(#"[{"type":"document","path":"/g","info":{}}]"#.utf8))
            }
            return (404, Data())
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        let gate = try await client.scopedGate(directory: "/work")
        #expect(gate.automationsEnabled == true)
        #expect(gate.commandAvailable == nil)
    }

    @Test func readFailureIsDefinitiveButMutationFailureIsUncertain() async throws {
        let port = 13610
        AutomationURLProtocol.handler = { request in
            if request.httpMethod == "GET" { return (503, Data()) }
            return (503, Data())
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        await expectFailure(.httpStatus(503)) { _ = try await client.list(directory: nil) }
        let draft = OpenCodeAutomationDraft(
            name: "A", trigger: .every(every: "1 minute", timeZone: nil),
            action: .prompt(text: "Review", target: nil))
        do {
            _ = try await client.create(.init(creator: nil, directory: "/work", draft: draft))
            Issue.record("a 5xx create was reported as a definite refusal")
        } catch let error as OpenCodeAutomationTransportError {
            #expect(error == .uncertain(.outcomeUnknown))
        }
    }

    @Test func malformedCreateResponseIsUncertain() async throws {
        let port = 13611
        AutomationURLProtocol.handler = { _ in
            (200, Data(#"{"data":{"id":"not-an-automation"}}"#.utf8))
        }
        defer { AutomationURLProtocol.handler = nil }
        let (client, session) = client(port: port)
        defer { session.invalidateAndCancel() }

        let draft = OpenCodeAutomationDraft(
            name: "A", trigger: .every(every: "1 minute", timeZone: nil),
            action: .prompt(text: "Review", target: nil))
        do {
            _ = try await client.create(.init(creator: nil, directory: "/work", draft: draft))
            Issue.record("a malformed accepted create was reported as a definite refusal")
        } catch let error as OpenCodeAutomationTransportError {
            #expect(error == .uncertain(.invalidResponse))
        }
    }

    private func expectFailure(
        _ expected: OpenCodeAutomationFailure,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("expected \(expected)")
        } catch let error as OpenCodeAutomationTransportError {
            #expect(error == .refused(expected))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    private func client(port: Int, password: String = "test-password")
        -> (OpenCodeAutomationHTTPClient, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AutomationURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let endpoint = OpenCodeServiceEndpoint(
            url: URL(string: "http://127.0.0.1:\(port)")!, password: password)
        return (OpenCodeAutomationHTTPClient(endpoint: endpoint, session: session), session)
    }

    private func requestBody(_ request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func formValue(_ name: String, in url: URL?) -> String? {
        guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return components.percentEncodedQueryItems?
            .first { $0.name.removingPercentEncoding == name }?
            .value?.removingPercentEncoding
    }
}

private final class LockedAutomationRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []

    func append(_ request: URLRequest) { lock.withLock { storage.append(request) } }
    var first: URLRequest? { lock.withLock { storage.first } }
    var all: [URLRequest] { lock.withLock { storage } }
    var count: Int { lock.withLock { storage.count } }
    subscript(index: Int) -> URLRequest { lock.withLock { storage[index] } }
}

extension LockedAutomationRequests: Sequence {
    func makeIterator() -> IndexingIterator<[URLRequest]> {
        lock.withLock { storage }.makeIterator()
    }
}

private final class LockedAutomationReplies: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [(Int, Data)]

    init(_ replies: [(Int, Data)]) { self.replies = replies }

    func next() -> (Int, Data) {
        lock.withLock {
            guard !replies.isEmpty else { return (500, Data()) }
            return replies.removeFirst()
        }
    }
}

private final class AutomationURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        do {
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
#endif
